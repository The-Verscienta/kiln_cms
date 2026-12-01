defmodule KilnCMS.Backups.OperationHoldKeepWorker do
  @moduledoc """
  Writes or removes a pre-operation hold's `.keep` (#2228,
  `KilnCMS.Backups.OperationHold`) on the node whose backup directory holds
  the set.

  A backup directory is either shared by every node or one per host (#2218),
  and a hold's set is in the directory its run wrote (`dir_id`), so the
  `.keep` must be next to it. The args name the hold, its directory and, for
  a pin, the attempt, and never the file's token, which the row keeps:
  Oban logs args, stores them and reports them.

    * `"pin"`, one per claim attempt that isn't on the directory's node:
      `Before.Holds.pin_here/1`. Its result goes into the job's own `meta`,
      and `pin_result/3` counts only that job's (completed, this hold, this
      attempt, and a recorded success), so neither an old answer nor a job
      that failed passes for a pin. A failure is recorded by its kind, with
      whether it was a `.keep` failure: only those are covered by
      `BACKUP_BEFORE_ALLOW_FAILURE`, so a claim must get the failure a pin
      on its own node would give it. A job that ended and recorded nothing
      (it crashed, or was canceled while it ran) could have failed in any
      way, so it is never one. Routed like the marker sync's per-directory
      jobs (`KilnCMS.Backups.DirQueues`): into `backup_dir_<id>` when a live
      node advertises that queue, else into `default`, where a node with
      another directory snoozes it for 30 s, at most 20 times, then gives
      up. One left waiting in a directory queue that no live node advertises
      for five minutes, or whose directory no live node reports for thirty,
      is canceled (`sweep_stranded/0`, from each heartbeat tick). Both are
      `.keep` failures (`:backup_dir_elsewhere`), as the claim's own timeout
      is. A job that comes after its claim stopped waiting may still create
      the file (`pin_here/1`). One attempt: the claim's retry is a new job.
    * `"release"`, queued in the transaction that ends the hold
      (`OperationHold.Changes.QueueKeepRelease`), so into `default` and with
      no read of who runs which queue. It stays there. What it deletes is
      decided from the row when it runs (`Before.Holds.release_here/2`).
      Not being on the directory's node, a row or a file that can't be read,
      and a pre-migrate status file that isn't done with the stamp, are
      tried again every 30 s for a day from when it was queued, counted by
      time and not by snoozes. Then it gives up with a warning, and the
      `.keep` left behind only keeps a backup longer. It has ten attempts,
      so a crash, or a node that stops while it runs, is tried again: every
      attempt decides afresh. A snooze uses none of them (Oban gives it
      back).
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before.Holds
  alias KilnCMS.Backups.{DirId, DirQueues, OperationHold}
  alias KilnCMS.Repo

  require Logger

  @affinity_snooze_s 30
  @affinity_max_snoozes 20
  @release_retry_s 30
  @release_give_up_s 86_400

  # Oban's backoff spreads these over about a quarter of an hour.
  @release_attempts 10

  # Where a pin's result goes in its job's meta: what a success says, or a
  # failure's kind, and beside that which failure it is.
  @result "pin"
  @pinned "ok"
  @failure "pin_failure"
  @keep_failure "keep"
  @other_failure "other"

  @ended_states ["completed", "cancelled", "discarded"]

  @doc false
  # The longest a pin in `default` snoozes for a node with its directory.
  @spec affinity_ms() :: pos_integer()
  def affinity_ms, do: @affinity_snooze_s * @affinity_max_snoozes * 1_000

  @doc "The job that writes `hold`'s `.keep` on its directory's node, for claim `attempt`."
  @spec pin_job(OperationHold.t(), String.t()) :: Oban.Job.changeset()
  def pin_job(%OperationHold{} = hold, attempt) do
    new(
      %{"op" => "pin", "hold" => hold.id, "dir" => hold.dir_id, "attempt" => attempt},
      route(hold.dir_id)
    )
  end

  @doc "The job that removes an ended `hold`'s own `.keep` on its directory's node."
  @spec release_job(OperationHold.t()) :: Oban.Job.changeset()
  def release_job(%OperationHold{} = hold),
    do:
      new(%{"op" => "release", "hold" => hold.id, "dir" => hold.dir_id},
        max_attempts: @release_attempts
      )

  defp route(dir_id) do
    if DirQueues.enabled?() and DirQueues.routable?(dir_id),
      do: [queue: DirQueues.name(dir_id)],
      else: []
  end

  @doc """
  What pin job `job_id` came to, for claim `attempt` of hold `hold_id`:
  `:ok` only when that job completed and recorded a success, `:waiting`
  while it may still run, else `{:error, reason}`: what `pin_here/1` gave
  it, `{:keep, :backup_dir_elsewhere}` when no node with its directory ran
  it, or `{:pin_job, how}` when nothing says how it failed.
  """
  @spec pin_result(integer(), String.t(), String.t()) :: :ok | :waiting | {:error, term()}
  def pin_result(job_id, hold_id, attempt) do
    case Repo.get(Oban.Job, job_id) do
      %Oban.Job{args: %{"op" => "pin", "hold" => ^hold_id, "attempt" => ^attempt}} = job ->
        result(job)

      _gone_or_another ->
        {:error, {:pin_job, :gone}}
    end
  end

  defp result(%Oban.Job{state: "completed", meta: %{@result => @pinned}}), do: :ok

  defp result(%Oban.Job{state: state, meta: %{@result => kind, @failure => failure}})
       when state in @ended_states and is_binary(kind) and kind != @pinned and
              failure in [@keep_failure, @other_failure],
       do: {:error, reason(failure, kind)}

  # Canceled before any attempt: it never looked at anything. A snooze gives
  # its attempt back, so this includes one only nodes without the directory
  # ever fetched.
  defp result(%Oban.Job{state: "cancelled", attempt: 0}),
    do: {:error, {:keep, :backup_dir_elsewhere}}

  defp result(%Oban.Job{state: "completed"}), do: {:error, {:pin_job, :completed}}
  defp result(%Oban.Job{state: "cancelled"}), do: {:error, {:pin_job, :cancelled}}
  defp result(%Oban.Job{state: "discarded"}), do: {:error, {:pin_job, :discarded}}
  defp result(%Oban.Job{}), do: :waiting

  # The failure `Holds.kind/1` gave this kind for, in the two shapes
  # `pin_here/1` has: `{:keep, kind}`, and a kind or `{kind, module}`.
  defp reason(@keep_failure, kind), do: {:keep, atom(kind)}

  defp reason(@other_failure, kind) do
    case String.split(kind, ":", parts: 2) do
      [first, module] -> {atom(first), atom("Elixir." <> module)}
      [first] -> atom(first)
    end
  end

  # Another release's node may name one this node doesn't have.
  defp atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end

  @doc """
  Cancel the pin jobs left waiting in a directory queue no node runs, as
  `KilnCMS.Backups.MarkerSyncWorker.sweep_stranded/0` does its own: one
  whose directory a live node (180 s) reports but none advertises its
  queue, after five minutes, and one whose directory no live node reports,
  after thirty. Each logs the give-up line once per directory. Beats that
  can't be read cancel nothing. Never a release job, which must outlast
  this. The heartbeat's sweep runs it. Returns how many it canceled.
  """
  @spec sweep_stranded() :: non_neg_integer()
  def sweep_stranded do
    with [_ | _] = waiting <- DirQueues.waiting(inspect(__MODULE__)),
         [_ | _] = pins <- only_pins(waiting),
         {:ok, statuses} <-
           pins |> Enum.map(& &1.dir_id) |> Enum.uniq() |> DirQueues.statuses() do
      pins
      |> Enum.filter(&(DirQueues.verdict(statuses[&1.dir_id], &1.waited_s) != :leave))
      |> cancel_stranded()
    else
      _none_or_unreadable -> 0
    end
  end

  defp only_pins(waiting) do
    ids = Enum.map(waiting, & &1.id)

    pins =
      Repo.all(
        from(j in Oban.Job,
          where: j.id in ^ids and fragment("?->>'op' = 'pin'", j.args),
          select: j.id
        )
      )

    Enum.filter(waiting, &(&1.id in pins))
  end

  defp cancel_stranded([]), do: 0

  defp cancel_stranded(stranded) do
    ids = Enum.map(stranded, & &1.id)

    {:ok, canceled} =
      Oban.cancel_all_jobs(
        from(j in Oban.Job,
          where: j.id in ^ids and j.state in ["available", "scheduled", "retryable"]
        )
      )

    stranded |> Enum.map(& &1.dir_id) |> Enum.uniq() |> Enum.each(&give_up_line/1)
    canceled
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"op" => "pin", "hold" => id, "dir" => dir_id}} = job)
      when is_binary(id) and is_binary(dir_id) do
    cond do
      here?(dir_id) ->
        pin(id, job)

      DirQueues.route?(job, dir_id) ->
        case DirQueues.move(job, DirQueues.name(dir_id)) do
          :ok -> {:snooze, 0}
          :gone -> {:cancel, :superseded}
        end

      (job.meta["snoozed"] || 0) < @affinity_max_snoozes ->
        {:snooze, @affinity_snooze_s}

      true ->
        give_up_line(dir_id)
        record(job, {:error, {:keep, :backup_dir_elsewhere}})
        {:cancel, :backup_dir_elsewhere}
    end
  end

  def perform(%Oban.Job{args: %{"op" => "release", "hold" => id, "dir" => dir_id}} = job)
      when is_binary(id) and is_binary(dir_id) do
    if here?(dir_id), do: release(id, dir_id, job), else: retry_release(job, :elsewhere)
  end

  def perform(%Oban.Job{}), do: {:cancel, :bad_args}

  defp here?(dir_id), do: DirId.current(Backups.dir()) == {:ok, dir_id}

  defp pin(id, job) do
    result = Holds.pin_here(id)
    meta = record(job, result)
    if result == :ok, do: :ok, else: {:cancel, meta[@result]}
  end

  # Kinds only, never a token or a message. Merged in place: the ack that
  # follows leaves `meta` alone.
  defp record(%Oban.Job{id: id}, result) do
    meta = recorded(result)

    if is_integer(id) do
      Repo.update_all(
        from(j in Oban.Job,
          where: j.id == ^id,
          update: [set: [meta: fragment("? || ?", j.meta, ^meta)]]
        ),
        []
      )
    end

    meta
  end

  defp recorded(:ok), do: %{@result => @pinned}

  defp recorded({:error, {:keep, reason}}),
    do: %{@result => Holds.kind(reason), @failure => @keep_failure}

  defp recorded({:error, reason}),
    do: %{@result => Holds.kind(reason), @failure => @other_failure}

  defp give_up_line(dir_id) do
    Logger.warning(
      "Backup hold .keep pin for backup directory #{dir_id} gave up: " <>
        "no node with that directory picked it up"
    )
  end

  defp release(id, dir_id, job) do
    case Holds.release_here(id, dir_id) do
      {:retry, reason} ->
        retry_release(job, reason)

      :kept ->
        Logger.warning(
          "Left the .keep of backup hold #{id} in place: it is no longer the file the " <>
            "hold wrote, or was touched since"
        )

        :ok

      :not_ended ->
        {:cancel, :not_ended}

      _released_or_gone ->
        :ok
    end
  end

  defp retry_release(%Oban.Job{inserted_at: %DateTime{} = at} = job, reason) do
    if DateTime.diff(DateTime.utc_now(), at) < @release_give_up_s do
      {:snooze, @release_retry_s}
    else
      Logger.warning(
        "Gave up removing the .keep of backup hold #{job.args["hold"]} after a day " <>
          "(#{Holds.kind(reason)}). It keeps that backup until it is deleted by hand"
      )

      {:cancel, :gave_up}
    end
  end

  defp retry_release(%Oban.Job{}, _reason), do: {:snooze, @release_retry_s}
end
