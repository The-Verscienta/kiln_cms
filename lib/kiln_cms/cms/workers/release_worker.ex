defmodule KilnCMS.CMS.Workers.ReleaseWorker do
  @moduledoc """
  Runs one content release's go-live or rollback (#500).

  A plain Oban worker rather than an AshOban trigger action, deliberately: the
  work *is* a transaction boundary that has to wrap N other Ash actions, and
  nesting that inside AshOban's own action transaction would leave no room to
  mark the release `:failed` — the failure write has to happen after the
  rollback, in a transaction of its own.

  AshOban still owns the *schedule*: `ContentRelease`'s `:go_live` trigger runs
  the minute cron per org, claims each due release (`:scheduled` →
  `:publishing`) through `:start_scheduled`, and that claim enqueues this
  worker. The claim is what makes the cron safe — a release already
  `:publishing` no longer matches the trigger. `:start_scheduled` filters its
  `UPDATE` on the trigger's own `where`, so a release unscheduled or moved to a
  later date between AshOban's read and the claim is not claimed, and AshOban
  cancels the job. "Publish now" claims through `:start` and enqueues this same
  worker.

  The outcome writes (`:mark_published`, `:mark_failed` and the rollback pair)
  land only while the release is still in its claim state (#2745). An admin
  who released the claim while this job ran has the last word: the go-live
  rolls back, and `KilnCMS.CMS.Releases` logs the missed failure write at info.

  **`max_attempts: 1`.** A release that aborted is in `:failed` with a reason an
  editor has to act on; silently retrying it a minute later would republish
  against the same broken item, and — worse — the second attempt would find the
  release in `:failed` rather than `:publishing` and do nothing while looking
  like a retry. Retrying is an explicit editorial act (reopen, fix, publish).
  """
  use Oban.Worker, queue: :scheduling, max_attempts: 1

  # How long a job for a release in an unknown state is put back, and how often.
  @hold_seconds 600
  @snooze_seconds 30

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Releases
  alias KilnCMS.Types.UnknownAtom

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"release_id" => id, "org_id" => org_id} = args} = job) do
    mode = args["mode"] || "publish"

    # As the system actor, which `ContentRelease` admits for `read`. A refusal
    # is not "vanished": `authorize_with: :error` makes it an error the job
    # records, rather than a quiet `:ok` that leaves the release in its claim
    # state with nobody told.
    case CMS.get_release(id, system_opts(org_id) ++ [authorize_with: :error]) do
      {:ok, %{state: %UnknownAtom{value: state}}} ->
        hold(job, "Release #{id}: #{mode} not run, state #{state} is not known to this release")

      {:ok, release} ->
        run(release, mode)

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.error(
          "Release #{id}: the #{mode} job may not read it: #{Exception.message(error)}"
        )

        {:error, error}

      # Deleted between the claim and the job. Nothing to publish, nothing to
      # report to — a discarded job here would just be noise in the queue.
      _ ->
        Logger.warning("Release #{id} vanished before its #{mode} job ran")
        :ok
    end
  end

  # A state a newer release wrote (#3508). `max_attempts: 1` means an error here
  # discards the job, so it is put back for a while first: during a rolling
  # deploy a node that knows the state can take it.
  defp hold(job, message) do
    waited = DateTime.diff(DateTime.utc_now(), job.inserted_at || DateTime.utc_now())

    if waited < @hold_seconds do
      {:snooze, @snooze_seconds}
    else
      Logger.error(message)
      {:error, message}
    end
  end

  # A release whose state no longer matches the job is not an error: the most
  # likely cause is a duplicate job (an at-least-once queue), and the claim
  # states exist precisely so the second one is a no-op.
  defp run(release, "publish"),
    do: report(guarded(release, &Releases.publish/1), release, "go-live")

  defp run(release, "rollback"),
    do: report(guarded(release, &Releases.roll_back/1), release, "rollback")

  defp run(release, mode) do
    Logger.error("Release #{release.id}: unknown worker mode #{inspect(mode)}")
    :ok
  end

  # An exception escaping here would leave the release in its claim state
  # forever — `max_attempts: 1` discards the job, and `:publishing` means "a
  # worker owns this", so nothing else will ever touch it while its items go on
  # reserving their content. Not every step is inside the transaction's own
  # error handling (the pre-transaction item read, the notification replay), so
  # the crash has to be converted into the state an operator can act on.
  # `:abandon` is the manual equivalent for a worker that died mid-flight.
  defp guarded(release, fun) do
    fun.(release)
  rescue
    error ->
      Logger.error(
        "Release #{release.id} crashed: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      abandon(release)
      {:error, error}
  end

  # As the system actor, which `ContentRelease` admits to `:abandon` (and to no
  # other admin action) so a crashed run can leave its claim state.
  defp abandon(release) do
    KilnCMS.CMS.abandon_release(release, %{}, system_opts(release.org_id))
  rescue
    _error -> :ok
  end

  defp system_opts(org_id),
    do: [actor: KilnCMS.CMS.Housekeeping.system(:releases), tenant: org_id]

  # The failure is already recorded on the release (state + reason + item), which
  # is where an editor looks. Returning `:ok` keeps Oban from retrying — see the
  # moduledoc — while the log line keeps it visible to operators.
  defp report({:ok, _updated}, _release, _what), do: :ok

  defp report({:error, {:unexpected_state, state}}, release, what) do
    Logger.info("Release #{release.id} #{what} skipped: already #{state}")
    :ok
  end

  # An admin's `:abandon` won against this run (#3075): nothing shipped and the
  # abandon recorded the outcome, so it is not an error to alert on.
  defp report({:error, :abandoned}, release, what) do
    Logger.info("Release #{release.id} #{what} stopped: abandoned while the worker ran")
    :ok
  end

  defp report({:error, reason}, release, what) do
    Logger.error("Release #{release.id} #{what} failed: #{inspect(reason)}")
    :ok
  end
end
