defmodule KilnCMS.CMS.Changes.ResetUnknownFormat do
  @moduledoc """
  On a retype, puts a `FieldDefinition`'s `format` back to `:rich`, the
  default, when the stored one is a value this release does not know (#3890,
  `KilnCMS.CMS.FieldDefinition.unknown_settings/1`).

  Only a `:text` field reads `format`, and only its form shows it, so an
  unknown one would otherwise stay on the retyped field where no one can see
  or replace it. A known format is left as it is, as it always was. Without a
  retype the unknown one is kept: an edit of something else must not erase
  what a newer release stored.
  """
  use Ash.Resource.Change

  alias KilnCMS.Types.UnknownAtom

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :field_type) and
         match?(%UnknownAtom{}, Ash.Changeset.get_attribute(changeset, :format)),
       do: Ash.Changeset.force_change_attribute(changeset, :format, :rich),
       else: changeset
  end
end
