defmodule KilnCMS.CMS.Changes.RestoreHiddenFields do
  @moduledoc """
  Keeps the custom fields a writer cannot see out of harm's way on their write
  (#2281).

  An editor under a read restriction (`field_read_grants`) is served a record
  with the private custom fields they may not read left out. Every write
  rebuilds `custom_fields` from the record it was handed
  (`Changes.ApplyCustomFields` merges the payload over `changeset.data`), and a
  held working copy is promoted or compared as a whole map — so a write built on
  the masked record would store the map **without** the hidden keys and wipe
  them. This change runs BEFORE everything that reads the map — `ApplyCustomFields`, and
  on `:update` and `:autosave` the title, slug and alias derived from it (declared on the
  actions ahead of them, since an action's own changes run before the resource's global
  ones) — and puts the hidden keys'
  stored values back into `changeset.data`, in `custom_fields` and in the
  working copy's held `custom_fields`, so the editor's save leaves them
  byte-identical in the row and in the version diff.

  Before that, a hidden field the payload names is refused and taken out of it
  (`Changes.EnforceCustomFieldGrants.refuse_hidden/2`), on a create too.

  The values come from a fresh read of the row (the one narrow
  `authorize?: false` read `Changes.FoldWorkingCopy` also makes: the row the
  caller's write was already authorized for, selecting two columns, none of it
  leaving the changeset). A read that fails or finds no row fails the write
  closed. A row trashed or deleted since the request read it is a not-found over
  the APIs, as it is for a writer nothing is hidden from (#4030).

  A write that changes an entry's type gets back what the old type hid as well;
  `Changes.LeaveOldTypeFields`, next, then decides what the entry takes along.

  A writer **below editor** (a `:draft_write` API key, on its owner's drafts)
  is served less: only the fields the type declares and does not mark private
  (`Preparations.MaskPrivateFields`), and no reference to a document they
  cannot read (`Preparations.MaskUnreadableReferences`). Their write is built on
  the stored maps themselves, from the same fresh read, so whatever the payload
  does not name is kept. What it does name, as they were served it, is put back
  together by `Changes.ApplyCustomFields` (`KilnCMS.CMS.HiddenReferences`).

  A write carrying no hidden keys' worth of restriction — an admin, a system
  write, an editor with no read restriction or one hiding nothing — is passed
  through untouched and costs nothing.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.Changes.EnforceCustomFieldGrants
  alias KilnCMS.CMS.Changes.LeaveOldTypeFields
  alias KilnCMS.CMS.Changes.ReportWriteConflict

  @impl true
  def change(changeset, _opts, %{actor: %KilnCMS.SystemActor{}}), do: changeset

  def change(%{action_type: :update} = changeset, _opts, %{actor: %{} = actor}) do
    case Scoping.effective_tier(actor, changeset) do
      :admin ->
        changeset

      :editor ->
        case hidden(changeset, actor) do
          [] -> changeset
          names -> changeset |> EnforceCustomFieldGrants.refuse_hidden(names) |> restore(names)
        end

      _below_editor ->
        restore(changeset, :all)
    end
  end

  # Nothing is stored yet.
  def change(%{action_type: :create} = changeset, _opts, %{actor: %{} = actor}),
    do: EnforceCustomFieldGrants.refuse_hidden(changeset, hidden_now(changeset, actor))

  def change(changeset, _opts, _context), do: changeset

  # The restriction is the new type's when the write changes the type, but the
  # record was served under the old one's.
  defp hidden(changeset, actor),
    do: Enum.uniq(hidden_now(changeset, actor) ++ LeaveOldTypeFields.hidden(changeset, actor))

  defp hidden_now(changeset, actor) do
    case EnforceCustomFieldGrants.restriction(changeset, actor) do
      %{hidden: hidden} -> hidden
      nil -> []
    end
  end

  # A `can?` probe (the MCP tool list, a policy-driven control) builds this
  # action on a blank record: nothing stored to put back, and nothing to fail.
  defp restore(%{data: %{id: nil}} = changeset, _hidden), do: changeset

  defp restore(%{data: %{id: id, org_id: org_id}, resource: resource} = changeset, hidden) do
    # authorize?: false — see the moduledoc.
    raw =
      resource
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select([:custom_fields, :working_fields])
      |> Ash.read_one(authorize?: false, tenant: org_id)

    case raw do
      {:ok, %{} = row} ->
        %{changeset | data: patch(changeset.data, row, hidden)}

      {:ok, nil} ->
        Ash.Changeset.add_error(
          changeset,
          ReportWriteConflict.not_found(changeset) || unchecked()
        )

      _unreadable ->
        Ash.Changeset.add_error(changeset, unchecked())
    end
  end

  defp unchecked,
    do: [field: :custom_fields, message: "could not be checked against your field access"]

  # Below editor the record in hand is only ever a masked view of the row.
  defp patch(data, row, :all) do
    held = held_custom_fields(row.working_fields)
    data = %{data | custom_fields: stringify(row.custom_fields || %{})}

    case data.working_fields do
      %{"custom_fields" => %{}} = fields when held != nil ->
        %{data | working_fields: Map.put(fields, "custom_fields", held)}

      _no_held_map ->
        data
    end
  end

  # `data` may be the live row or the working view of it (the probe
  # `Changes.StageWorkingFields` builds); each field is restored from whichever
  # of the stored maps the handed one matches once the hidden keys are set aside.
  defp patch(data, row, hidden) do
    live = stringify(row.custom_fields || %{})
    held = row.working_fields |> held_custom_fields()

    custom_fields = stringify(data.custom_fields || %{})

    source =
      if held != nil and Map.drop(custom_fields, hidden) == Map.drop(held, hidden) and
           Map.drop(custom_fields, hidden) != Map.drop(live, hidden), do: held, else: live

    data = %{data | custom_fields: restore_keys(custom_fields, source, hidden)}

    case data.working_fields do
      %{"custom_fields" => %{} = in_data} = fields when held != nil ->
        %{
          data
          | working_fields:
              Map.put(fields, "custom_fields", restore_keys(stringify(in_data), held, hidden))
        }

      _no_held_map ->
        data
    end
  end

  defp held_custom_fields(%{"custom_fields" => %{} = map}), do: stringify(map)
  defp held_custom_fields(_fields), do: nil

  defp restore_keys(map, source, hidden) do
    map
    |> Map.drop(hidden)
    |> Map.merge(Map.take(source, hidden))
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
