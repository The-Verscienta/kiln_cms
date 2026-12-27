defmodule KilnCMS.Backups.Run.Changes.MarkRegistered do
  @moduledoc """
  Whether `:register_found` inserted the row it built (#3838), as
  `registered?` in the returned record's metadata. Its upsert does nothing on
  a stamp that already has a row and hands that row back, so the ids differ:
  a rescan counts that set as already known, not as registered twice.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, run ->
      inserted? = Ash.Changeset.get_attribute(changeset, :id) == run.id
      {:ok, Ash.Resource.put_metadata(run, :registered?, inserted?)}
    end)
  end
end
