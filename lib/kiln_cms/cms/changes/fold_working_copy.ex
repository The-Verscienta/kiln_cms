defmodule KilnCMS.CMS.Changes.FoldWorkingCopy do
  @moduledoc """
  Folds a pending working copy into the row when a live record leaves
  `:published` — `:unpublish`, `:archive` and their scheduled twins
  (docs/working-copy.md).

  A working copy is only meaningful next to a published text
  (`KilnCMS.CMS.WorkingCopy`). Once the record is a draft again there is
  nothing for it to run ahead of, and the author's latest words are the ones
  the draft should carry: the text that *was* live is not lost, it is the
  version `published_version_id` pointed at, restorable like any other.
  Discarding those edits instead would be the one path in the model that
  throws work away without being asked.

  The whole copy folds (#1815): the title and body, the held fields in
  `working_fields` and the held tags and related content, the same set
  `PromoteWorkingCopy` publishes. One exception: a held slug or path alias
  another record has claimed since it was saved is left at the live value
  rather than failing the transition — an unpublish has to happen.

  Runs in a `before_action`, and reads the row's own working copy under a row
  lock rather than trusting `changeset.data`: the retiring transitions carry no
  `optimistic_lock`, so the struct an editor unpublishes from may predate the
  autosave that landed a second ago. Declared BEFORE `SetSearchText` on each
  action, so the search column is rebuilt from the folded text.

  The live `custom_fields` are read with them (#3876). A field rename rewrites
  the held map, its recorded base and the live map together
  (`Changes.SyncFieldValues`); judged against the struct's older live map, the
  moved base would read as a conflict nobody made, and the held fields would be
  dropped. The definitions are read after the lock, so they match that row.

  ## The live row stays readable

  The fold is what overwrites the live content, so the locked row is kept on the
  changeset for the hooks that tell others the document left delivery
  (`live_row/1`). They describe what was live: the held edits were never
  published, and stay with the draft. The row rather than the version
  `published_version_id` points at, because a live edit made by a path that
  records no version, or before a first version existed, is only in the row.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.CMS.Changes.PromoteWorkingCopy
  alias KilnCMS.CMS.FieldValueLock
  alias KilnCMS.CMS.Validations
  alias KilnCMS.CMS.WorkingCopy

  @live_row :kiln_live_row

  @doc """
  The row as readers had it before `changeset`'s action took it out of
  delivery: the title, the body, every held attribute
  (`WorkingCopy.held_attributes/1`) and the reader gates, with the rest not
  selected. `nil` when the action does not fold, or the row was not published.
  """
  @spec live_row(Ash.Changeset.t()) :: WorkingCopy.content() | nil
  def live_row(%Ash.Changeset{context: context}), do: Map.get(context, @live_row)

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, &fold(&1, context))
  end

  defp fold(changeset, context) do
    case current_row(changeset) do
      {:ok, %{working_copy_at: %DateTime{}} = row} ->
        current = %{
          changeset.data
          | working_title: row.working_title,
            working_blocks: row.working_blocks,
            working_fields: row.working_fields,
            working_base: row.working_base,
            working_copy_at: row.working_copy_at,
            custom_fields: row.custom_fields
        }

        # The lost-update guard, unasked: an unpublish cannot stop to ask, so
        # a key the live page changed after the draft was saved keeps the live
        # value (the draft's is still in history, as the version that saved it).
        %{promote: keys} = WorkingCopy.reconcile(current)

        %{attributes: attributes, relationships: relationships} =
          WorkingCopy.promotion(current, keys)

        changeset
        |> keep_live_row(row)
        |> adopt(row)
        |> fold_text(:title, "title" in keys, row.working_title)
        |> fold_text(:blocks, "blocks" in keys, row.working_blocks || [])
        |> PromoteWorkingCopy.promote_attributes(attributes, context)
        # A default or a computed value the draft did not hold (#3875).
        |> FieldValueLock.settle()
        |> keep_address_if_taken(context)
        |> PromoteWorkingCopy.promote_relationships(relationships)
        |> PromoteWorkingCopy.clear()

      # Nothing held, but the caller's struct may be as old as in the case above.
      {:ok, %{} = row} ->
        changeset |> keep_live_row(row) |> adopt(row)

      _none ->
        changeset
    end
  end

  defp keep_live_row(changeset, %{state: :published} = row),
    do: Ash.Changeset.put_context(changeset, @live_row, row)

  defp keep_live_row(changeset, _never_live), do: changeset

  defp fold_text(changeset, name, true, value),
    do: Ash.Changeset.force_change_attribute(changeset, name, value)

  defp fold_text(changeset, _name, false, _value), do: changeset

  # A held slug or path alias another record has claimed since it was saved
  # must not fail the transition: an unpublish has to happen, and the
  # scheduled twins have nobody to show an error to. The draft keeps its live
  # address instead; the editor can rename it again.
  defp keep_address_if_taken(changeset, context) do
    Enum.reduce(
      [{Validations.SlugAvailable, :slug}, {Validations.PathAliasValid, :path_alias}],
      changeset,
      fn {validation, attribute}, acc ->
        if Ash.Changeset.changing_attribute?(acc, attribute) and
             validation.validate(acc, [], context) != :ok do
          Ash.Changeset.force_change_attribute(acc, attribute, Map.get(acc.data, attribute))
        else
          acc
        end
      end
    )
  end

  # The caller's struct may predate the working copy entirely, and Ash drops a
  # change whose value equals what `changeset.data` already holds — so clearing
  # `working_copy_at` against a struct that never saw it set would write
  # nothing and leave the row's stamp in place. Bring the working columns on
  # `data` up to the row first, so the clears below register as changes, and
  # `custom_fields` with them, for the held map to be compared with.
  #
  # The slug, locale and reader gates too: once the fold has written over them,
  # `data` is the only place that still says where the document was live and for
  # whom, which a read-back check of the withdrawal needs (#3951), and the cache
  # bust, for the address to drop.
  #
  # The state: `:archive` runs from any, and the hooks ask `data` whether there
  # was anything live to withdraw. And `published_version_id`, which
  # `ClearPublishedVersion` clears: a struct from before the publish holds nil
  # already, and the clear would be dropped.
  defp adopt(changeset, row) do
    data = %{
      changeset.data
      | state: row.state,
        slug: row.slug,
        locale: row.locale,
        audience: row.audience,
        access_password_hash: row.access_password_hash,
        working_title: row.working_title,
        working_blocks: row.working_blocks,
        working_fields: row.working_fields,
        working_base: row.working_base,
        working_copy_at: row.working_copy_at,
        custom_fields: row.custom_fields,
        published_version_id: row.published_version_id
    }

    %{changeset | data: data}
  end

  # Locked, so a `:save_working_copy` racing this transition waits behind it
  # and then fails its own `state == :published` filter, rather than landing
  # between this read and the UPDATE that follows it. `FOR NO KEY UPDATE`: a
  # plain `FOR UPDATE` would also hold up the foreign key check of a child page
  # being filed under this one, until a release that retires it has committed.
  defp current_row(%{data: %{id: id, org_id: org_id}, resource: resource}) do
    # authorize?: false — #1402's content-read argument: this is the row the
    # caller's own transition was already authorized to write, re-read under a
    # lock for its own columns. What leaves the changeset is `live_row/1`, the
    # content readers already had, for the operator's own consumers.
    # The transition's caller is often the AshOban scheduler
    # (`:archive_scheduled`), which has no read grant on content, and a
    # `SystemActor` content-read grant would hand every system caller the
    # whole corpus, drafts included.
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select(
      [
        :state,
        :title,
        :blocks,
        :audience,
        :access_password_hash,
        :working_title,
        :working_blocks,
        :working_fields,
        :working_base,
        :working_copy_at,
        :published_version_id
      ] ++ WorkingCopy.held_attributes(resource)
    )
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(authorize?: false, tenant: org_id)
  end
end
