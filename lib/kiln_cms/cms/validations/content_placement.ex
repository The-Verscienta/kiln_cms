defmodule KilnCMS.CMS.Validations.ContentPlacement do
  @moduledoc """
  Guards where a document may sit in the content tree (#1597, D21): under a
  parent of its own type **in its own organization**, no deeper than
  `KilnCMS.CMS.ContentTree.max_depth/0` *counting the subtree it brings with
  it*, and never inside its own subtree.

  This is `KilnCMS.CMS.Validations.MenuItemPlacement` applied to content, and it
  keeps that module's two load-bearing shapes for the same reasons.

  **It only runs when `parent_id` is actually changing.** A depth check that
  fired on every write would freeze any row that ended up too deep — an editor
  could not rename it, and could not outdent it either, because outdenting is
  itself a write. Placement is a property of a move, so it is validated on moves.
  (`Ash.Changeset.get_attribute/2` falls back to the stored value, so an
  unconditional check also re-judges data the write never mentioned — the trap
  `KilnCMS.CMS.Validations.TagGroupInTenant` documents. Skipping unchanged
  attributes also spares a `SELECT` per keystroke under
  `AshPhoenix.Form.validate`.)

  **A move carries the moving document's children.** Checking only the moved
  record's new ancestor chain would let an editor re-parent a three-level subtree
  one level down and land its leaves past the cap — accepted at write time, then
  permanently unmovable. So the check is `ancestors + 1 + subtree height`.

  ## Two things content adds that menus did not

  **Tenancy.** `parent_id` is a plain FK to the same table with no org
  component, and content is `strategy :attribute` multitenant on `org_id`, so in
  a build that is not running strict tenancy nothing else stops a write naming
  another site's document as parent (the shape of #526, one table over). The
  parent is resolved under the writer's **own** org, which makes same-org a
  property of the lookup rather than an extra check — and the org is read from
  `to_tenant`, not from the `org_id` attribute, because on `:create` that
  attribute is not stamped until the action runs. Reading it instead would
  resolve every scoped create under the default org and invert the control.

  **Type.** Every admin-defined type's entries share one table, so the foreign
  key accepts any entry as a parent. The ancestor walk is filtered to the
  writer's `type_definition_id` (#3891), like the org a property of the lookup:
  an entry of another type is "not a <type> in this site", whether or not the
  caller could read it. A compiled type has a table of its own and no filter.

  This judges a placement. A change of type is refused while the entry has a
  parent or children, and a placement made at the same moment is judged again
  under a lock, by `KilnCMS.CMS.Changes.HoldEntryType` (#4028). A parent and
  child of different types can still exist from before those checks. Nothing can be placed beneath the child
  of such a pair until it is moved to a parent of its own type (or to the top
  level), because the walk stops at the foreign one.

  **Readability.** Menu items are world-readable; content is not. The walk reads
  as the caller with `authorize_with: :error` (via
  `KilnCMS.CMS.Validations.Lookup`), so a refused read is a `Forbidden` rejection
  rather than a quietly short answer — a subtree read short would under-count its
  height and accept a move that nests too deep.

  ## Trashed rows (#3378)

  Trash is a soft delete (AshArchival): the row stays, its children keep their
  `parent_id`, and restoring it puts the subtree back exactly as it was. So a
  trashed document still **counts** — as an ancestor in the walk and as a
  descendant in the height — and the cap holds over every row, trashed or not.
  Without that, restoring a parent could nest its children past the cap, or a
  move made while it sat in the trash could.

  The caller's read cannot see a trashed row (no read but `:trashed` returns
  one, and `:trashed` is admin-only), so the walk makes **one** exception to
  reading as the caller: when an ancestor *above the direct parent* comes back
  `nil`, it reads that row through `:trashed` **without authorization**, under
  the writer's own org, for its `id` and `parent_id` only, and if it is trashed
  carries on from its parent — read as the caller again. The height adds each
  level's trashed children the same way. Nothing else is read unauthorized:

    * a **live** ancestor the caller cannot read still raises `Forbidden`, above
      a trashed one as anywhere else;
    * the **direct** parent must be live and readable: a trashed one is "not a
      document in this site", as before. A document cannot be filed under the
      trash, only left there by it;
    * what the walk learns of a trashed row is that it exists and where it
      sits, which is what the depth arithmetic needs and no more.

  `:restore` changes no `parent_id`, so nothing is checked there; see
  `KilnCMS.CMS.ContentTree`, "Restoring from the trash is not re-checked".

  `KilnCMS.CMS.ContentTree.candidate_parents/3` loads trashed rows the same way,
  so the picker offers exactly these placements.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.CMS.ContentTree
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Validations.Lookup

  @impl true
  def validate(changeset, _opts, context) do
    if Ash.Changeset.changing_attribute?(changeset, :parent_id) do
      validate_move(changeset, Lookup.as_caller(context, org_id(changeset)))
    else
      :ok
    end
  end

  defp validate_move(changeset, read_opts) do
    case Ash.Changeset.get_attribute(changeset, :parent_id) do
      nil -> :ok
      parent_id -> validate_parent(changeset, parent_id, read_opts)
    end
  rescue
    forbidden in Ash.Error.Forbidden -> {:error, forbidden}
  end

  defp validate_parent(changeset, parent_id, read_opts) do
    id = Map.get(changeset.data, :id)

    if parent_id == id do
      {:error, invalid(parent_id, "can't be the document itself")}
    else
      check_ancestry(changeset, parent_id, id, read_opts)
    end
  end

  defp check_ancestry(changeset, parent_id, id, read_opts) do
    case ancestors(changeset, read_opts, parent_id) do
      {:error, message} ->
        {:error, invalid(parent_id, message)}

      {:ok, chain} ->
        cond do
          id && id in Enum.map(chain, & &1.id) ->
            {:error, invalid(parent_id, "can't be one of this document's own children")}

          # `chain` is the new ancestors, `+ 1` is the document itself, and
          # `height` is how many further levels it drags along.
          length(chain) + 1 + height(changeset, read_opts, id) >
              ContentTree.max_depth() ->
            {:error,
             invalid(
               parent_id,
               "would nest deeper than #{ContentTree.max_depth()} levels"
             )}

          true ->
            :ok
        end
    end
  end

  # The parent and everything above it, nearest first. Bounded by `max_depth`
  # plus one: a longer chain means pre-existing corruption (a cycle committed by
  # two concurrent moves), and walking it forever is what this exists to prevent.
  defp ancestors(changeset, read_opts, parent_id, acc \\ []) do
    if length(acc) > ContentTree.max_depth() do
      {:error, "is nested too deeply"}
    else
      case fetch(changeset, read_opts, parent_id) do
        nil -> through_trash(changeset, read_opts, parent_id, acc)
        %{parent_id: nil} = record -> {:ok, Enum.reverse([record | acc])}
        record -> ancestors(changeset, read_opts, record.parent_id, [record | acc])
      end
    end
  end

  # An ancestor the caller's read did not return (#3378). The DIRECT parent
  # (`acc == []`) must be a live document the caller can read: a trashed one is
  # refused here, an unreadable live one already raised `Forbidden`. Above it, a
  # trashed ancestor is stepped through — read without authorization, under the
  # writer's org, for its `id` and `parent_id` only — and still counted towards
  # the cap. Anything above it is read as the caller again.
  defp through_trash(changeset, _read_opts, _id, []), do: not_a_document(changeset)

  defp through_trash(changeset, read_opts, id, acc) do
    case fetch_trashed(changeset, read_opts, id) do
      nil -> not_a_document(changeset)
      %{parent_id: nil} = row -> {:ok, Enum.reverse([row | acc])}
      row -> ancestors(changeset, read_opts, row.parent_id, [row | acc])
    end
  end

  defp not_a_document(changeset), do: {:error, "is not a #{label(changeset)} in this site"}

  # Levels of descendants below `id` (0 for a leaf, and for a create — a new
  # document has no children yet). Stops once it has seen more than `max_depth`
  # levels: past that the answer is "too deep" either way, and the bound is what
  # keeps a corrupt cycle from spinning.
  defp height(changeset, read_opts, id, level \\ 0)

  defp height(_changeset, _read_opts, nil, level), do: level

  defp height(changeset, read_opts, id, level) do
    if level > ContentTree.max_depth() do
      level
    else
      case child_ids(changeset.resource, read_opts, id) ++
             trashed_child_ids(changeset, read_opts, id) do
        [] ->
          level

        children ->
          children |> Enum.map(&height(changeset, read_opts, &1, level + 1)) |> Enum.max()
      end
    end
  end

  # One live row of the writer's own type, as the caller, or `nil`. A list read
  # rather than a `get_*` interface, which would raise on the miss this walk
  # needs as an answer; `id` is the primary key, so it is one row at most.
  defp fetch(%{resource: resource} = changeset, read_opts, id) do
    filter =
      [id: id] ++ ContentTree.type_filter(resource, ContentTree.type_definition_id(changeset))

    resource
    |> ContentTypes.list_stored!(
      Keyword.put(read_opts, :query, filter: filter, select: [:id, :parent_id])
    )
    |> List.first()
  end

  # NOT scoped to the writer's type, unlike `fetch/3`: a child of another type
  # (left there before #3891 and #4028) moves with the subtree all the same, so leaving
  # it out would read the height short and accept a move past the cap.
  defp child_ids(resource, read_opts, id) do
    resource
    |> ContentTypes.list_stored!(
      Keyword.put(read_opts, :query, filter: [parent_id: id], select: [:id])
    )
    |> Enum.map(& &1.id)
  end

  # The two reads that run WITHOUT authorization (#3378), both under the
  # writer's own org and, for an entry, its own type. See the moduledoc,
  # "Trashed rows".
  defp fetch_trashed(changeset, read_opts, id),
    do: ContentTree.trashed_row(changeset.resource, id, scope(changeset, read_opts))

  defp trashed_child_ids(changeset, read_opts, id),
    do: ContentTree.trashed_child_ids(changeset.resource, id, scope(changeset, read_opts))

  defp scope(changeset, read_opts) do
    [
      org_id: Keyword.fetch!(read_opts, :tenant),
      type_definition_id: ContentTree.type_definition_id(changeset)
    ]
  end

  defp invalid(value, message),
    do: InvalidAttribute.exception(field: :parent_id, message: message, value: value)

  # Names the type in the editor-facing message, resolving a dynamic entry to
  # its own type name rather than the generic "entry" the module alone yields.
  defp label(changeset), do: ContentTypes.type_name_for(changeset) || "document"

  # The writer's org. `to_tenant` is populated at changeset-build time, so it is
  # what a validation can trust; the `org_id` ATTRIBUTE is not stamped from the
  # tenant until the action runs, so on `:create` it is still nil here. Mirrors
  # `KilnCMS.CMS.Validations.TagGroupInTenant`.
  defp org_id(%{to_tenant: org_id}) when is_binary(org_id), do: org_id
  defp org_id(%{to_tenant: %{id: org_id}}) when is_binary(org_id), do: org_id

  defp org_id(changeset),
    do: Ash.Changeset.get_attribute(changeset, :org_id) || KilnCMS.Accounts.default_org_id()
end
