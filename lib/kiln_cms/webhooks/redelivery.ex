defmodule KilnCMS.Webhooks.Redelivery do
  @moduledoc """
  **Redeliver failed since a time** (#2584): one endpoint's failed
  deliveries, sent again in one go. It is the recovery for an endpoint that
  failed for a while (a receiver answering `429` during
  `mix kiln.refire_all --notify`, say) and was auto-disabled: the deliveries
  screen lists only the newest 25 rows, so pressing each row's button was
  never practical.

  It is `KilnCMS.CMS.WebhookDelivery`'s `:redeliver_failed` action
  (`KilnCMS.CMS.redeliver_failed_webhook_deliveries/3`), admin-only, and each
  row goes out through `KilnCMS.Webhooks.redeliver/2`, the path the row's own
  button takes: a new ledger row and job, the same payload, signature and
  envelope.

  ## Which rows

  Failed rows of the endpoint created at or after `since`, oldest first, and
  of those only the ones nothing has superseded:

    * **not sent again already** (`redelivered_at` is unset). Each row is
      stamped as it is queued, inside the action's transaction, and the rows
      are read `FOR UPDATE SKIP LOCKED`, so two admins (or a double submit)
      never send one row twice;
    * **not a test ping**;
    * **the newest delivery of its document to this endpoint.** A failed
      `post.updated` followed by a delivered `post.unpublished` must not be
      sent again: it would put the withdrawn body back at the receiver. So a
      row is left out when any later row of this endpoint (whatever its
      event or status) carries the same payload `id`. Of several failed rows
      of one document, only the last is sent.
    * **of a document still on the delivery path**, for an event that sends
      a document's body (`<type>.published`, `.updated`, `.restored`): the
      document must still have a fired artifact. Unpublishing, deleting and
      purging remove those, and a manually disabled endpoint is sent no
      retraction (only an auto-disabled one is), so without this check a
      body withdrawn while the endpoint was off would go back out. A
      retraction, a domain event (`release.published`) and a taxonomy event
      are not checked.

  At most `cap/0` rows per call (default 100), each held back
  `spacing/0` seconds more than the one before (default 2), so a receiver
  that was rate-limiting is not handed the whole batch at once and tripped
  again. The result says whether more remain: run it again.

  ## What it cannot recover

  Only what has a ledger row. While an endpoint is disabled, a dispatch
  writes no row for it (only retractions still go to a disabled endpoint),
  so the events of that time are not here at all. To catch a receiver up on
  a whole site, re-announce it (`mix kiln.refire_all --notify --org <id>`)
  or have it read `GET /api/sync`.

  The endpoint must be active: the delivery worker settles a delivery to a
  disabled endpoint as failed without sending it.
  """

  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.CMS.WebhookDelivery
  alias KilnCMS.Webhooks

  @default_cap 100
  @default_spacing 2

  @doc "How many rows one call sends at most (`config :kiln_cms, #{inspect(__MODULE__)}, cap: n`)."
  @spec cap() :: pos_integer()
  def cap, do: config(:cap, @default_cap)

  @doc "Seconds between two queued redeliveries (`spacing: n` in the same config)."
  @spec spacing() :: non_neg_integer()
  def spacing, do: config(:spacing, @default_spacing)

  @doc """
  The `:redeliver_failed` action's body. `{:ok, %{queued: n, more: boolean}}`,
  or an error: no tenant, an endpoint the actor cannot read in this org, or
  a disabled endpoint.
  """
  @spec run(Ash.UUID.t(), DateTime.t(), map()) ::
          {:ok, %{queued: non_neg_integer(), more: boolean()}} | {:error, term()}
  def run(endpoint_id, since, context)

  # The resource is `global?` outside strict tenancy: without a tenant the
  # reads below would span every org.
  def run(_endpoint_id, _since, %{tenant: nil}),
    do: {:error, "redeliver_failed needs a tenant: pass `tenant:` the endpoint's org"}

  def run(endpoint_id, since, context) do
    org_id = Ash.ToTenant.to_tenant(context.tenant, WebhookDelivery)
    opts = [actor: context.actor, tenant: org_id, authorize?: Map.get(context, :authorize?, true)]

    # Read as the caller, in the caller's org: an `:uuid` argument names a
    # row, it does not grant it.
    with {:ok, endpoint} <- CMS.get_webhook_endpoint(endpoint_id, opts),
         :ok <- active(endpoint) do
      rows = candidates(endpoint.id, since, opts)
      on_path = on_delivery_path(org_id, rows)
      {send, rest} = rows |> Enum.filter(&deliverable?(&1, on_path)) |> Enum.split(cap())

      send
      |> Enum.with_index()
      |> Enum.each(fn {row, index} ->
        CMS.mark_webhook_delivery_redelivered!(row, opts)
        Webhooks.redeliver(row, schedule_in: index * spacing())
      end)

      {:ok, %{queued: length(send), more: rest != [] or length(rows) > read_bound()}}
    end
  end

  # Candidates read per call: the cap, and room for rows the current-state
  # check leaves out, so a run of withdrawn documents does not use up a run.
  defp read_bound, do: cap() * 5

  @body_verbs ~w(published updated restored)

  @spec deliverable?(struct(), %{optional(Ash.UUID.t()) => true}) :: boolean()
  defp deliverable?(row, on_path) do
    if body_event?(row.event), do: Map.has_key?(on_path, document_id(row)), else: true
  end

  defp body_event?(event) do
    event not in KilnCMS.CMS.WebhookEndpoint.domain_events() and
      match?(
        {_type, verb} when verb in @body_verbs,
        KilnCMS.CMS.WebhookEndpoint.content_event_parts(event)
      )
  end

  defp document_id(row), do: WebhookDelivery.document_id(row.payload)

  # The candidates' documents that still have a fired artifact: one query
  # per call.
  @spec on_delivery_path(Ash.UUID.t(), [struct()]) :: %{optional(Ash.UUID.t()) => true}
  defp on_delivery_path(org_id, rows) do
    ids =
      for row <- rows, body_event?(row.event), id = document_id(row), uniq: true, do: id

    fired(org_id, ids)
  end

  @spec fired(Ash.UUID.t(), [Ash.UUID.t()]) :: %{optional(Ash.UUID.t()) => true}
  defp fired(_org_id, []), do: %{}

  # Existence only: no body is read, and the ids come from this org's own
  # ledger rows.
  defp fired(org_id, ids) do
    %{rows: rows} =
      KilnCMS.Repo.query!(
        "SELECT DISTINCT document_id FROM published_artifacts WHERE org_id = $1 AND document_id = ANY($2)",
        [Ecto.UUID.dump!(org_id), Enum.map(ids, &Ecto.UUID.dump!/1)]
      )

    Map.new(rows, fn [id] -> {Ecto.UUID.load!(id), true} end)
  end

  defp active(%{active: true}), do: :ok
  defp active(_endpoint), do: {:error, "the endpoint is disabled: enable it first"}

  defp candidates(endpoint_id, since, opts) do
    query =
      WebhookDelivery
      |> Ash.Query.filter(
        endpoint_id == ^endpoint_id and status == :failed and inserted_at >= ^since and
          is_nil(redelivered_at) and event != "ping"
      )
      |> Ash.Query.filter(
        fragment(
          """
          NOT EXISTS (
            SELECT 1 FROM webhook_deliveries later
            WHERE later.org_id = ? AND later.endpoint_id = ?
              AND later.payload->>'id' = (?)->>'id'
              AND later.inserted_at > ?
          )
          """,
          org_id,
          endpoint_id,
          payload,
          inserted_at
        )
      )
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.Query.limit(read_bound() + 1)
      |> Ash.Query.lock("FOR UPDATE SKIP LOCKED")

    CMS.list_webhook_deliveries!(Keyword.put(opts, :query, query))
  end

  defp config(key, default) do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
