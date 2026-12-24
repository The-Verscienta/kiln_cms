defmodule KilnCMS.CMS.Changes.ClearDeliverPortable do
  @moduledoc """
  Clears a `FieldDefinition`'s `deliver_portable` flag whenever the field is
  not a top-level **rich** `:text` field.

  The same stance as `KilnCMS.CMS.Changes.ClearDeliverPlain`: the fields
  admin shows the toggle only for a rich `:text` field, so retyping one, or
  switching it to `format: :plain`, submits no `deliver_portable` param, and
  a stored `true` would otherwise linger on a field delivery never converts.
  A plain field is text as typed, which `custom_fields` already delivers as
  it is. A link field (R3) and a group sub-field are cleared too: their
  values live inside another field's, and `custom_fields_portable` only
  projects a record's own fields.

  A field whose format a newer release wrote (#3890) keeps its flag, though
  nothing is delivered for it here (`KilnCMS.CMS.PortableFields`): whether that
  format converts is the newer release's to say.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.FieldDefinition

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.get_attribute(changeset, :field_type) == :text and
         (Ash.Changeset.get_attribute(changeset, :format) == :rich or
            FieldDefinition.keeps_unknown?(changeset, :format)) and
         FieldDefinition.top_level?(changeset) do
      changeset
    else
      Ash.Changeset.force_change_attribute(changeset, :deliver_portable, false)
    end
  end
end
