defmodule KilnCMS.CMS.Changes.QueueLeftoverPublicCopyRemoval do
  @moduledoc """
  Queues the delete of the public files a purged `MediaItem` still had noted
  as left (`leftover_public_keys`, `KilnCMS.Media.PublicCopyRemoval`).

  Once the row is gone nothing says those files can still be fetched, so the
  job is inserted in the purge's own transaction: it exists exactly when the
  row is deleted, whoever purges it. The keys are read from the row as
  `Changes.LockMediaRow` locked it, which the action runs first.
  """
  use Ash.Resource.Change

  alias KilnCMS.Media.PublicCopyRemoval

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      with %{leftover_public_keys: [_ | _] = keys} = row <- changeset.data do
        row |> PublicCopyRemoval.job(keys) |> Oban.insert!()
      end

      {:ok, record}
    end)
  end
end
