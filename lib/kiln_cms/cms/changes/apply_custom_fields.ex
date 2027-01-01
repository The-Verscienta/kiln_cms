defmodule KilnCMS.CMS.Changes.ApplyCustomFields do
  @moduledoc """
  Coerces and validates a content record's `custom_fields` map against the
  `FieldDefinition` registry for its content type (the admin-UI-defined schema).

  Runs on create and whenever `custom_fields` changes. For each defined field it
  coerces the supplied value (or the field's default) to the declared type,
  enforces `required`, and checks `:select` membership — then writes back a
  cleaned map of JSON-native values (dates as ISO-8601 strings) so the jsonb
  column round-trips cleanly. Types beyond the built-ins dispatch to their
  registered `Kiln.FieldType`'s `cast/2` (see `KilnCMS.CMS.FieldTypes`). Definitions are
  read as `KilnCMS.CMS.Bookkeeping.system/0` (registry metadata, not user data),
  failing closed; `:media`/`:reference` targets are resolved as the caller.

  ## Partial updates merge; the payload is not the whole record

  On **update**, the supplied map is merged over the record's existing
  `custom_fields` with three-way, per-key semantics:

    * a key **present with a value** is coerced and written;
    * a key **present but blank** is cleared (or reset to its default);
    * a key **absent** from the payload keeps its stored value untouched.

  So an API/MCP client can `PATCH` a single field without resending the rest —
  omitting a field no longer silently wipes it. On **create** there is nothing
  to merge over, so absent fields fall to their defaults as before.

  The form editor is unaffected: it renders an input for every definition and
  submits the complete map (blank for empties), so every key is "present" and
  clearing a field by emptying it still works exactly as before.

  ## A key with no definition is refused, not quietly dropped

  The cleaned map is folded out of the *definitions*, so a key no
  `FieldDefinition` declares cannot be stored. What it used to do was vanish
  into a **successful** write: prose an editor typed came back `200 OK` and was
  simply not there, with nothing on any surface — response, log, editor — that
  said a key had been discarded.

  So a supplied key the registry does not know is now an **error** naming the
  key and listing the fields the type does define. Two shapes stay accepted,
  because neither is a value being lost: re-sending an undefined key with
  **exactly its stored value** (a client that reads a record, edits one field
  and writes the whole map back — its payload carries whatever the record
  already carries), and sending it **blank**, which asks for it to go.

  Machinery that copies a stored map wholesale — a version restore, a
  duplicate or translation, a content import — passes
  `context: %{custom_fields: :drop}`. Its payload is a whole map from
  *somewhere else*, which may legitimately hold keys this site never declared,
  and failing the copy over one would be a worse answer than dropping it. Those
  writes drop as before, but say so in the log rather than in silence.

  ## Nothing else should be left holding one

  Dropping is fold-shaped, not payload-shaped — and note what that does *not*
  mean. Since #329 a partial payload merges per key, so a **defined** key the
  caller left out is re-read from the record and written straight back; nothing
  about a one-field write endangers the other fields. The fold is over the
  *definitions*, so the only keys with nowhere to be re-read from are the ones
  the registry no longer declares.

  Which is enough to lose prose on an edit that had nothing to do with it. Any
  write touching `custom_fields` takes the stale keys with it, whether or not it
  mentions them — and on a type with a computed field, so does the refresh pass
  on a write that never mentions `custom_fields` at all. That lands hours or
  months after the definition it belonged to was deleted, on whoever happens to
  save next.

  Preserving those keys instead is not open to us — `custom_fields` is
  `public? true`, and #710 settled that deleting a definition must stop
  publishing its values, not leave them readable forever under a key nothing
  governs.

  What is fixed is the *window*: `KilnCMS.CMS.Changes.SyncFieldValues` keeps
  the stored keys in step with the registry, so destroying a `FieldDefinition`
  scrubs its key in the same transaction (and renaming one *moves* the values, since
  a rename never asked for anything to be lost). The loss happens where an
  admin asked for it, instead of lying in wait for whoever next edits a title.
  A key that survives that — a row written by an older release — is dropped by
  the next write as it always was, now with a warning naming it, so the scrub
  is at least visible once.

  ## A new draft from the editor may start blank

  The content editor creates a document's row from a scaffold title and slug
  before the writer has seen a single field
  (`KilnCMSWeb.ContentEditor.NewDraft.create/4`), so it passes
  `context: %{custom_fields_required: :defer}` and that one create leaves a
  blank required field blank. Every later save sends the whole map, so the
  writer is asked for the value on the first save, and the editor saves the
  form before Publish or Submit for review. The flag is ignored on anything but
  a create.

  ## Link fields: data on each connection

  A `:reference` definition may declare link fields (`FieldDefinition`
  rows with `link_of_id`, R3) — "Quantity" and "Role" on each ingredient a
  recipe connects. Their values ride on the snapshot as an added `"link"`
  map, `%{"id", "type", "slug", "title", "link" => %{"quantity" => 2}}`,
  and are coerced exactly as a top-level field is: the same types, the same
  `required`, `default` and `:select` rules. A snapshot whose connection
  carries no link value has no `"link"` key, so a field without link fields
  stores what it always did.

  An input item names its link values under `"link"`. Each link field merges
  the way a top-level key does, per connection: a supplied value is coerced,
  one the item leaves out keeps what the same connection stored before, and
  a connection new to the field falls to the defaults. A link key no link
  field declares is refused (or dropped, in `:drop` mode), as an undefined
  top-level key is.

  `KilnCMS.CMS.ContentLinks` copies each connection's `"link"` map onto its
  edge's `metadata` in the same transaction.

  ## Groups: an object, or a list of them

  A `:group` definition holds structured rows whose keys are its sub-fields
  (`FieldDefinition` rows with `group_of_id`) — `dosages` as a list of
  `%{"amount" => 2, "unit" => "g"}`. A group that is not `multiple` holds one
  object; a `multiple` one holds a list (repeating rows), bounded by
  `min_items`/`max_items` like a gallery. Each key is coerced by the
  sub-field's own rules — the same types, `required`, `default` and
  `:select` checks a top-level field gets — and a key no sub-field declares
  is refused (dropped, in `:drop` mode). A row whose values are all blank is
  no row at all, the way an emptied gallery slot is no image.

  There is no per-row merge: rows carry no identity to match an earlier row
  by, so a write that names the group sends all of it. Leaving the group's
  key out keeps it, as with any field.

  A sub-field may be a `Kiln.FieldType` (`FieldDefinition.row_field_types/0`),
  whose own `cast/2` takes the value as it does for a top-level field: a
  composite one (an address, a plugin's opening hours) is an object inside the
  row, and one whose parts are all blank is no value.

  Every problem names its path — `Unit (dosages[2].unit) must be one of the
  allowed options`, rows counted from 0 as the stored list indexes them — and
  a write reports every bad key at once rather than the first.

  A group's `default` is not used: a one-line string is not an object.

  ## Computed fields are outside all of that

  A `:computed` definition (#429) has no editor-supplied value at all. Those
  fields resolve in a second pass, after the editable ones, from the document
  and the values just coerced — and the payload is never consulted, so posting
  a value under a computed field's key can't overwrite it.

  ## A field type this release does not know

  A definition whose `field_type` this release does not register (#2605: a
  newer release's type after a rollback, a removed plugin's) is left out of
  every ordinary read (`KilnCMS.CMS.Preparations.RegisteredFieldTypes`), so
  the editor never shows it and freshly computed delivery leaves it out
  (the content API's raw `custom_fields` still returns a non-private value).
  Its values are still what a record holds, and erasing them on the next title edit would be
  the very loss described above. So this change reads the definitions with
  those rows included and **holds** their values: a held key counts as
  declared, is never coerced, checked or seen by a formula, and is written
  back as stored. Under `:strict`, a supplied value must equal the stored one
  (a whole-map round-trip); under `:drop`, a supplied value is carried
  verbatim. `definitions/3` still answers the registered definitions only.

  A **sub-field** of such a type is held inside its row or item
  (`KilnCMS.CMS.HeldSubFields`): kept while the row that holds it is kept, and
  a write that would lose it is refused.

  ## A list its type no longer takes

  A **held list** (`FieldDefinition.held_list?/1`, #2680) is a `multiple`
  field whose type can no longer hold a list: a plugin type whose
  `c:Kiln.FieldType.multiple?/0` stopped answering `true`. Its stored lists
  are held exactly as an unknown type's values are — kept, never coerced,
  out of the formulas', the conditions' and `required`'s sight — and a write
  that changes one is refused with a message saying how to get out (an admin
  saves the field as a single value, or deletes it). Unlike an unknown type's,
  the definition stays in `stashed_definitions/1`, so the search text still
  indexes the list.
  """
  use Ash.Resource.Change
  use Gettext, backend: KilnCMSWeb.Gettext

  require Ash.Query
  require Logger

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.Changes.LeaveOldTypeFields
  alias KilnCMS.CMS.Checks.LinkEndsReadable
  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.DynamicDefaults
  alias KilnCMS.CMS.FieldConstraints
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldValue
  alias KilnCMS.CMS.FieldValueLock
  alias KilnCMS.CMS.HeldSubFields
  alias KilnCMS.CMS.HiddenReferences
  alias KilnCMS.CMS.PrivateFields
  alias KilnCMS.CMS.ReferenceSelection
  alias KilnCMS.CMS.ReferenceSnapshots
  alias KilnCMS.CMS.RestoredValues
  alias KilnCMS.CMS.ScalarLists
  alias KilnCMS.CMS.UniqueValues
  alias KilnCMS.CMS.WorkingCopy

  # How many items one flexible field (#2282) holds when its definition sets no
  # `max_items`: a value is one JSONB tree that every write re-coerces. Set
  # `config :kiln_cms, :flexible, max_items: n` to change it (compile time).
  @flexible_max_items Application.compile_env(:kiln_cms, [:flexible, :max_items], 100)
  @item_meta ["_id", "_type", "_settings"]

  @scalar_list_types ScalarLists.types()
  @typed_list_types ScalarLists.typed()

  @impl true
  def change(changeset, opts, context) do
    # One date for every formula this write evaluates, and for the fire it
    # enqueues (`Computed.Context`, "Pinning today").
    changeset = KilnCMS.CMS.Computed.Context.pin_today(changeset)

    cond do
      opts[:resnapshot] == :media ->
        resnapshot_media(changeset, context)

      opts[:convert] == true ->
        convert(changeset, context)

      changeset.action_type == :create or
          Ash.Changeset.changing_attribute?(changeset, :custom_fields) ->
        changeset
        |> apply_definitions(merge_base(changeset), mode(changeset), context)
        |> LeaveOldTypeFields.settle()

      # An update that never mentions `custom_fields` still has to refresh
      # computed fields: their inputs are the *document* — a retitled page
      # changes `{{ slugify(title) }}`, a reworded one changes reading time.
      true ->
        changeset
        |> refresh_computed()
        |> LeaveOldTypeFields.settle()
        |> unique_after_move(context)
    end
  end

  # Bulk writes run `change/3` per record, as before; the batch hook exists so
  # a batch's unique-value locks are taken together and in order (#2276).
  @impl true
  def batch_change(changesets, opts, context),
    do: Enum.map(changesets, &change(&1, opts, context))

  @impl true
  # The field's lock first: "The lock order" in `KilnCMS.CMS.FieldValueLock`.
  def before_batch(changesets, _opts, _context),
    do: changesets |> FieldValueLock.ahead() |> UniqueValues.lock_batch()

  # A locale or type change moves the record into another uniqueness scope
  # (#2276) even when `custom_fields` is untouched.
  defp unique_after_move(changeset, context) do
    if Ash.Changeset.changing_attribute?(changeset, :locale) or
         Ash.Changeset.changing_attribute?(changeset, :type_definition_id),
       do:
         UniqueValues.register(changeset, stashed_definitions(changeset) || [],
           blind?: below_editor?(changeset, context, nil)
         ),
       else: changeset
  end

  # `:resnapshot_media` (`mix kiln.media.resnapshot`): re-resolve every stored
  # `:media` snapshot through the same coercion an editor's save runs, as if
  # the caller had re-sent exactly those values. Every other key is absent from
  # the "payload", so it merges through untouched — the editable pass never
  # re-resolves a `:reference`, and never re-checks a value nobody sent.
  #
  # A `:group` or `:flexible` field holding a `:media` sub-field anywhere in
  # its tree (#2282) is walked by `keep_media/4` instead: only the media
  # snapshots inside it are re-taken. Everything else in the value (every
  # `:reference` sub-value, an item of a type the field no longer has, a key no
  # sub-field declares, a required sub-field added since) is kept as stored.
  # This pass runs as the `:media` system actor, which has no content READ, and
  # a stale record must not block a snapshot refresh.
  defp resnapshot_media(changeset, context) do
    existing = merge_base(changeset)

    defs =
      Enum.filter(definitions_for(changeset), &(media_bearing?(&1) and has_value?(existing, &1)))

    supplied =
      for %{field_type: :media, name: name} <- defs, into: %{}, do: {name, existing[name]}

    changeset = apply_definitions(changeset, existing, :strict, context, supplied, :keep)
    read_opts = context |> Ash.Context.to_opts() |> Keyword.put(:tenant, changeset.to_tenant)

    Enum.reduce(defs, changeset, fn
      %{field_type: type} = def, changeset when type in [:group, :flexible] ->
        {value, problems} = keep_media(def, existing[def.name], def.name, read_opts)
        cleaned = Ash.Changeset.get_attribute(changeset, :custom_fields)

        changeset
        |> Ash.Changeset.force_change_attribute(:custom_fields, Map.put(cleaned, def.name, value))
        |> then(fn cs -> Enum.reduce(problems, cs, &add_path_error(&2, def, &1)) end)

      _media, changeset ->
        changeset
    end)
  end

  defp has_value?(existing, %{name: name}), do: Map.has_key?(existing, name)

  defp add_path_error(changeset, def, problem),
    do: Ash.Changeset.add_error(changeset, path_error(def, problem))

  # Returns `{value, problems}`: the stored value with each media snapshot
  # re-resolved, and a problem (`{path, label, message}`) for one whose media is
  # gone. The value keeps its shape wherever it is not what the definition
  # says (a row that is not an object, an item with an unknown `_type`).
  defp keep_media(%{field_type: :group} = def, value, path, read_opts) do
    subs = FieldDefinition.group_fields(def)

    case value do
      rows when is_list(rows) ->
        map_with_problems(rows, path, fn row, row_path ->
          keep_row(subs, row, row_path, read_opts)
        end)

      row ->
        keep_row(subs, row, path, read_opts)
    end
  end

  defp keep_media(%{field_type: :flexible} = def, items, path, read_opts) when is_list(items) do
    types = FieldDefinition.item_types(def)

    map_with_problems(items, path, fn
      %{"_type" => name} = item, item_path ->
        case Enum.find(types, &(&1.name == name)) do
          nil -> {item, []}
          type -> keep_item(type, item, item_path, read_opts)
        end

      item, _item_path ->
        {item, []}
    end)
  end

  defp keep_media(_def, value, _path, _read_opts), do: {value, []}

  defp map_with_problems(list, path, fun) do
    {kept, problems} =
      list
      |> Enum.with_index()
      |> Enum.map(fn {element, index} -> fun.(element, "#{path}[#{index}]") end)
      |> Enum.unzip()

    {kept, Enum.concat(problems)}
  end

  defp keep_item(type, item, path, read_opts) do
    {content, settings} =
      Enum.split_with(FieldDefinition.group_fields(type), &(not &1.item_setting))

    {item, problems} = keep_row(content, item, path, read_opts)

    case item do
      %{"_settings" => %{} = held} = item ->
        {held, more} = keep_row(settings, held, path <> "._settings", read_opts)
        {%{item | "_settings" => held}, problems ++ more}

      item ->
        {item, problems}
    end
  end

  defp keep_row(subs, %{} = row, path, read_opts) when not is_struct(row) do
    Enum.reduce(subs, {row, []}, fn sub, {row, problems} ->
      case Map.fetch(row, sub.name) do
        {:ok, value} ->
          {value, more} = keep_sub(sub, value, "#{path}.#{sub.name}", read_opts)
          {Map.put(row, sub.name, value), problems ++ more}

        :error ->
          {row, problems}
      end
    end)
  end

  defp keep_row(_subs, row, _path, _read_opts), do: {row, []}

  defp keep_sub(%{field_type: :media} = sub, %{} = value, path, read_opts)
       when not is_struct(value) do
    case resolve(Map.put(sub, :multiple, false), value, read_opts) do
      {:ok, snapshot} -> {snapshot, []}
      {:error, message} -> {value, [{path, sub.label, message}]}
      _other -> {value, []}
    end
  end

  defp keep_sub(%{field_type: type} = sub, value, path, read_opts)
       when type in [:group, :flexible],
       do: keep_media(sub, value, path, read_opts)

  defp keep_sub(_sub, value, _path, _read_opts), do: {value, []}

  @doc """
  Whether a top-level definition holds `:media` values: a `:media` field, or a
  `:group` / `:flexible` field with a `:media` sub-field anywhere in its tree.
  `KilnCMS.Media.Resnapshot` asks it to find the fields it visits.
  """
  @spec media_bearing?(map()) :: boolean()
  def media_bearing?(%{field_type: :media}), do: true

  def media_bearing?(%{field_type: :group} = definition),
    do: definition |> loaded_group_fields() |> Enum.any?(&media_bearing?/1)

  def media_bearing?(%{field_type: :flexible} = definition) do
    definition
    |> FieldDefinition.item_types()
    |> Enum.flat_map(&loaded_group_fields/1)
    |> Enum.any?(&media_bearing?/1)
  end

  def media_bearing?(_definition), do: false

  defp loaded_group_fields(%{group_fields: fields}) when is_list(fields), do: fields
  defp loaded_group_fields(_definition), do: []

  # `:convert_custom_field` (`mix kiln.fields.convert`): the rows parsed out of
  # the source field ride in the changeset context as `convert_custom_field:
  # %{name: group, live: rows}`, and are coerced as if the caller had sent
  # exactly that key — every other key merges through as stored.
  #
  # A live record's pending working copy may hold its own `custom_fields` map
  # (`KilnCMS.CMS.WorkingCopy`), saved before the group existed. Publishing the
  # copy replaces the live map with it, so the copy gets its own rows too
  # (`held:`, parsed from the copy's source value) — see `convert_held/4`.
  defp convert(changeset, context) do
    case changeset.context do
      %{convert_custom_field: %{name: _, live: _} = conversion} ->
        convert(changeset, conversion, context)

      _none ->
        Ash.Changeset.add_error(changeset, "no conversion in the changeset context")
    end
  end

  defp convert(changeset, %{name: name, live: live} = conversion, context) do
    changeset =
      apply_definitions(changeset, merge_base(changeset), :strict, context, %{name => live})

    case Map.fetch(conversion, :held) do
      {:ok, held} -> convert_held(changeset, name, held, context)
      :error -> changeset
    end
  end

  # The copy's `custom_fields` gets the group coerced from `rows` exactly as
  # the live map does. Its lost-update base (`working_base`) moves with it, so
  # the conversion is never what makes "Publish changes" report a conflict:
  # a base that matched the held map now matches the converted held map, one
  # that matched the live map now matches the converted live map, and any
  # other base (a conflict already) is left alone.
  defp convert_held(changeset, name, rows, context) do
    fields = WorkingCopy.held_fields(changeset.data)
    held = stringify_keys(fields["custom_fields"] || %{})
    def = Enum.find(definitions_for(changeset), &(&1.name == name))
    read_opts = context |> Ash.Context.to_opts() |> Keyword.put(:tenant, changeset.to_tenant)

    env = %{
      read_opts: read_opts,
      refs: :resolve,
      held_subs: HeldSubFields.find([def], [held, %{name => rows}], changeset.to_tenant)
    }

    case accumulate(def, %{name => rows}, held, {env, :strict, true}, {%{}, []}) do
      {cleaned, []} ->
        converted =
          case Map.fetch(cleaned, name) do
            {:ok, value} -> Map.put(held, name, value)
            :error -> Map.delete(held, name)
          end

        changeset
        |> Ash.Changeset.force_change_attribute(
          :working_fields,
          Map.put(fields, "custom_fields", converted)
        )
        |> Ash.Changeset.force_change_attribute(
          :working_base,
          rebase(changeset, held, converted)
        )

      {_cleaned, errors} ->
        Enum.reduce(errors, changeset, fn error, acc ->
          Ash.Changeset.add_error(acc, %{error | message: working_copy_message(error.message)})
        end)
    end
  end

  @doc """
  `message` marked as a problem with a published record's held working copy:
  `(working copy) Scores (scores) must be …`, translated (#3324). Every writer
  of the mark goes through here, so `strip_working_copy/1` can take it off
  again in whatever locale it was written.
  """
  @spec working_copy_message(String.t()) :: String.t()
  def working_copy_message(message),
    do: dgettext("errors", "(working copy) %{message}", message: message)

  @doc """
  `text` without the mark `working_copy_message/1` puts on it, for a surface
  that already shows the working copy (the inline reference editor). Matches
  the mark in the current locale, and the untranslated one.
  """
  @spec strip_working_copy(String.t()) :: String.t()
  def strip_working_copy(text) do
    sentinel = <<0>>

    [before, after_] =
      case String.split(working_copy_message(sentinel), sentinel, parts: 2) do
        [before, after_] -> [before, after_]
        [_none] -> ["(working copy) ", ""]
      end

    stripped = strip_mark(text, before, after_)
    if stripped == text, do: strip_mark(text, "(working copy) ", ""), else: stripped
  end

  defp strip_mark(text, before, after_) do
    if String.starts_with?(text, before) and String.ends_with?(text, after_) do
      text
      |> String.replace_prefix(before, "")
      |> String.replace_suffix(after_, "")
    else
      text
    end
  end

  defp rebase(changeset, held, converted) do
    record = changeset.data
    base = WorkingCopy.base_fingerprints(record)
    fingerprint = &WorkingCopy.fingerprint(changeset.resource, "custom_fields", &1)
    recorded = base["custom_fields"]

    cond do
      recorded == nil ->
        base

      recorded == fingerprint.(held) ->
        Map.put(base, "custom_fields", fingerprint.(converted))

      recorded == fingerprint.(stringify_keys(record.custom_fields || %{})) ->
        live = Ash.Changeset.get_attribute(changeset, :custom_fields)
        Map.put(base, "custom_fields", fingerprint.(live))

      true ->
        base
    end
  end

  @doc """
  Run the registry pass over a `custom_fields` map a restore just force-changed
  onto the changeset (#710).

  A version restore folds the stored map in raw, in a `before_action`, so it
  never passes through `change/3` — leaving `:select` values outside a
  since-narrowed option list unchecked, `:media`/`:reference` ids unresolved
  (a trashed id sails past `featured_image_id`'s dangling-reference check),
  computed fields showing the pre-restore document's value, and keys for
  deleted definitions publicly readable again.

  It runs against an EMPTY base, not the record's current map: a restore is a
  wholesale replacement (the compare view reports a key added since the target
  as *added*), so a key absent from the restored map falls to its default — the
  record lands in a shape an ordinary save could also produce.

  It restores in `:drop` mode: a snapshot predates whatever definition was
  deleted since, and a restore must not fail over a key that was perfectly
  valid when it was written — nor reinstate one, which is the whole point of
  #710.

  ## Values a field can no longer hold

  By default one refuses the write: publishing a working copy must not put a
  document live without a value its editor sees. `refusals: :leave_out`, for a
  version restore alone (#3995), brings back what it can instead
  (`KilnCMS.CMS.RestoredValues`) and says what it could not: `left_out/1`. A
  `required` field is then left blank rather than given its default.
  """
  @spec apply_restored(Ash.Changeset.t(), Ash.Resource.Change.Context.t(), keyword()) ::
          Ash.Changeset.t()
  def apply_restored(changeset, context, opts \\ []) do
    # A restored or promoted map was valid when it was written; a constraint
    # tightened since (#2276) is for the next edit, not a reason to fail this.
    changeset
    |> Ash.Changeset.set_context(%{
      custom_fields_constraints: :skip,
      kiln_leave_out_refused?: opts[:refusals] == :leave_out
    })
    |> apply_definitions(%{}, :drop, context)
  end

  @doc "What `apply_restored/3` left out with `refusals: :leave_out`, sorted by field."
  @spec left_out(Ash.Changeset.t()) :: [RestoredValues.entry()]
  def left_out(changeset), do: changeset.context[:kiln_left_out] || []

  # How this write treats a supplied `custom_fields` key no `FieldDefinition`
  # declares: `:strict` (the default) refuses it; `:drop` discards it with a
  # warning. Machinery that copies a stored map wholesale opts in via
  # `context: %{custom_fields: :drop}` — see the module doc.
  #
  # `:import` is `:drop` for everything but an item whose `_type` the field does
  # not declare (#2282): a JSON import fails that row with the item's path,
  # where a restore or a copy drops the item (its type may simply be gone).
  defp mode(changeset) do
    case changeset.context do
      %{custom_fields: :drop, custom_fields_items: :strict} -> :import
      %{custom_fields: :drop} -> :drop
      _other -> :strict
    end
  end

  # The base to merge the payload over. On create there is no record yet, so
  # absent fields fall to their defaults (empty base). On update we carry the
  # stored values forward, so a field the caller didn't mention is preserved
  # rather than dropped by the full-map rewrite. A restore passes `%{}` directly
  # (see `apply_restored/2`).
  defp merge_base(%{action_type: :create}), do: %{}
  defp merge_base(changeset), do: stringify_keys(changeset.data.custom_fields || %{})

  # `refs` is `:resolve` for every write but the media re-snapshot (`:keep`,
  # see `resnapshot_media/2`), which re-judges no constraint.
  defp apply_definitions(changeset, existing, mode, context, supplied \\ nil, refs \\ :resolve) do
    {all_defs, held} = scope_for(changeset)
    # A held list (#2680) is held beside the unknown types, but stays declared.
    {stale, defs} = Enum.split_with(all_defs, &FieldDefinition.held_list?/1)

    # A content import carries ANOTHER site's map (`custom_fields_held:
    # :drop`): a value under a held name was written by that site's field,
    # which may share only the name with this one. Not carried — dropped with
    # a warning like any key this site does not declare.
    held = if changeset.context[:custom_fields_held] == :drop, do: [], else: held ++ stale

    # The writing org (epic #336). `:media`/`:reference` fields resolve a snapshot
    # by id under this tenant, so a value pointing at another site's media/content
    # simply won't resolve (nil under `global?: true` → a validation error rather
    # than a cross-org leak). Tenant-less writes (default org) resolve as before.
    #
    # And as the CALLER (#1659): the snapshot copies the target's title, slug,
    # url and alt text into this record, so resolving it under a bypass let an
    # editor who may not read a draft learn its title by referencing its id. A
    # target the caller cannot read resolves like a missing one — a validation
    # error, never a write.
    read_opts = context |> Ash.Context.to_opts() |> Keyword.put(:tenant, changeset.to_tenant)

    # Value constraints (#2276) are skipped for machinery that carries values
    # the record already holds (a restore, a copy): `custom_fields_constraints:
    # :skip` in the changeset context.
    check? = changeset.context[:custom_fields_constraints] != :skip and refs == :resolve
    # `required_when` (#2277) binds an ordinary write only: a restore, a copy
    # and the media/convert passes (which hand their own `supplied`) skip it.
    required_when? = mode == :strict and is_nil(supplied)

    # What a writer below editor cannot see they cannot write: `unseen/3`.
    blind? = below_editor?(changeset, context, supplied)

    supplied =
      supplied ||
        stringify_keys(Ash.Changeset.get_attribute(changeset, :custom_fields) || %{})

    {supplied, unseen} = unseen(supplied, all_defs ++ held, blind? && mode)
    {supplied, unmatched} = carry_unseen(supplied, existing, defs, blind?, read_opts)

    # Computed fields (#429) are resolved in a second pass, after the editable
    # ones: their formulas reference sibling values, so they must see the
    # already-coerced results rather than raw params — and each other's, in
    # dependency order.
    {computed, editable} = Enum.split_with(defs, &(&1.field_type == :computed))

    # A duplicate (#2276) starts a new record, which must not claim the
    # source's unique values: they are left blank, and `required` does not
    # ask for them (the draft needs a value before it can be published).
    editable =
      if changeset.context[:custom_fields_unique] == :blank,
        do: Enum.reject(editable, &UniqueValues.unique_def?/1),
        else: editable

    # Dynamic defaults (#2286) settle first: on an ordinary create each stands
    # in for its field's `default`; on any other write none does.
    {editable, defaulted} =
      DynamicDefaults.settle(editable, %{
        create?:
          changeset.action_type == :create and
            changeset.context[:custom_fields_constraints] != :skip,
        today: DynamicDefaults.today(changeset),
        actor: context.actor,
        tenant: changeset.to_tenant,
        supplied: supplied
      })

    # Conditional rules (#2277) read the merged view; they only adjust `required`.
    editable =
      editable
      |> Conditions.apply_to(Map.merge(existing, supplied), required_when: required_when?)
      |> defer_required(changeset)
      |> defer_private(blind?)

    # The same for a held sub-field's values inside a row or an item, and
    # another site's are not carried either.
    env = %{
      read_opts: read_opts,
      refs: refs,
      held_subs: held_sub_fields(changeset, editable, [existing, supplied])
    }

    {changeset, cleaned, errors} =
      settle_editable(changeset, editable, supplied, blind?, env, fn def, acc ->
        accumulate(def, supplied, existing, {env, mode, check?}, acc)
      end)

    {cleaned, errors} =
      apply_computed(computed, changeset, cleaned, errors, PrivateFields.names(defs))

    # After the formulas, so none of them reads a held value (#2605).
    {cleaned, errors} = hold(held, changeset, supplied, mode, {cleaned, errors})

    # `defs ++ held`, not `all_defs`: under an import's `:drop` a held list is
    # in neither, so its value is dropped WITH the warning `note_dropped/2` logs.
    {refused, dropped} = undefined(defs ++ held, supplied, existing, mode)
    errors = Enum.map(refused, &undefined_error(&1, all_defs)) ++ unseen ++ unmatched ++ errors

    changeset
    |> Ash.Changeset.force_change_attribute(:custom_fields, cleaned)
    |> stash(all_defs)
    |> stash_held(held -- stale)
    |> stash_written(all_defs ++ held)
    |> stash_supplied(supplied)
    |> stash_defaulted(defaulted)
    |> note_dropped(dropped)
    |> then(fn cs -> Enum.reduce(errors, cs, &Ash.Changeset.add_error(&2, &1)) end)
    |> register_unique(defs, blind?)
  end

  defp held_sub_fields(changeset, definitions, values) do
    if changeset.context[:custom_fields_held] == :drop,
      do: %{},
      else: HeldSubFields.find(definitions, values, changeset.to_tenant)
  end

  # The editable values: a restore keeps what it can, any other write is refused.
  defp settle_editable(changeset, editable, supplied, blind?, env, accumulate) do
    if leave_out_refused?(changeset) do
      bring_back(changeset, editable, supplied, env, blind?)
    else
      {cleaned, errors} = Enum.reduce(editable, {%{}, []}, accumulate)
      {changeset, cleaned, errors}
    end
  end

  defp leave_out_refused?(changeset),
    do: changeset.context[:kiln_leave_out_refused?] == true

  # `bring_back/5` has settled them already, before the formulas ran.
  defp register_unique(changeset, defs, blind?) do
    if leave_out_refused?(changeset),
      do: changeset,
      else: UniqueValues.register(changeset, defs, blind?: blind?)
  end

  # A version restore's editable values (`RestoredValues`): what the fields can
  # hold, less what another record has claimed since. The formulas run after
  # this, so none of them derives a value from one that was left out.
  defp bring_back(changeset, editable, supplied, env, blind?) do
    env = %{
      blank?: &blank_for?/2,
      attempt: &attempt(&1, &2, env.read_opts),
      read_opts: env.read_opts,
      held_subs: env.held_subs
    }

    {cleaned, left} =
      Enum.reduce(editable, {%{}, []}, fn def, {cleaned, left} ->
        {value, problems} = RestoredValues.bring_back(def, supplied[def.name], env)
        left = List.wrap(RestoredValues.entry(def, problems)) ++ left

        case value do
          {:ok, value} -> {Map.put(cleaned, def.name, value), left}
          :none -> {cleaned, left}
        end
      end)

    case UniqueValues.taken(changeset, editable, cleaned, blind?: blind?) do
      {:ok, taken} ->
        entries =
          for def <- editable, def.name in taken, do: RestoredValues.entry(def, [{nil, :taken}])

        left = Enum.reject(left, &(&1.field in taken)) ++ entries
        left = Enum.sort_by(left, & &1.field)

        {Ash.Changeset.set_context(changeset, %{kiln_left_out: left}), Map.drop(cleaned, taken),
         []}

      {:error, error} ->
        {changeset, cleaned, [error]}
    end
  end

  # One value as a write that skips the constraints coerces it.
  defp attempt(def, raw, read_opts) do
    env = %{read_opts: read_opts, refs: :resolve, stored: nil, held_subs: %{}}

    def
    |> resolve_field(raw, env, {:drop, :skip})
    |> with_links(def, raw, nil, {read_opts, :drop, false})
  end

  # The editor's scaffold create (`KilnCMSWeb.ContentEditor.NewDraft`) writes a
  # row before the writer has seen a single field, so it cannot satisfy
  # `required` — and refusing it left a type with a required, default-less
  # field impossible to start from the editor at all. It passes
  # `custom_fields_required: :defer`: on that create only, a blank required
  # field is left blank. Every later write the editor makes sends the whole
  # map, so the first save — and the flush that runs before Publish or Submit
  # — asks for the value as usual. Ignored on any write but a create, so the
  # flag cannot be used to clear a required field on an existing record.
  defp defer_required(editable, %{
         action_type: :create,
         context: %{custom_fields_required: :defer}
       }),
       do: Enum.map(editable, &%{&1 | required: false})

  defp defer_required(editable, _changeset), do: editable

  # An actor whose reads are masked (`Preparations.MaskPrivateFields`) and who
  # writes all the same: a `:draft_write` API key, on its owner's drafts.
  #
  # `supplied` is set by the passes that hand their own values (a restore, the
  # media and convert passes), which are not a writer's payload.
  #
  # authorize?: false — a match on the write's own flag, not a bypass: such a
  # write is internal plumbing.
  defp below_editor?(_changeset, %{authorize?: false}, _supplied), do: false
  defp below_editor?(_changeset, %{actor: %KilnCMS.SystemActor{}}, _supplied), do: false

  defp below_editor?(changeset, %{actor: %{} = actor}, nil),
    do: KilnCMS.Accounts.Scoping.effective_tier(actor, changeset) not in [:admin, :editor]

  defp below_editor?(_changeset, _context, _supplied), do: false

  # Takes the keys such a writer cannot see out of the payload: a private
  # field's, and one no definition declares. The two are answered alike, and
  # neither answer depends on the stored value: a value is refused as an
  # undefined field (left out, in `:drop` mode), a blank is ignored. The stored
  # value stays (`Changes.RestoreHiddenFields`), and a create gets the default.
  defp unseen(supplied, _defs, false), do: {supplied, []}

  defp unseen(supplied, defs, mode) do
    visible = Enum.reject(defs, & &1.private)
    names = Enum.map(visible, & &1.name)
    {seen, unseen} = Map.split(supplied, names)

    refused =
      if mode == :strict,
        do: for({key, value} <- unseen, not blank?(value), do: undefined_error(key, visible)),
        else: []

    {seen, refused}
  end

  # A reference to a document such a writer cannot read was served to them as
  # absent (`Preparations.MaskUnreadableReferences`), and so is absent from the
  # map they send back: `KilnCMS.CMS.HiddenReferences`.
  defp carry_unseen(supplied, _existing, _defs, false, _read_opts), do: {supplied, []}

  defp carry_unseen(supplied, existing, defs, true, read_opts) do
    case existing |> Map.take(Map.keys(supplied)) |> ReferenceSnapshots.snapshots() do
      [] ->
        {supplied, []}

      snapshots ->
        ids = for %{"id" => id} <- snapshots, id = ReferenceSnapshots.canonical_id(id), do: id
        org_id = KilnCMS.Accounts.org_id(read_opts[:tenant])
        readable = LinkEndsReadable.readable_ids(read_opts[:actor], org_id, Enum.uniq(ids))
        {supplied, unmatched} = HiddenReferences.carry(supplied, existing, defs, readable)

        {supplied,
         Enum.map(
           unmatched,
           &error(
             &1,
             dgettext(
               "errors",
               "has items that can't be matched to the stored ones — send each item with its _id"
             )
           )
         )}
    end
  end

  # Nor are they asked for a private value: the first editor's save is.
  defp defer_private(editable, false), do: editable

  defp defer_private(editable, true),
    do: Enum.map(editable, &if(&1.private, do: %{&1 | required: false}, else: &1))

  # Split the keys no definition declares into the ones this write refuses and
  # the ones it drops. Neither is ever stored — the cleaned map is folded out of
  # the definitions — so the only question is whether the caller hears about it
  # as an error or as a log line.
  #
  # `:strict` refuses a supplied key, except when it merely re-states the value
  # already stored (a whole-map round-trip over a record that predates the
  # scrub) or is blank (asking for it to go). `:drop` refuses nothing. Stored
  # keys are always dropped: this write is rewriting the map either way, and
  # #710 forbids carrying a deleted definition's value forward.
  defp undefined(defs, supplied, existing, mode) do
    names = MapSet.new(defs, & &1.name)
    undefined? = &(not MapSet.member?(names, &1))

    stored = existing |> Map.keys() |> Enum.filter(undefined?)
    sent = supplied |> Map.keys() |> Enum.filter(undefined?)

    refused =
      if mode == :strict do
        Enum.reject(sent, fn key ->
          value = Map.get(supplied, key)
          blank?(value) or Map.get(existing, key) == value
        end)
      else
        []
      end

    {refused, Enum.uniq(stored ++ sent) -- refused}
  end

  # Say that a key was discarded — once, when the write actually runs.
  #
  # In a `before_action` rather than here, because `change/3` also runs on every
  # `AshPhoenix.Form.validate/2`: logging inline would put a line per keystroke
  # in the log for one record holding one stale key.
  #
  # Inside a hook already (`refresh_from_row/2`, a restore, a fold) it is said
  # at once: Ash walks a fixed list, so a hook added there never runs. A pass
  # `refresh_from_row/2` has replaced says nothing: what it dropped came from
  # the caller's struct, not from the row.
  defp note_dropped(changeset, []), do: changeset

  defp note_dropped(%{phase: :before_action} = changeset, keys), do: log_dropped(changeset, keys)

  defp note_dropped(changeset, keys) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if changeset.context[:kiln_custom_fields_refreshed],
        do: changeset,
        else: log_dropped(changeset, keys)
    end)
  end

  defp log_dropped(changeset, keys) do
    Logger.warning(
      "custom_fields: dropped #{Enum.map_join(Enum.sort(keys), ", ", &inspect/1)} on " <>
        "#{inspect(changeset.resource)} — no FieldDefinition declares them"
    )

    changeset
  end

  @doc """
  The computed-only pass again, over the `custom_fields` the row holds now
  (`stored`, read under a lock the caller took): for a write that takes no
  optimistic lock and must not write the map its struct was loaded with back
  over a field sync's (`Changes.RefreshCustomFields`, #3876).

  Runs in a `before_action`. The definitions are read here, after the row was
  locked, and replace the ones `change/3` stashed, so the two describe the
  same moment; whatever `change/3` wrote is discarded first.
  """
  @spec refresh_from_row(Ash.Changeset.t(), map() | nil) :: Ash.Changeset.t()
  def refresh_from_row(changeset, stored) do
    %{changeset | data: %{changeset.data | custom_fields: stored}}
    |> Ash.Changeset.clear_change(:custom_fields)
    |> Ash.Changeset.set_context(%{kiln_custom_fields_refreshed: true})
    |> refresh_computed()
  end

  # The computed-only path, for an update that changes the document but not
  # `custom_fields`. It deliberately does **not** re-run the editable pass: a
  # stored `:media`/`:reference` snapshot must not be re-resolved, and a
  # since-changed definition must not reject a value the caller never sent.
  #
  # This costs one indexed definitions read per content update. The attribute
  # is force-changed only when a computed value actually moved, so a write that
  # derives nothing new stays byte-identical to before — no spurious version
  # diff, no phantom "changed" attribute for anything downstream to react to.
  defp refresh_computed(changeset) do
    {defs, held} = scope_for(changeset)
    changeset = changeset |> stash(defs) |> stash_held(held) |> stash_written(defs ++ held)

    # A held list (#2680) is kept as stored, as an unknown type's value is.
    {stale, defs} = Enum.split_with(defs, &FieldDefinition.held_list?/1)

    case Enum.filter(defs, &(&1.field_type == :computed)) do
      [] -> changeset
      computed -> recompute(changeset, {defs, held ++ stale}, computed)
    end
  end

  defp recompute(changeset, {defs, held}, computed) do
    stored =
      changeset.data.custom_fields
      |> Kernel.||(%{})
      |> stringify_keys()

    # Project onto the current definitions, as `apply_definitions/3` and
    # `Firing.CustomFields.resolve/2` both do. Carrying `stored` whole here
    # would let this path resurrect a key whose definition was deleted, and
    # would feed formulas a sibling value the other two paths no longer see —
    # three write paths giving three answers for one document.
    #
    # This is the path that made a *title edit* destroy a stale key, so it says
    # so. A record should not be in this state at all: `Changes.SyncFieldValues`
    # scrubs the key when the definition is destroyed and moves the values when
    # it is renamed, so what is left is a row written before that existed.
    #
    # A held field's value (#2605) is kept as stored, out of the formulas' sight.
    {defined, undefined} = Map.split(stored, Enum.map(defs ++ held, & &1.name))
    {held_values, defined} = Map.split(defined, Enum.map(held, & &1.name))

    editable = Map.drop(defined, Enum.map(computed, & &1.name))

    {cleaned, errors} =
      apply_computed(computed, changeset, editable, [], PrivateFields.names(defs))

    cleaned = Map.merge(cleaned, held_values)

    if cleaned == stored and errors == [] do
      changeset
    else
      changeset
      |> Ash.Changeset.force_change_attribute(:custom_fields, cleaned)
      |> note_dropped(Map.keys(undefined))
      |> then(fn cs -> Enum.reduce(errors, cs, &Ash.Changeset.add_error(&2, &1)) end)
    end
  end

  # Derive every computed field from the document plus the editable values just
  # resolved. The supplied payload is **not consulted**: a computed field is
  # read-only everywhere (editor, JSON:API, GraphQL, MCP), so whatever a client
  # posted under its key is discarded rather than trusted.
  #
  # A blank result simply skips the key — `required` is deliberately **not**
  # enforced here. There is no editor to require anything of: the input renders
  # read-only, so a formula that evaluates blank for a record would attach an
  # error nobody can clear, to *every* create and *every* update of that content
  # type, bricking it until an admin edits the definition.
  # `Validations.ComputeExpression` refuses `required` on a computed definition
  # up front so the option can't be set in the first place.
  defp apply_computed([], _changeset, cleaned, errors, _private), do: {cleaned, errors}

  #
  # In dependency order (`Computed.derive/3`), so a formula over another
  # computed field sees the value it derives on this same write.
  #
  # A private field (#2044) is out of the formulas' sight: a computed value is
  # delivered, so one derived from a private value would publish it. The
  # private values are put back for storage, untouched. `private` comes from the
  # definitions this write read, not the cached names: what a formula derives is
  # stored, so a cache that is behind would outlive its bust here.
  defp apply_computed(defs, changeset, cleaned, errors, private) do
    {private, visible} = Map.split(cleaned, private)
    context = KilnCMS.CMS.Computed.Context.from_changeset(changeset, visible)

    {defs |> KilnCMS.CMS.Computed.derive(context, visible) |> Map.merge(private), errors}
  end

  # The definitions in scope: a compiled content type's (by its type atom) or,
  # on the generic entry tier, the owning dynamic type's (by definition id —
  # nil while the entry is still invalid means simply no custom fields yet).
  # Read under the writing org (epic #336) so a record only ever sees its own
  # site's field schema.
  #
  # As `KilnCMS.CMS.Bookkeeping.system/0` (#1659), not as the caller: this runs
  # on EVERY content update (the computed-field refresh), so its caller is
  # whoever wrote — an editor, the AshOban scheduler, a firing or search
  # worker. `FieldDefinition` admits the system actor to read (registry
  # metadata, not user data).
  #
  # FAIL CLOSED: `authorize_with: :error`. A refused read filters to `[]`, and
  # the cleaned map is folded out of the definitions — so "no definitions"
  # would drop every stored value on the record, skip every `required`, and
  # refuse every key the caller sent. A refusal raises instead.
  defp definitions_for(changeset), do: changeset |> scope_for() |> elem(0)

  # The definitions in scope, and the "held" ones beside them (#2605): rows
  # whose `field_type` this release does not register. One read that includes
  # them (`FieldDefinition.all_types_context/0`), split here. A held field is
  # not coerced, checked, computed over or offered to anything — its stored
  # value is only carried through the write (module doc, "A field type this
  # release does not know").
  defp scope_for(%{resource: resource} = changeset) do
    resource
    |> read_definitions(
      Ash.Changeset.get_attribute(changeset, :type_definition_id),
      changeset.to_tenant,
      FieldDefinition.all_types_context()
    )
    |> Enum.split_with(&(not FieldDefinition.unknown_type?(&1)))
  end

  @doc """
  The field definitions in scope for a record of `resource` on `tenant` — by
  its type atom, or on the generic entry tier by `type_definition_id` (`nil`
  there means no custom fields yet). The same system-actor, fail-closed read
  this change makes; public for `KilnCMS.CMS.SearchableFields`, which reads
  the same schema for a loaded record.
  """
  @spec definitions(module(), Ash.UUID.t() | nil, term()) :: [KilnCMS.CMS.FieldDefinition.t()]
  def definitions(resource, type_definition_id, tenant),
    do: read_definitions(resource, type_definition_id, tenant, %{})

  @doc """
  `definitions/3` with the fields of a type this release does not know (#2605):
  everything the type declares.
  """
  @spec declared(module(), Ash.UUID.t() | nil, term()) :: [KilnCMS.CMS.FieldDefinition.t()]
  def declared(resource, type_definition_id, tenant),
    do:
      read_definitions(
        resource,
        type_definition_id,
        tenant,
        FieldDefinition.all_types_context()
      )

  defp read_definitions(resource, type_definition_id, tenant, context) do
    opts = [
      actor: KilnCMS.CMS.Bookkeeping.system(),
      authorize_with: :error,
      tenant: tenant,
      context: context
    ]

    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      case type_definition_id do
        nil -> []
        id -> KilnCMS.CMS.field_definitions_for_definition!(id, opts)
      end
    else
      KilnCMS.CMS.field_definitions_for!(resource.__kiln_content_type__(), opts)
    end
  end

  @doc "The most items a `:flexible` field takes: its own `max_items`, or the default cap."
  @spec flexible_max_items(map()) :: pos_integer()
  def flexible_max_items(definition),
    do: Map.get(definition, :max_items) || @flexible_max_items

  @doc """
  The definitions this change read for `changeset`, if it ran — stashed in
  the changeset's context so `Changes.SetSearchText`, declared after it on
  every write that indexes, does not read them a second time.
  """
  @spec stashed_definitions(Ash.Changeset.t()) :: [KilnCMS.CMS.FieldDefinition.t()] | nil
  def stashed_definitions(changeset), do: changeset.context[:kiln_field_definitions]

  defp stash(changeset, defs),
    do: Ash.Changeset.set_context(changeset, %{kiln_field_definitions: defs})

  @doc """
  The names of the held fields this change carried for `changeset` (#2605):
  defined, but of a field type this release does not know, so their stored
  values were kept rather than coerced. `[]` if the change did not run.
  """
  @spec held_names(Ash.Changeset.t()) :: [String.t()]
  def held_names(changeset), do: changeset.context[:kiln_held_fields] || []

  defp stash_held(changeset, held),
    do: Ash.Changeset.set_context(changeset, %{kiln_held_fields: Enum.map(held, & &1.name)})

  @doc """
  Every definition whose value `changeset` may store, the held ones included:
  what `KilnCMS.CMS.FieldValueLock` checks the write against. `nil` if no pass
  over the definitions ran.
  """
  @spec written_definitions(Ash.Changeset.t()) :: [KilnCMS.CMS.FieldDefinition.t()] | nil
  def written_definitions(changeset), do: changeset.context[:kiln_written_definitions]

  @doc false
  # For a write whose map was built elsewhere: the probe of
  # `Changes.StageWorkingFields`, the shared-field copy.
  @spec stash_written(Ash.Changeset.t(), [KilnCMS.CMS.FieldDefinition.t()] | nil) ::
          Ash.Changeset.t()
  def stash_written(changeset, defs),
    do: Ash.Changeset.set_context(changeset, %{kiln_written_definitions: defs})

  # Carry each held field's value through the write (#2605). Its type is one
  # this release cannot coerce or check, so the value is never re-derived,
  # only kept:
  #
  #   * absent from the payload, the stored value stays (an update);
  #   * `:strict`: a supplied value must equal the stored one (a client
  #     writing back the map it read), anything else is refused;
  #   * `:drop` (a restore, a promote, a copy): a supplied value is carried
  #     verbatim — it is a whole map from somewhere this site wrote. (Not an
  #     import, which passes `custom_fields_held: :drop` and holds nothing.)
  #
  # A duplicate leaves a held field that is unique blank, as it does any
  # other unique field (#2276).
  defp hold([], _changeset, _supplied, _mode, acc), do: acc

  defp hold(held, changeset, supplied, mode, acc) do
    stored = held_base(changeset)
    blank_unique? = changeset.context[:custom_fields_unique] == :blank

    Enum.reduce(held, acc, fn def, {cleaned, errors} = acc ->
      name = def.name

      cond do
        blank_unique? and UniqueValues.unique_def?(def) ->
          acc

        Map.has_key?(supplied, name) and mode in [:drop, :import] ->
          {Map.put(cleaned, name, supplied[name]), errors}

        Map.has_key?(supplied, name) and supplied[name] != Map.get(stored, name) ->
          {cleaned, [held_error(def) | errors]}

        Map.has_key?(stored, name) ->
          {Map.put(cleaned, name, stored[name]), errors}

        true ->
          acc
      end
    end)
  end

  # What a held field holds now: a restore's `existing` is `%{}`, so this is
  # read off the record, not the merge base.
  defp held_base(%{action_type: :create}), do: %{}
  defp held_base(changeset), do: stringify_keys(changeset.data.custom_fields || %{})

  defp held_error(def) do
    if FieldDefinition.held_list?(def) do
      error(
        def,
        dgettext(
          "errors",
          "can't be changed: its field type (%{type}) no longer takes a list of values. " <>
            "The stored list is kept. An admin can save the field as a single value " <>
            "(keeping each record's first item) or delete it",
          type: def.field_type
        )
      )
    else
      error(
        def,
        dgettext(
          "errors",
          "can't be changed: its field type (%{type}) is not one this release knows. " <>
            "Upgrade Kiln or reinstall the plugin that provides it, or delete the field",
          type: def.field_type
        )
      )
    end
  end

  # The keys the caller actually sent, before the merge and the defaults
  # filled the rest in. `KilnCMS.I18n.Validations.SharedFieldsReadOnly` judges
  # only these: a default this change filled into a key the payload never
  # named is not a value the caller wrote (#1860).
  defp stash_supplied(changeset, supplied),
    do: Ash.Changeset.set_context(changeset, %{kiln_custom_fields_supplied: Map.keys(supplied)})

  @doc """
  The `custom_fields` keys the caller supplied on this write, if this change
  ran — `nil` when it did not.
  """
  @spec supplied_keys(Ash.Changeset.t()) :: [String.t()] | nil
  def supplied_keys(changeset), do: changeset.context[:kiln_custom_fields_supplied]

  defp stash_defaulted(changeset, names),
    do: Ash.Changeset.set_context(changeset, %{kiln_custom_fields_defaulted: names})

  @doc """
  The keys a dynamic default (#2286) stands in for on this write: the payload
  left them blank or absent. A field grant does not count them as the editor's
  change.
  """
  @spec defaulted_keys(Ash.Changeset.t()) :: [String.t()]
  def defaulted_keys(changeset), do: changeset.context[:kiln_custom_fields_defaulted] || []

  @doc """
  One error per required custom field that `changeset` would leave blank on
  the record — read off the `custom_fields` it writes, after `required_when`
  (#2277) has settled. Computed fields never count: they cannot be required.

  The check `KilnCMS.CMS.Validations.RequiredCustomFields` runs at publish. A
  write that never names `custom_fields` does not run the editable pass, and
  the editor's scaffold create defers `required` (module doc, "A new draft
  from the editor may start blank"), so a draft can reach Publish with a
  required field still empty.
  """
  @spec missing_required(Ash.Changeset.t()) :: [Exception.t()]
  def missing_required(changeset) do
    defs = stashed_definitions(changeset) || definitions_for(changeset)

    values =
      changeset
      |> Ash.Changeset.get_attribute(:custom_fields)
      |> Kernel.||(%{})
      |> stringify_keys()

    defs
    |> Enum.reject(&(&1.field_type == :computed or FieldDefinition.held_list?(&1)))
    |> Conditions.apply_to(values, required_when: true)
    |> Enum.filter(&(&1.required and blank_for?(&1, Map.get(values, &1.name))))
    |> Enum.map(&error(&1, dgettext("errors", "is required before publishing")))
  end

  # Resolve one definition's value and fold it into the {cleaned, errors} acc.
  # Three-way per key: a field the caller *supplied* is coerced/cleared; a field
  # they omitted keeps its `existing` stored value (the merge); a field with
  # neither falls to its default (fresh field / create).
  defp accumulate(def, supplied, existing, {env, mode, check?}, {cleaned, errors}) do
    ctx = {env.read_opts, mode, check?}
    # `stored`: what a list of people (#2681) already holds, kept as it is, and
    # the rows a held sub-field's values are carried from.
    env = Map.put(env, :stored, Map.get(existing, def.name))

    cond do
      Map.has_key?(supplied, def.name) ->
        def
        |> resolve_field(
          Map.get(supplied, def.name),
          env,
          {mode, grandfather(check?, Map.get(existing, def.name))}
        )
        |> constrain(def, Map.get(existing, def.name), check?)
        |> select(def, Map.get(existing, def.name), ctx)
        |> with_links(def, Map.get(supplied, def.name), Map.get(existing, def.name), ctx)
        |> fold(def, cleaned, errors)

      Map.has_key?(existing, def.name) ->
        # Untouched by this write: keep the stored (already-coerced) value as-is.
        # No re-coercion, so a stale reference/media snapshot isn't re-resolved
        # and a since-changed definition can't reject a value the caller never
        # sent.
        {Map.put(cleaned, def.name, Map.get(existing, def.name)), errors}

      true ->
        def
        |> resolve_field(nil, env, {mode, grandfather(check?, nil)})
        |> constrain(def, nil, check?)
        |> select(def, nil, ctx)
        |> with_links(def, def.default, nil, ctx)
        |> fold(def, cleaned, errors)
    end
  end

  # What a group row is compared against to be left unchecked: the rows the
  # field stored, or nothing when constraints are off (every row passes).
  defp grandfather(false, _stored), do: :skip
  defp grandfather(true, stored), do: {:rows, List.wrap(stored)}

  # Value constraints (#2276) on a coerced value. A value equal to the stored
  # one is grandfathered — a form resubmits every field, and a constraint
  # tightened since must not reject what the record already holds. Groups
  # check their own rows (`coerce_row`), where the row index is still known.
  defp constrain({:ok, _value} = ok, %{field_type: :group}, _stored, _check?), do: ok
  defp constrain({:ok, _value} = ok, %{field_type: :flexible}, _stored, _check?), do: ok
  defp constrain({:ok, _value} = ok, _def, _stored, false), do: ok

  defp constrain({:ok, value} = ok, def, stored, true) do
    cond do
      value == stored ->
        ok

      stored_item_list?(def, value, stored) ->
        constrain_problems(ok, new_items(def, value, stored))

      true ->
        constrain_problems(ok, FieldConstraints.check(def, value))
    end
  end

  defp constrain(other, _def, _stored, _check?), do: other

  defp constrain_problems(ok, []), do: ok
  defp constrain_problems(_ok, problems), do: {:errors, problems}

  # A scalar list (`multiple` string, integer, date, …) is checked per item;
  # an item already stored is not re-litigated, so adding a tag to a list
  # holding one now-too-long tag — or a score to a list holding one above a
  # since-tightened `max` — still saves. Only the items it did not hold are
  # checked, each under its own position in the list as stored: the path
  # `scores[2]` from 0, the text `item 3` from 1, as a coercion error counts
  # (`FieldConstraints.check_item/4`, #2683).
  defp stored_item_list?(%{multiple: true, field_type: type}, value, stored)
       when type in @scalar_list_types,
       do: is_list(value) and is_list(stored)

  defp stored_item_list?(_def, _value, _stored), do: false

  defp new_items(def, value, stored) do
    value
    |> Enum.with_index()
    |> Enum.reject(fn {item, _index} -> item in stored end)
    |> Enum.flat_map(fn {item, index} -> FieldConstraints.check_item(def, item, index) end)
  end

  # A reference field's `selection` (#2285): every target the write ADDS must
  # be one the field accepts. "Added" is by id against the stored value, never
  # by comparing snapshots (a retitled target or a link map differs while the
  # connection is the same), so a connection already held is never re-judged
  # and removing or reordering is never refused. One read per target type, as
  # the writer, restricted to the added ids plus the selection's own filter —
  # the same evaluator and read action the picker uses, so the two agree. A
  # system actor and `authorize?: false` skip the filter (the evaluator says
  # so) but the target was already resolved above. A reference sub-field of an
  # item or group row (#2282) carries no `selection` (`ClearReferenceOptions`
  # drops it off a top-level field), so this pass is the top level's only.
  defp select({:ok, value} = ok, %{field_type: :reference} = def, stored, {read_opts, _, true}) do
    selection = ReferenceSelection.normalize(Map.get(def, :selection))
    # Canonical on both sides: a stored id in upper case (a value written
    # around this path) is the same connection, not an added one.
    stored_ids = stored |> snapshot_ids() |> MapSet.new(&ReferenceSnapshots.canonical_id/1)

    added =
      for %{"id" => id} = item <- List.wrap(value),
          not MapSet.member?(stored_ids, ReferenceSnapshots.canonical_id(id)),
          do: item

    if is_nil(selection) or added == [] do
      ok
    else
      with :ok <- unaccepted(added, selection, read_opts), do: ok
    end
  end

  defp select(result, _def, _stored, _ctx), do: result

  defp unaccepted(added, selection, read_opts) do
    added
    |> Enum.group_by(&Map.get(&1, "type"))
    |> Enum.reduce_while(:ok, fn {type, items}, :ok ->
      case missing_from_selection(type, items, selection, read_opts) do
        [] -> {:cont, :ok}
        missing -> {:halt, {:error, not_accepted(missing)}}
      end
    end)
  rescue
    # A real boundary, narrowed to Ash errors: a selection that went stale
    # (a value its field can no longer cast) makes the read fail, and the
    # writer needs a message, not a 500. A database error is not caught here:
    # it would leave the transaction aborted.
    _error in Ash.Error.Invalid ->
      {:error,
       dgettext(
         "errors",
         "could not be checked against which records it accepts — an admin should review " <>
           "the field's selection"
       )}
  end

  defp missing_from_selection(type, items, selection, read_opts) do
    ids = Enum.map(items, & &1["id"])
    accepted = MapSet.new(ReferenceSelection.accepted_ids(selection, type, ids, read_opts))
    Enum.reject(items, &MapSet.member?(accepted, &1["id"]))
  end

  defp not_accepted([only]),
    do:
      dgettext("errors", "%{item} isn't one of the records this field accepts.",
        item: item_label(only, snapshot_title(only)) || ""
      )

  defp not_accepted(items),
    do:
      dgettext("errors", "%{items} aren't among the records this field accepts.",
        items: Enum.map_join(items, ", ", &item_label(&1, snapshot_title(&1)))
      )

  # --- link fields (R3) ----------------------------------------------------------

  # Attach each connection's link values to a coerced reference value: one
  # snapshot or a list of them. `raw` is what the caller supplied for the
  # field; `stored` the field's value before this write, whose connections
  # keep the link values an item leaves out.
  defp with_links({:ok, value}, %{field_type: :reference} = def, raw, stored, ctx) do
    case FieldDefinition.link_fields(def) do
      [] -> {:ok, value}
      links -> attach_links(value, links, inputs(raw, def), stored_links(stored), ctx)
    end
  end

  defp with_links(result, _def, _raw, _stored, _ctx), do: result

  # The non-blank input items, in order — the same items the coercion kept,
  # since a list of references refuses repeats rather than dropping them. A
  # blank input was coerced from the field's default, which names no link
  # values.
  defp inputs(raw, def) do
    case raw |> List.wrap() |> Enum.reject(&blank?/1) do
      [] -> def.default |> List.wrap() |> Enum.reject(&blank?/1)
      items -> items
    end
  end

  # Keyed by the canonical id, so a connection stored in upper case keeps
  # its link values.
  defp stored_links(stored) do
    stored
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"id" => id, "link" => %{} = link} ->
        case ReferenceSnapshots.canonical_id(id) do
          nil -> []
          canonical -> [{canonical, link}]
        end

      _other ->
        []
    end)
    |> Map.new()
  end

  defp attach_links(items, links, inputs, stored, ctx) when is_list(items) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, position}, {:ok, acc} ->
      case link_item(item, Enum.at(inputs, position - 1), links, stored, ctx) do
        {:ok, item} ->
          {:cont, {:ok, [item | acc]}}

        {:error, message} ->
          {:halt,
           {:error,
            dgettext("errors", "— item %{position} %{message}",
              position: position,
              message: message
            )}}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp attach_links(item, links, inputs, stored, ctx) do
    case link_item(item, List.first(inputs), links, stored, ctx) do
      {:ok, item} -> {:ok, item}
      {:error, message} -> {:error, dgettext("errors", "— %{message}", message: message)}
    end
  end

  # One connection's link values: per link field, the supplied value
  # (coerced), else the one this connection stored, else the default.
  #
  # One put back for a writer who cannot see it keeps its own as they are.
  defp link_item(item, {:kept, _snapshot}, _links, _stored, _ctx), do: {:ok, item}

  defp link_item(item, input, links, stored, {read_opts, mode, check?}) do
    given = link_input(input)
    kept = Map.get(stored, ReferenceSnapshots.canonical_id(item["id"]), %{})

    {cleaned, problems} =
      Enum.reduce(links, {%{}, []}, fn link, {cleaned, problems} ->
        case link_value(link, given, kept, read_opts, check?) do
          :skip -> {cleaned, problems}
          {:ok, value} -> {Map.put(cleaned, link.name, value), problems}
          {:error, {:full, text}} -> {cleaned, [text | problems]}
          {:error, message} -> {cleaned, [compose(link.label, message) | problems]}
        end
      end)

    problems = Enum.reverse(problems) ++ undefined_links(given, links, kept, mode)

    case problems do
      [] when cleaned == %{} ->
        {:ok, Map.delete(item, "link")}

      [] ->
        {:ok, Map.put(item, "link", cleaned)}

      _ ->
        {:error,
         dgettext("errors", "%{item}: %{problems}",
           item: item_label(item, item["title"]) || "",
           problems: Enum.join(problems, "; ")
         )}
    end
  end

  defp link_value(link, given, kept, read_opts, check?) do
    cond do
      Map.has_key?(given, link.name) ->
        link
        |> resolve(Map.get(given, link.name), read_opts)
        |> link_constraints(link, Map.get(kept, link.name), check?)

      Map.has_key?(kept, link.name) ->
        {:ok, Map.get(kept, link.name)}

      true ->
        resolve(link, nil, read_opts)
    end
  end

  # The same constraints a top-level field gets, on a connection's value; the
  # first problem stands for the item (`link_item` joins what it collects).
  defp link_constraints({:ok, value} = ok, link, kept, true) when value != kept do
    case FieldConstraints.check(link, value, link.name) do
      [] -> ok
      [{_path, _label, text} | _] -> {:error, text}
    end
  end

  defp link_constraints(result, _link, _kept, _check?), do: result

  defp link_input(%{"link" => %{} = link}), do: stringify_keys(link)
  defp link_input(%{link: %{} = link}), do: stringify_keys(link)
  defp link_input(_input), do: %{}

  # A link key no link field declares, the way `undefined/4` treats a
  # top-level one: refused unless it is blank or re-states the stored value.
  defp undefined_links(_given, _links, _kept, mode) when mode in [:drop, :import], do: []

  defp undefined_links(given, links, kept, :strict) do
    names = Enum.map(links, & &1.name)

    given
    |> Enum.reject(fn {key, value} ->
      key in names or blank?(value) or Map.get(kept, key) == value
    end)
    |> Enum.map(fn {key, _value} ->
      dgettext("errors", "\"%{key}\" is not a detail of this connection (details: %{names})",
        key: key,
        names: Enum.join(Enum.sort(names), ", ")
      )
    end)
  end

  # --- groups ------------------------------------------------------------------

  # `env` carries what a nested `:media` / `:reference` sub-field resolves
  # with: the write's `read_opts` (the caller and the writing tenant, #1659 —
  # never a system actor, never empty) and `refs`. It is threaded to every sub-field, however deep.
  defp resolve_field(%{field_type: :group} = def, raw, env, {mode, held}),
    do: def |> resolve_group(raw, mode, held, env) |> carry_held(def, mode, env)

  defp resolve_field(%{field_type: :flexible} = def, raw, env, {mode, held}),
    do: resolve_flexible(def, raw, def.name, mode, held, env)

  # A list of people (#2681): the ids it already held are kept whether or not
  # the person is still on the site; only the ones it adds are checked.
  defp resolve_field(%{field_type: :user, multiple: true} = def, raw, env, _mode) do
    raw = if blank_for?(def, raw), do: def.default, else: raw

    cond do
      blank_for?(def, raw) and def.required -> {:error, dgettext("errors", "is required")}
      blank_for?(def, raw) -> :skip
      true -> coerce_people(raw, def, env.read_opts, Map.get(env, :stored))
    end
  end

  defp resolve_field(def, raw, env, _mode), do: resolve(def, raw, env.read_opts)

  # The stored rows' held values (`HeldSubFields`) back on a group's coerced
  # ones. A write that is no writer's payload (`:drop`, `:import`) carries what
  # its rows hold instead (`coerce_row`).
  defp carry_held(result, %{id: id} = def, :strict, %{held_subs: held} = env)
       when is_map_key(held, id) do
    with {:ok, rows} <- coerced_rows(result) do
      case HeldSubFields.carry_rows(rows, List.wrap(env.stored), def, held) do
        {:ok, []} -> result
        {:ok, rows} when def.multiple -> {:ok, rows}
        {:ok, [row | _]} -> {:ok, row}
        :error -> {:error, held_sub_error(held[id])}
      end
    end
  end

  defp carry_held(result, _def, _mode, _env), do: result

  defp coerced_rows(:skip), do: {:ok, []}
  defp coerced_rows({:ok, rows}), do: {:ok, List.wrap(rows)}
  defp coerced_rows(errors), do: errors

  defp held_sub_error(names) do
    dgettext(
      "errors",
      "can't be changed this way: it would lose stored values of %{names}, whose field type " <>
        "is not one this release knows. Upgrade Kiln or reinstall the plugin that provides it, " <>
        "or delete the sub-field",
      names: Enum.map_join(Enum.sort(names), ", ", &inspect/1)
    )
  end

  # Whether a coerced group row still has to meet its sub-fields' constraints:
  # not when constraints are off, nor when the field already stores that row.
  defp row_unchecked?(:skip, _row), do: true
  defp row_unchecked?({:rows, stored}, row), do: row in stored

  # The stored rows as the writer sees them, without what they hold for a type
  # this release does not know.
  defp without_held({:rows, stored}, %{id: id} = def, %{held_subs: held})
       when is_map_key(held, id) do
    {:rows,
     Enum.map(stored, fn
       %{} = row when not is_struct(row) -> row |> HeldSubFields.split(def, held) |> elem(1)
       other -> other
     end)}
  end

  defp without_held(held, _def, _env), do: held

  # A group's value from what the caller sent: `:skip` when there are no rows
  # and none are required, else one coerced object (or a list of them), or
  # every problem found, each under its path.
  defp resolve_group(def, raw, mode, held, env) do
    rows =
      raw
      |> group_rows()
      |> Enum.with_index()
      |> Enum.reject(fn {row, _index} -> blank_row?(row, def) end)

    cond do
      rows == [] and def.required ->
        {:error, dgettext("errors", "is required")}

      rows == [] ->
        :skip

      def.multiple ->
        coerce_rows(rows, def, mode, held, env)

      # A single group handed a list (stored while the field was `multiple`)
      # keeps its first row, as a single media field keeps its first image.
      true ->
        rows |> hd() |> elem(0) |> coerce_row(def, def.name, mode, held, env) |> one_row()
    end
  end

  defp group_rows(rows) when is_list(rows), do: rows
  defp group_rows(nil), do: []
  defp group_rows(row), do: [row]

  # A composite cell's untouched inputs post a map of blanks, which only its
  # definition tells from a value.
  defp blank_row?(%{} = row, def) when not is_struct(row) do
    subs = Map.new(FieldDefinition.group_fields(def), &{&1.name, &1})

    Enum.all?(row, fn {key, value} ->
      case subs[to_string(key)] do
        %{} = sub when is_map(value) or is_list(value) ->
          blank?(value) or (registry_type?(sub) and blank_for?(sub, value))

        _scalar_or_undeclared ->
          blank?(value)
      end
    end)
  end

  defp blank_row?(row, _def), do: blank?(row)

  # Whether a `Kiln.FieldType` module coerces the sub-field, not the host.
  defp registry_type?(%{field_type: type}), do: KilnCMS.CMS.FieldTypes.get(type) != nil

  defp coerce_rows(rows, def, mode, held, env) do
    {kept, problems} =
      Enum.reduce(rows, {[], []}, fn {row, index}, {kept, problems} ->
        case coerce_row(row, def, "#{def.name}[#{index}]", mode, held, env) do
          {:ok, cleaned} -> {[cleaned | kept], problems}
          {:errors, found} -> {kept, problems ++ found}
        end
      end)

    case problems do
      [] -> kept |> Enum.reverse() |> within_bounds(def)
      _ -> {:errors, problems}
    end
  end

  defp one_row({:ok, row}), do: {:ok, row}
  defp one_row(errors), do: errors

  # One object: each sub-field coerced from its key (or its default when the
  # key is absent), and every key no sub-field declares refused.
  defp coerce_row(%{} = row, def, path, mode, held, env) when not is_struct(row) do
    {carried, given} = row |> stringify_keys() |> HeldSubFields.split(def, env.held_subs)

    subs =
      Conditions.apply_to(FieldDefinition.group_fields(def), given,
        required_when: mode == :strict
      )

    {cleaned, problems} =
      Enum.reduce(subs, {%{}, []}, fn sub, {cleaned, problems} ->
        case sub_value(sub, Map.get(given, sub.name), env) do
          :skip -> {cleaned, problems}
          {:ok, value} -> {Map.put(cleaned, sub.name, value), problems}
          {:error, message} -> {cleaned, [{"#{path}.#{sub.name}", sub.label, message} | problems]}
        end
      end)

    # Constraints (#2276) on the coerced values, under this row's index. A row
    # the field already stores is left alone.
    constraints =
      if held |> without_held(def, env) |> row_unchecked?(cleaned),
        do: [],
        else: FieldConstraints.check_row(def, cleaned, path)

    case Enum.reverse(problems) ++
           undefined_sub_fields(given, subs, def, path, mode) ++ constraints do
      [] -> {:ok, Map.merge(cleaned, carried)}
      problems -> {:errors, problems}
    end
  end

  defp coerce_row(_row, def, path, _mode, _held, _env),
    do: {:errors, [{path, def.label, dgettext("errors", "must be an object")}]}

  # A sub-field of a group row or an item holds one value. A `:media` or
  # `:reference` one (#2282, "group parity") holds one snapshot, resolved
  # exactly as the top-level field of that type is: from the id the value
  # names (a bare id, or a snapshot a client round-trips — never trusted, it is
  # rebuilt from the record), read as the CALLER under the writing tenant
  # (`env.read_opts`, #1659), so a target the writer cannot read is refused
  # like a missing one. Never `[]`, never a system actor.
  #
  # A `Kiln.FieldType`'s value may be an object or a list (an address, a JSON
  # value), which its own `cast/2` judges as it does for a top-level field.
  # Every other sub-field is scalar, so a nested object or list is refused
  # before it reaches a coercion that would stringify it. A list is refused for
  # a type that takes lists too, a media or reference one included: a sub-field
  # is never a list or a gallery (`ClearMultiple`).
  defp sub_value(%{field_type: type}, value, _env)
       when type in [:media, :reference] and is_list(value),
       do: {:error, FieldValue.not_single()}

  defp sub_value(%{field_type: type} = sub, value, env) when type in [:media, :reference],
    do: resolve(Map.put(sub, :multiple, false), value, env.read_opts)

  defp sub_value(%{field_type: type}, value, _env)
       when type in @scalar_list_types and (is_map(value) or is_list(value)),
       do: {:error, FieldValue.not_single()}

  defp sub_value(sub, value, _env) when is_map(value) or is_list(value) do
    if registry_type?(sub),
      do: resolve(sub, value, []),
      else: {:error, FieldValue.not_single()}
  end

  defp sub_value(sub, value, _env), do: resolve(sub, value, [])

  # A blank key no sub-field declares asks for nothing, as at the top level.
  defp undefined_sub_fields(_given, _subs, _def, _path, mode) when mode in [:drop, :import],
    do: []

  defp undefined_sub_fields(given, subs, def, path, :strict) do
    names = Enum.map(subs, & &1.name)

    given
    |> Enum.reject(fn {key, value} -> key in names or blank?(value) end)
    |> Enum.sort()
    |> Enum.map(fn {key, _value} ->
      {"#{path}.#{key}", def.label,
       dgettext("errors", "is not a sub-field of this group (sub-fields: %{names})",
         names: Enum.join(Enum.sort(names), ", ")
       )}
    end)
  end

  # --- flexible content (#2282) ------------------------------------------------

  # A flexible field's value from what the caller sent: `:skip` when there are
  # no items and none are required, else the list of coerced items, or every
  # problem found, each under its path (`sections[2].headline`). `path` is the
  # field's own path — its name at the top level, an item's path plus the
  # sub-field's name when nested. `held` is `:skip` or `{:rows, stored_items}`.
  defp resolve_flexible(def, raw, path, mode, held, env) do
    case flexible_input(raw) do
      {:ok, items} ->
        holding = holding_items(def, mode, env)

        # An item whose only value is a held one shows as a blank card.
        items =
          Enum.reject(Enum.with_index(items), fn {item, _index} ->
            blank_item?(item) and not is_map_key(holding, given_id(item))
          end)

        lost = lost_names(def, holding, items, env)

        cond do
          lost != [] ->
            {:error, held_sub_error(lost)}

          items == [] and def.required ->
            {:error, dgettext("errors", "is required")}

          items == [] ->
            :skip

          true ->
            coerce_items(items, def, path, mode, held, env)
        end

      :error ->
        {:error, dgettext("errors", "must be a list of items")}
    end
  end

  # The stored items with a held value (`HeldSubFields`) in them, by `_id`:
  # each must still be there after a writer's save.
  defp holding_items(def, :strict, %{held_subs: held} = env) when held != %{} do
    for %{"_id" => id} = item <- List.wrap(env.stored),
        HeldSubFields.item_names(def, item, held) != [],
        into: %{},
        do: {id, item}
  end

  defp holding_items(_def, _mode, _env), do: %{}

  defp lost_names(_def, holding, _items, _env) when holding == %{}, do: []

  defp lost_names(def, holding, items, env) do
    sent = MapSet.new(items, fn {item, _index} -> given_id(item) end)

    for {id, item} <- holding,
        not MapSet.member?(sent, id),
        name <- HeldSubFields.item_names(def, item, env.held_subs),
        uniq: true,
        do: name
  end

  defp given_id(%{} = item) when not is_struct(item), do: item["_id"] || item[:_id]
  defp given_id(_other), do: nil

  defp flexible_input(blank) when blank in [nil, ""], do: {:ok, []}
  defp flexible_input(items) when is_list(items), do: {:ok, items}
  defp flexible_input(_other), do: :error

  # An item is blank when everything but its meta keys is: an untouched card
  # the editor posts is no item at all, as a blank group row is no row.
  defp blank_item?(%{} = item) when not is_struct(item) do
    item
    |> Map.drop(@item_meta ++ [:_id, :_type, :_settings])
    |> Map.values()
    |> Enum.all?(&blank_item_value?/1)
  end

  defp blank_item?(other), do: blank?(other)

  defp blank_item_value?(value) when is_list(value), do: Enum.all?(value, &blank_item?/1)
  defp blank_item_value?(value), do: blank_item?(value)

  defp coerce_items(items, def, path, mode, held, env) do
    types = FieldDefinition.item_types(def)
    stored = flexible_stored(held)

    stored_by_id =
      for %{"_id" => id} = item <- stored, is_binary(id), into: %{}, do: {id, item}

    unchanged = unchanged_items(held, stored)

    {kept, problems, _used} =
      Enum.reduce(items, {[], [], MapSet.new()}, fn {item, index}, {kept, problems, used} ->
        ctx = %{
          def: def,
          types: types,
          mode: mode,
          stored: stored_by_id,
          carried_from: holding_items(def, mode, env),
          unchanged: unchanged,
          env: env
        }

        case coerce_item(item, "#{path}[#{index}]", ctx, used) do
          {{:ok, cleaned}, used} -> {[cleaned | kept], problems, used}
          {{:errors, found}, used} -> {kept, problems ++ found, used}
          {:drop, used} -> {kept, problems, used}
        end
      end)

    with [] <- problems,
         kept = Enum.reverse(kept),
         {:ok, kept} <- flexible_bounds(kept, def),
         [] <- type_bounds(kept, types, path) do
      if kept == [], do: :skip, else: {:ok, kept}
    else
      {:error, _message} = error -> error
      [_ | _] = found -> {:errors, found}
    end
  end

  defp flexible_stored({:rows, stored}), do: Enum.filter(stored, &is_map/1)
  defp flexible_stored(_held), do: []

  # What an item is compared against to be left unchecked: the stored items
  # minus their ids (an item written before ids existed still matches), or
  # nothing when constraints are off.
  defp unchanged_items(:skip, _stored), do: :all
  defp unchanged_items({:rows, _}, stored), do: MapSet.new(stored, &strip_ids/1)

  defp unchanged?(:all, _item), do: true
  defp unchanged?(set, item), do: MapSet.member?(set, strip_ids(item))

  defp strip_ids(%{} = map) when not is_struct(map),
    do: map |> Map.delete("_id") |> Map.new(fn {k, v} -> {k, strip_ids(v)} end)

  defp strip_ids(list) when is_list(list), do: Enum.map(list, &strip_ids/1)
  defp strip_ids(other), do: other

  defp coerce_item(item, path, ctx, used) when is_map(item) and not is_struct(item) do
    given = stringify_keys(item)
    {id, used} = item_id(given["_id"], used)

    result =
      case Enum.find(ctx.types, &(&1.name == given["_type"])) do
        nil -> unknown_item_type(given, path, ctx)
        type -> coerce_typed_item(given, id, type, path, ctx)
      end

    {result, used}
  end

  defp coerce_item(_item, path, ctx, used),
    do: {{:errors, [{path, ctx.def.label, dgettext("errors", "must be an object")}]}, used}

  # A client's `_id` is kept when it is a UUID this write has not used yet;
  # otherwise (absent, malformed, a repeat) the item gets a new one.
  defp item_id(raw, used) do
    id =
      case is_binary(raw) && Ecto.UUID.cast(raw) do
        {:ok, uuid} -> if MapSet.member?(used, uuid), do: Ash.UUID.generate(), else: uuid
        _ -> Ash.UUID.generate()
      end

    {id, MapSet.put(used, id)}
  end

  defp unknown_item_type(_given, path, %{mode: :drop}) do
    Logger.warning(
      "flexible custom field: dropped #{path}, an item type this field no longer has"
    )

    :drop
  end

  defp unknown_item_type(given, path, %{def: def, types: types}) do
    names = types |> Enum.map(& &1.name) |> Enum.sort() |> Enum.join(", ")

    problem =
      case given["_type"] do
        type when type in [nil, ""] ->
          dgettext("errors", "is required (item types: %{names})", names: names)

        type ->
          dgettext("errors", "%{type} is not an item type of this field (item types: %{names})",
            type: inspect(to_string_safe(type)),
            names: names
          )
      end

    {:errors, [{"#{path}._type", def.label, problem}]}
  end

  defp to_string_safe(value) when is_binary(value) or is_atom(value) or is_number(value),
    do: to_string(value)

  defp to_string_safe(_value), do: "?"

  defp coerce_typed_item(given, id, type, path, ctx) do
    subs = FieldDefinition.group_fields(type)

    case item_settings(given["_settings"]) do
      {:ok, settings_given} ->
        held_subs = ctx.env.held_subs

        {sent, content_given} =
          given |> Map.drop(@item_meta) |> HeldSubFields.split(type, held_subs)

        {sent_settings, settings_given} = HeldSubFields.split(settings_given, type, held_subs)
        stored_item = Map.get(ctx.stored, id, %{})
        holding = Map.get(ctx.carried_from, id, %{})
        ctx = put_in(ctx.env[:stored_item], holding)

        {carried, problems_c} = carried_values(sent, holding, type, path, ctx)

        {carried_settings, problems_cs} =
          carried_values(
            sent_settings,
            Map.get(holding, "_settings") || %{},
            type,
            path <> "._settings",
            ctx
          )

        # An item's conditions see its own fields, content and settings together.
        subs =
          Conditions.apply_to(subs, Map.merge(content_given, settings_given),
            required_when: ctx.mode == :strict
          )

        {content_subs, setting_subs} = Enum.split_with(subs, &(not &1.item_setting))

        {content, problems} =
          item_values(content_subs, content_given, stored_item, path, ctx, {%{}, []})

        {settings, problems_s} =
          item_values(
            setting_subs,
            settings_given,
            Map.get(stored_item, "_settings") || %{},
            path <> "._settings",
            ctx,
            {%{}, []}
          )

        problems =
          Enum.reverse(problems) ++
            Enum.reverse(problems_s) ++
            problems_c ++
            problems_cs ++
            retyped_item(holding, type, path, ctx) ++
            undefined_item_keys(content_given, content_subs, path, type, ctx.mode) ++
            undefined_item_keys(
              settings_given,
              setting_subs,
              path <> "._settings",
              type,
              ctx.mode
            )

        item =
          assemble_item(
            Map.merge(content, carried),
            Map.merge(settings, carried_settings),
            id,
            type
          )

        constraints =
          if problems == [] and not unchanged?(ctx.unchanged, item),
            do: FieldConstraints.check_row(type, Map.merge(content, settings), path),
            else: []

        case problems ++ constraints do
          [] -> {:ok, item}
          found -> {:errors, found}
        end

      :error ->
        {:errors, [{path <> "._settings", type.label, dgettext("errors", "must be an object")}]}
    end
  end

  # An item given another type keeps none of the values its old type held.
  defp retyped_item(%{"_type" => stored} = holding, %{name: name} = type, path, ctx)
       when stored != name do
    names = HeldSubFields.item_names(ctx.def, holding, ctx.env.held_subs)
    [{path, type.label, held_sub_error(names)}]
  end

  defp retyped_item(_holding, _type, _path, _ctx), do: []

  # An item's held values (`HeldSubFields`): the stored ones, which one the
  # writer sends must equal. A write that is no writer's payload carries what
  # the item holds.
  defp carried_values(sent, stored, type, path, %{mode: :strict, env: env}) do
    {held, _rest} = HeldSubFields.split(stored, type, env.held_subs)

    if Enum.all?(sent, fn {name, value} -> Map.get(held, name) == value end) do
      {held, []}
    else
      {held, [{path, type.label, held_sub_error(Map.keys(sent))}]}
    end
  end

  defp carried_values(sent, _stored, _type, _path, _ctx), do: {sent, []}

  defp item_settings(nil), do: {:ok, %{}}

  defp item_settings(%{} = settings) when not is_struct(settings),
    do: {:ok, stringify_keys(settings)}

  defp item_settings(_other), do: :error

  defp assemble_item(content, settings, id, type) do
    item = Map.merge(content, %{"_id" => id, "_type" => type.name})
    if settings == %{}, do: item, else: Map.put(item, "_settings", settings)
  end

  defp item_values(subs, given, stored, path, ctx, acc) do
    Enum.reduce(subs, acc, fn sub, acc ->
      sub_path = "#{path}.#{sub.name}"
      collect_item_value(item_value(sub, given, stored, sub_path, ctx), sub, sub_path, acc)
    end)
  end

  defp collect_item_value(:skip, _sub, _sub_path, acc), do: acc

  defp collect_item_value({:ok, value}, sub, _sub_path, {cleaned, problems}),
    do: {Map.put(cleaned, sub.name, value), problems}

  defp collect_item_value({:error, message}, sub, sub_path, {cleaned, problems}),
    do: {cleaned, [{sub_path, sub.label, message} | problems]}

  defp collect_item_value({:errors, found}, _sub, _sub_path, {cleaned, problems}),
    do: {cleaned, Enum.reverse(found, problems)}

  defp item_value(%{field_type: :flexible} = sub, given, stored, sub_path, ctx) do
    held =
      if ctx.unchanged == :all,
        do: :skip,
        else: {:rows, List.wrap(Map.get(stored, sub.name))}

    env = Map.put(ctx.env, :stored, nested_stored(ctx.env, sub))
    resolve_flexible(sub, Map.get(given, sub.name), sub_path, ctx.mode, held, env)
  end

  defp item_value(sub, given, _stored, _sub_path, ctx),
    do: sub_value(sub, Map.get(given, sub.name), ctx.env)

  # The nested list of the stored item this one is, for its held values.
  defp nested_stored(%{stored_item: item}, %{item_setting: true, name: name}),
    do: item |> Map.get("_settings") |> Kernel.||(%{}) |> Map.get(name)

  defp nested_stored(%{stored_item: item}, %{name: name}), do: Map.get(item, name)

  # A blank key no sub-field declares asks for nothing, as at the top level.
  defp undefined_item_keys(_given, _subs, _path, _type, mode) when mode in [:drop, :import],
    do: []

  defp undefined_item_keys(given, subs, path, type, :strict) do
    names = Enum.map(subs, & &1.name)

    given
    |> Enum.reject(fn {key, value} -> key in names or blank_item_value?(value) end)
    |> Enum.sort()
    |> Enum.map(fn {key, _value} ->
      {"#{path}.#{key}", type.label,
       dgettext("errors", "is not a field of the %{type} item type (fields: %{names})",
         type: type.name,
         names: Enum.join(Enum.sort(names), ", ")
       )}
    end)
  end

  # The field's own bounds, with the default cap standing in for a missing
  # `max_items`.
  defp flexible_bounds(items, def),
    do: within_bounds(items, Map.put(def, :max_items, flexible_max_items(def)))

  # Per item type: `max_items` (and `min_items`, once the field holds items).
  defp type_bounds(items, types, path) do
    counts = Enum.frequencies_by(items, & &1["_type"])

    Enum.flat_map(types, fn type ->
      count = Map.get(counts, type.name, 0)
      min = Map.get(type, :min_items)
      max = Map.get(type, :max_items)

      cond do
        is_integer(max) and count > max ->
          [
            {path, type.label,
             dngettext(
               "errors",
               "can have at most %{count} %{type} item (has %{has})",
               "can have at most %{count} %{type} items (has %{has})",
               max,
               type: type.name,
               has: count
             )}
          ]

        is_integer(min) and count < min ->
          [
            {path, type.label,
             dngettext(
               "errors",
               "needs at least %{count} %{type} item (has %{has})",
               "needs at least %{count} %{type} items (has %{has})",
               min,
               type: type.name,
               has: count
             )}
          ]

        true ->
          []
      end
    end)
  end

  defp fold(:skip, _def, cleaned, errors), do: {cleaned, errors}
  defp fold({:ok, value}, def, cleaned, errors), do: {Map.put(cleaned, def.name, value), errors}

  defp fold({:error, message}, def, cleaned, errors),
    do: {cleaned, [error(def, message) | errors]}

  defp fold({:errors, problems}, def, cleaned, errors),
    do: {cleaned, Enum.reverse(Enum.map(problems, &path_error(def, &1)), errors)}

  # The coerced value for a definition from a supplied `raw` (or its default):
  # `:skip` when blank-and-optional, or an error when blank-and-required.
  defp resolve(def, raw, read_opts) do
    blank? = &blank_for?(def, &1)
    raw = if blank?.(raw), do: def.default, else: raw

    cond do
      blank?.(raw) and def.required -> {:error, dgettext("errors", "is required")}
      blank?.(raw) -> :skip
      true -> coerce(raw, def, read_opts)
    end
  end

  # A flexible field (#2282) is a list of items; it is blank when it holds none.
  defp blank_for?(%{field_type: :flexible}, value), do: value in [nil, []]

  # A key/value list (#2278) has no parts: it is empty when it holds no pair,
  # or only pairs with neither key nor value. Never stored as `[]`.
  defp blank_for?(%{field_type: :key_value}, value) when is_list(value),
    do: Enum.all?(value, &blank_pair?/1)

  defp blank_for?(%{field_type: :key_value}, value) when is_map(value) and not is_struct(value),
    do: map_size(value) == 0

  # Business hours hold a list among their parts, the special dates: an entry
  # added and never filled in is no value either.
  defp blank_for?(%{field_type: :business_hours}, value)
       when is_map(value) and not is_struct(value),
       do: value |> BusinessHours.drop_blank_special() |> Map.values() |> Enum.all?(&blank?/1)

  # Blankness, per field type. A **composite** type (one declaring
  # `input_parts/1`, e.g. `:geolocation`) submits a map of parts, and an
  # untouched widget submits a map of blanks — that is the field being empty.
  #
  # This must NOT apply to every map. `:media`/`:reference` accept an
  # unresolved payload like `%{"id" => ""}`, which is *invalid*, not absent:
  # treating it as blank silently clears the field, or substitutes the
  # definition's default, where it used to return "must be an existing media
  # item".
  defp blank_for?(def, value) when is_map(value) and not is_struct(value) do
    if composite?(def), do: Enum.all?(Map.values(value), &blank?/1), else: false
  end

  # A gallery (`multiple` media) is blank when every entry is: the editor
  # always submits a leading `""` so that removing the last image still sends
  # the key, and an emptied gallery must clear rather than keep what it held.
  #
  # The same holds for a single media field handed a list (a value stored while
  # the field was a gallery — a working copy, a version, an API round-trip).
  #
  # A list of references (`multiple` reference) follows the same rule, for the
  # same reasons.
  defp blank_for?(%{field_type: type}, value)
       when type in [:media, :reference] and is_list(value),
       do: Enum.all?(value, &blank?/1)

  # So does a list of people (#2681) — but only a field that holds several:
  # a single person field sent `[]` is refused, as it always was, rather
  # than quietly cleared.
  defp blank_for?(%{field_type: :user, multiple: true}, value) when is_list(value),
    do: Enum.all?(value, &blank?/1)

  # An empty list sent to a single scalar field is not "no value" but a list
  # where one value goes (#2743): refused as a group sub-field refuses it.
  defp blank_for?(%{field_type: type} = def, [])
       when type in @scalar_list_types and not is_map_key(def, :multiple),
       do: false

  defp blank_for?(%{field_type: type, multiple: multiple}, [])
       when type in @scalar_list_types and multiple != true,
       do: false

  # A multiple select's picker, a list of phrases and every other scalar list
  # post the same leading `""`, so the same rule — and a single one handed a
  # list follows it too.
  defp blank_for?(%{field_type: type}, value)
       when type in @scalar_list_types and is_list(value),
       do: Enum.all?(value, &blank?/1)

  defp blank_for?(_def, value), do: blank?(value)

  defp blank_pair?(%{} = pair) when not is_struct(pair),
    do: pair |> Map.values() |> Enum.all?(&blank?/1)

  defp blank_pair?(other), do: blank?(other)

  defp composite?(%{field_type: type} = def) do
    case KilnCMS.CMS.FieldTypes.get(type) do
      nil ->
        false

      module ->
        Code.ensure_loaded?(module) and function_exported?(module, :input_parts, 1) and
          module.input_parts(def) != []
    end
  end

  # Tenant-aware dispatch: only `:media`/`:reference` resolve records (and so need
  # the writing tenant and actor); every other field type coerces purely from its
  # value, so it delegates to the type-only `coerce/2` below.
  defp coerce(value, %{field_type: :media, multiple: true} = def, read_opts) do
    with {:ok, items} <- coerce_gallery(value, read_opts),
         do: within_bounds(items, def)
  end

  defp coerce(value, %{field_type: :reference, multiple: true} = def, read_opts) do
    with {:ok, items} <- coerce_reference_list(value, def, read_opts),
         do: within_bounds(items, def)
  end

  # A single media field handed a gallery list keeps its first item — the same
  # answer `SyncFieldValues` gives when a gallery is narrowed, so a working copy
  # or a version saved before the flip still promotes and restores.
  defp coerce(value, %{field_type: :media} = def, read_opts) when is_list(value),
    do: value |> Enum.reject(&blank?/1) |> List.first() |> coerce_media(def, read_opts)

  defp coerce(value, %{field_type: :media} = def, read_opts),
    do: coerce_media(value, def, read_opts)

  # A single reference handed a list (stored while the field was multiple)
  # keeps its first item, as a single media field does.
  defp coerce(value, %{field_type: :reference} = def, read_opts) when is_list(value),
    do: value |> Enum.reject(&blank?/1) |> List.first() |> coerce_reference(def, read_opts)

  defp coerce(value, %{field_type: :reference} = def, read_opts),
    do: coerce_reference(value, def, read_opts)

  # A single `:user` field handed a list (stored while it held several
  # people, #2681) keeps its first person, as a single media field does.
  defp coerce(value, %{field_type: :user}, read_opts) when is_list(value),
    do: value |> Enum.reject(&blank?/1) |> List.first() |> coerce_user(read_opts)

  defp coerce(value, %{field_type: :user}, read_opts), do: coerce_user(value, read_opts)

  defp coerce(value, %{field_type: :select, multiple: true} = def, _read_opts) do
    with {:ok, terms} <- coerce_terms(value, def), do: within_bounds(terms, def)
  end

  defp coerce(value, %{field_type: :string, multiple: true} = def, _read_opts) do
    with {:ok, items} <- coerce_phrases(value), do: within_bounds(items, def)
  end

  # A typed list (`ScalarLists.typed/0`: numbers, dates, links, …): each item
  # coerced as the single field would coerce it, then counted.
  defp coerce(value, %{field_type: type, multiple: true} = def, _read_opts)
       when type in @typed_list_types do
    with {:ok, items} <- coerce_items(value, def), do: within_bounds(items, def)
  end

  # An empty list on a single scalar field (`blank_for?/2` leaves it): a list
  # where one value goes (#2743), with no first item to keep.
  defp coerce([], %{field_type: type}, _read_opts) when type in @scalar_list_types,
    do: {:error, FieldValue.not_single()}

  # A single scalar field handed a list (stored while the field was multiple —
  # a working copy, a restored version — or an API client sending an array)
  # keeps its first item, as a single media field does, rather than
  # stringifying the whole list into one value.
  defp coerce(value, %{field_type: type} = def, _read_opts)
       when type in @scalar_list_types and is_list(value) do
    case value |> Enum.reject(&blank?/1) |> List.first() do
      item when is_binary(item) or is_number(item) ->
        coerce(item, def)

      other ->
        {:error,
         dgettext("errors", "must be a single value (got %{value})", value: inspect(other))}
    end
  end

  defp coerce(value, def, _read_opts), do: coerce(value, def)

  # A console account (#2044): the user's id, which must name one of the
  # writing site's people — an admin, or a member with any role
  # (`Scoping.users_with_tier/2`, the roster the editor's picker offers).
  # Stored as the bare id; the field is private, so it is never delivered.
  # A stored id round-trips; an account removed from the site since is
  # refused on the next write of the field, as a deleted reference target is.
  defp coerce_user(value, read_opts) do
    with {:ok, id} <- extract_id(value),
         true <- site_person?(id, read_opts[:tenant]) do
      {:ok, id}
    else
      _ ->
        {:error,
         dgettext(
           "errors",
           "must be a person on this site (they may have been removed from it, or their account erased)"
         )}
    end
  end

  # A list of people (#2681, `KilnCMS.CMS.PeopleLists`): ids in the writer's
  # order, a repeat kept once where it first appears. An id the field already
  # `stored` is kept even if that person has left the site since (the editor
  # shows them as "Unavailable"); every id the write adds must be one of the
  # site's people, read once for the whole list. The first one that is not is
  # named by its position.
  defp coerce_people(value, def, read_opts, stored) do
    items = value |> List.wrap() |> Enum.reject(&blank?/1)
    # Only an id can be held over: a stored value that is no id (text left
    # by a retype from a text field) is checked like any new one.
    kept =
      stored
      |> KilnCMS.CMS.PeopleLists.ids()
      |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))

    with {:ok, ids} <- people_ids(items) do
      ids = Enum.uniq(ids)
      added = Enum.reject(ids, &(&1 in kept))

      case first_stranger(ids, added, read_opts[:tenant]) do
        nil -> within_bounds(ids, def)
        index -> {:error, not_a_person(index + 1)}
      end
    end
  end

  defp people_ids(items) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, position}, {:ok, acc} ->
      case extract_id(item) do
        {:ok, id} -> {:cont, {:ok, [String.trim(id) | acc]}}
        :error -> {:halt, {:error, not_a_person(position)}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  # Names both ways someone leaves a site's people, never which one applies:
  # saying it would tell an editor what happened to an account.
  defp not_a_person(position),
    do:
      dgettext(
        "errors",
        "%{item} must be a person on this site (they may have been removed from it, or their account erased)",
        item: list_item(position, nil)
      )

  # The index of the first id the write adds that is not one of the site's
  # people; the roster is read only when the write adds someone.
  defp first_stranger(_ids, [], _tenant), do: nil

  defp first_stranger(ids, added, tenant) do
    roster = roster_ids(tenant)
    Enum.find_index(ids, &(&1 in added and not MapSet.member?(roster, &1)))
  end

  defp roster_ids(tenant) do
    tenant
    |> KilnCMS.Accounts.Scoping.users_with_tier([:admin, :editor, :viewer])
    |> MapSet.new(& &1.id)
  end

  @doc false
  def site_person?(id, tenant) do
    tenant
    |> KilnCMS.Accounts.Scoping.users_with_tier([:admin, :editor, :viewer])
    |> Enum.any?(&(&1.id == id))
  end

  @doc """
  One item of a typed list (`KilnCMS.CMS.ScalarLists.typed/0`) as the list
  would store it — `{:ok, value}` or `{:error, message}` — so the content
  editor can tell that a date-time picked as `T10:00` repeats a stored
  `T10:00:00` (#2289). Any other definition gets the item back unchanged.
  """
  @spec coerce_item(map(), term()) :: {:ok, term()} | {:error, String.t()}
  def coerce_item(%{field_type: type} = definition, item) when type in @typed_list_types,
    do: coerce(item, Map.put(definition, :multiple, false))

  def coerce_item(_definition, item), do: {:ok, item}

  # --- coercion to JSON-native values ----------------------------------------

  # The type-only coercion every field type shares with filter operands
  # (`KilnCMS.CMS.FieldValue`).
  defp coerce(value, def), do: FieldValue.coerce(value, def)

  # A multiple select's terms: each a string (a number is taken as its text),
  # trimmed, blanks and repeats dropped, order kept. Each must be one of the
  # `options` unless the field takes terms of its own (`allow_custom`), and
  # none may be a JSON-encoded list — the string form this type replaces, which
  # an old client sending `"[\"a\",\"b\"]"` would otherwise store as one
  # term named after the whole list.
  defp coerce_terms(value, def) do
    terms =
      value
      |> List.wrap()
      |> Enum.reject(&blank?/1)

    case Enum.find(terms, &(not (is_binary(&1) or is_number(&1)))) do
      nil ->
        terms
        |> Enum.map(&FieldDefinition.option_value(def, &1 |> to_string() |> String.trim()))
        |> Enum.uniq()
        |> check_terms(def)

      other ->
        {:error,
         dgettext("errors", "must be a list of terms (got %{value})", value: inspect(other))}
    end
  end

  # A list of phrases (`multiple` `:string`, "Symptoms"): the terms rules
  # without a vocabulary — and an item holding several lines is several
  # items, so a pasted list (or an API client's `"a\nb"`) splits rather than
  # storing one item with line breaks in it. `\R` needs the `u` flag: without
  # it `:re` reads bytes, takes 0x85 (NEL) for a line break, and splits inside
  # any character whose UTF-8 holds that byte (內 is E5 85 A7), leaving invalid
  # UTF-8 that fails the write.
  defp coerce_phrases(value) do
    with {:ok, items} <- coerce_terms(value, %{allow_custom: true, options: []}) do
      items
      |> Enum.flat_map(&String.split(&1, ~r/\R/u))
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> then(&{:ok, &1})
    end
  end

  # A typed list's items: blanks dropped, a string item holding several lines
  # split into one item per line (as a list of phrases is), each coerced by
  # the single field's own rules (`multiple: false` — a built-in such as
  # `:email` goes through its module's `cast/2`), repeats dropped *after*
  # coercion (so `#FFF` and `#ffffff` are one colour) unless the type keeps
  # them (numbers), order kept. An item that is not a string or a number, or
  # a string holding a JSON-encoded list, is refused rather than stored.
  defp coerce_items(value, %{field_type: type} = def) do
    raw = value |> List.wrap() |> Enum.reject(&blank?/1)
    {_items, others} = Enum.split_with(raw, &(is_binary(&1) or is_number(&1)))

    cond do
      others != [] ->
        {:error,
         dgettext("errors", "must be a list of values (got %{value})", value: inspect(hd(others)))}

      Enum.any?(raw, &json_list?(trim_item(&1))) ->
        {:error,
         dgettext("errors", "holds a JSON-encoded list — send the items as a list instead")}

      true ->
        coerce_each(raw, Map.put(def, :multiple, false), ScalarLists.distinct?(type))
    end
  end

  # Each item coerced as the single field (`single`) would coerce it, in
  # order, a repeat dropped where `distinct?` (keeping where it first
  # appears); the first refusal is named by its position. An item must
  # coerce to one string or one number: a plugin type's `cast/2` (#2680)
  # answering a map or a list for an item refuses the write rather than
  # storing a value no list filter or schema describes.
  #
  # The position is the one the item would have in the list as stored,
  # counting from 1 — one per line, blanks and repeats left out — so it is
  # the `item N` a value rule names for the same item
  # (`FieldConstraints.check_item/4`, #2683).
  defp coerce_each(raw, single, distinct?) do
    raw
    |> Enum.flat_map(&split_item/1)
    |> Enum.reduce_while({:ok, [], 0, MapSet.new()}, fn item, {:ok, acc, count, seen} ->
      position = count + 1

      case coerce(item, single) do
        {:ok, coerced} when is_binary(coerced) or is_number(coerced) ->
          {:cont, keep_item(coerced, {:ok, acc, count, seen}, distinct?)}

        {:ok, other} ->
          note_non_scalar(single, other)

          {:halt,
           {:error,
            {:item, position,
             dgettext("errors", "must be one value: the field type returned %{value}",
               value: inspect(other)
             )}}}

        {:error, message} ->
          {:halt, {:error, {:item, position, message}}}
      end
    end)
    |> case do
      {:ok, items, _count, _seen} -> {:ok, Enum.reverse(items)}
      {:error, _message} = error -> error
    end
  end

  # A coerced item joins the list, unless the list is distinct and already
  # holds it (the first occurrence stays, as `Enum.uniq/1` keeps it).
  defp keep_item(item, {:ok, acc, count, seen}, false), do: {:ok, [item | acc], count + 1, seen}

  defp keep_item(item, {:ok, acc, count, seen} = state, true) do
    if MapSet.member?(seen, item),
      do: state,
      else: {:ok, [item | acc], count + 1, MapSet.put(seen, item)}
  end

  # Say once per field type module, not once per write, that its `cast/2`
  # answers something a list item cannot be: the plugin's bug, which every
  # write of such a list will keep refusing until it is fixed.
  defp note_non_scalar(%{field_type: type}, value) do
    module = KilnCMS.CMS.FieldTypes.get(type)
    key = {__MODULE__, :non_scalar_item, module}

    if module && :persistent_term.get(key, false) == false do
      :persistent_term.put(key, true)

      Logger.warning(
        "custom_fields: #{inspect(module)}.cast/2 returned #{inspect(value)} for one item " <>
          "of a #{type} list; a list item must be one string or number, so the write was refused"
      )
    end

    :ok
  end

  defp split_item(item) when is_binary(item) do
    item
    |> String.split(~r/\R/u)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_item(item), do: [item]

  defp trim_item(item) when is_binary(item), do: String.trim(item)
  defp trim_item(item), do: item

  defp check_terms(terms, def) do
    line = KilnCMS.Limits.line()

    cond do
      Enum.any?(terms, &json_list?/1) ->
        {:error,
         dgettext("errors", "holds a JSON-encoded list — send the terms as a list instead")}

      Enum.any?(terms, &(String.length(&1) > line)) ->
        {:error, dgettext("errors", "has a term longer than %{line} characters", line: line)}

      not Map.get(def, :allow_custom, false) and Enum.any?(terms, &(&1 not in def.options)) ->
        stray = Enum.reject(terms, &(&1 in def.options))

        {:error,
         dgettext("errors", "has terms that are not allowed options: %{terms}",
           terms: Enum.join(stray, ", ")
         )}

      true ->
        {:ok, terms}
    end
  end

  defp json_list?("[" <> _ = term), do: match?({:ok, list} when is_list(list), Jason.decode(term))
  defp json_list?(_term), do: false

  # A media field: the editor submits a MediaItem id; the stored value is a
  # snapshot (`KilnCMS.Media.Snapshot`: id, url, alt, dimensions, focal point,
  # variants) resolved at write time, so delivery needs no extra lookup — the
  # same embed-at-write-time stance image blocks take. Re-saving refreshes the
  # snapshot (see that module for what else does). Accepts a previously stored map too
  # (API writers may round-trip the stored shape). Scoped to the writing tenant
  # so a media reference can't point across sites (epic #336).
  defp coerce_media(value, _def, read_opts) do
    with {:ok, id} <- extract_id(value),
         {:ok, media} <- KilnCMS.CMS.get_media_item(id, read_opts) do
      {:ok, KilnCMS.Media.Snapshot.of(media)}
    else
      _ -> {:error, dgettext("errors", "must be an existing media item")}
    end
  end

  # A gallery media field (`multiple: true`): an ordered list of the same
  # snapshots a single media field stores, one per picked item. Order is the
  # editor's — it is the order the gallery renders in. Blanks (the editor's
  # leading `""`) drop out, and an item picked twice is kept once, where it
  # first appears. A lone id or snapshot is accepted as a one-item gallery, so a
  # writer that predates the flag still lands a valid value. Any id that does
  # not resolve fails the whole field rather than quietly shortening it.
  defp coerce_gallery(value, read_opts) do
    items = value |> List.wrap() |> Enum.reject(&blank?/1)

    with {:ok, ids} <- gallery_ids(items),
         {:ok, by_id} <- read_media(ids, read_opts),
         :ok <- all_found(ids, by_id) do
      {:ok,
       ids
       |> Enum.uniq()
       |> Enum.map(&by_id[&1])
       |> Enum.map(&KilnCMS.Media.Snapshot.of/1)}
    end
  end

  defp gallery_ids(items) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, position}, {:ok, acc} ->
      with {:ok, id} <- extract_id(item), {:ok, uuid} <- Ecto.UUID.cast(id) do
        {:cont, {:ok, [uuid | acc]}}
      else
        _ -> {:halt, {:error, missing_message(position, item)}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  # One read for the whole gallery, not one per image: this runs on every
  # editor validate, i.e. per keystroke. Read as the caller, under the writing
  # tenant, exactly as a single media field's `get_media_item` is.
  defp read_media([], _read_opts), do: {:ok, %{}}

  defp read_media(ids, read_opts) do
    query = Ash.Query.filter(KilnCMS.CMS.MediaItem, id in ^ids)

    case KilnCMS.CMS.list_media_items(Keyword.put(read_opts, :query, query)) do
      {:ok, items} -> {:ok, Map.new(items, &{&1.id, &1})}
      {:error, _error} -> {:error, dgettext("errors", "must only contain existing media items")}
    end
  end

  # Name the image that failed — the editor still shows its tile from the
  # stored snapshot, so "one of them" leaves the writer guessing which.
  defp all_found(ids, by_id) do
    case Enum.find_index(ids, &(not Map.has_key?(by_id, &1))) do
      nil -> :ok
      index -> {:error, missing_message(index + 1, Enum.at(ids, index))}
    end
  end

  defp missing_message(position, item) do
    case extract_id(item) do
      {:ok, id} ->
        dgettext(
          "errors",
          "image %{position} (%{id}) is not an existing media item — remove it from the gallery",
          position: position,
          id: id
        )

      :error ->
        dgettext(
          "errors",
          "image %{position} is not an existing media item — remove it from the gallery",
          position: position
        )
    end
  end

  @doc """
  The ids a stored media or reference value holds, in order: a list (gallery,
  list of references) or a single snapshot, as snapshots or bare ids, blanks
  dropped. One rule for every reader of the stored shape (the editor, the
  translation lock).
  """
  @spec snapshot_ids(term()) :: [String.t()]
  def snapshot_ids(value) do
    value
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"id" => id} when is_binary(id) and id != "" -> [id]
      id when is_binary(id) and id != "" -> [id]
      _blank -> []
    end)
  end

  # A content reference: resolves the target id against the field's declared
  # target type (compiled or dynamic) and stores a snapshot
  # (`%{"id", "type", "slug", "title"}`) — id/type are the stable keys
  # consumers fetch fresh content with; slug/title are display labels that may
  # go stale until the next save. Scoped to the writing tenant so a reference
  # can't point across sites (epic #336).
  #
  # A field that allows several types (`target_types`, R2) needs the input to
  # say which one it names — `%{"id", "type"}`, which a stored snapshot already
  # is. With one allowed type a bare id is enough, and a `"type"` the input
  # carries is not consulted, exactly as before R2.
  #
  # `{:kept, snapshot}` is a stored value put back for a writer who cannot see it
  # (`HiddenReferences`), so there is nothing to read as them.
  defp coerce_reference({:kept, snapshot}, _def, _read_opts), do: {:ok, snapshot}

  defp coerce_reference(value, def, read_opts) do
    allowed = FieldDefinition.reference_targets(def)

    with {:ok, id} <- extract_id(value),
         {:type, {:ok, target}} <- {:type, item_type(value, allowed)},
         ct when not is_nil(ct) <- KilnCMS.CMS.ContentTypes.get(target),
         {:ok, record} <- KilnCMS.CMS.ContentTypes.get_record(ct, id, read_opts) do
      {:ok, reference_snapshot(record, target)}
    else
      {:type, {:error, reason}} ->
        {:error, type_message(reason, allowed)}

      _ ->
        {:error,
         dgettext("errors", "must be an existing %{types} record", types: types_label(allowed))}
    end
  end

  defp reference_snapshot(record, type),
    do: %{"id" => record.id, "type" => type, "slug" => record.slug, "title" => record.title}

  # Which allowed type an input item names. One allowed type is the answer
  # whatever the item says; several need the item to name one of them.
  defp item_type(_item, []), do: {:ok, nil}
  defp item_type(_item, [only]), do: {:ok, only}

  defp item_type(item, allowed) do
    case given_type(item) do
      nil -> {:error, :untyped}
      type -> if type in allowed, do: {:ok, type}, else: {:error, {:not_allowed, type}}
    end
  end

  defp given_type(%{"type" => type}) when is_binary(type) and type != "", do: type
  defp given_type(_item), do: nil

  defp type_message(:untyped, allowed),
    do:
      dgettext("errors", "must say which type of content it links to (one of: %{types})",
        types: Enum.join(allowed, ", ")
      )

  defp type_message({:not_allowed, type}, allowed),
    do:
      dgettext("errors", "can't link to %{type} — this field links to %{types}",
        type: type,
        types: Enum.join(allowed, ", ")
      )

  defp types_label([]), do: dgettext("errors", "content")

  defp types_label(allowed),
    do: Enum.join(allowed, " " <> dgettext("errors", "or") <> " ")

  # A list of references (`multiple: true`): an ordered list of the same
  # snapshots a single reference stores. Order is the writer's. Unlike a
  # gallery, a target named twice is an error rather than quietly kept once —
  # a list of references is an editorial choice per item (and, from R3, carries
  # per-link data), so the writer is told which one repeats. A lone id or
  # snapshot is a one-item list; any id that does not resolve fails the field.
  # On a field that allows several types every item names its own, and the
  # list may mix them.
  #
  # The messages are for an editor, not a developer: an item is named by its
  # title wherever one is known (the record's, or the stale snapshot's), and by
  # its id only when there is nothing else to call it.
  defp coerce_reference_list(value, def, read_opts) do
    allowed = FieldDefinition.reference_targets(def)
    items = value |> List.wrap() |> Enum.reject(&blank?/1)
    given = Enum.reject(items, &match?({:kept, _snapshot}, &1))

    with {:ok, picked} <- reference_ids(given, allowed),
         {:ok, by_id} <- read_references(picked, read_opts),
         :ok <- no_repeats(picked, by_id),
         :ok <- all_resolved(picked, by_id) do
      picked
      |> Enum.map(fn {id, type, _title} -> reference_snapshot(by_id[id], type) end)
      |> beside_kept(items)
    end
  end

  # The resolved references in `items`' order, with the ones put back for a
  # writer who cannot see them (`coerce_reference/3`) where they stand.
  defp beside_kept(resolved, items) do
    {all, []} =
      Enum.map_reduce(items, resolved, fn
        {:kept, snapshot}, resolved -> {snapshot, resolved}
        _given, [snapshot | resolved] -> {snapshot, resolved}
      end)

    {:ok, all}
  end

  # `{uuid, type, title}` per item — the title a snapshot carried, if it was one.
  defp reference_ids(items, allowed) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, position}, {:ok, acc} ->
      label = item_label(item, snapshot_title(item))

      with {:ok, id} <- extract_id(item),
           {:ok, uuid} <- Ecto.UUID.cast(id),
           {:ok, type} <- item_type(item, allowed) do
        {:cont, {:ok, [{uuid, type, snapshot_title(item)} | acc]}}
      else
        {:error, :untyped} ->
          {:halt, {:error, untyped(position, label, allowed)}}

        {:error, {:not_allowed, type}} ->
          {:halt, {:error, not_allowed(position, label, type, allowed)}}

        _ ->
          {:halt, {:error, unresolved(position, label)}}
      end
    end)
    |> case do
      {:ok, picked} -> {:ok, Enum.reverse(picked)}
      error -> error
    end
  end

  defp no_repeats(picked, by_id) do
    ids = Enum.map(picked, &elem(&1, 0))

    case ids -- Enum.uniq(ids) do
      [] ->
        :ok

      [id | _] ->
        {_id, _type, title} = Enum.find(picked, &(elem(&1, 0) == id))
        record_title = by_id |> Map.get(id, %{}) |> Map.get(:title)

        {:error,
         dgettext("errors", "lists %{item} twice — each item can only be added once",
           item: item_label(id, record_title || title) || ""
         )}
    end
  end

  defp all_resolved(picked, by_id) do
    case Enum.find_index(picked, fn {id, _type, _title} -> not Map.has_key?(by_id, id) end) do
      nil ->
        :ok

      index ->
        {id, _type, title} = Enum.at(picked, index)
        {:error, unresolved(index + 1, item_label(id, title))}
    end
  end

  # One read per target type (one in all for a single-type field — this runs on
  # every editor validate), as the caller and under the writing tenant — the
  # same reach a single reference's `get_record` has, so a list cannot name
  # what a single field could not. An id is found only among the records of
  # the type its item named.
  defp read_references(picked, read_opts) do
    picked
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.reduce_while({:ok, %{}}, fn {type, ids}, {:ok, acc} ->
      case read_references(type, ids, read_opts) do
        {:ok, found} -> {:cont, {:ok, Map.merge(acc, found)}}
        error -> {:halt, error}
      end
    end)
  end

  defp read_references(type, ids, read_opts) do
    case KilnCMS.CMS.ContentTypes.get(type) do
      nil ->
        {:error, dgettext("errors", "links to a content type that no longer exists")}

      _ct ->
        records =
          KilnCMS.CMS.ContentTypes.list!(
            type,
            Keyword.put(read_opts, :query,
              filter: [id: [in: ids]],
              select: [:id, :slug, :title]
            )
          )

        {:ok, Map.new(records, &{&1.id, &1})}
    end
  rescue
    error ->
      Scoping.raise_unreadable(error)
      {:error, dgettext("errors", "could not be checked — try saving again")}
  end

  defp snapshot_title(%{"title" => title}) when is_binary(title) and title != "", do: title
  defp snapshot_title(_item), do: nil

  # `“Title”` when there is one, else the id as given, else nothing.
  defp item_label(_item, title) when is_binary(title), do: "“#{title}”"

  defp item_label(item, nil) do
    case extract_id(item) do
      {:ok, id} -> "(#{id})"
      :error -> nil
    end
  end

  # A list of references' item, named by its position from 1 and, when it
  # has one, its title or id: `item 2 “Mint”`.
  defp list_item(position, nil), do: dgettext("errors", "item %{position}", position: position)

  defp list_item(position, label),
    do: dgettext("errors", "item %{position} %{label}", position: position, label: label)

  defp untyped(position, label, allowed),
    do:
      dgettext("errors", "%{item} doesn't say which type of content it is (one of: %{types})",
        item: list_item(position, label),
        types: Enum.join(allowed, ", ")
      )

  defp not_allowed(position, label, type, allowed),
    do:
      dgettext(
        "errors",
        "%{item} is of type %{type}, which this field can't link to — it links to %{types}",
        item: list_item(position, label),
        type: type,
        types: Enum.join(allowed, ", ")
      )

  defp unresolved(position, label),
    do:
      dgettext(
        "errors",
        "%{item} no longer exists or can't be linked — remove it from the list",
        item: list_item(position, label)
      )

  # `min_items` / `max_items` on a list field. Only a field that holds items
  # reaches here — an emptied optional field is `:skip`ped before coercion, and
  # `required` is what asks for at least one.
  defp within_bounds(items, def) do
    count = length(items)
    min = Map.get(def, :min_items)
    max = Map.get(def, :max_items)

    cond do
      is_integer(min) and count < min ->
        {:error,
         dngettext(
           "errors",
           "needs at least %{count} item (has %{has})",
           "needs at least %{count} items (has %{has})",
           min,
           has: count
         )}

      is_integer(max) and count > max ->
        {:error,
         dngettext(
           "errors",
           "can have at most %{count} item (has %{has})",
           "can have at most %{count} items (has %{has})",
           max,
           has: count
         )}

      true ->
        {:ok, items}
    end
  end

  defp extract_id(%{"id" => id}) when is_binary(id) and id != "", do: {:ok, id}
  defp extract_id(id) when is_binary(id), do: {:ok, id}
  defp extract_id(_other), do: :error

  # --- helpers ---------------------------------------------------------------

  # Type-independent blankness. Maps are handled by `blank_for?/2`, which knows
  # the definition — an empty map is only "no value" for a composite type.
  defp blank?(%{} = value) when not is_struct(value), do: map_size(value) == 0

  defp blank?(value), do: value in [nil, ""] or (is_binary(value) and String.trim(value) == "")

  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  # A key the registry does not declare. The message lists what the type DOES
  # define: the mistake is nearly always a typo or a name that drifted from the
  # definition, and the answer is right there in the list.
  defp undefined_error(key, defs) do
    defined =
      case Enum.map(defs, & &1.name) |> Enum.sort() do
        [] ->
          dgettext("errors", "this content type defines no custom fields")

        names ->
          dgettext("errors", "defined fields: %{names}", names: Enum.join(names, ", "))
      end

    InvalidAttribute.exception(
      field: :custom_fields,
      message:
        dgettext("errors", "\"%{key}\" is not a defined custom field (%{defined})",
          key: key,
          defined: defined
        ),
      value: key
    )
  end

  # A problem inside a group, named in the message by its path rather than
  # the field's name. `value` stays the group's name: it is what the editor
  # files a custom-field error under.
  defp path_error(def, {_path, _label, {:full, text}}) do
    InvalidAttribute.exception(field: :custom_fields, message: text, value: def.name)
  end

  defp path_error(def, {path, label, message}) do
    InvalidAttribute.exception(
      field: :custom_fields,
      message: compose("#{label} (#{path})", message),
      value: def.name
    )
  end

  defp error(def, message) do
    InvalidAttribute.exception(
      field: :custom_fields,
      message: compose("#{def.label} (#{def.name})", message),
      value: def.name
    )
  end

  # A message completing the field it is about (#3324): `Scores (scores) must
  # be at most 10`. A list item's coercion error (`coerce_each/3`) names the
  # item the way a value rule does (`FieldConstraints.item_label/2`), so one
  # list reports both in the same words in every locale.
  defp compose(field, {:item, position, message}),
    do: compose(FieldConstraints.item_label(field, position), message)

  defp compose(field, message),
    do: dgettext("errors", "%{field} %{message}", field: field, message: message)
end
