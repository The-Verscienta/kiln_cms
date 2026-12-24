defmodule KilnCMS.CMS.Changes.ClearLinkFieldOptions do
  @moduledoc """
  On a link field (`link_of_id` set, R3), a group sub-field (`group_of_id`
  set) or an item type of a flexible field (`flex_of_id`, #2282), resets the options that only mean something on a record-level field:
  `searchable` and `names_record` (search reads a record's own fields, not
  the data on its connections or inside a group's rows), `localization`
  (the value lives inside its parent field's value, so it follows that field
  across locales), `section` (the parent's own heading is the one it sits
  under) and `width` (it sits inside its parent's input, not on the section's
  row).

  The same stance as `KilnCMS.CMS.Changes.ClearMultiple`: the fields admin
  never renders those controls for a sub-field, so clearing beats an error
  on a control nobody can see. `multiple` needs nothing here: `ClearMultiple`
  clears it on every sub-field, the one list type a sub-field may have
  (`:select`) included.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.FieldDefinition

  @impl true
  def change(changeset, _opts, _context) do
    if FieldDefinition.top_level?(changeset) do
      changeset
    else
      changeset
      |> Ash.Changeset.force_change_attribute(:searchable, false)
      |> Ash.Changeset.force_change_attribute(:names_record, false)
      |> reset(:localization, :localized)
      |> Ash.Changeset.force_change_attribute(:section, nil)
      |> reset(:width, :full)
    end
  end

  # Never over a value a newer release wrote (#3890), unless the type changes.
  defp reset(changeset, attribute, value) do
    if FieldDefinition.keeps_unknown?(changeset, attribute),
      do: changeset,
      else: Ash.Changeset.force_change_attribute(changeset, attribute, value)
  end
end
