defmodule KilnCMS.CMS.Changes.HoldEntryType do
  @moduledoc """
  Keeps a dynamic entry and the entries around it in the content tree of one
  type (#4028).

  Entries of every admin-defined type share one table, and a parent has to be
  of its child's type. `KilnCMS.CMS.Validations.ContentPlacement` holds that for
  a move; this holds it for the other way to break it, a change of
  `type_definition_id`, and for the two at the same moment. A compiled type has
  a table of its own, so there is nothing to hold.

  ## A change of type

  Refused, with an error on `type_definition_id`, while the entry

    * has a parent, live or in the trash;
    * has a child: live or in the trash, of any type. A trashed child keeps its
      `parent_id` and comes back under this entry when it is restored.

  The refusal says no more than that. The rows are read without authorization
  (a child nobody looked at would still end up under another type), so how many
  there are and what they are called is not the caller's to learn here.

  Pairs of two types made before this existed are left alone and follow the same
  rule: move the entry to the top level, then change its type.

  ## When it is checked

  In a `before_action`, on the row as it is: the entry is locked `FOR UPDATE`,
  its `parent_id` read again (`:move` leaves `lock_version` alone, so the struct
  can be behind), and only then are its children looked for, live and trashed in
  one statement (`KilnCMS.CMS.ContentTree.children?/3`).

  Not while the changeset is built. Ash returns an error from there **before** it
  authorizes the write, so a caller who may read the entry but not write it would
  learn that a document they cannot see sits beneath it.

  ## A placement at the same moment

  A move into this entry has not committed when the children are looked for, and
  the move's own validation read the type before it changed. So a placement
  checks once more in its `before_action`: it locks its own row
  `FOR NO KEY UPDATE`, reads its type again, and reads the new parent's type
  `FOR KEY SHARE`, the two in id order (`KilnCMS.CMS.FieldValueLock`, "The lock
  order"). That mode conflicts with the `FOR UPDATE` above, so one of the
  two waits for the other and sees what it did. It doesn't conflict with
  `FOR NO KEY UPDATE`, so two entries moved under each other don't deadlock here.

  The hooks are added after `Changes.GuardNewFieldValues`', whose locks come
  before any row's.
  """
  use Ash.Resource.Change
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts
  alias KilnCMS.CMS.ContentTree
  alias KilnCMS.CMS.ContentTypes

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Resource.Info.attribute(changeset.resource, :type_definition_id),
      do: changeset |> hold_type() |> hold_placement(),
      else: changeset
  end

  # ── A change of type ──────────────────────────────────────────────────────

  defp hold_type(changeset) do
    if ContentTypes.changes_type?(changeset),
      do: Ash.Changeset.before_action(changeset, &check_type/1),
      else: changeset
  end

  defp check_type(%{valid?: false} = changeset), do: changeset

  defp check_type(%{resource: resource, data: %{id: id}} = changeset) do
    row = live(changeset, id, [:parent_id], :for_update)

    cond do
      # Gone or trashed: `Changes.RefuseTrashed` answers for the write.
      is_nil(row) ->
        changeset

      row.parent_id ->
        refuse_type(
          changeset,
          gettext("This entry is filed under another document. Move it to the top level first.")
        )

      ContentTree.children?(resource, id, org_id(changeset)) ->
        refuse_type(
          changeset,
          gettext(
            "This entry has documents beneath it, including any in the trash. Move them out first."
          )
        )

      true ->
        changeset
    end
  end

  defp refuse_type(changeset, message) do
    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(
        field: :type_definition_id,
        message: message,
        value: Ash.Changeset.get_attribute(changeset, :type_definition_id)
      )
    )
  end

  # ── A placement ───────────────────────────────────────────────────────────

  defp hold_placement(changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :parent_id),
      do: Ash.Changeset.before_action(changeset, &check_placement/1),
      else: changeset
  end

  defp check_placement(%{valid?: false} = changeset), do: changeset

  defp check_placement(changeset) do
    case Ash.Changeset.get_attribute(changeset, :parent_id) do
      nil -> changeset
      parent_id -> check_parent(changeset, parent_id)
    end
  end

  defp check_parent(changeset, parent_id) do
    given = Ash.Changeset.get_attribute(changeset, :type_definition_id)
    types = locked_types(changeset, parent_id)

    own_type =
      if keeps_type?(changeset), do: Map.get(types, changeset.data.id, given), else: given

    cond do
      Map.get(types, parent_id) == own_type ->
        changeset

      own_type != given ->
        refuse_parent(
          changeset,
          parent_id,
          gettext("can't be set: this entry's type has just changed. Load the entry again.")
        )

      true ->
        label = ContentTypes.type_name_for(changeset) || "document"
        refuse_parent(changeset, parent_id, "is not a #{label} in this site")
    end
  end

  # The types of the new parent and, on an update, of the entry, by id, as their
  # rows have them now. Locked in id order, as every writer of content rows does.
  defp locked_types(changeset, parent_id) do
    own = if changeset.action_type == :update, do: [{changeset.data.id, "FOR NO KEY UPDATE"}]

    for {id, lock} <- Enum.sort([{parent_id, "FOR KEY SHARE"} | own || []]),
        row = live(changeset, id, [:type_definition_id], lock),
        into: %{},
        do: {id, row.type_definition_id}
  end

  defp keeps_type?(changeset),
    do: changeset.action_type == :update and not ContentTypes.changes_type?(changeset)

  defp refuse_parent(changeset, parent_id, message) do
    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(field: :parent_id, message: message, value: parent_id)
    )
  end

  # ── Reads ─────────────────────────────────────────────────────────────────

  defp live(changeset, id, select, lock) do
    changeset.resource
    |> ContentTypes.list_stored!(
      # authorize?: false — the entry's own site, and only its and the parent's place and type (#4028)
      authorize?: false,
      tenant: org_id(changeset),
      query: [filter: [id: id], select: [:id | select], lock: lock]
    )
    |> List.first()
  end

  defp org_id(%{to_tenant: org_id}) when is_binary(org_id), do: org_id

  defp org_id(changeset),
    do: Ash.Changeset.get_attribute(changeset, :org_id) || Accounts.default_org_id()
end
