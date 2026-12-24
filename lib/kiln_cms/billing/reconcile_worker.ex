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

  Per organization, `Billing.stale_memberships/2`, all holding a provider
  subscription, by a cutoff 24 hours back (the provider renews at period end;
  a day is ample for the event to arrive):

    * `:active` or `:past_due`, with a `current_period_end` before the cutoff;
    * `:active` or `:past_due` with no stored period end, or `:incomplete`,
      when the last provider event applied (or, with none, the row's last
      write) is before the cutoff (#3878).

  Of those, a row is due when no provider event or reconcile stamped it within
  the last hour (`last_provider_event_at`), and the sweep has not asked about
  it for 6 hours, or for 1 hour when that check failed
  (`reconcile_checked_at`, `reconcile_outcome`).

  ## Rows nobody can repair do not starve the rest

  Every row a run reaches is marked as checked at the run's start, whatever
  the answer (`Membership`'s `:record_reconcile_check`), and at most 100 rows
  per organization are taken per run, the one checked longest ago first and a
  never checked one before those (then the oldest period end). So rows the
  provider keeps answering the same way for go to the back of the queue
  instead of the front (#3878). A row the run did not reach is not marked.

  ## Outcomes

    * changed: the provider's state differs, and is applied and stamped with
      the retrieval time, ordered as an event;
    * unchanged: the provider reports what the row holds; the membership is
      left as it is;
    * ignored: the provider does not know the subscription (404), its status
      is unknown, the event guard refused it, or the account was erased;
      the membership is left as it is;
    * failed: a transport or provider error, or a write that lost a race
      with a webhook; the membership is left as it is and tried again after an
      hour.

  ## Stopping early

  Some failures say nothing about the row they met, and asking about the other
  rows would only spend the run's 20 minutes on timeouts:

    * a refused (401) or unreadable credential ends the run at once;
    * an outage is a timeout, a transport error, or a 403, 408, 429 or 5xx
      answer. 3 in a row, with no other answer in between, end the run when
      they come from more than one organization, and only their organization's
      turn when they all come from one. So an organization whose own rows
      always fail stops nobody else, and a real outage costs a run 4 calls at
      most.

  Ending the run logs one warning, with how many organizations it did not
  reach. Organizations are taken in a new random order on every run, so the
  ones left out by a stopped run, or by the time budget, are not the same ones
  each time. Rows not reached are still due, and first in their organization's
  order, whenever its turn comes.

  ## Logging

  An ignored or failed row is a warning when its answer differs from the last
  one, and once every 7 days while it stays the same (`reconcile_warned_at`);
  otherwise it is logged at debug. One summary line per run (`checked`,
  `changed`, `unchanged`, `ignored`, `failed`, `backlog`) at info, or warning
  when a row failed or was newly warned about, and the telemetry event
  `[:kiln_cms, :billing, :reconcile]` with those counts. `backlog` is how many
  due rows the per-organization limit left for a later run.

  ## Fails closed

  The reads run as the billing system actor with `authorize_with: :error`: a
  lost grant raises instead of finding no stale rows. A row whose check could
  not be marked fails its org too, since an unmarked row is taken first again.
  An org that fails, by an error or a raise, does not keep the others from
  being swept; the summary and the telemetry event still go out, and the job
  then raises, naming the orgs that failed, so a failing sweep is never a quiet
  "checked 0".

  ## Scheduling

  A no-op until billing is configured (`KilnCMS.Billing.configured?/0`):
  silent when it was never set up, or only in part. When a secret is set up
  but can't be read (`KilnCMS.Billing.unreadable_secrets/0`), the run is
  skipped with a warning that names the secret and the reason, never the key
  (#3992): when the reason changes, and once a day while it stays the same,
  per node. The run still succeeds and emits no telemetry event. On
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

  require Ash.Expr
  require Logger

  alias KilnCMS.Billing
  alias KilnCMS.Billing.Subscriptions

  @grace_hours 24
  @recheck_after_minutes 60
  # How long a settled answer stands before the provider is asked again.
  @settled_recheck_hours 6
  # Taken off both waits, so a run starting a little earlier in its hour than
  # the last one still finds the rows that one marked.
  @recheck_slack_minutes 5
  @per_org 100
  # Outages (`scope/1`) in a row that end an org's turn, or the run.
  @outage_limit 3
  @rewarn_after_days 7
  # How long an unreadable credential stays quiet after its warning.
  @unreadable_rewarn_ms :timer.hours(24)
  @unreadable_warned {__MODULE__, :unreadable_warned}
  # A run stops starting provider calls after this long (a provider outage
  # costs a request timeout per row); the job's own timeout is above it.
  @budget_ms :timer.minutes(20)

  @counts %{checked: 0, changed: 0, unchanged: 0, ignored: 0, failed: 0, backlog: 0}

  # What a run carries from row to row. `warned?`: a row was newly warned
  # about. `outages`: the org of each outage since the provider last answered.
  # `stop`: `:org` ends the org's turn, a text the run, for that reason.
  @start %{counts: @counts, warned?: false, outages: [], stop: nil, failed_orgs: []}

  @impl Oban.Worker
  def timeout(_job), do: @budget_ms + :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Billing.configured?() do
      rearm_unreadable_warning()
      run()
    else
      warn_unreadable()
    end

    :ok
  end

  @doc false
  # Why the run is skipped, when a secret is set up but can't be read. `now` is
  # monotonic milliseconds, given by tests. The latch is node-local and holds
  # the reasons, never a key.
  @spec warn_unreadable(integer()) :: :ok
  def warn_unreadable(now \\ System.monotonic_time(:millisecond)) do
    case Billing.unreadable_secrets() do
      # Never set up, set up in part, or disconnected.
      [] ->
        rearm_unreadable_warning()

      unreadable ->
        if unreadable_warning_due?(unreadable, now) do
          :persistent_term.put(@unreadable_warned, {unreadable, now})

          Logger.warning(
            "billing reconcile: skipped, no membership is checked until this is fixed: " <>
              "billing is set up, but " <> Enum.map_join(unreadable, "; ", &describe_unreadable/1)
          )
        end

        :ok
    end
  end

  @doc false
  # The next unreadable credential is reported again, whatever its reason.
  @spec rearm_unreadable_warning() :: :ok
  def rearm_unreadable_warning do
    :persistent_term.erase(@unreadable_warned)
    :ok
  end

  defp unreadable_warning_due?(unreadable, now) do
    case :persistent_term.get(@unreadable_warned, nil) do
      {^unreadable, warned_at} -> now - warned_at >= @unreadable_rewarn_ms
      _none_or_another_reason -> true
    end
  end

  defp describe_unreadable({secret, reason}),
    do: "the #{secret_label(secret)} can't be read (#{KilnCMS.Keys.describe_error(reason)})"

  defp secret_label(:secret_key), do: "API key"
  defp secret_label(:webhook_secret), do: "webhook signing secret"

  @doc false
  # The sweep itself, for the worker and tests. Options: `:now`, `:per_org`,
  # `:budget_ms` and `:order`, a function that puts the org ids in order.
  # Returns the counts; raises when an org failed.
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms)
    per_org = Keyword.get(opts, :per_org, @per_org)

    org_ids = KilnCMS.Accounts.list_org_ids()
    # Random, so no org is always behind one that uses the run up.
    order = Keyword.get(opts, :order, &Enum.shuffle/1)

    {acc, _left} =
      org_ids
      |> order.()
      |> Enum.reduce_while({@start, length(org_ids)}, fn org_id, {acc, left} ->
        acc = sweep_org(org_id, now, per_org, deadline, %{acc | stop: nil})
        left = left - 1

        if is_binary(acc.stop) do
          Logger.warning(
            "billing reconcile: stopped early, with #{left} more organization(s) " <>
              "not reached. #{acc.stop}"
          )

          {:halt, {acc, left}}
        else
          {:cont, {acc, left}}
        end
      end)

    report(acc)

    if acc.failed_orgs != [] do
      raise "billing reconcile incomplete for orgs #{inspect(Enum.reverse(acc.failed_orgs))}"
    end

    acc.counts
  end

  defp sweep_org(org_id, now, per_org, deadline, acc) do
    {memberships, backlog} = due(org_id, now, per_org)
    acc = update_in(acc.counts.backlog, &(&1 + backlog))
    Enum.reduce_while(memberships, acc, &step(&1, &2, now, deadline))
  rescue
    # One org must not stop the others; the job raises for it at the end.
    error ->
      Logger.error("billing reconcile failed for org #{org_id}: #{inspect(error)}")
      fail_org(acc, org_id)
  end

  defp step(membership, acc, now, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      {:halt, %{acc | stop: "The time budget is spent."}}
    else
      acc = check_row(membership, now, acc)
      {if(acc.stop, do: :halt, else: :cont), acc}
    end
  end

  # The rows to ask about, and how many more are due.
  defp due(org_id, now, per_org) do
    # As the billing system actor, which `Membership` admits for `:stale`,
    # failing closed: a refused read raises rather than finding nothing.
    opts = [actor: Billing.system(), tenant: org_id, authorize_with: :error]
    before = DateTime.add(now, -@grace_hours, :hour)
    filter = due_filter(now)

    memberships =
      Billing.stale_memberships!(
        before,
        opts ++
          [
            query: [
              filter: filter,
              sort: [
                reconcile_checked_at: :asc_nils_first,
                current_period_end: :asc_nils_first,
                id: :asc
              ],
              limit: per_org
            ]
          ]
      )

    {memberships, backlog(length(memberships), per_org, before, filter, opts)}
  end

  # A count takes no `authorize_with` and cannot tell a refusal from none; the
  # same read before it has raised by now.
  defp backlog(taken, per_org, _before, _filter, _opts) when taken < per_org, do: 0

  defp backlog(taken, _per_org, before, filter, opts) do
    opts = Keyword.delete(opts, :authorize_with)

    before
    |> Billing.query_to_stale_memberships(opts ++ [query: [filter: filter]])
    |> Ash.count!(opts)
    |> Kernel.-(taken)
    |> max(0)
  end

  defp due_filter(now) do
    stamped_before = DateTime.add(now, -@recheck_after_minutes, :minute)
    failed_before = DateTime.add(now, -(@recheck_after_minutes - @recheck_slack_minutes), :minute)

    settled_before =
      DateTime.add(now, -(@settled_recheck_hours * 60 - @recheck_slack_minutes), :minute)

    Ash.Expr.expr(
      (is_nil(last_provider_event_at) or last_provider_event_at < ^stamped_before) and
        (is_nil(reconcile_checked_at) or reconcile_checked_at < ^settled_before or
           (reconcile_outcome == "failed" and reconcile_checked_at < ^failed_before))
    )
  end

  defp check_row(membership, now, acc) do
    answer = ask(membership)
    outages = if answer.scope == :outage, do: [membership.org_id | acc.outages], else: []
    stop = stop(answer, outages)

    # The failure that ends the run gets the run's one warning, not the row's.
    warn? = not is_binary(stop) and warn?(membership, answer, now)
    if answer.message, do: Logger.log(if(warn?, do: :warning, else: :debug), answer.message)

    acc = %{
      acc
      | counts: tally(acc.counts, answer.count),
        warned?: acc.warned? or warn?,
        outages: outages,
        stop: stop
    }

    case mark(membership, answer.outcome, warn?, now) do
      :ok -> acc
      :error -> fail_org(acc, membership.org_id)
    end
  end

  # Whether this answer ends the org's turn or the run ("Stopping early" in the
  # moduledoc).
  defp stop(%{scope: :credentials, detail: detail}, _outages),
    do: "No membership can be checked until this is fixed: #{detail}"

  defp stop(%{detail: detail}, outages) when length(outages) >= @outage_limit do
    if outages |> Enum.uniq() |> length() > 1,
      do: "The provider failed #{length(outages)} times in a row, the last: #{detail}",
      else: :org
  end

  defp stop(_answer, _outages), do: nil

  defp warn?(_membership, %{message: nil}, _now), do: false

  defp warn?(%{reconcile_warned_at: nil}, _answer, _now), do: true

  defp warn?(membership, answer, now) do
    membership.reconcile_outcome != answer.outcome or
      DateTime.diff(now, membership.reconcile_warned_at, :day) >= @rewarn_after_days
  end

  # Marks the row as checked, which puts it behind every other due row. Not
  # part of the transition's transaction: a mark lost to a crash costs one
  # more provider call.
  defp mark(membership, outcome, warned?, now) do
    attrs = %{reconcile_checked_at: now, reconcile_outcome: outcome}
    attrs = if warned?, do: Map.put(attrs, :reconcile_warned_at, now), else: attrs

    case Billing.record_reconcile_check(membership, attrs,
           actor: Billing.system(),
           tenant: membership.org_id
         ) do
      {:ok, _membership} ->
        :ok

      {:error, error} ->
        if gone?(error) do
          :ok
        else
          Logger.error(
            "billing reconcile: the check of membership #{membership.id} was not saved: " <>
              inspect(error)
          )

          :error
        end
    end
  rescue
    # Not every database failure comes back as an error: waiting for a
    # connection raises. The other rows, and the other orgs, still get theirs.
    error ->
      Logger.error(
        "billing reconcile: the check of membership #{membership.id} was not saved: " <>
          inspect(error)
      )

      :error
  end

  # The row was deleted since it was read: nothing left to mark.
  defp gone?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &is_struct(&1, Ash.Error.Changes.StaleRecord))

  defp gone?(_error), do: false

  # One row's answer: `count` is the counter it goes under, `outcome` what is
  # stored on the row, `message` the line to log (nil: nothing for an operator
  # to know), and `scope` what a failure is about (`scope/1`).
  defp ask(membership) do
    case Subscriptions.reconcile(membership) do
      {:ok, _membership} ->
        answer(:changed, "changed", nil)

      {:unchanged, _membership} ->
        answer(:unchanged, "unchanged", nil)

      {:ignored, reason} ->
        answer(:ignored, ignored_outcome(reason), ignored_message(reason, membership))

      {:error, reason} ->
        scope = scope(reason)
        failed(membership, describe(reason, scope), scope)
    end
  rescue
    # One row must not stop the others, nor stay unmarked and come first again.
    error -> failed(membership, inspect(error), :row)
  catch
    kind, reason when kind in [:exit, :throw] ->
      failed(membership, inspect({kind, reason}), :row)
  end

  defp answer(count, outcome, message, scope \\ :row),
    do: %{count: count, outcome: outcome, message: message, scope: scope, detail: nil}

  defp failed(membership, detail, scope) do
    message =
      "billing reconcile: membership #{membership.id} not reconciled, tried again later: " <>
        detail

    %{answer(:failed, "failed", message, scope) | detail: detail}
  end

  defp ignored_outcome({:unknown_status, _status}), do: "unknown_status"
  defp ignored_outcome(reason), do: to_string(reason)

  defp ignored_message(:subscription_not_found, membership) do
    "billing reconcile: the provider does not know subscription " <>
      "#{inspect(membership.provider_subscription_id)} of membership #{membership.id}; " <>
      "left unchanged. Check it in the provider's dashboard."
  end

  defp ignored_message({:unknown_status, status}, membership) do
    "billing reconcile: unknown provider subscription status #{inspect(status)} for " <>
      "membership #{membership.id}; left unchanged."
  end

  defp ignored_message(:erased_account, membership) do
    "billing reconcile: the account of membership #{membership.id} was erased, so the state " <>
      "of subscription #{inspect(membership.provider_subscription_id)} was not applied. " <>
      "Check in the provider's dashboard that it is canceled."
  end

  # A webhook applied a newer event while the provider was being asked.
  defp ignored_message(:out_of_order, _membership), do: nil

  defp ignored_message(reason, membership) do
    "billing reconcile: the state of subscription " <>
      "#{inspect(membership.provider_subscription_id)} was not applied to membership " <>
      "#{membership.id} (#{reason}). Check it in the provider's dashboard."
  end

  # Whether a failure is about the row, or about the provider as a whole: the
  # credentials (`:credentials`), or, probably, its availability (`:outage`).
  defp scope({:http_status, 401, _body}), do: :credentials

  # A 403 may be about one subscription, so it takes a few to stop anything.
  defp scope({:http_status, status, _body}) when status in [403, 408, 429] or status >= 500,
    do: :outage

  defp scope({:http_status, _status, _body}), do: :row
  defp scope(reason) when reason in [:timeout, :closed], do: :outage
  defp scope(%struct{}) when struct in [Req.TransportError, Req.HTTPError], do: :outage
  defp scope(%{__exception__: true}), do: :row
  # Not the provider's and not a write's: `Billing.credentials/0`'s own errors.
  defp scope(_reason), do: :credentials

  # A failed write is an Ash error, not the provider's; `describe_error/1`
  # would call it unreachable. A provider failure keeps its operator-facing
  # wording, which never echoes a response body.
  defp describe(%{__exception__: true} = error, :row), do: Exception.message(error)
  defp describe(reason, _scope), do: Billing.describe_error(reason)

  # An org can fail more than once: every one of its rows may refuse its mark.
  defp fail_org(%{failed_orgs: [org_id | _]} = acc, org_id), do: acc
  defp fail_org(acc, org_id), do: %{acc | failed_orgs: [org_id | acc.failed_orgs]}

  defp tally(counts, outcome),
    do: counts |> Map.update!(:checked, &(&1 + 1)) |> Map.update!(outcome, &(&1 + 1))

  defp report(%{counts: %{checked: 0} = counts}), do: emit(counts)

  defp report(%{counts: counts, warned?: warned?}) do
    level = if counts.failed > 0 or warned?, do: :warning, else: :info

    Logger.log(
      level,
      "billing reconcile: checked #{counts.checked}, changed #{counts.changed}, " <>
        "unchanged #{counts.unchanged}, ignored #{counts.ignored}, failed #{counts.failed}, " <>
        "backlog #{counts.backlog}"
    )

    emit(counts)
  end

  defp emit(counts), do: :telemetry.execute([:kiln_cms, :billing, :reconcile], counts, %{})

  @doc "Hours past `current_period_end` before a membership is reconciled."
  @spec grace_hours() :: pos_integer()
  def grace_hours, do: @grace_hours

  @doc "Minutes after a provider stamp, or a failed check, before the row is looked at again."
  @spec recheck_after_minutes() :: pos_integer()
  def recheck_after_minutes, do: @recheck_after_minutes

  @doc "Hours after a check that did not fail before the row is looked at again."
  @spec settled_recheck_hours() :: pos_integer()
  def settled_recheck_hours, do: @settled_recheck_hours

  @doc "Rows reconciled per organization per run, at most."
  @spec per_org() :: pos_integer()
  def per_org, do: @per_org
end
