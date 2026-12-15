defmodule KilnCMS.Billing.ReconcileWorker do
  @moduledoc """
  Repairs memberships whose provider events were lost (#3304).

  A membership's state is applied from provider webhooks. When those never
  arrive (the endpoint was disabled, the sweeper gave up on them, or they are
  past the provider's retry window), the row keeps its last state: an
  `:active` row whose period ended and whose renewal or cancellation never
  came keeps granting. Hourly by default (`KILN_BILLING_RECONCILE_CRON`), this
  sweep asks the provider for each such row's subscription and applies the
  answer through `KilnCMS.Billing.Subscriptions.reconcile/1`, the same check
  and write a delivered event goes through.

  ## Which rows

  Per organization, `Billing.stale_memberships/2`: `:active` or `:past_due`
  with a provider subscription, whose `current_period_end` is more than
  24 hours past (the provider renews at period end; a day is ample for the
  event to arrive). Of those, a row stamped by a provider event or a previous
  reconcile within the last hour (`last_provider_event_at`) is left for the
  next run, and at most 100 rows per organization are taken per run,
  oldest period end first.

  ## Outcomes

    * written: the provider's state differs, and is applied and stamped with
      the retrieval time, ordered as an event;
    * unchanged: the provider reports what the row holds; nothing is written;
    * ignored: the provider does not know the subscription (404, logged at
      warning), its status is unknown, or the event guard refused it;
      nothing is changed;
    * failed: a transport or provider error, or a write that lost a race
      with a webhook; the row is left and retried next run.

  One summary line per run (`checked`, `changed`, `unchanged`, `ignored`,
  `failed`) at info, warning when anything failed or was ignored, and the
  telemetry event `[:kiln_cms, :billing, :reconcile]` with those counts.

  ## Fails closed

  The reads run as the billing system actor with `authorize_with: :error`: a
  lost grant raises instead of finding no stale rows. Each org is swept even
  when another fails; the job then raises, naming the orgs that failed, so a
  failing sweep is never a quiet "checked 0".

  ## Scheduling

  A no-op until billing is configured (`KilnCMS.Billing.configured?/0`). On
  the `:billing_maintenance` queue, which a node of the previous release does
  not poll, so the provider calls never hold up the webhook sweeper's queue.
  Unique while one is queued or running, so runs never overlap; a run that
  hits the time budget stops early and leaves the rest for the next.
  """
  use Oban.Worker,
    queue: :billing_maintenance,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended]
    ]

  require Logger

  alias KilnCMS.Billing
  alias KilnCMS.Billing.Subscriptions

  @grace_hours 24
  @recheck_after_minutes 60
  @per_org 100
  # A run stops starting provider calls after this long (a provider outage
  # costs a request timeout per row); the job's own timeout is above it.
  @budget_ms :timer.minutes(20)

  @counts %{checked: 0, changed: 0, unchanged: 0, ignored: 0, failed: 0}

  @impl Oban.Worker
  def timeout(_job), do: @budget_ms + :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Billing.configured?(), do: run()
    :ok
  end

  @doc false
  # The sweep itself, for the worker and tests. Options: `:now`, `:per_org`
  # and `:budget_ms`. Returns the counts; raises when an org failed.
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms)
    per_org = Keyword.get(opts, :per_org, @per_org)

    {counts, failed_orgs} =
      Enum.reduce(KilnCMS.Accounts.list_org_ids(), {@counts, []}, fn org_id, {counts, failed} ->
        try do
          {sweep_org(org_id, now, per_org, deadline, counts), failed}
        rescue
          error ->
            Logger.error("billing reconcile failed for org #{org_id}: #{inspect(error)}")
            {counts, [org_id | failed]}
        end
      end)

    report(counts)

    if failed_orgs != [] do
      raise "billing reconcile incomplete for orgs #{inspect(Enum.reverse(failed_orgs))}"
    end

    counts
  end

  defp sweep_org(org_id, now, per_org, deadline, counts) do
    org_id
    |> stale(now, per_org)
    |> Enum.reduce_while(counts, fn membership, counts ->
      if System.monotonic_time(:millisecond) > deadline do
        Logger.warning("billing reconcile: time budget spent; the rest waits for the next run")
        {:halt, counts}
      else
        {:cont, tally(counts, reconcile_one(membership))}
      end
    end)
  end

  defp stale(org_id, now, per_org) do
    recheck_before = DateTime.add(now, -@recheck_after_minutes * 60, :second)

    # As the billing system actor, which `Membership` admits for `:stale`,
    # failing closed: a refused read raises rather than finding nothing.
    Billing.stale_memberships!(DateTime.add(now, -@grace_hours * 3600, :second),
      actor: Billing.system(),
      tenant: org_id,
      authorize_with: :error,
      query: [
        filter: [
          or: [
            [last_provider_event_at: [is_nil: true]],
            [last_provider_event_at: [less_than: recheck_before]]
          ]
        ],
        sort: [current_period_end: :asc, id: :asc],
        limit: per_org
      ]
    )
  end

  defp reconcile_one(membership) do
    case Subscriptions.reconcile(membership) do
      {:ok, _membership} ->
        :changed

      {:unchanged, _membership} ->
        :unchanged

      {:ignored, :subscription_not_found} ->
        Logger.warning(
          "billing reconcile: the provider does not know subscription " <>
            "#{inspect(membership.provider_subscription_id)} of membership #{membership.id}; " <>
            "left unchanged. Check it in the provider's dashboard."
        )

        :ignored

      {:ignored, _reason} ->
        :ignored

      {:error, reason} ->
        Logger.warning(
          "billing reconcile: membership #{membership.id} not reconciled, retried next run: " <>
            describe(reason)
        )

        :failed
    end
  rescue
    error ->
      Logger.warning(
        "billing reconcile: membership #{membership.id} not reconciled, retried next run: " <>
          inspect(error)
      )

      :failed
  end

  # A failed write is an Ash error, not the provider's; `describe_error/1`
  # would call it unreachable. A provider failure keeps its operator-facing
  # wording, which never echoes a response body.
  defp describe(%{__exception__: true} = error) when not is_struct(error, Req.TransportError),
    do: Exception.message(error)

  defp describe(reason), do: Billing.describe_error(reason)

  defp tally(counts, outcome),
    do: counts |> Map.update!(:checked, &(&1 + 1)) |> Map.update!(outcome, &(&1 + 1))

  defp report(%{checked: 0} = counts), do: emit(counts)

  defp report(counts) do
    level = if counts.failed + counts.ignored > 0, do: :warning, else: :info

    Logger.log(
      level,
      "billing reconcile: checked #{counts.checked}, changed #{counts.changed}, " <>
        "unchanged #{counts.unchanged}, ignored #{counts.ignored}, failed #{counts.failed}"
    )

    emit(counts)
  end

  defp emit(counts), do: :telemetry.execute([:kiln_cms, :billing, :reconcile], counts, %{})

  @doc "Hours past `current_period_end` before a membership is reconciled."
  @spec grace_hours() :: pos_integer()
  def grace_hours, do: @grace_hours

  @doc "Minutes after a provider stamp before the row is looked at again."
  @spec recheck_after_minutes() :: pos_integer()
  def recheck_after_minutes, do: @recheck_after_minutes

  @doc "Rows reconciled per organization per run, at most."
  @spec per_org() :: pos_integer()
  def per_org, do: @per_org
end
