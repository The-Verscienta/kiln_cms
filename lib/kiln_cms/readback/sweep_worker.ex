defmodule KilnCMS.Readback.SweepWorker do
  @moduledoc """
  Every ten minutes (cron), picks up the read-back checks nobody is looking
  after (#3951). Without it each of these would stay open for good:

    * a node of the previous release handled the delivery, during a rolling
      deploy, and knows nothing of checks;
    * telling the check about its delivery failed, which is only logged
      (`KilnCMS.Readback.acknowledged/2`);
    * `KilnCMS.Readback.OpenWorker` died between writing the check and reading
      its delivery back;
    * the check's job is gone: discarded after its attempts, cancelled or
      deleted.

  ## What it does

  A check still `:waiting` after `@waiting_grace_minutes`
  is told what its delivery came to. One with a look overdue by
  `@overdue_minutes` and no job is queued again. One too old
  for a look to mean anything is settled in the state it was in, so it never
  becomes `:verified` on what a page shows days later: a day after the 2xx
  (`KilnCMS.Readback.too_old?/1`), or `@waiting_days` after the
  transition when the delivery never came to anything.

  It makes no outbound request and judges nothing. Every write is the one the
  ordinary path makes, filtered on the state it read, so a sweep that runs
  twice, or beside the ordinary path, changes nothing the second time, and a
  check that still has a job never gets another.

  At most `per_org/0` checks of each sort per site and run, oldest first; the
  next run takes the rest. A site or a check that fails is logged and passed
  over.
  """
  use Oban.Worker, queue: :readback, max_attempts: 1, unique: [period: 300]

  require Ash.Query
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ReadbackCheck
  alias KilnCMS.Readback

  @waiting_grace_minutes 10
  @overdue_minutes 30
  # Past the last retry of any delivery: a retraction's go on for about a day.
  @waiting_days 7

  # Seconds between two looks queued by one run, so that a thousand pages of one
  # host are not all due at once.
  @spread_seconds 2
  @per_org 200

  @doc "The most checks of each sort one run takes on per site."
  @spec per_org() :: pos_integer()
  def per_org, do: @per_org

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(_job) do
    for org_id <- KilnCMS.Accounts.list_org_ids() do
      passing_over("site #{org_id}", fn ->
        org_id |> untold() |> each(&tell/1)
        org_id |> too_old() |> each(&Readback.expire/1)
        org_id |> lost() |> Enum.with_index() |> each(&requeue/1)
      end)
    end

    :ok
  end

  # ── Waiting for a delivery that has come to something ──────────────────────

  # Those whose delivery is still pending, or in a status this release doesn't
  # know (#3508), are left out in the query, so a batch of them cannot fill the
  # limit. The delivery nilifies, with its endpoint.
  defp untold(org_id) do
    sweepable(
      org_id,
      ReadbackCheck
      |> Ash.Query.filter(
        state == :waiting and inserted_at < ^ago(@waiting_grace_minutes, :minute) and
          (is_nil(delivery_id) or delivery.status in [:succeeded, :failed] or
             transitioned_at < ^ago(@waiting_days, :day))
      )
      |> Ash.Query.sort(inserted_at: :asc)
    )
  end

  # The target went with its endpoint, or was removed: nothing left to ask,
  # whatever became of the delivery.
  defp tell(%{target_id: nil} = check), do: Readback.supersede(check)

  defp tell(check) do
    case delivery(check) do
      %{status: :failed} ->
        Readback.give_up(check)

      %{status: :succeeded} = delivery ->
        at = delivery.delivered_at || delivery.updated_at

        if Readback.too_old?(at),
          do: Readback.expire(check, at),
          else: Readback.acknowledge(check, at)

      # Being sent again since the query, unless it has been for a week.
      %{} ->
        if DateTime.before?(check.transitioned_at, ago(@waiting_days, :day)),
          do: Readback.expire(check),
          else: :ok

      # Pruned: what it came to is not known any more.
      nil ->
        Readback.expire(check)
    end
  end

  defp delivery(%{delivery_id: nil}), do: nil

  defp delivery(%{delivery_id: id, org_id: org_id}) do
    CMS.get_webhook_delivery!(id, [not_found_error?: false] ++ Readback.read_opts(org_id))
  end

  # ── Acknowledged, and nobody is looking ────────────────────────────────────

  defp too_old(org_id) do
    sweepable(
      org_id,
      ReadbackCheck
      |> Ash.Query.filter(state != :waiting and acknowledged_at < ^Readback.oldest_acknowledged())
      |> Ash.Query.sort(acknowledged_at: :asc)
    )
  end

  # `has_live_job?` is for the limit's sake: checks on a paced host are overdue
  # and fine. What rules out a second job is the worker's `unique`.
  defp lost(org_id) do
    sweepable(
      org_id,
      ReadbackCheck
      |> Ash.Query.filter(
        state != :waiting and next_look_at < ^ago(@overdue_minutes, :minute) and
          not has_live_job?
      )
      |> Ash.Query.sort(next_look_at: :asc)
    )
  end

  defp requeue({check, index}) do
    delay = Readback.jitter(index * @spread_seconds)
    next = DateTime.add(DateTime.utc_now(), delay, :millisecond)

    case CMS.requeue_readback_check(check, %{next_look_at: next}, Readback.opts(check.org_id)) do
      {:ok, _check} -> :ok
      {:error, error} -> if Readback.stale?(error), do: :ok, else: raise(error)
    end
  end

  # ── Plumbing ───────────────────────────────────────────────────────────────

  defp sweepable(org_id, query) do
    CMS.list_readback_checks!(
      [query: query |> Ash.Query.filter(is_nil(settled_at)) |> Ash.Query.limit(@per_org)] ++
        Readback.read_opts(org_id)
    )
  end

  defp each(checks, fun),
    do: Enum.each(checks, &passing_over("check #{id(&1)}", fn -> fun.(&1) end))

  defp id({check, _index}), do: check.id
  defp id(check), do: check.id

  defp passing_over(what, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Read-back sweep passed over #{what}: " <> Exception.message(error))
  end

  defp ago(amount, unit), do: DateTime.add(DateTime.utc_now(), -amount, unit)
end
