defmodule KilnCMS.Backups.Run.Changes.EnqueuePings do
  @moduledoc """
  Enqueues the dead-man's-switch pings of a scheduled run's outcome (#2229,
  part B) in the write that records it: a transactional outbox, as
  `Run.Changes.AfterOutcome` does for the report (ADR 0094).

  On `:finish`, `:fail`, `:note_resume_refused` and `:cancel_resume` (the
  last two fail a stale `running` run), an `after_action` hook inserts one
  `KilnCMS.Backups.PingWorker` job per id in the run's `schedule_ids`, in a
  single `Oban.insert_all/1` on the action's own connection, when the write
  changed the run's status and the outcome is one a check hears about:

    * `"success"`: the run `succeeded`, fully off-site (`:complete`) or with
      no destination (`:none`), and never failed (`last_failed_at` nil). A
      resumed run that then succeeds sends no success ping: its failure
      already pinged `/fail`, and the check stays down until the next
      scheduled run succeeds;
    * `"fail"`: the run `failed`, or `succeeded` only partly off-site
      (`:partial`, or `:failed` when no destination was reached).

  Nothing else pings: a manual run (no `schedule_ids`), a skipped or
  canceled run, a succeeded run with no off-site outcome. Whether the run
  covered every component of the schedule is the worker's question, asked
  when it runs, on the schedule as it is then (a run narrowed to the
  database on a node without media pings neither way).

  The jobs carry the schedule's id, the run's id, the kind and the run's
  `finished_at`, never the URL: the URL is the credential (ADR 0028), read
  back when the job runs. Not `unique`, for the reason in ADR 0094: the
  try-lock can drop an insert inside a transaction. A write that rolls back
  leaves no job; an insert that fails fails the write. A retried job pings
  again, which a check takes as one ping.
  """
  use Ash.Resource.Change

  alias KilnCMS.Backups.PingWorker

  @impl true
  def change(changeset, _opts, _context), do: Ash.Changeset.after_action(changeset, &enqueue/2)

  defp enqueue(changeset, run) do
    case kind(changeset.data, run) do
      nil ->
        {:ok, run}

      kind ->
        _jobs = run |> PingWorker.jobs(kind) |> Oban.insert_all()
        {:ok, run}
    end
  end

  @doc """
  The ping `run`'s outcome sends, given the row as it was before the write
  (`before`): `"success"`, `"fail"` or nil. See the moduledoc.
  """
  @spec kind(map(), map()) :: String.t() | nil
  def kind(_before, %{schedule_ids: []}), do: nil
  def kind(%{status: status}, %{status: status}), do: nil
  def kind(_before, %{status: :failed}), do: "fail"

  def kind(_before, %{status: :succeeded, offsite_status: offsite} = run)
      when offsite in [:complete, :none],
      do: if(is_nil(run.last_failed_at), do: "success")

  def kind(_before, %{status: :succeeded, offsite_status: offsite})
      when offsite in [:partial, :failed],
      do: "fail"

  def kind(_before, _run), do: nil
end
