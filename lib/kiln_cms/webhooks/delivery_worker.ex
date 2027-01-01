defmodule KilnCMS.Webhooks.DeliveryWorker do
  @moduledoc """
  Delivers a single webhook: POSTs the signed JSON payload to one endpoint.
  Retried with backoff by Oban; non-2xx responses and transport errors fail
  the job so it retries. Every attempt is recorded on the `WebhookDelivery`
  ledger row; exhausting the retries marks it `:failed` and counts against
  the endpoint's `consecutive_failures` (auto-disable — see
  `KilnCMS.Webhooks`). A deleted endpoint settles the row and succeeds; an
  inactive one only receives `"ping"` test deliveries — and retractions, when
  it was auto-disabled rather than switched off by an admin.

  A retraction (#1926) carries `"retraction" => true` in its args and its own
  `max_attempts` (`KilnCMS.Webhooks.retraction_max_attempts/0`); `backoff/1`
  spaces its attempts by `KilnCMS.Webhooks.retraction_backoff/1`. Its outcome
  never touches the endpoint's failure count, and an exhausted one is handed
  to `KilnCMS.Webhooks.RetractionLost`. To an endpoint auto-disabled for longer
  than `KilnCMS.Webhooks.retraction_stale_after_days/0` the first failure is
  final. One that gets through stamps the document's earlier lost retractions
  to that endpoint as recovered (`KilnCMS.Webhooks.mark_recovered/2`).
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 5

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Deprecations
  alias KilnCMS.SafeFetch
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMS.Webhooks
  alias KilnCMS.Webhooks.HealthNotice
  alias KilnCMS.Webhooks.RetractionLost
  alias KilnCMS.Webhooks.SlackFormat

  @impl Oban.Worker
  def backoff(%Oban.Job{args: %{"retraction" => true}, attempt: attempt}),
    do: Webhooks.retraction_backoff(attempt)

  def backoff(%Oban.Job{} = job), do: Oban.Worker.backoff(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id, "org_id" => tenant}} = job)
      when is_binary(tenant) do
    # `org_id` scopes the ledger read/settlement to the delivery's site (epic
    # #336); every job this release enqueues carries it.
    with {:ok, delivery} <- fetch_delivery(id, tenant),
         :ok <- known_status(delivery),
         {:ok, endpoint} <- fetch_endpoint(delivery, tenant) do
      attempt(%{delivery | endpoint: endpoint}, job)
    else
      # Ledger row pruned/deleted from under the job — nothing to deliver.
      :gone ->
        :ok

      {:unknown_status, message} ->
        Logger.warning("Webhook delivery #{id} not sent: " <> message)
        {:error, message}

      {:error, error} ->
        Logger.error(
          "Webhook delivery #{id} could not be read, retrying: " <> Exception.message(error)
        )

        {:error, error}
    end
  end

  # Any other shape was enqueued by a release before 0.12: a ledger job with no
  # `org_id`, or a pre-ledger `endpoint_id`/`event`/`payload` job. 0.12 still
  # ran both with a deprecation warning; 1.0 removed them (#1543). Cancelled,
  # not raised: a crash would retry a job that can never succeed, and running it
  # against a guessed org is exactly the fallback that was removed.
  def perform(%Oban.Job{args: args}), do: Deprecations.cancel_legacy_job(__MODULE__, args)

  # Both reads run as `Webhooks.system/0` (#1659) with `authorize_with: :error`.
  # Under a filter policy a refused read comes back as "not found", and each
  # "not found" here is a decision: a missing ledger row means "pruned, nothing
  # to deliver" (the job succeeds and the webhook is never sent), and a missing
  # endpoint means "deleted" (the row is settled as failed and the job
  # succeeds). A lost grant must read as neither. With `:error` it is a
  # Forbidden, which `perform/1` logs and hands to Oban to retry.
  #
  # The endpoint is read on its own rather than `load:`-ed with the delivery:
  # a relationship load authorizes with the relationship's own
  # `authorize_read_with` (`:filter` by default), not with the parent read's,
  # so a refused endpoint would have loaded as `nil`, which is "deleted".
  defp fetch_delivery(id, tenant) do
    case CMS.get_webhook_delivery(id,
           actor: Webhooks.system(),
           authorize_with: :error,
           tenant: tenant
         ) do
      {:ok, delivery} -> {:ok, delivery}
      {:error, error} -> if not_found?(error), do: :gone, else: {:error, error}
    end
  end

  # A status a newer release added (#3508) may mean the row is held or called
  # off, and an attempt here would send it and overwrite the status. The job
  # fails and retries instead, leaving the row as it is, so a node that knows
  # the status can take it.
  defp known_status(%{status: %UnknownAtom{value: value}}),
    do: {:unknown_status, "its status #{inspect(value)} is not one this release knows"}

  defp known_status(_delivery), do: :ok

  # The reference nilifies when the endpoint is deleted (#1926).
  defp fetch_endpoint(%{endpoint_id: nil}, _tenant), do: {:ok, nil}

  defp fetch_endpoint(delivery, tenant) do
    case CMS.get_webhook_endpoint(delivery.endpoint_id,
           actor: Webhooks.system(),
           authorize_with: :error,
           tenant: tenant
         ) do
      {:ok, endpoint} -> {:ok, endpoint}
      {:error, error} -> if not_found?(error), do: {:ok, nil}, else: {:error, error}
    end
  end

  defp not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.all?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(_error), do: false

  defp attempt(%{endpoint: endpoint} = delivery, job) do
    cond do
      is_nil(endpoint) or match?(%Ash.NotLoaded{}, endpoint) ->
        settle(delivery, job, {:error, "endpoint deleted"}, true)
        :ok

      not WebhookEndpoint.receives?(endpoint, delivery.event, delivery.retraction) ->
        settle(delivery, job, {:error, "endpoint inactive"}, true)
        :ok

      true ->
        outcome = deliver(endpoint, delivery.id, delivery.event, delivery.payload)
        final? = final_attempt?(delivery, job)
        settle(delivery, job, outcome, final?)

        case outcome do
          {:ok, _status} -> :ok
          # Settled as final before Oban's budget ran out (a stale endpoint):
          # stop here, or the next retry would reopen a settled row.
          {:error, reason} when final? and job.attempt < job.max_attempts -> {:cancel, reason}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # A retraction to an endpoint that has sat auto-disabled past the stale
  # window gets one attempt, not a day of them (#1926): a long-dead receiver
  # must not hold queue slots for every unpublish.
  defp final_attempt?(%{retraction: true, endpoint: endpoint}, job),
    do: job.attempt >= job.max_attempts or Webhooks.stale_endpoint?(endpoint)

  defp final_attempt?(_delivery, job), do: job.attempt >= job.max_attempts

  # Record this attempt on the ledger row — and, when the outcome is final,
  # on the endpoint's health counters (success resets, exhaustion bumps and
  # may auto-disable).
  #
  # Written as `Webhooks.system/0` (#1659). A bookkeeping write that fails —
  # the grant lost, or the database — is LOGGED and does not change the job's
  # outcome, which the POST alone decides. Raising here after a 2xx would fail
  # the job and have Oban send the webhook again, a duplicate the receiver can
  # only drop by `delivery_id`; swallowing it without a word would leave the
  # row `:pending` with nobody told why.
  defp settle(delivery, job, {:ok, status}, _final?) do
    # The fetched delivery/endpoint carry their org; settle under it (epic #336).
    delivery
    |> CMS.record_webhook_delivery_attempt(
      %{
        status: :succeeded,
        attempts: job.attempt,
        last_status: status,
        last_error: nil,
        delivered_at: DateTime.utc_now()
      },
      actor: Webhooks.system(),
      tenant: delivery.org_id
    )
    |> log_unrecorded(delivery, "attempt")

    # `record_delivery_success` decides on the row as it now stands, not on
    # this job's copy: it resets an endpoint that is active, and leaves one
    # that is not (a ping, a retraction to an auto-disabled endpoint, or an
    # endpoint auto-disabled since this job read it) exactly as it is (#1926).
    if delivery.endpoint do
      delivery.endpoint
      |> CMS.record_webhook_success(%{}, actor: Webhooks.system(), tenant: delivery.org_id)
      |> log_unrecorded(delivery, "endpoint success")
    end

    Webhooks.mark_recovered(delivery, DateTime.utc_now())
    KilnCMS.Propagation.delivery_settled(delivery)

    # The 2xx is where a read-back check starts looking (#3951). Like the two
    # above it logs its own failures: raising here would send the webhook again.
    KilnCMS.Readback.acknowledged(delivery, DateTime.utc_now())
  end

  defp settle(delivery, job, {:error, reason}, final?) do
    delivery
    |> CMS.record_webhook_delivery_attempt(
      failure_attrs(job, reason, final?),
      actor: Webhooks.system(),
      tenant: delivery.org_id
    )
    |> log_unrecorded(delivery, "attempt")

    # A given-up delivery is terminal for its propagation record (#1927), and
    # for its read-back check: there is no change to look for (#3951).
    if final? do
      KilnCMS.Propagation.delivery_settled(delivery)
      KilnCMS.Readback.not_delivered(delivery)
    end

    cond do
      not final? ->
        :ok

      # A retraction never counts towards auto-disable (#1926); exhausting one
      # is surfaced instead. Not for a deleted endpoint: its ledger rows go
      # with it, and there is nobody left to retract from.
      delivery.retraction ->
        if is_struct(delivery.endpoint, KilnCMS.CMS.WebhookEndpoint),
          do:
            RetractionLost.surface(delivery, reason,
              notify?: not Webhooks.stale_endpoint?(delivery.endpoint)
            )

      # Bump health only for a live endpoint that truly exhausted its retries —
      # a failed ping against an already-disabled endpoint proves nothing new.
      # The first failure in a row, and the one that switches the endpoint
      # off, are told to the site's admins (`HealthNotice`). This job's copy
      # only filters: `record_delivery_failure` counts on the row as it now
      # stands, and the notice reads the record it returns (#2737).
      is_struct(delivery.endpoint, KilnCMS.CMS.WebhookEndpoint) and delivery.endpoint.active ->
        record_endpoint_failure(delivery)

      true ->
        :ok
    end
  end

  defp record_endpoint_failure(delivery) do
    case CMS.record_webhook_failure(delivery.endpoint, %{},
           actor: Webhooks.system(),
           tenant: delivery.org_id
         ) do
      {:ok, endpoint} -> HealthNotice.surface(endpoint)
      error -> log_unrecorded(error, delivery, "endpoint failure")
    end
  end

  # A failed attempt; the last one gives the delivery up, and stamps when
  # (#1928): `updated_at` moves again on a later recovery or payload scrub.
  defp failure_attrs(job, reason, final?) do
    base = %{attempts: job.attempt, last_status: parse_status(reason), last_error: reason}

    if final?,
      do: Map.merge(base, %{status: :failed, failed_at: DateTime.utc_now()}),
      else: Map.put(base, :status, :pending)
  end

  defp log_unrecorded({:ok, _record}, _delivery, _what), do: :ok

  defp log_unrecorded({:error, error}, delivery, what) do
    Logger.error(
      "Webhook delivery #{delivery.id}: #{what} not recorded on the ledger: " <>
        Exception.message(error)
    )
  end

  # "endpoint returned HTTP 503" → 503, for the ledger's status column.
  defp parse_status("endpoint returned HTTP " <> code), do: String.to_integer(code)
  defp parse_status(_reason), do: nil

  # The address pinning, the TLS options that keep SNI and hostname
  # verification pointed at the real name, the restored `Host` header and the
  # refusal to follow a redirect all live in `KilnCMS.SafeFetch` — extracted
  # from this function, and since #753 called from it rather than copied beside
  # it. There was one correct implementation and two copies of it; the next
  # TLS-option edit would have touched one.
  #
  # A secret that does not open (the `SECRET_KEY_BASE` it was encrypted under
  # has been rotated away) refuses the delivery rather than sending it unsigned
  # or signed with something the receiver never saw: either would be rejected
  # at a receiver that verifies, and accepted at one that does not.
  defp deliver(endpoint, delivery_id, event, payload) do
    case WebhookEndpoint.secret(endpoint) do
      nil ->
        {:error, "delivery failed: signing secret unreadable"}

      secret ->
        deliver_to(WebhookEndpoint.url(endpoint), endpoint, secret, delivery_id, event, payload)
    end
  end

  # The URL is encrypted under the same `SECRET_KEY_BASE` (#2794). There is
  # nowhere to send to until an admin enters it again.
  defp deliver_to(nil, _endpoint, _secret, _delivery_id, _event, _payload),
    do: {:error, "delivery failed: endpoint URL unreadable"}

  defp deliver_to(url, endpoint, secret, delivery_id, event, payload) do
    case body(endpoint, delivery_id, event, with_live_url(payload, event, url)) do
      {:ok, body} -> post_body(url, secret, delivery_id, event, body)
      {:error, reason} -> {:error, reason}
    end
  end

  # A Kiln ping tells the receiver its own full URL. The ledger holds it masked
  # (#2794), so it is put in here, before the body is signed. A Slack ping
  # carries none, and its rendering prints none.
  defp with_live_url(%{"endpoint_url" => _masked} = payload, "ping", url),
    do: %{payload | "endpoint_url" => url}

  defp with_live_url(payload, _event, _url), do: payload

  # The body is rendered here, at send time, by the endpoint's format (#2245),
  # and the signature below covers the body actually sent: Slack ignores the
  # headers, but there stays one send path, and a relay in front of a
  # Slack-compatible receiver can still verify them.
  #
  # Kiln's envelope: `delivery_id` rides inside the body, so the signature
  # covers it; the header copy is for routing and logging without a parse.
  # Stable across a delivery's retries — it is the ledger row's id.
  defp body(%{format: :kiln}, delivery_id, event, payload),
    do: {:ok, Jason.encode!(%{event: event, data: payload, delivery_id: delivery_id})}

  defp body(%{format: :slack} = endpoint, _delivery_id, event, payload),
    do: {:ok, Jason.encode!(SlackFormat.render(event, with_site_name(payload, endpoint)))}

  # A format a later release added (`KilnCMS.Types.UnknownAtom`), met after a
  # rollback: this release cannot render it, and sending Kiln's envelope to a
  # receiver set up for something else would only fail there.
  defp body(_unknown, _delivery_id, _event, _payload),
    do: {:error, "delivery failed: endpoint format not supported by this release"}

  # A payload that names no site gets the endpoint's site's name at send time
  # (#2797), for the Slack message only; the ledger row keeps what was queued.
  # A ping queued by a 1.9 node while a rolling deploy to 1.10 was under way
  # carries Kiln's ping payload (`message`, `endpoint_url`, `sent_at`) and no
  # `site_name`, and was posted as "KilnCMS webhook test for `-`". Not a
  # clause for that one shape: any Slack render without a name falls back here.
  defp with_site_name(payload, endpoint) when is_map(payload) do
    case Map.get(payload, "site_name", Map.get(payload, :site_name)) do
      name when is_binary(name) and name != "" ->
        payload

      _missing ->
        payload
        |> Map.delete(:site_name)
        |> Map.put("site_name", KilnCMS.Branding.for_org(endpoint.org_id).site_name)
    end
  end

  defp with_site_name(payload, _endpoint), do: payload

  defp post_body(url, secret, delivery_id, event, body) do
    # Headers are built here, at send time, from nothing the job stored: a job
    # enqueued before an upgrade goes out with the headers of the release that
    # runs it. That is how #1616 dropped the body-only `x-kilncms-signature`
    # without a job migration.
    timestamp = System.system_time(:second)

    headers =
      [
        {"content-type", "application/json"},
        {Webhooks.timestamped_signature_header(),
         Webhooks.timestamped_signature(secret, timestamp, body)},
        {Webhooks.event_header(), event},
        {Webhooks.delivery_id_header(), delivery_id}
      ]

    url
    |> SafeFetch.post(body,
      headers: headers,
      tls_link: :webhooks,
      # Bound how long a slow or hanging endpoint can hold this Oban worker;
      # queue concurrency is limited. `req_options` is applied last, so the
      # test env can still override it.
      receive_timeout: 15_000,
      # A webhook receiver's response body is never read — only its status
      # decides the ledger. `truncate_body: true` keeps the default byte cap
      # protecting this worker's memory while making a chatty endpoint a
      # delivered 200 rather than a failure, which is what it was before the
      # cap existed.
      truncate_body: true,
      req_options: Webhooks.req_options()
    )
    |> classify()
  end

  # The ledger's `last_error` is read by humans and its vocabulary is documented
  # on `KilnCMS.CMS.WebhookDelivery` — `"endpoint returned HTTP 500"`,
  # `"delivery failed: timeout"`, `"blocked webhook URL: …"`. `SafeFetch` writes
  # for its own callers and prefixes differently, so each of its shapes is
  # translated rather than wrapped: wrapping produced
  # `"delivery failed: request failed: %Req.TransportError{…}"`, which is the
  # documented vocabulary with somebody else's inside it.
  #
  # Matching on another module's message text is a deliberate coupling to a
  # display string. Getting it wrong costs a less specific message, never a
  # wrong delivery outcome — every clause below settles the same way. The
  # translations are pinned by tests so a reworded `SafeFetch` goes red here
  # instead of quietly double-prefixing again.
  defp classify({:ok, %{status: status}}) when status in 200..299, do: {:ok, status}
  defp classify({:ok, %{status: status}}), do: {:error, "endpoint returned HTTP #{status}"}

  defp classify({:error, "blocked URL: " <> reason}),
    do: {:error, "blocked webhook URL: #{reason}"}

  defp classify({:error, "request failed: " <> reason}),
    do: {:error, "delivery failed: #{reason}"}

  defp classify({:error, reason}), do: {:error, "delivery failed: #{reason}"}
end
