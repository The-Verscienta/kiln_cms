defmodule KilnCMS.CMS.Changes.SyncFieldValues do
  @moduledoc """
  Keeps the `custom_fields` keys stored on content in step with the
  `FieldDefinition` rows that govern them: **destroying** a definition purges
  its key, **renaming** one moves the values to the new key, and flipping a
  media, reference or select field's `multiple` flag **reshapes** its values
  between a single value and a list (a gallery, a list of references, several
  terms). Changing a field's **type**, or plain text into formatted text,
  converts its values (`KilnCMS.CMS.FieldRetype`, #3881).

  The first two otherwise leave records holding a key no definition declares, and
  such a key is on borrowed time. `Changes.ApplyCustomFields` folds the stored
  map out of the *definitions*, so the value dies on whatever write touches
  that record next — which is normally an edit to something else entirely. An
  editor retitles a page and three paragraphs of prose go with it, months after
  the admin action that actually doomed them, with nothing connecting the two.

  Renaming is the worse of the two, because nothing about it asks for data to
  be lost: the field disappears from the editor the moment it is renamed and
  the values are dropped, one record at a time, in the background. Moving them
  is what a rename obviously meant.

  A destroy genuinely does mean "these values go" — #710 settled that a deleted
  definition must stop publishing what was stored under it, and `custom_fields`
  is `public? true`, so keeping them is not on the table. What changes is *when*:
  the moment the admin asked, rather than whenever each record is next written.

  ## How

  One statement per definition over the type's own table, scoped to the
  definition's org (epic #336), touching only rows that actually carry the key.
  Deliberately not through Ash:

    * it is **schema maintenance**, not an authored edit — it must not mint a
      version per record, re-fire, bump `updated_at`, or notify;
    * a type can hold hundreds of thousands of rows, and this is one statement.

  Firing projects a record's values onto the current definitions by name
  (`KilnCMS.Firing.CustomFields.resolve/3`), so a newly fired artifact never
  holds a retired key. It does not look at types, and an artifact fired before
  the change keeps what it held: `Changes.BustTypeRegistry` re-fires the type's
  published documents after the commit.

  ## A changed type

  A value stored under the old type is converted to the new one by the cast a
  save would use, in the same transaction and under the same locks. That
  replaces the reshape, since the conversion settles the list shape too, and
  follows the rename. It is the one operation that reads the values here rather
  than rewriting them in one SQL statement (`KilnCMS.CMS.FieldRetype.Store`),
  because the casts are Elixir, plugin types' included.

    * **Plain text made formatted counts.** The type stays `:text`, but what
      the field holds is read as HTML from then on, so each value goes through
      the sanitizer a save would use. The other way round changes nothing: the
      stored markup is shown as it is.
    * **What would be lost is refused.** A value the new type cannot hold is
      removed, and one that cannot be converted back is rewritten. Either
      refuses the update with exact numbers
      (`KilnCMS.CMS.Errors.FieldValuesWouldBeLost`) unless the caller passed
      `remove_at_most` and `rewrite_at_most` at those numbers or above.
    * **The type it had is read again.** The values are read as the type
      `changeset.data` names, so a type change holds the definition's row and is
      refused as stale if another one has changed it since. So is one of a
      nested field that finds a parent renamed once it holds the locks.
    * **Ten minutes at most.** A large type takes minutes, and holds its locks
      for as long ("Locks for the length of the request", below).
      `retype_timeout/0` is there to end a change that hangs: past it the change
      is cancelled and nothing is changed. An action has no such limit of its
      own, and one that runs inside a caller's transaction has the caller's.
    * **At every depth.** A link field, a group sub-field and a sub-field of an
      item type are converted where they are (`KilnCMS.CMS.FieldRetype.Place`),
      a link field's edges included.
    * **Never left undone.** An orphaned field has no records to convert. One
      whose values cannot be reached for any other reason (its content type or
      a parent does not resolve, its items are nested too deep) is refused,
      where a rename goes ahead.

  ## Link fields

  A link field (`link_of_id`, R3) has no key of its own: its values live in
  the `"link"` map of each connection its reference field holds, and on each
  of that field's edges as `metadata`. Destroying one removes its key from
  both copies, renaming one moves it, in the parent field's table — the same
  two statements, one level down. A connection whose `"link"` map empties
  loses the key, as a write that sets no link value stores none.

  ## Group sub-fields

  A group sub-field (`group_of_id`) has no key of its own either: its values
  are one key of the object a group holds, or of each object in its list.
  Destroying one removes that key from every row, renaming one moves it —
  the link-field statements again, over the rows themselves instead of their
  `"link"` maps. A row left with no keys is dropped, as a write drops a
  blank row; flipping a group's `multiple` reshapes it as it does a gallery.

  ## Flexible content

  An **item type** (`flex_of_id`, #2282) and a **sub-field of one** have no key
  of their own either: their values live inside the items of a flexible field,
  which may sit inside the items of another (down to
  `FieldDefinition.max_flexible_depth/0` levels). Renaming a sub-field renames
  its key inside every item of that type, destroying one purges it (an item it
  empties is dropped, as a write drops a blank item), renaming an item type
  rewrites each item's `_type`, destroying one removes its items.
  `KilnCMS.CMS.FlexiblePath` finds the path from the owning type's top-level
  flexible field and builds the statement, qualified by every step: item type
  names are unique only within one flexible field, so none is matched by name
  alone.

  Destroying an item type removes its items only because
  `Validations.ItemTypeInUse` let the destroy through (no items, or
  `purge_items?: true`); with `purge_items?: true` the items are removed in the
  destroy's own transaction (an `after_action`), so the type and its items go
  together or not at all. Destroying a whole flexible field, or a nested one, is
  the group's behavior: the key is purged here. The database cascades from the
  field to its item types and their sub-fields **without** passing through this
  module, which is safe because the values went with the key.

  ## Working copies

  A live record's pending working copy (`KilnCMS.CMS.WorkingCopy`) holds its
  own `custom_fields` map in `working_fields`, and publishing it replaces the
  live map. So every rewrite above reaches the held map too (#2744): a rename
  left only on the live side would publish the old key, which no definition
  declares any more, and lose the draft's value.

    * **Same row, same statement.** Each operation is one SQL expression
      (`rewrite/2`) applied to both maps of a row in a single `UPDATE`, which
      reads the row as it was for both, so the copies cannot tear. A key only
      the draft holds is rewritten too.
    * **Re-base.** The copy's lost-update base (`working_base`) is the
      fingerprint of the live map it was saved against. It moves with the
      rewrite (`WorkingCopy.rebase/5`): a base that matched the held map now
      matches the rewritten held map, one that matched the live map the
      rewritten live map, and any other base — a real conflict — stays as it
      is, so a rename never makes "Publish changes", a release or an
      unpublish see a conflict nobody made, nor hides one somebody did. A copy
      the rewrite leaves equal to the live map stops holding `custom_fields`;
      `working_copy_at` stays, so the record still reads as pending until it
      is published or discarded.
    * **`lock_version`.** Every rewritten row's lock version moves, unlike
      the other background writers (oEmbed resolves, media re-snapshots,
      `mix kiln.fields.convert`, the event sweep): this write changes the set
      of keys a form read earlier would write back, so a stale editor's save
      or publish is refused as changed elsewhere rather than restoring the
      old key. An API client holding an ETag gets one 412, and a release
      go-live that read its records before the rename fails as stale and is
      retried. `updated_at`, versions, firing and notifications are left
      alone, as before.
    * **Locks.** The statement locks the rows it rewrites, in id order, and
      holds them until the definition commits. A transaction advisory lock
      per table, org and governing field (the field itself, or the top-level
      field a sub-field, link field or item lives under) makes two syncs of
      the same field take turns; syncs of different fields touch disjoint
      keys and edges and run side by side.

  Versions are not rewritten (they are hash-chained, #671): a version saved
  before a rename still names the old key. A rename is written down in the
  definition's `former_names` instead (`Changes.RecordFormerName`), and a
  restore moves such a key to the current name (`KilnCMS.CMS.FormerNames`,
  #3371).

  ## When, and what a failure does

  The value sync runs in the definition's own transaction (an `after_action`,
  #3372), after the conditions that read a renamed field have followed it and
  an item type's items have been purged. The definition and its values commit
  together or not at all.

    * **No save lands in between.** Until the commit, every other connection
      reads the old definitions and the old values. A content save checks its
      payload against the definitions it reads when it is built
      (`ApplyCustomFields`), so one built meanwhile still declares the old key
      and keeps it, for the sync to move; one that loaded a row the sync has
      locked waits for the commit and is refused as stale (`lock_version`,
      above). Before #3372 the sync ran after the commit, and a save in
      between checked a row still holding the old key against the new
      definitions, which dropped it.
    * **A failure refuses the write.** A statement that fails, a registry
      read that fails, or a raise while re-basing a copy returns
      `KilnCMS.CMS.Errors.FieldValuesNotSynced`, naming the operation and the
      field, and is logged. The definition, every record's live and held
      values, the edges and the lock versions stay as they were; the fields
      admin says so. There is no fallback that moves the live values alone:
      one malformed held value (one no write produces, such as a held map
      that is not an object) refuses the operation for the whole type until
      that record is repaired.
    * **Inside a caller's transaction** (`KilnCMS.CMS.JoinGraduation.retire/2`,
      a `KilnCMS.CMS.FieldSync` import) the refusal is the action's error,
      and the caller rolls back whole.
    * **Locks for the length of the request.** The rewrite locks every row
      that carries the key and holds those locks, with the advisory lock,
      until the definition commits. An ordinary save of one of those records
      waits for the commit, as Ash gives its transaction no limit, and is then
      refused as changed elsewhere. A bulk write of one, which is what an API
      update is, has the repository's limit (15 seconds) and fails past it. A
      save that stores a first value for the field waits ten seconds at most in
      all, however many fields are being changed, then it is refused. Each can
      be made again once the change is done. No statement or lock timeout is set
      here beyond the repository's own, but for a changed type (above).

  ## Writes that take no optimistic lock

  A write can load a record before the sync and reach the row after it. The
  editor's saves are refused by `lock_version` (above). The others must not
  write the map they loaded back over the rewritten one (#3876):

    * `:publish`, `:publish_scheduled` and the transitions out of
      `:published` (`:unpublish`, `:archive` and their scheduled twins) must
      happen, so they are not refused: they lock the row, take its
      `custom_fields` as they are now and read the definitions after that
      (`Changes.RefreshCustomFields`, `Changes.FoldWorkingCopy`).
    * `:refresh_computed`, `:resnapshot_media` and `:convert_custom_field`
      filter on the `lock_version` they read (`Changes.UnchangedSinceRead`),
      which the sync moved. They lose, and their next run meets the new row.

  ## A first value under the key

  The statement finds the rows that hold the key when it starts. A write that
  stores the **first** value under it on another row, or creates a row with
  one, would commit a key no definition declares. So a write that introduces a
  value shares an advisory lock the sync takes exclusively, and checks the
  definition again before it goes on (`KilnCMS.CMS.FieldValueLock`, #3875). One
  that meets a sync waits for it and is refused as changed elsewhere; one that
  got there first makes the sync wait, and its value is moved with the rest.
  Ordinary saves introduce nothing and take no lock.

  The order every writer takes its locks in is written down in
  `KilnCMS.CMS.FieldValueLock`, "The lock order". Here it is: the definition's
  row (its own write), the field's advisory locks, the content rows by id, the
  edges.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Errors.FieldValuesNotSynced
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldRetype
  alias KilnCMS.CMS.FieldRetype.Place
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.CMS.WorkingCopy

  require Logger

  @retype_timeout :timer.minutes(10)

  @doc """
  How long a type change may hold its transaction, in milliseconds. A caller
  that opens the transaction itself has to give it as long.
  """
  @spec retype_timeout() :: pos_integer()
  def retype_timeout, do: @retype_timeout

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> prepare_retype()
    |> Ash.Changeset.after_action(&rewrite_conditions(&1, &2, context))
    |> Ash.Changeset.after_action(&purge_items(&1, &2))
    # Registered last, so it runs after the two above as it did when it ran
    # after the commit: the rules have followed the rename, and an item type's
    # items are already gone. In the definition's own transaction (#3372), so
    # no save can commit between the definition and its values; see "When,
    # and what a failure does" in the moduledoc.
    |> Ash.Changeset.after_action(&sync(&1, {:ok, &2}))
  end

  @doc """
  Whether `changeset` changes the type of a field, or makes its plain text
  formatted, and so converts its stored values. An item type is no field: it
  has items, and is always a group.
  """
  @spec converts?(Ash.Changeset.t()) :: boolean()
  def converts?(%{action_type: :update} = changeset) do
    not FieldDefinition.item_type?(changeset.data) and
      (Ash.Changeset.changing_attribute?(changeset, :field_type) or
         formats?(changeset.data, %{
           field_type: Ash.Changeset.get_attribute(changeset, :field_type),
           format: Ash.Changeset.get_attribute(changeset, :format)
         }))
  end

  def converts?(_changeset), do: false

  @doc """
  Whether changing `from` into `to` makes a plain text field a formatted one:
  its values were stored as typed, and are read as HTML from then on.
  """
  @spec formats?(map(), map()) :: boolean()
  def formats?(%{field_type: :text} = from, %{field_type: :text} = to),
    do: not FieldDefinition.sanitized_text?(from) and FieldDefinition.sanitized_text?(to)

  def formats?(_from, _to), do: false

  @doc """
  What changing the field `from` into `to` would lose of its stored values
  (`KilnCMS.CMS.FieldRetype.Store.count/4`), or why that can't be told, as a
  sentence that holds no stored value. Takes no lock and writes nothing: for a
  plan of the change, which counts again when it runs.

  `from` is the definition as stored, `to` the one the update would store.
  """
  @spec loss(FieldDefinition.t(), FieldDefinition.t()) ::
          {:ok, FieldRetype.Store.tally()} | {:error, String.t()}
  def loss(from, to) do
    with {:ok, top, place} <- Place.locate(from),
         {:orphaned, false} <- {:orphaned, FieldDefinition.orphaned?(top)},
         {:ok, table, filter, params} <- target(top) do
      KilnCMS.Repo.with_timeout(@retype_timeout, fn ->
        FieldRetype.Store.count(from, to, place, {table, filter, params})
      end)
    else
      # No table, so no records: a change of it converts nothing.
      {:orphaned, true} -> {:ok, FieldRetype.Store.nothing_lost()}
      :error -> {:error, FieldValuesNotSynced.describe(:unresolved)}
      {:error, reason} -> {:error, FieldValuesNotSynced.describe(reason)}
    end
  end

  defp prepare_retype(changeset) do
    if converts?(changeset) do
      # Two limits. Ash hands the changeset's own timeout to the transaction,
      # and `:infinity` where there is none, which `with_timeout/2` does not
      # override: that one is for what runs outside the transaction.
      changeset
      |> Ash.Changeset.timeout(changeset.timeout, @retype_timeout)
      |> Ash.Changeset.around_transaction(&with_retype_timeout/2)
      |> Ash.Changeset.before_action(&refuse_stale_type/1)
    else
      refuse_stale_format(changeset)
    end
  end

  # Whether a field made formatted holds plain text to convert is read from the
  # definition in hand, so one that has changed since it was read is refused
  # even where that one held no text.
  defp refuse_stale_format(%{action_type: :update} = changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :format) and
         FieldDefinition.sanitized_text?(%{
           format: Ash.Changeset.get_attribute(changeset, :format)
         }),
       do: Ash.Changeset.before_action(changeset, &refuse_stale_type/1),
       else: changeset
  end

  defp refuse_stale_format(changeset), do: changeset

  defp with_retype_timeout(changeset, callback),
    do: KilnCMS.Repo.with_timeout(@retype_timeout, fn -> callback.(changeset) end)

  # The conversion reads the stored values as the type `changeset.data` names.
  # Holding the row first keeps the lock order: the definition's row, then the
  # field's advisory locks, then the content.
  defp refuse_stale_type(changeset) do
    %{data: data} = changeset

    held = [data.name, to_string(data.field_type), data.multiple, to_string(data.format)]

    case KilnCMS.Repo.query(
           "SELECT name, field_type, multiple, format FROM field_definitions " <>
             "WHERE id = $1 FOR UPDATE",
           [uuid(data.id)],
           KilnCMS.Repo.statement_options()
         ) do
      {:ok, %{rows: [^held]}} ->
        changeset

      {:ok, _changed_or_gone} ->
        Ash.Changeset.add_error(
          changeset,
          Ash.Error.Changes.StaleRecord.exception(
            resource: changeset.resource,
            field: :field_type
          )
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # A rename moves the field every conditional rule (#2277) of its siblings
  # reads, so those rules follow it — in the rename's own transaction, so no
  # reader sees a rule naming a field that no longer exists.
  defp rewrite_conditions(%{action_type: :update} = changeset, definition, context) do
    from = changeset.data.name

    if from == definition.name do
      {:ok, definition}
    else
      # Inside the rename's own transaction, on purpose (see above).
      opts =
        context
        |> Ash.Context.to_opts()
        |> Keyword.put(:tenant, changeset.to_tenant)
        # A dependent of a type this release does not know (#2605) has its
        # rule rewritten too: `KnownFieldType` admits this one write to it.
        |> Keyword.put(:context, %{
          warn_on_transaction_hooks?: false,
          kiln_condition_rename: true
        })

      definition
      |> Map.put(:name, from)
      |> KilnCMS.CMS.Validations.FieldCondition.dependents(changeset.to_tenant)
      |> Enum.reduce_while({:ok, definition}, &rewrite_dependent(&1, &2, from, opts))
    end
  end

  defp rewrite_conditions(_changeset, definition, _context), do: {:ok, definition}

  # Destroying an item type with `purge_items?: true` removes its items in the
  # destroy's own transaction (#2282): the type and its items go together or
  # not at all, and no write that commits between the guard and the purge can
  # outlive the type with the purge still pending. A concurrent save that adds
  # an item of the type waits for the commit and is refused
  # (`KilnCMS.CMS.FieldValueLock`). A failure here rolls the destroy back, as a
  # failure of the value sync below does.
  defp purge_items(
         %{action_type: :destroy} = changeset,
         %{flex_of_id: flex_id, name: name} = definition
       )
       when not is_nil(flex_id) do
    if purge_requested?(changeset) do
      previous = %{definition | name: name}

      case FlexiblePath.item_path_detailed(previous, definition.org_id) do
        {:ok, top, steps} ->
          purge_type_items(top, steps, definition)

        # The flexible field went first and took every value with it.
        {:error, :gone} ->
          {:ok, definition}

        {:error, reason} ->
          {:error, not_synced("removed the items of #{inspect(name)} from", reason)}
      end
    else
      {:ok, definition}
    end
  end

  defp purge_items(_changeset, definition), do: {:ok, definition}

  defp purge_requested?(changeset),
    do: Ash.Changeset.get_argument(changeset, :purge_items?) == true

  # Already inside the destroy's transaction (an `after_action`), so a
  # failure is returned and rolls the destroy back. The held items go with the
  # live ones (`rewrite_held/4`); the edges go with the rest of the sync, in
  # the same transaction (`{:item_links, steps}`).
  defp purge_type_items(top, steps, definition) do
    op = {:item, steps, :purge_type}

    with false <- KilnCMS.CMS.FieldDefinition.orphaned?(top),
         {:ok, table, filter, params} <- target(top) do
      case rewrite_held(op, top, {table, filter, params}, false) do
        :ok -> {:ok, definition}
        {:error, :unresolved} -> {:ok, definition}
        {:error, error} -> {:error, not_synced(op, error)}
      end
    else
      # An orphaned owner governs no table; an unresolvable one is the same
      # case `run/3` logs.
      true -> {:ok, definition}
      :error -> {:ok, definition}
    end
  rescue
    error -> {:error, not_synced({:item, steps, :purge_type}, error)}
  end

  defp rewrite_dependent(dependent, {:ok, definition} = acc, from, opts) do
    rewritten = %{
      visible_when: rename_rule(dependent.visible_when, from, definition.name),
      required_when: rename_rule(dependent.required_when, from, definition.name)
    }

    case KilnCMS.CMS.update_field_definition(dependent, rewritten, opts) do
      {:ok, _dependent} -> {:cont, acc}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp rename_rule(nil, _from, _to), do: nil
  defp rename_rule(rule, from, to), do: KilnCMS.CMS.Conditions.rename(rule, from, to)

  defp sync(changeset, {:ok, %{link_of_id: parent_id} = definition} = result)
       when not is_nil(parent_id) do
    case parent(parent_id, definition) do
      :gone ->
        # The parent went first (its destroy cascades to this row) and took
        # every value with it.
        unreachable(changeset, definition, :gone, result)

      {:error, _refused} = refused ->
        refused

      {:ok, parent} ->
        changeset
        |> link_operations(parent, definition)
        |> Enum.reduce(result, &run(&1, parent, &2))
    end
  end

  defp sync(changeset, {:ok, %{group_of_id: parent_id} = definition} = result)
       when not is_nil(parent_id) do
    case parent(parent_id, definition) do
      :gone ->
        unreachable(changeset, definition, :gone, result)

      {:error, _refused} = refused ->
        refused

      {:ok, %{flex_of_id: flex_id} = item_type} when not is_nil(flex_id) ->
        sync_item(changeset, item_type, definition, result)

      {:ok, parent} ->
        changeset
        |> group_operations(parent, definition)
        |> Enum.reduce(result, &run(&1, parent, &2))
    end
  end

  # An item type: its items are reached through the path to it, under the
  # name they still carry (the old one, on a rename).
  defp sync(changeset, {:ok, %{flex_of_id: flex_id} = definition} = result)
       when not is_nil(flex_id) do
    previous = %{definition | name: changeset.data.name}

    case FlexiblePath.item_path_detailed(previous, definition.org_id) do
      {:ok, top, steps} ->
        changeset
        |> item_type_operations(steps, definition)
        |> Enum.reduce(result, &run(&1, top, &2))

      # The flexible field went first (its destroy cascades to this row) and
      # took every value with it.
      {:error, :gone} ->
        result

      {:error, :too_deep} ->
        too_deep(previous, result)

      # The registry read failed: not "nothing to sync", so the write waits.
      {:error, :unreadable} ->
        {:error, not_synced("rewrote the items of #{inspect(previous.name)} in", :unreadable)}
    end
  end

  defp sync(changeset, {:ok, definition} = result) do
    changeset
    |> operations(definition)
    |> Enum.reduce(result, &run(&1, definition, &2))
  end

  # A destroy purges; an update purges nothing. It moves the key if `name`
  # moved, then converts the values (under the key they now live at) if the
  # type changed, or reshapes them if only a list field's `multiple` flipped.
  # Every other definition edit (label, help text, position) leaves the stored
  # values where they are.
  defp operations(%{action_type: :destroy}, definition), do: [{:purge, definition.name}]

  defp operations(%{action_type: :update} = changeset, definition) do
    previous = changeset.data

    rename =
      if previous.name == definition.name,
        do: [],
        else: [{:rename, previous.name, definition.name}]

    case conversion(changeset, {:key, definition.name}, definition) do
      [] -> rename ++ reshape(previous, definition)
      conversion -> rename ++ conversion
    end
  end

  defp operations(_changeset, _definition), do: []

  # The conversion of the values at `place`, under the names they have after a
  # rename in the same update.
  defp conversion(changeset, place, definition) do
    if converts?(changeset),
      do: [{:convert, place, changeset.data, definition, limits(changeset)}],
      else: []
  end

  defp limits(changeset) do
    %{
      remove_at_most: Ash.Changeset.get_argument(changeset, :remove_at_most),
      rewrite_at_most: Ash.Changeset.get_argument(changeset, :rewrite_at_most)
    }
  end

  defp reshape(previous, definition) do
    # A list field is any `ClearMultiple.list_types/0` field with `multiple`.
    #
    # A held list (`FieldDefinition.held_list?/1`, #2680) counts as a list on
    # both sides: it stays one through every update (`ClearMultiple`), and the
    # fields admin's narrowing save keeps each record's first item.
    was_list? = list_or_held?(previous)
    list? = list_or_held?(definition)

    cond do
      was_list? == list? -> []
      list? -> [{:reshape, definition.name, :to_list}]
      true -> [{:reshape, definition.name, :to_single}]
    end
  end

  defp link_operations(%{action_type: :destroy}, parent, definition),
    do: [{:purge_link, parent.name, definition.name}]

  defp link_operations(%{action_type: :update} = changeset, parent, definition) do
    rename =
      if changeset.data.name == definition.name,
        do: [],
        else: [{:rename_link, parent.name, changeset.data.name, definition.name}]

    rename ++ conversion(changeset, {:link, parent.name, definition.name}, definition)
  end

  defp link_operations(_changeset, _parent, _definition), do: []

  defp group_operations(%{action_type: :destroy}, parent, definition),
    do: [{:purge_sub_field, parent.name, definition.name}]

  defp group_operations(%{action_type: :update} = changeset, parent, definition) do
    rename =
      if changeset.data.name == definition.name,
        do: [],
        else: [{:rename_sub_field, parent.name, changeset.data.name, definition.name}]

    rename ++ conversion(changeset, {:row, parent.name, definition.name}, definition)
  end

  defp group_operations(_changeset, _parent, _definition), do: []

  # A sub-field of an item type: the path ends at that item type.
  defp sync_item(changeset, item_type, definition, result) do
    case FlexiblePath.item_path_detailed(item_type, definition.org_id) do
      {:ok, top, steps} ->
        changeset
        |> item_field_operations(steps, definition)
        |> Enum.reduce(result, &run(&1, top, &2))

      {:error, :gone} ->
        unreachable(changeset, definition, :gone, result)

      {:error, :too_deep} ->
        with {:ok, _definition} <- unreachable(changeset, definition, :too_deep, result),
             do: too_deep(item_type, result)

      {:error, :unreadable = reason} ->
        {:error,
         not_synced(
           "rewrote the #{inspect(changeset.data.name)} items of #{inspect(item_type.name)} in",
           reason
         )}
    end
  end

  defp item_field_operations(%{action_type: :destroy}, steps, definition),
    do: [{:item, steps, {:purge_field, definition.name, definition.item_setting}}]

  defp item_field_operations(%{action_type: :update} = changeset, steps, definition) do
    %{name: name, item_setting: setting?} = definition
    from = changeset.data.name

    rename =
      if from == name, do: [], else: [{:item, steps, {:rename_field, from, name, setting?}}]

    rename ++ conversion(changeset, {:item, steps, name, setting?}, definition)
  end

  defp item_field_operations(_changeset, _steps, _definition), do: []

  # `steps` end in the item type under its old name.
  # Already removed in the destroy's own transaction when `purge_items?` asked
  # for it (`purge_items/2`).
  defp item_type_operations(%{action_type: :destroy} = changeset, steps, _definition),
    do:
      if(purge_requested?(changeset),
        do: [{:item_links, steps}],
        else: [{:item, steps, :purge_type}]
      )

  defp item_type_operations(%{action_type: :update} = changeset, steps, definition) do
    if changeset.data.name == definition.name,
      do: [],
      else: [{:item, steps, {:rename_type, definition.name}}]
  end

  defp item_type_operations(_changeset, _steps, _definition), do: []

  # A conversion that cannot reach the values would leave them all under a type
  # they do not have. Any other operation goes ahead.
  defp unreachable(changeset, definition, reason, result) do
    case conversion(changeset, {:key, definition.name}, definition) do
      [] -> result
      [op] -> {:error, not_synced(op, reason)}
    end
  end

  # A chain deeper than `FieldDefinition.max_flexible_depth/0` is malformed:
  # no statement can address its items. A rename or a plain destroy is logged
  # and goes ahead, as before #3372, rather than leave a type nobody can
  # change. A destroy with `purge_items?` still refuses (`purge_items/2`): it
  # was asked to remove the items, and cannot.
  defp too_deep(definition, result) do
    Logger.warning(
      "custom_fields: the item path of #{inspect(definition.name)} is deeper than " <>
        "#{FieldDefinition.max_flexible_depth()} levels; its stored items were not rewritten"
    )

    result
  end

  # The parent a link or group sub-field's values live under: `:gone` when it
  # is not there (its destroy cascaded to this row and took the values with
  # it), a refusal when the read itself failed. This runs in the definition's
  # transaction, so a read that failed is not taken for "nothing to sync".
  defp parent(id, definition) do
    case KilnCMS.CMS.get_field_definition(id,
           actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
           tenant: definition.org_id
         ) do
      {:ok, %{} = parent} ->
        {:ok, parent}

      {:ok, nil} ->
        :gone

      {:error, error} ->
        if not_found?(error),
          do: :gone,
          else: {:error, not_synced("synced #{inspect(definition.name)} on", error)}
    end
  end

  defp not_found?(%{errors: errors}) when is_list(errors),
    do: errors != [] and Enum.all?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp not_found?(_error), do: false

  defp list_or_held?(definition), do: list?(definition) or FieldDefinition.held_list?(definition)

  defp list?(%{field_type: type, multiple: multiple}),
    do: multiple == true and type in KilnCMS.CMS.Changes.ClearMultiple.list_types()

  # An orphaned definition (#1770) governs no table: its content type is gone,
  # so there is no record of it left to purge, and nothing to warn about when
  # an admin clears it away. An operation after one that failed inside an
  # outer transaction would only fail again (Postgres refuses every statement
  # of an aborted transaction), so the failure is passed on as it is.
  defp run(_op, _definition, {:error, _reason} = failed), do: failed

  defp run(op, definition, result) do
    if KilnCMS.CMS.FieldDefinition.orphaned?(definition) do
      result
    else
      run_on_target(op, definition, result)
    end
  end

  defp run_on_target(op, definition, result) do
    case target(definition) do
      {:ok, table, filter, params} ->
        case rewrite_values(op, definition, {table, filter, params}) do
          :ok -> result
          {:error, reason} -> {:error, reason}
        end

      # As in `unreachable/4`.
      :error when elem(op, 0) == :convert ->
        {:error, not_synced(op, :unresolved)}

      :error ->
        Logger.warning(
          "custom_fields: could not resolve the table for field " <>
            "#{inspect(definition.name)}; its stored values are now out of step with the registry"
        )

        result
    end
  end

  # See "Working copies" in the moduledoc for what is atomic with what.
  #
  # Always inside the definition's transaction (an `after_action`), which may
  # itself be inside one a caller opened (`JoinGraduation.retire/2`, a
  # `FieldSync` import). A failure is returned as the action's error, so the
  # definition rolls back with its values: a nested `Repo.rollback/1` would
  # doom the outer transaction without saying why, and a failed statement has
  # aborted it anyway. A raise (a held value the re-base cannot read) is
  # turned into the same error here, so the fields admin can name it rather
  # than crash; the transaction rolls back either way.
  defp rewrite_values(op, definition, target) do
    case rewrite_held(op, definition, target, true) do
      :ok -> :ok
      # An answer to the caller, with nothing gone wrong to log.
      {:refused, error} -> {:error, error}
      {:error, error} -> {:error, not_synced(op, error)}
    end
  rescue
    error -> {:error, not_synced(op, error)}
  end

  # The refusal, logged as well: the fields admin shows the admin a flash,
  # and a lock timeout, a deadlock or a dropped connection must reach the
  # operator too, which an `:invalid` error does not on its own.
  defp not_synced(op, reason) when is_binary(op) do
    error = FieldValuesNotSynced.exception(operation: op, reason: reason)
    Logger.error("custom_fields: #{Exception.message(error)}")
    error
  end

  defp not_synced(op, reason), do: not_synced(describe(op), reason)

  @held "(working_fields -> 'custom_fields')"

  @doc false
  # The advisory lock's key, for the test that checks which syncs share one.
  @spec lock_key(String.t(), FieldDefinition.t()) :: String.t()
  def lock_key(table, definition),
    do: "kiln:field_sync:#{table}:#{definition.org_id}:#{definition.id}"

  @doc false
  # The second half of the field's lock, the one content writes share
  # (`KilnCMS.CMS.FieldValueLock`). A key of its own, so `lock_key/2` is held
  # only by syncs and two of them take turns whatever the saves are doing.
  @spec writers_key(String.t(), FieldDefinition.t()) :: String.t()
  def writers_key(table, definition), do: lock_key(table, definition) <> ":writers"

  # The live map and the held one in one statement, then the edges, then the
  # re-base of every copy the statement rewrote. Must run in a transaction.
  defp rewrite_held({:convert, place, from, to, limits} = op, definition, target, _links?) do
    {table, filter, params} = target

    with {:ok, resource} <- resolve_resource(definition),
         :ok <- lock(table, definition),
         :ok <- still_there(to, definition, place),
         {:ok, count} <- FieldRetype.Store.convert(from, to, place, target, resource, limits) do
      if count > 0, do: Logger.info("custom_fields: #{describe(op)} #{count} record(s)")
      op |> link_statements(table, filter, params) |> run_all()
    end
  end

  defp rewrite_held(op, definition, {table, filter, params}, links?) do
    statements = if links?, do: link_statements(op, table, filter, params), else: []

    with {:ok, resource} <- resolve_resource(definition),
         :ok <- lock(table, definition),
         {:ok, rows} <- rewrite_both(op, table, filter, params),
         :ok <- run_all(statements) do
      rebase(rows, resource, table)
    end
  end

  # A parent's name was read before the lock was granted, and a rename of it may
  # have held that lock. The values are then under another key, and looking
  # under the old one would find nothing to convert.
  defp still_there(to, %{id: top_id}, place) do
    case Place.locate(to) do
      {:ok, %{id: ^top_id}, ^place} ->
        :ok

      {:error, :unreadable} ->
        {:error, :unreadable}

      _moved ->
        {:refused,
         Ash.Error.Changes.StaleRecord.exception(resource: FieldDefinition, field: :field_type)}
    end
  end

  defp resolve_resource(definition) do
    case target_resource(definition) do
      {:ok, resource} -> {:ok, resource}
      :error -> {:error, :unresolved}
    end
  end

  # Two syncs of the same field take turns. `definition` is the governing
  # one (the field itself, or the top-level field its values live under, for
  # a sub-field, a link field or an item), keyed by id so a rename racing a
  # rename of the same field still meets it. Syncs of other fields rewrite
  # other keys and edges, lock rows in id order, and are not held up: a lock
  # per table would serialize every field sync of a type, and a transaction
  # lock lasts until the caller's outer transaction ends.
  #
  # With it goes the lock a content write shares while it stores a first value
  # for the field (#3875), so none does between this statement and the commit.
  @doc false
  @spec lock(String.t(), FieldDefinition.t()) :: :ok | {:error, term()}
  def lock(table, definition), do: lock_all([{table, definition}])

  @doc false
  # `lock/2` of several fields, in the order given.
  @spec lock_all([{String.t(), FieldDefinition.t()}]) :: :ok | {:error, term()}
  def lock_all(fields) do
    keys =
      Enum.flat_map(fields, fn {table, definition} ->
        [lock_key(table, definition), writers_key(table, definition)]
      end)

    case KilnCMS.Repo.query(
           "SELECT pg_advisory_xact_lock(hashtextextended(key, 0)) FROM unnest($1::text[]) AS key",
           [keys],
           KilnCMS.Repo.statement_options()
         ) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # `rewrite/2` over both maps of each row that carries what `op` changes in
  # either: the live column, and the held copy when there is one. Every SET
  # reads the row as it was, so the two copies are rewritten from the same
  # pre-image, and `c` locks exactly the rows rewritten (`FOR UPDATE`; under
  # READ COMMITTED a row a concurrent save changed is re-read and re-tested).
  # `lock_version` moves on each: a form read before this statement must not
  # write its pre-rewrite map back (see the moduledoc).
  #
  # Returns the pre- and post-images of the rows that hold a copy; the rest
  # come back as bare ids, counted for the log.
  #
  # `sobelow_skip`: the only interpolations are the table name, the fragments
  # `rewrite/2` builds and the `$n` placeholder tail. The table comes from the
  # resource's own `postgres do table` — a compile-time DSL setting, never a
  # request value — and the fragments and placeholders are SQL this module
  # generates. Every actual *value* (the field names, the org, the type id) is
  # a bound parameter, which is what Sobelow cannot see from a `Repo.query/2`
  # handed a variable.
  defp rewrite_both({:item_links, _steps}, _table, _filter, _params), do: {:ok, []}

  # sobelow_skip ["SQL.Query"]
  defp rewrite_both(op, table, filter, params) do
    {new_live, carries_live, bound} = rewrite(op, "custom_fields")
    {new_held, carries_held, ^bound} = rewrite(op, @held)
    holds = "working_fields ? 'custom_fields' AND #{carries_held}"

    sql = """
    WITH c AS (
      SELECT id AS c_id, custom_fields AS l0, #{@held} AS h0, working_base AS b0
        FROM #{table}
       WHERE (#{carries_live} OR (#{holds}))#{filter.(length(bound))}
       ORDER BY id
         FOR UPDATE
    ), u AS (
      UPDATE #{table} AS t
         SET custom_fields = CASE WHEN #{carries_live} THEN #{new_live} ELSE custom_fields END,
             working_fields =
               CASE WHEN #{holds}
                    THEN jsonb_set(working_fields, '{custom_fields}', #{new_held})
                    ELSE working_fields END,
             lock_version = lock_version + 1
        FROM c
       WHERE t.id = c.c_id
      RETURNING t.id, c.l0, c.h0, c.b0, t.custom_fields AS l1, t.working_fields -> 'custom_fields' AS h1
    )
    SELECT id, h0 IS NOT NULL,
           CASE WHEN h0 IS NOT NULL THEN l0 END, h0, CASE WHEN h0 IS NOT NULL THEN b0 END,
           CASE WHEN h0 IS NOT NULL THEN l1 END, h1
      FROM u
    """

    case KilnCMS.Repo.query(sql, bound ++ params, KilnCMS.Repo.statement_options()) do
      {:ok, %{num_rows: 0}} ->
        {:ok, []}

      {:ok, %{num_rows: count, rows: rows}} ->
        Logger.info("custom_fields: #{describe(op)} #{count} record(s)")
        {:ok, for([id, true | images] <- rows, do: [id | images])}

      {:error, error} ->
        {:error, error}
    end
  end

  # sobelow_skip ["SQL.Query"]
  defp run_all(statements) do
    Enum.reduce_while(statements, :ok, fn {sql, bound, what}, :ok ->
      case KilnCMS.Repo.query(sql, bound, KilnCMS.Repo.statement_options()) do
        {:ok, result} ->
          log_rows(result, what)
          {:cont, :ok}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp log_rows(%{num_rows: 0}, _what), do: :ok

  defp log_rows(%{num_rows: rows}, what),
    do: Logger.info("custom_fields: #{what} #{rows} record(s)")

  # Each rewritten copy's lost-update base follows the rewrite
  # (`WorkingCopy.rebase/5`), and a copy left equal to the live map stops
  # holding `custom_fields` at all — a copy holds only what differs. One
  # statement for all of them. Shared with `FieldRetype.Store`: each row is its
  # id, live map, held map and base before the rewrite, then both maps after it.
  @doc false
  @spec rebase([list()], module(), String.t()) :: :ok | {:error, term()}
  # sobelow_skip ["SQL.Query"]
  def rebase(rows, resource, table) do
    changes =
      for [id, l0, h0, b0, l1, h1] <- rows,
          change = rebased(resource, id, {l0, h0, b0}, {l1, h1}),
          change != nil,
          do: change

    if changes == [] do
      :ok
    else
      {ids, bases, drops} = unzip3(changes)

      """
      UPDATE #{table} AS t
         SET working_fields =
               CASE WHEN u.drop_held THEN t.working_fields - 'custom_fields'
                    ELSE t.working_fields END,
             working_base = u.new_base
        FROM unnest($1::uuid[], $2::jsonb[], $3::boolean[]) AS u(id, new_base, drop_held)
       WHERE t.id = u.id
      """
      |> KilnCMS.Repo.query([ids, bases, drops], KilnCMS.Repo.statement_options())
      |> case do
        {:ok, _result} -> :ok
        {:error, error} -> {:error, error}
      end
    end
  end

  defp rebased(resource, id, {l0, h0, base}, {l1, h1}) do
    rebased = WorkingCopy.rebase(resource, base, "custom_fields", {l0, h0}, {l1, h1})
    drop? = fingerprint(resource, l1) == fingerprint(resource, h1)
    rebased = if drop?, do: Map.delete(rebased, "custom_fields"), else: rebased

    if drop? or rebased != base, do: {id, rebased, drop?}
  end

  defp fingerprint(resource, stored) do
    WorkingCopy.fingerprint(
      resource,
      "custom_fields",
      WorkingCopy.cast(resource, :custom_fields, stored)
    )
  end

  defp unzip3(triples) do
    triples
    |> Enum.reduce({[], [], []}, fn {a, b, c}, {as, bs, cs} -> {[a | as], [b | bs], [c | cs]} end)
    |> then(fn {as, bs, cs} -> {Enum.reverse(as), Enum.reverse(bs), Enum.reverse(cs)} end)
  end

  defp describe({:purge, name}), do: "purged #{inspect(name)} from"
  defp describe({:rename, from, to}), do: "moved #{inspect(from)} to #{inspect(to)} on"
  defp describe({:reshape, name, :to_list}), do: "made #{inspect(name)} a list on"
  defp describe({:reshape, name, :to_single}), do: "made #{inspect(name)} a single item on"

  defp describe({:convert, place, from, to, _limits}),
    do: "converted #{inspect(Place.path(place))} from #{from.field_type} to #{to.field_type} on"

  defp describe({:purge_link, field, name}),
    do: "purged link value #{inspect(name)} of #{inspect(field)} from"

  defp describe({:rename_link, field, from, to}),
    do: "moved link value #{inspect(from)} of #{inspect(field)} to #{inspect(to)} on"

  defp describe({:purge_sub_field, field, name}),
    do: "purged sub-field #{inspect(name)} of #{inspect(field)} from"

  defp describe({:rename_sub_field, field, from, to}),
    do: "moved sub-field #{inspect(from)} of #{inspect(field)} to #{inspect(to)} on"

  defp describe({:item_links, steps}), do: "removed the item links of #{inspect(steps)} in"

  defp describe({:item, steps, op}),
    do: "rewrote the #{inspect(op_name(op))} items of #{inspect(steps)} in"

  # A value rewrite as SQL over the map expression `m` — the `custom_fields`
  # column, or a working copy's held map (`(working_fields -> 'custom_fields')`):
  # `{new, carries, params}`. `new` is the rewritten map, `carries` the
  # predicate saying `m` holds something `op` changes (`new` is only
  # evaluated where it does), and `params` are bound to `$1…$n`, so any
  # further parameters (the org/type filter) follow them. `m` may appear many
  # times and is only read.
  #
  # `$1` is the key being retired, `$2` the key it becomes (rename only).
  defp rewrite({:purge, name}, m), do: {"(#{m} - $1::text)", "#{m} ? $1::text", [name]}

  defp rewrite({:rename, from, to}, m) do
    {"((#{m} - $1::text) || jsonb_build_object($2::text, #{m} -> $1::text))", "#{m} ? $1::text",
     [from, to]}
  end

  # Single → list wraps each stored snapshot (or select term, phrase, number,
  # date, …) in a one-item list — lossless.
  # List → single keeps each list's first snapshot and clears an empty one;
  # the rest of a list has nowhere to go, which the fields admin says before
  # the admin saves. Only values already in the other shape are touched.
  defp rewrite({:reshape, name, :to_list}, m) do
    {"jsonb_set(#{m}, ARRAY[$1::text], jsonb_build_array(#{m} -> $1::text))",
     "jsonb_typeof(#{m} -> $1::text) IN ('object', 'string', 'number')", [name]}
  end

  defp rewrite({:reshape, name, :to_single}, m) do
    new = """
    CASE WHEN jsonb_array_length(#{m} -> $1::text) = 0
         THEN #{m} - $1::text
         ELSE jsonb_set(#{m}, ARRAY[$1::text], #{m} -> $1::text -> 0)
    END
    """

    {new, "jsonb_typeof(#{m} -> $1::text) = 'array'", [name]}
  end

  # A link field's key, removed from (or moved within) the `"link"` map of
  # every connection the parent field holds — one snapshot or a list of them.
  # `$1` is the parent field, `$2` the link key, `$3` its new name (rename).
  # Only maps where some connection carries the key are touched: the
  # jsonpath's lax mode looks into a list's items and a lone snapshot alike.
  defp rewrite({:purge_link, field, name}, m) do
    item = """
    CASE WHEN jsonb_typeof(e -> 'link') = 'object' AND (e -> 'link') ? $2::text
         THEN CASE WHEN ((e -> 'link') - $2::text) = '{}'::jsonb THEN e - 'link'
                   ELSE jsonb_set(e, '{link}', (e -> 'link') - $2::text) END
         ELSE e END
    """

    {each_connection(item, m), link_carries(m), [field, name]}
  end

  defp rewrite({:rename_link, field, from, to}, m) do
    item = """
    CASE WHEN jsonb_typeof(e -> 'link') = 'object' AND (e -> 'link') ? $2::text
         THEN jsonb_set(e, '{link}',
                        ((e -> 'link') - $2::text) || jsonb_build_object($3::text, (e -> 'link') -> $2::text))
         ELSE e END
    """

    {each_connection(item, m), link_carries(m), [field, from, to]}
  end

  # A group sub-field's key, removed from (or moved within) every row the
  # group holds — one object or a list of them. `$1` is the group, `$2` the
  # sub-field, `$3` its new name (rename). A purge that empties a row drops
  # it from a list, and drops the group's key when it held one object.
  defp rewrite({:purge_sub_field, field, name}, m) do
    new = """
    CASE jsonb_typeof(#{m} -> $1::text)
      WHEN 'array' THEN
        jsonb_set(#{m}, ARRAY[$1::text],
          (SELECT COALESCE(jsonb_agg(r ORDER BY ord), '[]'::jsonb)
             FROM (SELECT CASE WHEN jsonb_typeof(e) = 'object' THEN e - $2::text ELSE e END AS r, ord
                     FROM jsonb_array_elements(#{m} -> $1::text)
                          WITH ORDINALITY AS x(e, ord)) AS kept
            WHERE r <> '{}'::jsonb))
      WHEN 'object' THEN
        CASE WHEN ((#{m} -> $1::text) - $2::text) = '{}'::jsonb
             THEN #{m} - $1::text
             ELSE jsonb_set(#{m}, ARRAY[$1::text], (#{m} -> $1::text) - $2::text)
        END
      ELSE #{m}
    END
    """

    {new, sub_field_carries(m), [field, name]}
  end

  defp rewrite({:rename_sub_field, field, from, to}, m) do
    item = """
    CASE WHEN jsonb_typeof(e) = 'object' AND e ? $2::text
         THEN (e - $2::text) || jsonb_build_object($3::text, e -> $2::text)
         ELSE e END
    """

    {each_connection(item, m), sub_field_carries(m), [field, from, to]}
  end

  # An item tree's values (`KilnCMS.CMS.FlexiblePath`), qualified by every
  # step of the path.
  defp rewrite({:item, steps, op}, m), do: FlexiblePath.map_sql(steps, op, m)

  defp op_name(op) when is_atom(op), do: op
  defp op_name(op), do: elem(op, 0)

  # `item` rewrites one element `e` of the value under `$1` (a connection, a
  # group row); a list is rebuilt item by item, in its order.
  defp each_connection(item, m) do
    """
    jsonb_set(#{m}, ARRAY[$1::text],
      CASE jsonb_typeof(#{m} -> $1::text)
        WHEN 'array' THEN
          (SELECT COALESCE(jsonb_agg((#{item}) ORDER BY ord), '[]'::jsonb)
             FROM jsonb_array_elements(#{m} -> $1::text) WITH ORDINALITY AS x(e, ord))
        ELSE (SELECT (#{item}) FROM (SELECT #{m} -> $1::text AS e) AS one)
      END)
    """
  end

  defp link_carries(m) do
    "jsonb_path_exists(#{m} -> $1::text, 'lax $.link.keyvalue() ? (@.key == $k)', " <>
      "jsonb_build_object('k', $2::text))"
  end

  defp sub_field_carries(m) do
    "jsonb_path_exists(#{m} -> $1::text, 'lax $[*].keyvalue() ? (@.key == $k)', " <>
      "jsonb_build_object('k', $2::text))"
  end

  # The field's reference edges (#1594) follow its values: a purge deletes
  # them, a rename moves them to the new key. Scoped by the same table, org
  # and type as the value statement, through the edge's source. Edges of any
  # other field type match nothing (`kind = 'reference'`).
  #
  # An edge of a reference inside a group row or an item (#2282) is keyed by
  # its dotted definition path (`KilnCMS.CMS.ContentLinks.desired/2`:
  # `sections.hero.cta`), so a field's edges are the ones at its own name and
  # everything under `name.`: a purge or a rename of a group, a flexible field,
  # a sub-field or an item type acts on that whole prefix. Field names hold
  # no dot, so a prefix never matches a sibling (`sections` vs `sections2`);
  # `LIKE`'s own wildcards (`_` is common in names) are escaped.
  #
  # Each statement is `{sql, params, what}`; the only interpolations are the
  # table name and the `$n` tail, as in `rewrite_both/4`.
  defp link_statements({:purge, name}, table, filter, params) do
    [
      {
        """
        DELETE FROM content_links
         WHERE kind = 'reference' AND (field = $1::text OR field LIKE $2::text)
           AND source_id IN (SELECT id FROM #{table} WHERE TRUE#{filter.(2)})
        """,
        [name, under(name) | params],
        "deleted the #{inspect(name)} reference links of"
      }
    ]
  end

  defp link_statements({:rename, from, to}, table, filter, params) do
    [
      {
        """
        UPDATE content_links
           SET field = $2::text || substr(field, char_length($1::text) + 1)
         WHERE kind = 'reference' AND (field = $1::text OR field LIKE $3::text)
           AND source_id IN (SELECT id FROM #{table} WHERE TRUE#{filter.(3)})
        """,
        [from, to, under(from) | params],
        "moved the #{inspect(from)} reference links to #{inspect(to)} on"
      }
    ]
  end

  # A list → single narrowing keeps each record's first reference, so its
  # edge (position 0) stays and every later one goes with the value it
  # mirrored. Single → list keeps the one edge at position 0 as it is. A media
  # field has no reference edges, so this matches nothing for a gallery.
  defp link_statements({:reshape, name, :to_single}, table, filter, params) do
    [
      {
        """
        DELETE FROM content_links
         WHERE kind = 'reference' AND field = $1 AND position > 0
           AND source_id IN (SELECT id FROM #{table} WHERE TRUE#{filter.(1)})
        """,
        [name | params],
        "deleted the narrowed #{inspect(name)} reference links of"
      }
    ]
  end

  defp link_statements({:reshape, _name, :to_list}, _table, _filter, _params), do: []

  # No value of a reference outlives a change of its type, nor does its edge.
  defp link_statements({:convert, place, %{field_type: :reference}, _, _}, table, filter, params),
    do: link_statements({:purge, Place.path(place)}, table, filter, params)

  # `FieldRetype.Store` has converted a link field's, value by value.
  defp link_statements({:convert, _place, _from, _to, _limits}, _table, _filter, _params), do: []

  # An item tree's edges follow their values: the path of the sub-field or
  # item type the operation names, as `ContentLinks.desired/2` keys them.
  defp link_statements({:item, steps, op}, table, filter, params) do
    prefix = edge_path(steps)

    case op do
      {:rename_field, from, to, _setting?} ->
        link_statements(
          {:rename, prefix <> "." <> from, prefix <> "." <> to},
          table,
          filter,
          params
        )

      {:purge_field, name, _setting?} ->
        link_statements({:purge, prefix <> "." <> name}, table, filter, params)

      # `steps` end in the item type under its old name.
      {:rename_type, to} ->
        renamed = edge_path(Enum.drop(steps, -1) ++ [{elem(List.last(steps), 0), to}])
        link_statements({:rename, prefix, renamed}, table, filter, params)

      :purge_type ->
        link_statements({:purge, prefix}, table, filter, params)
    end
  end

  # An item type destroyed with `purge_items?` already lost its items in the
  # destroy's own transaction; its edges go here, with the rest of the sync.
  defp link_statements({:item_links, steps}, table, filter, params),
    do: link_statements({:purge, edge_path(steps)}, table, filter, params)

  # A group's sub-field edges are `group.sub`.
  defp link_statements({:purge_sub_field, field, name}, table, filter, params),
    do: link_statements({:purge, field <> "." <> name}, table, filter, params)

  defp link_statements({:rename_sub_field, field, from, to}, table, filter, params),
    do:
      link_statements({:rename, field <> "." <> from, field <> "." <> to}, table, filter, params)

  # A link field's copy on the parent field's edges (R3): the edge's
  # `metadata` is the connection's `"link"` map.
  defp link_statements({:purge_link, field, name}, table, filter, params) do
    [
      {
        """
        UPDATE content_links
           SET metadata = metadata - $2::text
         WHERE kind = 'reference' AND field = $1 AND metadata ? $2::text
           AND source_id IN (SELECT id FROM #{table} WHERE TRUE#{filter.(2)})
        """,
        [field, name | params],
        "purged link value #{inspect(name)} from the links of"
      }
    ]
  end

  defp link_statements({:rename_link, field, from, to}, table, filter, params) do
    [
      {
        """
        UPDATE content_links
           SET metadata = (metadata - $2::text) || jsonb_build_object($3::text, metadata -> $2::text)
         WHERE kind = 'reference' AND field = $1 AND metadata ? $2::text
           AND source_id IN (SELECT id FROM #{table} WHERE TRUE#{filter.(3)})
        """,
        [field, from, to | params],
        "moved link value #{inspect(from)} to #{inspect(to)} on the links of"
      }
    ]
  end

  # `{flexible field, item type}` steps as the dotted prefix of their edges.
  defp edge_path(steps),
    do: Enum.map_join(steps, ".", fn {field, type} -> field <> "." <> type end)

  # `LIKE` pattern for "everything under `path.`", wildcards in names escaped.
  defp under(path) do
    escaped = String.replace(path, ["\\", "%", "_"], &("\\" <> &1))
    escaped <> ".%"
  end

  @doc """
  The table holding the records `definition` governs, a function building the
  `WHERE` tail (` AND …`) whose placeholders start after the `n` parameters a
  statement bound first, and that tail's parameters — or `:error` when the
  owner no longer resolves. A dynamic type's fields all live on the shared
  `entries` table (D17), so that one narrows by type as well as by org.
  Shared with `KilnCMS.CMS.SelectTerms`, which reads the same rows.
  """
  @spec target(
          KilnCMS.CMS.FieldDefinition.t()
          | %{required(:type_definition_id) => Ecto.UUID.t(), required(:org_id) => Ecto.UUID.t()}
        ) ::
          {:ok, String.t(), (non_neg_integer() -> String.t()), list()} | :error
  def target(%{type_definition_id: id} = definition) when not is_nil(id) do
    {:ok, table(KilnCMS.CMS.Entry),
     fn n -> " AND org_id = $#{n + 1} AND type_definition_id = $#{n + 2}" end,
     [uuid(definition.org_id), uuid(id)]}
  end

  def target(definition) do
    case target_resource(definition) do
      {:ok, resource} ->
        {:ok, table(resource), fn n -> " AND org_id = $#{n + 1}" end, [uuid(definition.org_id)]}

      :error ->
        :error
    end
  end

  @doc """
  The resource whose table `target/1` names: `KilnCMS.CMS.Entry` for a
  dynamic type's field, the content type's own resource otherwise, `:error`
  when the owner no longer resolves.
  """
  @spec target_resource(KilnCMS.CMS.FieldDefinition.t()) :: {:ok, module()} | :error
  def target_resource(%{type_definition_id: id}) when not is_nil(id), do: {:ok, KilnCMS.CMS.Entry}

  def target_resource(%{content_type: type} = definition) when not is_nil(type) do
    case KilnCMS.CMS.ContentTypes.get(type, definition.org_id) do
      %{resource: resource} -> {:ok, resource}
      _other -> :error
    end
  end

  def target_resource(_definition), do: :error

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)

  defp uuid(value) when is_binary(value) do
    case Ecto.UUID.dump(value) do
      {:ok, dumped} -> dumped
      :error -> value
    end
  end

  defp uuid(value), do: value
end
