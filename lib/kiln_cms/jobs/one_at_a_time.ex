defmodule KilnCMS.Jobs.OneAtATime do
  @moduledoc """
  Runs a worker's jobs one at a time per unique key (#3360).

  A worker that reads the live row when it runs must not dedupe a new job
  against one that is already `:executing`: the running job read the row
  before the change that queued the new one. So those workers leave
  `:executing` out of their `unique` states. On its own that lets the queued
  job start beside the running one straight away (a queue runs several jobs at
  once), and two runs for the same row then interleave their writes, and the
  older one can finish last.

  `wait_turn/2`, called first in `perform/1`, closes that. A job whose key has
  another job executing that started before it snoozes
  (`{:snooze, seconds}`). A snoozed job sits in `:scheduled`, which is in the
  worker's unique states, so every enqueue meanwhile is absorbed by it (the
  workers use `period: :infinity`, because a snooze does not reset the
  `inserted_at` a period is measured from): one job runs and at most one
  waits, and the waiting one reads the row after the running one is done.

    * **The key** is the worker's own `unique` `:keys`, as its `use
      Oban.Worker` declares them, matched by jsonb containment of the job's
      values for those keys. A job inserted with a `unique:` override that
      changes the keys is still serialized by the worker's keys. A worker
      without `:keys` raises: an empty key would match every job it has.
      A worker whose unique key holds more than the row it writes passes
      `keys:` to serialize on fewer of them: `RefireWorker` keeps
      pass-through and must-fire jobs for one document apart in its unique
      key, but both write that document's artifacts, so they take turns by
      `[:org_id, :type, :id]`. `FireWorker` does the same for the
      `"withdrawal"` in its key.
    * **Who goes first** is whoever started first: `attempted_at`, then the
      lower id. So two jobs that start together do not both snooze, and a
      retry of an older job waits for a newer one that is already running.
    * **A snooze costs no attempt.** Oban's engine takes the attempt back
      (`attempt - 1`), so a long run ahead cannot use up the waiting job's
      `max_attempts`.
    * **An orphan does not hold the key.** A job whose node died (a deploy
      gives running jobs 15 s) stays `:executing` until `Oban.Lifeline`
      rescues it, hours later. A blocker that started longer ago than the
      worker's own `timeout/1` (after which Oban would have killed it) plus a
      minute, or than 15 minutes for a worker with no timeout, is taken for
      an orphan and ignored. A real run longer than that bound overlaps the
      next one, as every run did before #3360.

  ## Per node, best effort across nodes

  The check is a read, then the run: there is no lock held for the job's
  length (a session advisory lock would pin a pool connection that long). On
  one node a queue's producer starts jobs from one fetch, so they see each
  other. Two nodes that start same-key jobs within the same instant, or whose
  clocks disagree about `attempted_at`, can both run. That is the overlap
  every job had before #3360, now rare, and the change is no longer dropped.

  A job that was never inserted (`Oban.Testing.perform_job/3`, an inline run)
  has no id and runs.
  """

  import Ecto.Query, only: [from: 2]

  @snooze_seconds 2

  # A blocker older than this is an orphan, for a worker with no timeout.
  @orphan_after_ms :timer.minutes(15)

  # Added to a worker's own timeout: Oban kills a job past its timeout, so the
  # row may lag that by the time the kill is recorded.
  @timeout_grace_ms :timer.minutes(1)

  @doc """
  `:ok` when `job` may run now, `{:snooze, seconds}` when another job of
  `worker` with the same unique key started before it and is still executing.

  `keys:` serializes on those args instead of the worker's unique `:keys`.

  Raises `ArgumentError` when `worker` declares no unique `:keys` and no
  `keys:` is given.
  """
  @spec wait_turn(module(), Oban.Job.t(), [{:keys, [atom(), ...]}]) ::
          :ok | {:snooze, pos_integer()}
  def wait_turn(worker, job, opts \\ [])

  def wait_turn(worker, %Oban.Job{id: nil}, opts) do
    _keys = keys!(worker, opts)
    :ok
  end

  def wait_turn(worker, %Oban.Job{} = job, opts) do
    if ahead?(worker, job, keys!(worker, opts)), do: {:snooze, @snooze_seconds}, else: :ok
  end

  defp ahead?(worker, %Oban.Job{id: id, args: args} = job, keys) do
    name = inspect(worker)
    key = Map.take(args, Enum.map(keys, &to_string/1))
    started = job.attempted_at || DateTime.utc_now()
    live_since = DateTime.add(DateTime.utc_now(), -orphan_after_ms(worker, job), :millisecond)

    # `state` leads Oban's `(state, queue, priority, scheduled_at, id)` index,
    # and the executing rows are few.
    from(j in Oban.Job,
      where:
        j.state == "executing" and j.worker == ^name and j.id != ^id and
          fragment("? @> ?", j.args, ^key) and j.attempted_at > ^live_since and
          (j.attempted_at < ^started or (j.attempted_at == ^started and j.id < ^id))
    )
    |> KilnCMS.Repo.exists?()
  end

  defp orphan_after_ms(worker, job) do
    case worker.timeout(job) do
      ms when is_integer(ms) -> ms + @timeout_grace_ms
      :infinity -> @orphan_after_ms
    end
  end

  defp keys!(worker, opts) do
    case Keyword.get(opts, :keys) || unique_keys(worker) do
      [_ | _] = keys ->
        keys

      _none ->
        raise ArgumentError,
              "#{inspect(worker)} declares no unique :keys, so OneAtATime would hold " <>
                "every one of its jobs behind any other"
    end
  end

  defp unique_keys(worker) do
    worker.__opts__() |> Keyword.get(:unique, []) |> Keyword.get(:keys, [])
  end
end
