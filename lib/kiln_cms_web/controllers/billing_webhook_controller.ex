defmodule KilnCMSWeb.BillingWebhookController do
  @moduledoc """
  Inbound payment-provider webhooks (#337 Phase 2).

  Authorized by the provider's HMAC signature over the **raw** request body — not
  by a session — so the route is CSRF-free and every action runs
  `authorize?: false` behind that verification. The raw bytes are preserved by
  `KilnCMSWeb.Plugs.RawBodyReader`; re-encoding the parsed JSON would not reproduce
  them.

  ## Verify → record+enqueue → ack

  Processing is **not** inline. The provider times out at around 20 seconds and
  treats a timeout as a failure, while handling an event does one or two outbound
  API calls plus a multi-row transaction — an inline bet against an external API on
  a path whose failure mode is "the provider disables our endpoint". Recording
  before enqueuing also means the durable dedupe record exists before any work
  starts.

  ## This controller must never read the ambient tenant

  `KilnCMSWeb.Plugs.SetTenant` resolves the tenant from `conn.host` and falls back
  to the default org for an unknown host; a webhook arrives at whatever host the
  provider was configured with. Organization resolution happens from the event, in
  `KilnCMS.Billing.Webhooks`.

  ## Status codes

  | Condition | Code | Why |
  |---|---|---|
  | billing not configured | 404 | don't confirm the route exists on an unconfigured instance |
  | billing set up, but a secret can't be read | 404 | the same answer, so a caller learns nothing; the log says which secret and why (`KilnCMS.Billing.UnreadableKeys`, #4035), once a day per node while the reason stays the same |
  | missing raw body | 400 | reader misconfiguration; must be loud |
  | missing/invalid signature | 400 | the provider's convention. Not 401/403, which invite retry loops and read as a WAF block |
  | malformed payload, or no id/type | 400 | genuine malformation, post-verification |
  | duplicate of a `:processed`/`:ignored` or live `:processing` event | 200 | we already have it; anything else makes the provider retry work we've done |
  | duplicate of a `:received`/`:failed` (or stale `:processing`) event | 200 | acked **after** re-enqueueing its job (the job is unique, so a pending one is not doubled) |
  | duplicate whose row cannot be read or re-enqueued | 500 | the provider must retry |
  | duplicate whose status this release does not know (#3508) | 500 | it may not be settled; the provider must retry |
  | unhandled event type | 200 | success from the provider's view; no row written |
  | recorded and enqueued | 200 | |
  | record/enqueue failure | 500 | we have *not* durably accepted it, so the provider must retry |

  Recording and enqueueing are one transaction (`WebhookEvent`'s `:receive`), so a
  failed enqueue leaves no row and the redelivery starts clean. A crash **after**
  the 200 is never redelivered by the provider; that recovery is the worker's
  rescue, Oban's retry and the stale-`:processing` reclaim, not this controller.
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.Billing
  alias KilnCMS.Billing.Subscriptions
  alias KilnCMS.Billing.UnreadableKeys
  alias KilnCMS.Billing.WebhookEvent

  @signature_header "stripe-signature"

  def stripe(conn, _params) do
    if Billing.configured?() do
      UnreadableKeys.rearm(:webhook)
      handle(conn)
    else
      # Logged when a secret is set up but can't be read (#4035): the provider's
      # deliveries are lost until it is fixed, and the answer can't say so.
      UnreadableKeys.warn(:webhook)
      send_resp(conn, :not_found, "")
    end
  end

  defp handle(conn) do
    with {:ok, raw_body} <- raw_body(conn),
         {:ok, secret} <- webhook_secret(),
         {:ok, event} <- verify(raw_body, signature(conn), secret),
         {:ok, id, type} <- identify(event) do
      record(conn, event, id, type)
    else
      {:error, reason} -> reject(conn, reason)
    end
  end

  # A verified event we don't act on is acked without writing a row, so a
  # misconfigured endpoint sending every event type can't fill the table.
  defp record(conn, event, id, type) do
    if Subscriptions.handled?(type) do
      insert_and_enqueue(conn, event, id, type)
    else
      send_resp(conn, :ok, "")
    end
  end

  defp insert_and_enqueue(conn, event, id, type) do
    # authorize?: false — (moduledoc) a webhook has no actor, and
    # `WebhookEvent`'s policies forbid every create — the grant is the
    # provider's HMAC over the raw body, already checked by `verify/3` above.
    # The org is resolved from the event later, never from `conn`.
    case Billing.receive_webhook_event(
           %{provider: :stripe, provider_event_id: id, type: type, payload: event},
           authorize?: false
         ) do
      {:ok, _record} ->
        send_resp(conn, :ok, "")

      {:error, %{errors: errors}} ->
        # A duplicate is matched STRUCTURALLY on the dedupe identity, never on
        # error text. We already hold this event; whether it still needs a job
        # depends on its row.
        if WebhookEvent.duplicate?(errors) do
          redeliver(conn, id)
        else
          Logger.error("billing webhook: could not record event #{id}")
          send_resp(conn, :internal_server_error, "")
        end

      {:error, _reason} ->
        Logger.error("billing webhook: could not record event #{id}")
        send_resp(conn, :internal_server_error, "")
    end
  end

  # A redelivery of an event we hold. If it is unsettled the previous attempt
  # may have died before processing it, so enqueue again: the job is unique while
  # pending and `:claim` guards double processing. A settled or actively claimed
  # event is just acked.
  defp redeliver(conn, id) do
    # authorize?: false — same grant as the insert: the verified HMAC. The
    # `by_event_id` read is platform-admin only for people, and a webhook has no
    # actor.
    case Billing.webhook_event_by_event_id(id, authorize?: false, not_found_error?: false) do
      {:ok, %WebhookEvent{} = row} ->
        cond do
          WebhookEvent.held?(row) ->
            # Not known to be settled, so not acked: the provider tries again,
            # and a release that knows the value can answer (#3508).
            Logger.error("billing webhook: event #{id} is in a state this release does not know")
            send_resp(conn, :internal_server_error, "")

          WebhookEvent.redeliverable?(row) ->
            enqueue(conn, row)

          true ->
            send_resp(conn, :ok, "")
        end

      _missing_or_error ->
        Logger.error("billing webhook: could not look up duplicate event #{id}")
        send_resp(conn, :internal_server_error, "")
    end
  end

  defp enqueue(conn, row) do
    case KilnCMS.Billing.WebhookWorker.enqueue(row) do
      {:ok, _job} ->
        send_resp(conn, :ok, "")

      {:error, _reason} ->
        Logger.error("billing webhook: could not re-enqueue event #{row.provider_event_id}")
        send_resp(conn, :internal_server_error, "")
    end
  end

  defp reject(conn, reason) do
    # Logged without the body or the signature header — neither belongs in logs.
    Logger.warning("billing webhook rejected: #{inspect(reason)}")
    send_resp(conn, :bad_request, "")
  end

  defp raw_body(conn) do
    case conn.private[:raw_body] do
      body when is_binary(body) and body != "" -> {:ok, body}
      _other -> {:error, :missing_raw_body}
    end
  end

  defp webhook_secret do
    case Billing.credentials() do
      {:ok, %{webhook_secret: secret}} -> {:ok, secret}
      {:error, reason} -> {:error, reason}
    end
  end

  defp signature(conn) do
    case get_req_header(conn, @signature_header) do
      [value | _rest] -> value
      [] -> nil
    end
  end

  defp verify(raw_body, signature, secret) do
    case Billing.provider().verify_webhook(raw_body, signature, secret, []) do
      {:ok, event} -> {:ok, event}
      {:error, reason} -> {:error, reason}
    end
  end

  defp identify(%{"id" => id, "type" => type}) when is_binary(id) and is_binary(type),
    do: {:ok, id, type}

  defp identify(_event), do: {:error, :missing_event_id_or_type}
end
