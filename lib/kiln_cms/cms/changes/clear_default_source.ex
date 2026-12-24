defmodule KilnCMS.CMS.Changes.ClearDefaultSource do
  @moduledoc """
  Keeps a `FieldDefinition`'s dynamic default (#2286) consistent, by clearing
  rather than rejecting — the same stance as `ClearCompute`: an error would
  land on a control the form no longer renders.

    * a `default_source` the field's type cannot take (retyped, or a link or
      group sub-field) is dropped (`KilnCMS.CMS.DynamicDefaults.sources_for/1`);
    * a `multiple` field keeps none (a list is not a single copied value);
    * a field with a source has no static `default` — the source replaces it;
    * `default_field` only means something for `:copy_of`.

  A source a newer release wrote (#3890) is left alone, with whatever `default`
  and `default_field` stand beside it: this release can't tell which of them it
  uses, and an unrelated edit must not erase it. It goes when the field's type
  changes or it becomes `multiple`.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.DynamicDefaults
  alias KilnCMS.CMS.FieldDefinition

  @impl true
  def change(changeset, _opts, _context) do
    if FieldDefinition.keeps_unknown?(changeset, :default_source) and
         not Ash.Changeset.changing_attribute?(changeset, :multiple),
       do: changeset,
       else: settle(changeset)
  end

  defp settle(changeset) do
    source = Ash.Changeset.get_attribute(changeset, :default_source)
    type = Ash.Changeset.get_attribute(changeset, :field_type)

    source = if usable?(changeset, source, type), do: source, else: nil

    changeset
    |> Ash.Changeset.force_change_attribute(:default_source, source)
    |> clear_field(source)
    |> clear_static(source)
  end

  defp usable?(_changeset, nil, _type), do: false

  defp usable?(changeset, source, type) do
    source in DynamicDefaults.sources_for(type) and
      not Ash.Changeset.get_attribute(changeset, :multiple) and
      FieldDefinition.top_level?(changeset)
  end

  defp clear_field(changeset, :copy_of), do: changeset

  defp clear_field(changeset, _source),
    do: Ash.Changeset.force_change_attribute(changeset, :default_field, nil)

  defp clear_static(changeset, nil), do: changeset

  defp clear_static(changeset, _source),
    do: Ash.Changeset.force_change_attribute(changeset, :default, nil)
end
