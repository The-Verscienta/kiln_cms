defmodule KilnCMS.CMS.Changes.LeaveOldTypeFields do
  @moduledoc """
  An entry that changes type takes along the custom fields its old type
  publicly declares, and those private in both types.

  A key means what the type declares it to mean, so the same name can be a
  private field of the old type and a public one of the new. Carried over, the
  private value would be published. Every value but those above
  (`travelling/4`) is therefore taken out of the stored map when
  `type_definition_id` changes: for every writer, whether or not the write
  sends `custom_fields`, and in a held working copy as well. A value the write
  itself sends is the writer's own and is stored under the new type as usual.

  A value that comes along to a field that is formatted text in the new type is
  sanitized as a save under that type would, in the working copy too.

  A field private in both types stays out of public either way, so its value is
  kept. The exception is an editor whose read grants (#2281) hide it on the old
  type and not on the new one, where they could then read it.

  Runs right after `Changes.RestoreHiddenFields`, which completes the record with
  what the writer was not shown, and before anything is derived from it. What stays is put into `changeset.data`, the base every later
  change builds on; `settle/1`, called by `Changes.ApplyCustomFields` when it is
  done, puts the stored map back there and makes the result a change. Ash drops
  a change equal to the data, so without that the old map would stay in the row.

  The definitions are read with the write, not from the cached names
  (`KilnCMS.CMS.PrivateFields`), which may be behind.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Entry
  alias KilnCMS.CMS.FormattedValues
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.PrivateFields
  alias KilnCMS.CMS.WorkingCopy

  @impl true
  def change(changeset, _opts, context) do
    if ContentTypes.changes_type?(changeset), do: leave(changeset, context.actor), else: changeset
  end

  @doc """
  The names a stored map keeps when it goes from the type `old_id` to a type
  declaring `new`, which `changeset` gives the entry, moved by `actor`.
  `public_names` picks the public names among the old type's definitions: a
  version restored onto another type (`Changes.RestoreVersion`) keeps the same,
  but for those of its day.
  """
  @spec travelling(
          Ash.Changeset.t(),
          Ash.UUID.t() | nil,
          [struct()],
          term(),
          ([struct()] -> [String.t()])
        ) :: [String.t()]
  def travelling(changeset, old_id, new, actor, public_names \\ &PrivateFields.public_names/1) do
    old = declared(changeset, old_id)
    both = Enum.filter(PrivateFields.names(old), &(&1 in PrivateFields.names(new)))
    given = struct(changeset.resource, given_type(changeset))
    shown = hidden(changeset, old_id, old, actor) -- HiddenFields.names_among(actor, given, new)

    public_names.(old) ++ (both -- shown)
  end

  @doc """
  The old type's fields `actor` was not shown on the record this write changes
  the type of. `[]` when it changes no type. `Changes.RestoreHiddenFields` puts
  them back into the record first: what is not in it cannot be seen to go.
  """
  @spec hidden(Ash.Changeset.t(), term()) :: [String.t()]
  def hidden(%{data: data} = changeset, actor) do
    if ContentTypes.changes_type?(changeset) do
      old_id = data.type_definition_id
      hidden(changeset, old_id, declared(changeset, old_id), actor)
    else
      []
    end
  end

  defp hidden(changeset, type_id, definitions, actor) do
    entry = struct(Entry, org_id: changeset.data.org_id, type_definition_id: type_id)
    HiddenFields.names_among(actor, entry, definitions)
  end

  # A compiled type's document has no type id.
  defp given_type(changeset) do
    [
      org_id: changeset.data.org_id,
      type_definition_id: Ash.Changeset.get_attribute(changeset, :type_definition_id)
    ]
  end

  # A dynamic type's fields, also for a document that was promoted since and is
  # no entry any more.
  defp declared(changeset, type_id) do
    # `declared/3` asks for a function of it, which loads nothing.
    Code.ensure_loaded!(Entry)
    ApplyCustomFields.declared(Entry, type_id, changeset.to_tenant)
  end

  defp leave(%{data: data} = changeset, actor) do
    new = declared(changeset, Ash.Changeset.get_attribute(changeset, :type_definition_id))
    names = travelling(changeset, data.type_definition_id, new, actor)
    kept = carried(data.custom_fields || %{}, names, new)

    %{changeset | data: %{data | custom_fields: kept}}
    |> Ash.Changeset.set_context(%{kiln_type_change: %{stored: data.custom_fields}})
    |> leave_held(&carried(&1, names, new), kept)
  end

  # The same name can also be plain text in the old type and formatted text in
  # the new one, which is read as HTML: a value that comes along is put through
  # the sanitizer a save under the new type would use.
  defp carried(values, names, new),
    do: values |> PrivateFields.keep(names) |> FormattedValues.sanitize(new)

  # The held map moves with the live one, and its lost-update base with both
  # (`WorkingCopy.rebase/5`): what is left behind is nobody's edit.
  defp leave_held(%{data: data} = changeset, carried, kept) do
    with %{"custom_fields" => %{} = held} = fields <- WorkingCopy.held_fields(data),
         held_kept when held_kept != held <- carried.(held) do
      base =
        WorkingCopy.rebase(
          changeset.resource,
          WorkingCopy.base_fingerprints(data),
          "custom_fields",
          {changeset.context.kiln_type_change.stored, held},
          {kept, held_kept}
        )

      changeset
      |> Ash.Changeset.force_change_attribute(
        :working_fields,
        Map.put(fields, "custom_fields", held_kept)
      )
      |> Ash.Changeset.force_change_attribute(:working_base, base)
    else
      _nothing_to_leave -> changeset
    end
  end

  @doc """
  Ends what this change began, once the custom fields are resolved. Any other
  write passes through.
  """
  @spec settle(Ash.Changeset.t()) :: Ash.Changeset.t()
  def settle(%{context: %{kiln_type_change: %{stored: stored}}} = changeset) do
    resolved = Ash.Changeset.get_attribute(changeset, :custom_fields)

    %{changeset | data: %{changeset.data | custom_fields: stored}}
    |> Ash.Changeset.clear_change(:custom_fields)
    |> Ash.Changeset.force_change_attribute(:custom_fields, resolved)
  end

  def settle(changeset), do: changeset
end
