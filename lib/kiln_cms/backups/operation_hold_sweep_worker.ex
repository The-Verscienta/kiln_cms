defmodule KilnCMS.Backups.OperationHoldSweepWorker do
  @moduledoc """
  Moves pre-operation holds (#2228, `KilnCMS.Backups.OperationHold`) that
  nothing else will move. Every 5 minutes (`KILN_BACKUP_HOLD_SWEEP_CRON`,
  `*/5 * * * *` by default, `false` turns it off), as the `:backups` system
  actor, over the holds still on their way (`:open_holds`: `:waiting`,
  `:ready` and `:running`, named; a status this release doesn't know is
  never swept):

    * **`:waiting`**: resolved again (`KilnCMS.Backups.Before.resolve/1`),
      which makes it `:ready` once its backup verified, or `:backup_failed`
      once its chain settled without one. One still waiting after
      3 hours becomes `:backup_failed` too, but never while its run is
      `:running` or the backup lock names its chain or its run's chain (or,
      with no chain yet, while the lock is held at all: its request may be
      queued there), `Before.Holds.in_progress?/1`.
      The time is a backstop only.
    * **`:ready`**, never claimed (no `.keep` token saved), for an hour:
      `:abandoned`, which the row refuses once a token is saved. An
      operation must claim its hold while it is still `:ready`
      (`:start_operation` is from `:ready` only), so one the sweeper
      moved can't start.
    * **`:ready`** with a token saved (a claim that was interrupted, or a
      row a restore brought back from before its operation ran), an hour
      after its latest claim began (`claim_started_at`):
      `:operation_failed` with the error `swept:claim`. Its `.keep` may
      exist and its operation may have run, so the hold and the file stay
      until a platform admin releases it. Nothing else ends it.
    * **`:running`** for 24 hours (longer than any operation takes: the
      node running it died): `:operation_failed` with the error
      `swept:stuck`, so a platform admin can release it. Not a release: the
      hold and its `.keep` stay. An operation that was only slow and
      succeeds after all still ends it (`succeed` accepts a hold marked
      so).

    * **`:running`** whose job is over without its own end having run
      (`Operations.dead?/1`, no `settled: true` on the job: a deploy or
      the job's time limit killed it mid-operation, #3840): at once,
      `:operation_failed` with the error `swept:killed`, and the site's
      page hears `:failed` (`operation_failed: true`, `backup_held: true`).
      The hold and its `.keep` stay, as for `swept:stuck`.

  After the holds, `KilnCMS.Backups.Before.Operations.reopen_orphans/1`
  handles the operations whose job was killed, for up to a minute a pass
  (the next goes on where it stopped): it reopens, as the admin who
  asked, a form whose delete never started, and tells the site's page
  (`KilnCMS.Backups.Before.Orphans`). That is the one write here made as a
  person, through the form's own policies.

  `:operation_failed` is never swept: only a platform admin releases it. A
  transition that loses a race (the operation claimed the hold first) is
  refused by the row and skipped. A hold whose sweep raises or exits is
  logged (its id and the exception's type only) and left for the next one,
  and the others are still swept. A failed read of the holds sweeps
  nothing. The sweeper never asks for a backup.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, OperationHold}
  alias KilnCMS.Backups.Before.{Holds, Operations}

  require Logger

  @waiting_s 3 * 3600
  @ready_s 3600
  # More than a claim waits (`claim_timeout_ms:`, 15 minutes by default). A
  # claim slower than this is refused by the row when it tries to start.
  @claim_s 3600
  @running_s 24 * 3600

  # What a swept `:running` hold's `error` says. `succeed` accepts such a
  # hold, so an operation that was only slow still ends it.
  @stuck "swept:stuck"

  # What a swept claim's `error` says. `succeed` doesn't accept it.
  @claim "swept:claim"

  # What a `:running` hold whose job was killed says (#3840).
  @killed "swept:killed"

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    result = sweep(DateTime.utc_now())
    Operations.reopen_orphans(job_id: job.id)
    result
  end

  @doc """
  One sweep at `now`. `:ok`, or `{:error, reason}` when the holds can't be
  read (nothing swept).
  """
  @spec sweep(DateTime.t()) :: :ok | {:error, term()}
  def sweep(now) do
    case Backups.list_open_backup_operation_holds(
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, holds} ->
        Enum.each(holds, &sweep_alone(&1, now))

      {:error, error} ->
        Logger.warning(
          "Backup hold sweep skipped: couldn't read the holds (#{inspect(error.__struct__)})"
        )

        {:error, {:read_holds, error.__struct__}}
    end
  end

  # A boundary: what one hold's sweep raises must not keep the others from
  # theirs. Its message, or an exit's reason, could hold anything, so only
  # its type is logged.
  defp sweep_alone(hold, now) do
    sweep_one(hold, now)
  catch
    kind, reason ->
      Logger.error(
        "Backup hold #{hold.id} not swept: its sweep stopped (#{type(kind, reason)}). " <>
          "It is tried again at the next sweep"
      )
  end

  defp type(:error, reason), do: inspect(Exception.normalize(:error, reason).__struct__)
  defp type(exit_or_throw, _reason), do: Atom.to_string(exit_or_throw)

  defp sweep_one(%OperationHold{status: :waiting} = hold, now) do
    case Before.resolve(hold) do
      {:ok, %OperationHold{status: :waiting} = hold} ->
        if older?(hold.inserted_at, @waiting_s, now) and not Holds.in_progress?(hold),
          do: transition(hold, :fail_backup, "timeout")

      {:ok, _moved} ->
        :ok

      {:error, reason} ->
        # Its kind: `reason` can be a whole error.
        Logger.warning("Backup hold #{hold.id} not swept: #{Holds.kind(reason)}")
    end
  end

  defp sweep_one(%OperationHold{status: :ready, keep_token: token} = hold, now)
       when is_binary(token) do
    if older?(hold.claim_started_at || hold.updated_at, @claim_s, now),
      do: transition(hold, :fail_operation, @claim)
  end

  defp sweep_one(%OperationHold{status: :ready} = hold, now) do
    if older?(hold.resolved_at || hold.updated_at, @ready_s, now),
      do: transition(hold, :abandon, "not_started")
  end

  defp sweep_one(%OperationHold{status: :running} = hold, now) do
    case killed_job(hold) do
      {:killed, job} ->
        killed(hold, job)

      :alive_or_unknown ->
        if older?(hold.operation_started_at || hold.updated_at, @running_s, now),
          do: transition(hold, :fail_operation, @stuck)
    end
  end

  defp sweep_one(_hold, _now), do: :ok

  # The hold's job, when it is dead (`Operations.dead?/1`) and its own end
  # never ran (no `settled: true`): it was killed mid-operation. A job that
  # ended (its success or failure couldn't be recorded on the hold), one
  # still alive, one pruned or unreadable: the 24 hours decide.
  defp killed_job(%OperationHold{operation_ref: ref}) when is_binary(ref) do
    case Operations.job_for_ref(ref) do
      # Only a job of this release (`marks`) stamps `settled`.
      {:ok, %Oban.Job{meta: meta, args: %{"marks" => true}} = job} ->
        if Operations.dead?(job) and meta["settled"] != true,
          do: {:killed, job},
          else: :alive_or_unknown

      _none_or_unreadable ->
        :alive_or_unknown
    end
  end

  defp killed_job(_hold), do: :alive_or_unknown

  defp killed(hold, %Oban.Job{args: args}) do
    with {:ok, _moved} <- transition(hold, :fail_operation, @killed),
         {:ok, operation} <- Before.OperationWorker.operation(args["operation"]) do
      Operations.broadcast(args["org_id"], hold.operation_ref, operation, args["form_id"], %{
        status: :failed,
        reason: :killed_running,
        message: Before.describe(:killed_running),
        operation_failed: true,
        backup_held: true
      })
    end
  end

  defp older?(%DateTime{} = at, seconds, now), do: DateTime.diff(now, at) >= seconds
  defp older?(_at, _seconds, _now), do: false

  defp transition(hold, action, kind) do
    result =
      case action do
        :fail_backup ->
          Backups.fail_backup_operation_hold_backup(hold, %{error: kind}, actor: Backups.system())

        :abandon ->
          Backups.abandon_backup_operation_hold(hold, %{error: kind}, actor: Backups.system())

        :fail_operation ->
          Backups.fail_backup_operation_hold(hold, %{error: kind}, actor: Backups.system())
      end

    case result do
      {:ok, moved} ->
        Logger.warning(
          "Backup hold #{hold.id} (#{hold.operation}) moved from #{hold.status} to " <>
            "#{moved.status}: #{kind}"
        )

        {:ok, moved}

      {:error, error} ->
        Logger.info("Backup hold #{hold.id} not swept (#{inspect(error.__struct__)})")
        {:error, error}
    end
  end
end
