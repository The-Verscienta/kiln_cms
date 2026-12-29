defmodule KilnCMS.Backups.Run.Changes.ReevaluateInterrupted do
  @moduledoc """
  The guard of `KilnCMS.Backups.Run`'s `:reevaluate_interrupted` action
  (#2846): an imported row that `KilnCMS.Backups.Importer` recorded as
  "Interrupted" is rewritten, once, when its stamp turned out to have
  finished after all.

  It runs in a `before_action`, declared after `get_and_lock_for_update()`,
  so it judges the row as locked for the rest of the transaction, not the
  struct the importer listed. The row must still be:

    * `origin: :imported`, `failed`, with the importer's Interrupted error
      (`KilnCMS.Backups.Importer.interrupted_message/0`). A row rewritten
      meanwhile (a second importer on another node) no longer is;
    * free of any `pruned` mark, on an artifact or a part, under any key.
      Retention marks what it deleted (`:mark_pruned`, locked the same way),
      and the importer's listing predates that deletion: rewriting would
      record deleted files as present.

  ## An empty checksum sidecar (#4099)

  The action also takes two other moves of an `origin: :imported` row, and
  only these, judged on the row as locked like the first:

    * `succeeded` to `failed` with the error
      `KilnCMS.Backups.Run.empty_sidecar_error/0`: a sidecar of the backup is
      0 bytes, so `scripts/restore.sh` refuses it;
    * `failed` with exactly that error to `succeeded` with none: the sidecar
      was repaired.

  Neither may write `components`, `finished_at` or `artifacts`, so nothing the
  row records of its files, a `pruned` mark included, can be lost, and a mark
  doesn't refuse them.

  Anything else is refused with `Ash.Error.Changes.StaleRecord` and nothing
  is written. On success the log gains one line saying why. `Normalize` runs
  in the change body, before this hook, so the log is capped here with
  `KilnCMS.Backups.Log.cap/1` directly.
  """
  use Ash.Resource.Change

  alias KilnCMS.Backups.{Importer, Log, Run}

  @message "Re-evaluated: the stamp's .partial files are gone and its set is complete"
  @finished_empty "Re-evaluated: the stamp's .partial files are gone, but a checksum sidecar is " <>
                    "empty, so restore.sh refuses this backup"
  @emptied "Judged again: a checksum sidecar of this backup is empty, so restore.sh refuses it"

  @file_fields [:components, :finished_at, :artifacts]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &reevaluate/1)
  end

  defp reevaluate(%{data: run} = changeset) do
    case verdict(run, changeset) do
      {level, message} ->
        entry = %{at: DateTime.utc_now(), level: level, step: "import", message: message}
        Ash.Changeset.force_change_attribute(changeset, :log, Log.cap((run.log || []) ++ [entry]))

      :stale ->
        Ash.Changeset.add_error(
          changeset,
          Ash.Error.Changes.StaleRecord.exception(resource: changeset.resource)
        )
    end
  end

  # The log line of an allowed rewrite of the row as locked, or `:stale`.
  defp verdict(run, changeset) do
    if interrupted?(run) do
      cond do
        pruned?(run.artifacts) -> :stale
        to_empty?(changeset) -> {:error, @finished_empty}
        true -> {:info, @message}
      end
    else
      sidecar_verdict(run, changeset)
    end
  end

  defp to_empty?(changeset),
    do: Ash.Changeset.get_attribute(changeset, :error) == Run.empty_sidecar_error()

  defp sidecar_verdict(%{origin: :imported} = run, changeset) do
    empty = Run.empty_sidecar_error()

    to =
      {Ash.Changeset.get_attribute(changeset, :status),
       Ash.Changeset.get_attribute(changeset, :error)}

    cond do
      Enum.any?(@file_fields, &Ash.Changeset.changing_attribute?(changeset, &1)) ->
        :stale

      run.status == :succeeded and to == {:failed, empty} ->
        {:error, @emptied}

      {run.status, run.error} == {:failed, empty} and to == {:succeeded, nil} ->
        {:info, Run.repaired_sidecar_message()}

      true ->
        :stale
    end
  end

  defp sidecar_verdict(_run, _changeset), do: :stale

  defp interrupted?(run),
    do:
      run.origin == :imported and run.status == :failed and
        run.error == Importer.interrupted_message()

  defp pruned?(artifacts) do
    Enum.any?(artifacts || [], fn artifact ->
      marked?(artifact.destinations) or
        Enum.any?(artifact.parts || [], &marked?(&1["destinations"]))
    end)
  end

  defp marked?(%{} = destinations),
    do: Enum.any?(destinations, fn {_key, entry} -> pruned_entry?(entry) end)

  defp marked?(_none), do: false

  defp pruned_entry?(%{"status" => "pruned"}), do: true
  defp pruned_entry?(_entry), do: false
end
