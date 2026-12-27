defmodule KilnCMS.CMS.Validations.KnownState do
  @moduledoc """
  Refuses a write to a content record whose stored `state` this release does
  not know (#3508): one a newer release wrote, loaded as a
  `KilnCMS.Types.UnknownAtom`.

  It reads the state the record **has**, not the one the write would give it:
  an action that sets a state this release knows must not pass by doing so.

  Declared once for every update and destroy of a content type, less
  `KilnCMS.CMS.Content.unknown_state_writes/0`.
  """
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    if Map.get(changeset.data, :state) in KilnCMS.CMS.Content.states() do
      :ok
    else
      {:error,
       field: :state,
       message: "is one this release of Kiln does not know, so the record can't be changed here"}
    end
  end
end
