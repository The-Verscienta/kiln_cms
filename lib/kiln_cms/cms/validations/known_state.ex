defmodule KilnCMS.CMS.Validations.KnownState do
  @moduledoc """
  Refuses a write to a content record whose stored `state` this release does
  not know (#3508): one a newer release wrote, loaded as a
  `KilnCMS.Types.UnknownAtom`.

  It reads the state the record **has**, not the one the write would give it:
  an action that sets a state this release knows must not pass by doing so.

  Declared once for every update and destroy of a content type, less
  `KilnCMS.CMS.Content.unknown_state_writes/0`.

  An atomic write (a bulk action, or an action whose every change is atomic)
  has no loaded record to look at, so `atomic/3` puts the same rule in the
  `UPDATE` or `DELETE` itself: the `state` column as stored, not
  `atomic_ref(:state)`, which is the value the write would give it.
  """
  use Ash.Resource.Validation

  import Ash.Expr

  @message "is one this release of Kiln does not know, so the record can't be changed here"

  @impl true
  def validate(changeset, _opts, _context) do
    if Map.get(changeset.data, :state) in KilnCMS.CMS.Content.states() do
      :ok
    else
      {:error, field: :state, message: @message}
    end
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:atomic, [:state], expr(is_nil(state) or state not in ^KilnCMS.CMS.Content.states()),
     expr(
       error(^Ash.Error.Changes.InvalidAttribute, %{
         field: :state,
         message: ^@message,
         vars: %{}
       })
     )}
  end
end
