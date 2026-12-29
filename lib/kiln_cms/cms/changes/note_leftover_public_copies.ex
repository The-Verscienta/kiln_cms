defmodule KilnCMS.CMS.Changes.NoteLeftoverPublicCopies do
  @moduledoc """
  Keeps `MediaItem.leftover_public_keys`: adds the keys in the `left`
  argument, takes away the ones in `removed`, and stores `nil` when none are
  left.

  Worked out from the row under its lock (`Changes.LockMediaRow`), not from
  the caller's record: an item restricted twice has two removal jobs
  (`KilnCMS.Media.PublicCopyRemoval`), and each must keep what the other
  noted.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.LockMediaRow

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case LockMediaRow.lock(changeset) do
        {:ok, locked} -> note(locked)
        # Left to the write, which reports a `StaleRecord`.
        :gone -> changeset
      end
    end)
  end

  defp note(changeset) do
    left = Ash.Changeset.get_argument(changeset, :left) || []
    removed = Ash.Changeset.get_argument(changeset, :removed) || []
    noted = changeset.data.leftover_public_keys || []

    keys = Enum.uniq(noted ++ left) -- removed

    Ash.Changeset.force_change_attribute(
      changeset,
      :leftover_public_keys,
      if(keys == [], do: nil, else: keys)
    )
  end
end
