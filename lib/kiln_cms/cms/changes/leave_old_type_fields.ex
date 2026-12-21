defmodule KilnCMS.CMS.Changes.LeaveOldTypeFields do
  @moduledoc """
  An entry that changes type takes along only the custom fields its old type
  publicly declares.

  A key means what the type declares it to mean, so the same name can be a
  private field of the old type and a public one of the new. Carried over, the
  private value would be published. The values the old type does not publicly
  declare are therefore taken out of the stored map when `type_definition_id`
  changes: for every writer, whether or not the write sends `custom_fields`,
  and in a held working copy as well. A value the write itself sends is the
  writer's own and is stored under the new type as usual.

  Runs right after `Changes.RestoreHiddenFields`, before anything is derived
  from the record. What stays is put into `changeset.data`, the base every later
  change builds on; `settle/1`, called by `Changes.ApplyCustomFields` when it is
  done, puts the stored map back there and makes the result a change. Ash drops
  a change equal to the data, so without that the old map would stay in the row.

  The definitions are read with the write, not from the cached names
  (`KilnCMS.CMS.PrivateFields`), which may be behind.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.PrivateFields
  alias KilnCMS.CMS.WorkingCopy

  @impl true
  def change(%{action_type: :update, data: %{id: id}} = changeset, _opts, _context)
      when not is_nil(id) do
    if Ash.Resource.Info.attribute(changeset.resource, :type_definition_id) != nil and
         Ash.Changeset.changing_attribute?(changeset, :type_definition_id),
       do: leave(changeset),
       else: changeset
  end

  def change(changeset, _opts, _context), do: changeset

  defp leave(%{data: data} = changeset) do
    public =
      changeset.resource
      |> ApplyCustomFields.declared(data.type_definition_id, changeset.to_tenant)
      |> PrivateFields.public_names()

    kept = PrivateFields.keep(data.custom_fields || %{}, public)

    %{changeset | data: %{data | custom_fields: kept}}
    |> Ash.Changeset.set_context(%{kiln_type_change: %{stored: data.custom_fields}})
    |> leave_held(public, kept)
  end

  # The held map moves with the live one, and its lost-update base with both
  # (`WorkingCopy.rebase/5`): what is left behind is nobody's edit.
  defp leave_held(%{data: data} = changeset, public, kept) do
    with %{"custom_fields" => %{} = held} = fields <- WorkingCopy.held_fields(data),
         held_kept when held_kept != held <- PrivateFields.keep(held, public) do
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
