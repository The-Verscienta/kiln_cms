defmodule KilnCMS.Firing.Changes.StampManifestKeyIds do
  @moduledoc """
  Writes `manifest_key_ids` from the manifest an artifact is stored with, and
  clears it when there is none. In the action rather than its caller, so no
  write of a manifest can leave the last one's ids behind.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    key_ids =
      changeset
      |> Ash.Changeset.get_attribute(:manifest)
      |> KilnCMS.Provenance.manifest_key_ids()

    Ash.Changeset.force_change_attribute(changeset, :manifest_key_ids, key_ids)
  end
end
