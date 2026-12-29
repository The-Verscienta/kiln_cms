defmodule KilnCMS.CMS.FieldSync do
  @moduledoc """
  Config-sync for custom fields (#2288): export every `FieldDefinition` of a
  site (and the admin-defined `TypeDefinition`s that own some of them) to a
  versioned JSON document, and import such a document into another site or
  environment with a diff and a dry run first.

  Moving a model from staging to production used to mean redoing it by hand.
  This moves the *definitions* — never content. It runs through the same
  `FieldDefinition` / `TypeDefinition` actions an admin's click does, so every
  validation, change and policy applies (validation constraints, conditional
  rules, private fields, …), and **nothing here issues DDL**: fields are rows,
  and the schema changes of a release stay migrations.

  ## The document

      {
        "format": "kiln-field-definitions",
        "version": 1,
        "owners": [
          {"kind": "compiled", "type": "page", "fields": [ … ], "sections": [ … ]},
          {"kind": "dynamic", "type": "recipe", "definition": { … }, "fields": [ … ],
           "sections": [ … ]}
        ]
      }

  A field carries **every** attribute its create action accepts (the list is
  read from the action, so an attribute added later is covered without
  touching this module) except the four owner ids, which become the nesting:
  a `:reference` field holds its link fields under `"link_fields"`, a
  `:group` its sub-fields under `"group_fields"`, and a `:flexible` field its
  item types under `"item_types"` (each an ordinary `:group` entry, itself
  holding `"group_fields"`, so a flexible sub-field nests its own
  `"item_types"` down to the depth cap). A key a hand-written file
  leaves out takes the attribute's default, so a file means the same thing to
  every environment, except where the stored value is one a newer release wrote
  and this one does not know (#3890): that one is kept unless the file names
  another. Role and membership field *grants* are not field
  attributes — they live on roles and are not part of this document; a
  role's travel in a document of their own (`KilnCMS.CMS.FieldGrantSync`).

  A reference field's `selection` (which records it may add, #2285) is **not**
  part of the document either: it names tag and category ids, which are per
  site, and fields of its target types that this import may not have created
  yet. An import neither writes it, changes it nor clears it, so what an
  environment configured survives; a file that carries a `"selection"` key is
  refused like any unknown key.

  An owner's `"sections"` lists how its sections are laid out in the editor
  (`KilnCMS.CMS.FieldSection`, #2280): `name`, `display` and `initially`, one
  entry per stored layout of a section some field of the owner carries. A
  section with no entry is the default accordion, so the export leaves out a
  layout at the defaults, and an entry at the defaults stores nothing: it
  removes the row its section has, if any, with or without `prune?`. An
  entry for a section no top-level field carries once the import is done
  (no field in the file, nor a stored one it keeps) is refused (#2881): it
  would lay nothing out until a later field inherited it. A field the import
  moves out of a section, or deletes, takes the section's layout with it
  when no other field carries the section. The key is optional on
  import: an owner without it (a file written before layouts existed) leaves
  that owner's layouts as they are, even with `prune?: true`; an owner with
  it, `[]` included, declares all its layouts. A file this release writes
  cannot be imported by a release that predates #2280 (and a file with a
  `:flexible` field's `"item_types"` or an `"item_setting": true` key cannot be
  imported by one that predates #2282; `"item_setting"` is left out of the file
  when it is `false`, so a site with no flexible fields exports the same file as
  before; `"edit_inline"` (#2283) is left out the same way unless it is `true`, and so is `"deliver_llm"` (#2282); a file with it cannot be imported by a release that predates it): every field carries
  `"width"`, a key such a release refuses as unknown. The same holds, from
  #2432, for `"step"`, `"prefix"` and `"suffix"` (a number's editor options,
  `null` when unset); a file without them still imports unchanged. A file
  with a group or item-type sub-field's `"widget"` set (#2673) cannot be
  imported by a release that predates it: such a release offers a sub-field no
  editor input and refuses the widget. The same holds, from #3944, for a
  number or reference sub-field's `"widget"` and for any on a link field.

  ## Import

  `import_doc/2` plans first: each field is a `:create`, an `:update` (with the
  attributes that differ), `:unchanged` or — only with `prune?: true` —
  `:delete`, matched by owner and name. A dry run (the default) also runs the
  whole apply inside a transaction it then rolls back, so a field the real run
  would refuse (a bad regex, a condition naming a missing sibling) is reported
  now. An apply is one transaction: any refusal writes nothing.

  Importing the same file twice changes nothing the second time.

  **Dropping data needs a flag.** A field that is deleted (a rename in the
  file is a delete plus a create) or that stops being a list while records hold
  a value under its name is *blocked*: nothing is written unless
  `allow_data_loss?: true`. The check is one existence query per such field; a
  link or group sub-field is judged by its parent's key. A check that fails, or
  a field whose records can't be found, counts as holding values.

  **A changed type converts the values** (`KilnCMS.CMS.FieldRetype`, #3881). The
  plan converts them all without storing any, and counts what would be lost:

    * nothing: the change goes ahead without the flag;
    * something: it is blocked, with the numbers. With `allow_data_loss?: true`
      the change may lose that much and no more, so an import is refused if
      there is more to lose by the time it runs. The numbers are part of the
      `digest/1`: a plan shown with others is stale;
    * it can't be told (the records can't be reached, or a plugin type's cast
      fails): an error of the plan, which no flag overrides.

  A plain text field made formatted (`"format": "rich"`, or the key left out)
  converts its values the same way.

  An import with such a change may hold its transaction as long as the change
  itself may (`Changes.SyncFieldValues.retype_timeout/0`).

  Without `prune?` a field absent from the file is left alone (and listed).
  An admin-defined type the file does not list is archived only with
  `prune_types?: true` (#2440), a flag of its own because `prune?` acts only
  inside the owners the file lists. Archiving is the type's own destroy, a
  soft delete: its entries and fields stay stored and the trash restores it.
  A type with entries is *blocked* like a field holding values, since its
  entries leave the site. Compiled types are never touched.

  Admin only: both directions need the actor to be able to define fields.
  """

  alias KilnCMS.AfterCommit
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ClearWidget
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldGrantSync
  alias KilnCMS.CMS.FieldSection
  alias KilnCMS.CMS.FieldValueLock
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.CMS.SectionLayouts
  alias KilnCMS.CMS.TypeDefinition
  alias KilnCMS.CMS.Validations.DefaultSource
  alias KilnCMS.Repo

  @format "kiln-field-definitions"
  @version 1

  @owner_keys ~w(content_type type_definition_id link_of_id group_of_id flex_of_id)a
  # Attributes of a field that belong to one site and are not synced (#2285):
  # `selection` names tag and category ids, which differ per site, and fields
  # of its targets that this import may not have created yet.
  @site_keys ~w(selection)a
  @rules ~w(visible_when required_when)
  # An item type (#2282) is a `:group` row owned by its flexible field
  # (`flex_of_id`), listed under it as `"item_types"`; its own sub-fields are
  # its `"group_fields"`, and one of them may be a flexible field in turn.
  @child_lists [
    {"link_fields", :reference},
    {"group_fields", :group},
    {"item_types", :flexible}
  ]
  @section_owner_keys ~w(content_type type_definition_id)a
  # The keys of one entry of `"owners"`: what `export/1` writes and
  # `parse_owner/2` reads.
  @document_owner_keys ~w(kind type definition fields sections)

  @type report :: map()

  @doc "The `format` marker of the document."
  @spec format() :: String.t()
  def format, do: @format

  @doc "The document version this module writes and reads."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc """
  The field attributes a document carries (strings), read from the create
  action so a new attribute is covered automatically.
  """
  @spec field_keys() :: [String.t()]
  def field_keys do
    FieldDefinition
    |> Ash.Resource.Info.action(:create)
    |> Map.fetch!(:accept)
    |> Enum.reject(&(&1 in @owner_keys or &1 in @site_keys))
    |> Enum.map(&Atom.to_string/1)
    |> Enum.sort()
  end

  @doc """
  The section-layout attributes a document carries (strings), read from the
  `KilnCMS.CMS.FieldSection` create action like `field_keys/0`.
  """
  @spec section_keys() :: [String.t()]
  def section_keys do
    FieldSection
    |> Ash.Resource.Info.action(:create)
    |> Map.fetch!(:accept)
    |> Enum.reject(&(&1 in @section_owner_keys))
    |> Enum.map(&Atom.to_string/1)
    |> Enum.sort()
  end

  @doc false
  # The keys of a field that hold its child rows (link fields, sub-fields,
  # item types), sorted: pinned by `FieldSyncVersionTest` (#2882), since a
  # reader refuses a field carrying a list it does not know.
  @spec child_list_keys() :: [String.t()]
  def child_list_keys, do: @child_lists |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  @doc false
  # The keys of one owner entry in `"owners"`, sorted: pinned by
  # `FieldSyncVersionTest` (#2882). Not `@owner_keys`, which names a field's
  # owner attributes. `parse_owner/2` reads these and ignores any other.
  @spec document_owner_keys() :: [String.t()]
  def document_owner_keys, do: Enum.sort(@document_owner_keys)

  @doc "The dynamic-type attributes a document carries (strings)."
  @spec type_keys() :: [String.t()]
  def type_keys do
    TypeDefinition
    |> Ash.Resource.Info.action(:create)
    |> Map.fetch!(:accept)
    |> Enum.map(&Atom.to_string/1)
    |> Enum.sort()
  end

  # --- export ----------------------------------------------------------------

  @doc """
  The site's field definitions as a document map.

  Options: `actor:` (required, an admin), `tenant:` (the org).
  Fields of a compiled type that no longer exists (orphans) and of an archived
  dynamic type are left out.
  """
  @spec export(keyword()) :: {:ok, map()} | {:error, :forbidden}
  def export(opts) do
    scope = Keyword.take(opts, [:actor, :tenant])

    with :ok <- authorize(scope) do
      types = CMS.list_type_definitions!(scope)
      fields = CMS.list_field_definitions!(scope)
      sections = CMS.list_field_sections!(scope)

      children = Enum.group_by(fields, &FieldDefinition.parent_id/1)
      top = Enum.filter(fields, &is_nil(FieldDefinition.parent_id(&1)))

      compiled_sections = compiled_by_type(sections)

      compiled =
        top
        |> compiled_by_type()
        |> Enum.map(fn {type, fs} ->
          %{
            "kind" => "compiled",
            "type" => type,
            "fields" => field_docs(fs, children),
            "sections" => section_docs(Map.get(compiled_sections, type, []), fs)
          }
        end)

      dynamic =
        Enum.map(types, fn type ->
          fs = Enum.filter(top, &(&1.type_definition_id == type.id))

          %{
            "kind" => "dynamic",
            "type" => type.name,
            "definition" => attrs_doc(type, type_keys()),
            "fields" => field_docs(fs, children),
            "sections" =>
              sections |> Enum.filter(&(&1.type_definition_id == type.id)) |> section_docs(fs)
          }
        end)

      owners = Enum.sort_by(compiled ++ dynamic, &{&1["kind"], &1["type"]})
      {:ok, %{"format" => @format, "version" => @version, "owners" => owners}}
    end
  end

  # Rows of a compiled type that still exists, by its name. A field's and a
  # section's owner columns are the same, so `FieldDefinition.orphaned?/1`
  # judges both.
  defp compiled_by_type(rows) do
    rows
    |> Enum.reject(&(is_nil(&1.content_type) or FieldDefinition.orphaned?(&1)))
    |> Enum.group_by(&Atom.to_string(&1.content_type))
  end

  # Only the layouts of sections a field of the owner still carries: a row a
  # renamed or deleted section left behind lays nothing out. A row at the
  # defaults renders as no row does, so it is no entry either (#2652), and
  # neither is one this release does not know (#3293): it renders as the
  # default here, and importing the file into this release would refuse
  # its value.
  defp section_docs(sections, fields) do
    carried = MapSet.new(fields, & &1.section)

    sections
    |> Enum.filter(&MapSet.member?(carried, &1.name))
    |> Enum.reject(&(FieldSection.default?(&1) or FieldSection.unloadable?(&1)))
    |> Enum.sort_by(& &1.name)
    |> Enum.map(&attrs_doc(&1, section_keys()))
  end

  defp field_docs(fields, children) do
    fields
    |> Enum.sort_by(&{&1.position, &1.name})
    |> Enum.map(&field_doc(&1, children))
  end

  defp field_doc(field, children) do
    doc =
      field
      |> attrs_doc(field_keys())
      |> omit_false_setting()
      |> omit_unset_edit_inline()
      |> omit_false_deliver_llm()

    Enum.reduce(@child_lists, doc, fn {key, type}, acc ->
      subs = if field.field_type == type, do: Map.get(children, field.id, []), else: []
      if subs == [], do: acc, else: Map.put(acc, key, field_docs(subs, children))
    end)
  end

  # `item_setting` (#2282) is written only when set, so the files of a site with
  # no flexible fields do not change and an older reader, which refuses an
  # unknown key, still reads them. A missing key imports as `false`.
  defp omit_false_setting(%{"item_setting" => false} = doc), do: Map.delete(doc, "item_setting")
  defp omit_false_setting(doc), do: doc

  # `edit_inline` (#2283) is written only when on, for the same reason: a site
  # that never ticks it exports the file it always did, which an older reader
  # still accepts. A missing key imports as off.
  defp omit_unset_edit_inline(%{"edit_inline" => on} = doc) when on in [nil, false],
    do: Map.delete(doc, "edit_inline")

  defp omit_unset_edit_inline(doc), do: doc

  # `deliver_llm` (#2282) is written only when on, for the same reason.
  defp omit_false_deliver_llm(%{"deliver_llm" => false} = doc), do: Map.delete(doc, "deliver_llm")
  defp omit_false_deliver_llm(doc), do: doc

  defp attrs_doc(record, keys),
    do: Map.new(keys, fn key -> {key, jsonify(Map.get(record, String.to_existing_atom(key)))} end)

  @doc false
  def jsonify(nil), do: nil
  def jsonify(value) when is_boolean(value), do: value
  def jsonify(value) when is_atom(value), do: Atom.to_string(value)
  def jsonify(%{__struct__: _} = value), do: to_string(value)

  def jsonify(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), jsonify(v)} end)

  def jsonify(value) when is_list(value), do: Enum.map(value, &jsonify/1)
  def jsonify(value), do: value

  # --- import ----------------------------------------------------------------

  @doc """
  Plan, and optionally apply, a document. Returns `{:ok, report}`, or
  `{:error, report}` when the document is invalid, the plan is blocked, or a
  write was refused (`report.errors`, `report.blocked`); nothing is written in
  any `:error` case.

  Options: `actor:` (an admin), `tenant:`, `apply?:` (default `false` — a dry
  run), `prune?:` (delete fields absent from the file), `prune_types?:`
  (archive the admin-defined types the file does not list), `allow_data_loss?:`,
  `expect_digest:` (a `digest/1` of the plan the caller showed; when the plan
  computed now differs, nothing runs and the result is `{:error, :stale}` —
  how the console screen applies exactly the diff the admin confirmed),
  `lock_timeout:` (how long to wait for saves and other field changes to finish,
  in milliseconds; past it the import is an `:error` that says to try again).
  """
  @spec import_doc(map(), keyword()) ::
          {:ok, report()} | {:error, :forbidden | :stale | report()}
  def import_doc(doc, opts) do
    scope = Keyword.take(opts, [:actor, :tenant])
    apply? = Keyword.get(opts, :apply?, false)
    prune = {Keyword.get(opts, :prune?, false), Keyword.get(opts, :prune_types?, false)}
    allow? = Keyword.get(opts, :allow_data_loss?, false)
    expect = Keyword.get(opts, :expect_digest)
    lock_timeout = Keyword.get(opts, :lock_timeout)

    with :ok <- authorize(scope) do
      case parse(doc) do
        {:error, problems} ->
          {:error, invalid_report(problems, apply?)}

        {:ok, owners} ->
          plan_and_run(owners, scope, {apply?, prune, allow?, expect, lock_timeout})
      end
    end
  end

  defp invalid_report(problems, apply?) do
    errors = Enum.map(problems, &%{path: "document", messages: [&1]})
    %{empty_report(apply?) | errors: errors}
  end

  defp plan_and_run(owners, scope, {apply?, prune, allow?, expect, lock_timeout}) do
    {ops, errors} = plan(owners, scope, prune)
    report = build_report(ops, scope, apply?)
    report = %{report | errors: errors ++ report.errors}

    cond do
      expect != nil and digest(report) != expect -> {:error, :stale}
      report.errors != [] -> {:error, report}
      report.blocked != [] and not allow? -> {:error, report}
      true -> execute(report, Keyword.put(scope, :lock_timeout, lock_timeout), apply?)
    end
  end

  @doc """
  A fingerprint of what a report would write: every op's kind, action, path,
  attributes or changes, and data-loss refusal — not the stored records, and
  not whether the report is a dry run. Two plans with the same digest do the
  same thing, so a screen that shows a plan can pass it back as
  `expect_digest:` and apply exactly what it showed.
  """
  @spec digest(report()) :: String.t()
  def digest(%{ops: ops}) do
    ops
    |> Enum.map(&Map.take(&1, [:kind, :op, :path, :attrs, :changes, :blocked]))
    |> normalize()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Maps become sorted key lists, so the digest does not depend on how a map
  # was built.
  defp normalize(%{} = map),
    do: map |> Enum.map(fn {k, v} -> {k, normalize(v)} end) |> Enum.sort()

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&normalize/1) |> List.to_tuple()

  defp normalize(other), do: other

  defp authorize(scope) do
    if CMS.can_create_field_definition?(scope[:actor], %{}, tenant: scope[:tenant]),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp empty_report(apply?),
    do: %{
      dry_run?: not apply?,
      applied?: false,
      ops: [],
      counts: %{},
      blocked: [],
      errors: [],
      untouched: []
    }

  # --- parsing ---------------------------------------------------------------

  defp parse(%{"format" => @format, "version" => @version, "owners" => owners})
       when is_list(owners) do
    {parsed, problems} =
      owners
      |> Enum.with_index()
      |> Enum.map(fn {owner, i} -> parse_owner(owner, "owners[#{i}]") end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    problems = Enum.flat_map(problems, fn {:error, list} -> list end)
    owners = Enum.map(parsed, fn {:ok, owner} -> owner end)

    problems = problems ++ duplicate_owners(owners)

    if problems == [], do: {:ok, owners}, else: {:error, problems}
  end

  defp parse(%{"format" => @format, "version" => version}),
    do:
      {:error,
       ["unsupported document version #{inspect(version)} (this release reads #{@version})"]}

  defp parse(_other), do: {:error, ["not a #{@format} document"]}

  defp duplicate_owners(owners) do
    owners
    |> Enum.frequencies_by(&{&1.kind, &1.type})
    |> Enum.filter(fn {_key, n} -> n > 1 end)
    |> Enum.map(fn {{kind, type}, _n} -> "#{kind} type #{inspect(type)} appears twice" end)
  end

  defp parse_owner(%{"kind" => kind, "type" => type, "fields" => fields} = owner, path)
       when kind in ["compiled", "dynamic"] and is_binary(type) and is_list(fields) do
    {def_result, def_problems} = parse_definition(kind, owner["definition"], path)
    {fields, problems} = parse_fields(fields, "#{path}.#{type}", [])
    {sections, section_problems} = parse_sections(owner["sections"], "#{path}.#{type}")

    case def_problems ++ problems ++ section_problems do
      [] ->
        {:ok,
         %{kind: kind, type: type, definition: def_result, fields: fields, sections: sections}}

      list ->
        {:error, list}
    end
  end

  defp parse_owner(_other, path),
    do: {:error, ["#{path}: needs \"kind\" (compiled | dynamic), \"type\" and a \"fields\" list"]}

  defp parse_definition("compiled", nil, _path), do: {nil, []}

  defp parse_definition("compiled", _def, path),
    do: {nil, ["#{path}: a compiled type has no \"definition\""]}

  defp parse_definition("dynamic", nil, _path), do: {nil, []}

  defp parse_definition("dynamic", %{} = definition, path) do
    case Map.keys(definition) -- type_keys() do
      [] -> {definition |> fill(TypeDefinition, type_keys()) |> keep_absent(definition), []}
      unknown -> {nil, ["#{path}.definition: unknown key(s) #{Enum.join(unknown, ", ")}"]}
    end
  end

  defp parse_definition(_kind, _def, path),
    do: {nil, ["#{path}: \"definition\" must be an object"]}

  defp parse_fields(fields, path, _acc) do
    results = Enum.map(fields, &parse_field(&1, path))

    names =
      for {:ok, f} <- results, do: f["name"]

    dups =
      names
      |> Enum.frequencies()
      |> Enum.filter(fn {_n, c} -> c > 1 end)
      |> Enum.map(fn {n, _} -> "#{path}: field #{inspect(n)} appears twice" end)

    problems =
      Enum.flat_map(results, fn
        {:error, list} -> list
        _ -> []
      end) ++ dups

    {for({:ok, f} <- results, do: f), problems}
  end

  defp parse_field(%{} = field, path) do
    name = field["name"]
    here = if is_binary(name), do: "#{path}.#{name}", else: "#{path}.?"
    child_keys = Enum.map(@child_lists, &elem(&1, 0))
    unknown = Map.keys(field) -- (field_keys() ++ child_keys)

    cond do
      not is_binary(name) or not is_binary(field["label"]) ->
        {:error, ["#{here}: \"name\" and \"label\" are required"]}

      unknown != [] ->
        {:error, ["#{here}: unknown key(s) #{Enum.join(unknown, ", ")}"]}

      true ->
        given = field |> Map.drop(child_keys) |> flexible_default()

        given
        |> fill(FieldDefinition, field_keys())
        |> Map.put(:omitted, field_keys() -- Map.keys(given))
        |> parse_children(field, here)
    end
  end

  defp parse_field(_other, path), do: {:error, ["#{path}: a field must be an object"]}

  defp parse_children(attrs, field, here) do
    results =
      for {key, type} <- @child_lists, Map.has_key?(field, key) do
        cond do
          attrs["field_type"] != Atom.to_string(type) ->
            {key, {:error, ["#{here}: \"#{key}\" only belongs to a #{type} field"]}}

          not is_list(field[key]) ->
            {key, {:error, ["#{here}: \"#{key}\" must be a list"]}}

          true ->
            {subs, problems} = field[key] |> item_type_defaults(key) |> parse_fields(here, [])
            problems = problems ++ item_type_problems(key, subs, here)
            {key, if(problems == [], do: {:ok, subs}, else: {:error, problems})}
        end
      end

    case Enum.flat_map(results, fn
           {_k, {:error, p}} -> p
           _ -> []
         end) do
      [] ->
        {:ok, Enum.reduce(results, attrs, fn {k, {:ok, subs}}, acc -> Map.put(acc, k, subs) end)}

      problems ->
        {:error, problems}
    end
  end

  # A flexible field is always a list (`Changes.ClearMultiple` stores it so):
  # a hand-written entry may leave `"multiple"` out.
  defp flexible_default(%{"field_type" => "flexible"} = field),
    do: Map.put_new(field, "multiple", true)

  defp flexible_default(field), do: field

  # An item type is a group that is always a list of items: an entry may leave
  # both out (`Changes.ClearMultiple` stores them anyway), so a hand-written
  # file imports to the same rows every time.
  defp item_type_defaults(types, "item_types"),
    do:
      Enum.map(types, fn
        %{} = type -> type |> Map.put_new("field_type", "group") |> Map.put_new("multiple", true)
        other -> other
      end)

  defp item_type_defaults(subs, _key), do: subs

  defp item_type_problems("item_types", subs, here) do
    for %{"field_type" => type, "name" => name} <- subs, type != "group" do
      "#{here}.#{name}: an item type is a \"group\", not #{inspect(type)}"
    end
  end

  defp item_type_problems(_key, _subs, _here), do: []

  # No `"sections"` key: a file from before layouts existed. It says nothing
  # about them, so the import leaves them alone (`nil`, not `[]`).
  defp parse_sections(nil, _path), do: {nil, []}

  defp parse_sections(sections, path) when is_list(sections) do
    results = Enum.map(sections, &parse_section(&1, "#{path}.sections"))
    parsed = for {:ok, section} <- results, do: section

    dups =
      parsed
      |> Enum.frequencies_by(& &1["name"])
      |> Enum.filter(fn {_name, n} -> n > 1 end)
      |> Enum.map(fn {name, _n} -> "#{path}.sections: section #{inspect(name)} appears twice" end)

    {parsed, Enum.flat_map(results, &section_problems/1) ++ dups}
  end

  defp parse_sections(_other, path), do: {[], ["#{path}: \"sections\" must be a list"]}

  defp section_problems({:error, problems}), do: problems
  defp section_problems({:ok, _section}), do: []

  defp parse_section(%{"name" => name} = section, path) when is_binary(name) do
    case Map.keys(section) -- section_keys() do
      [] -> {:ok, fill(section, FieldSection, section_keys())}
      unknown -> {:error, ["#{path}.#{name}: unknown key(s) #{Enum.join(unknown, ", ")}"]}
    end
  end

  defp parse_section(_other, path),
    do: {:error, ["#{path}: a section must be an object with a \"name\""]}

  # A key the file leaves out takes the attribute's default.
  defp fill(map, resource, keys) do
    Map.new(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> {key, jsonify(value)}
        :error -> {key, jsonify(default(resource, key))}
      end
    end)
  end

  # `title_template` (#2287) arrived after version 1 shipped, so a document from
  # an older build never carries it. Its absence means "unchanged", not "clear":
  # filling it with the attribute default would null every template on a re-import.
  defp keep_absent(filled, definition) do
    if Map.has_key?(definition, "title_template"),
      do: filled,
      else: Map.delete(filled, "title_template")
  end

  defp default(resource, key) do
    case Ash.Resource.Info.attribute(resource, String.to_existing_atom(key)) do
      %{default: fun} when is_function(fun, 0) -> fun.()
      %{default: {m, f, a}} -> apply(m, f, a)
      %{default: value} -> value
      nil -> nil
    end
  end

  # --- planning --------------------------------------------------------------

  # One op per row, parents before children. `existing` is the stored record.
  # Returns the ops and the problems that refuse the whole plan.
  defp plan(owners, scope, {prune?, prune_types?}) do
    types = Map.new(CMS.list_type_definitions!(scope), &{&1.name, &1})
    fields = CMS.list_field_definitions!(scope)
    sections = CMS.list_field_sections!(scope)
    by_children = Enum.group_by(fields, &FieldDefinition.parent_id/1)
    hidden = unregistered_fields(scope, fields)

    type_ops =
      Enum.flat_map(owners, &type_op(&1, types)) ++ type_prunes(owners, types, prune_types?)

    trashed = trashed_types(owners, types, scope)

    # The stored fields an import keeps whatever the file says: a field of
    # an unregistered type always, and every other one unless it prunes.
    kept = if prune?, do: hidden, else: hidden ++ fields

    planned =
      Enum.map(owners, fn owner ->
        existing = existing_top(owner, types, fields)
        field_ops = field_ops(owner.fields, existing, by_children, "#{owner.type}", [], prune?)
        carried = carried_after(owner, existing_top(owner, types, kept))
        rows = existing_owned(owner, types, sections)

        section_ops =
          owner
          |> section_ops(rows, prune?)
          |> left_behind(owner, rows, left_names(field_ops) -- MapSet.to_list(carried))

        {field_ops, section_ops, ghost_sections(owner, carried)}
      end)

    {type_ops ++
       Enum.flat_map(planned, &elem(&1, 0)) ++ Enum.flat_map(planned, &elem(&1, 1)),
     trashed ++ Enum.flat_map(planned, &elem(&1, 2))}
  end

  # The section names an owner's top-level fields carry once the import is
  # done: the file's fields, and the stored ones it keeps (`stored`: those
  # the file does not name and will not delete).
  defp carried_after(owner, stored) do
    named = MapSet.new(owner.fields, & &1["name"])

    MapSet.new(
      Enum.map(owner.fields, & &1["section"]) ++
        for(field <- stored, not MapSet.member?(named, field.name), do: field.section)
    )
  end

  # The sections the import's own field writes take a top-level field out of.
  defp left_names(field_ops) do
    for %{kind: :field, parent: [], existing: %{section: section}} = op <- field_ops,
        is_binary(section),
        leaves_section?(op),
        uniq: true,
        do: section
  end

  # A stored layout of a section the import leaves with no field is deleted,
  # and the plan says so (#2881) rather than listing it as kept: whatever the
  # file says about it (nothing, or no `"sections"` key at all). The
  # reconcile after the writes is the backstop. An orphan no write of this
  # import made is left as it was.
  defp left_behind(section_ops, owner, rows, emptied) do
    ops =
      Enum.map(section_ops, fn
        %{op: :untouched} = op ->
          if section_name(op) in emptied, do: %{op | op: :delete}, else: op

        op ->
          op
      end)

    planned = MapSet.new(ops, &section_name/1)

    ops ++
      for row <- rows, row.name in emptied, not MapSet.member?(planned, row.name) do
        %{
          op: :delete,
          kind: :section,
          path: "#{owner.type}/section/#{row.name}",
          attrs: nil,
          changes: %{},
          existing: row,
          owner: owner.type
        }
      end
  end

  # The fields of a type this release does not register (#2605): no read
  # above returns them, and no import writes them, but each still carries its
  # section.
  defp unregistered_fields(scope, fields) do
    shown = MapSet.new(fields, & &1.id)

    scope
    |> Keyword.put(:context, FieldDefinition.all_types_context())
    |> CMS.list_field_definitions!()
    |> Enum.reject(&MapSet.member?(shown, &1.id))
  end

  # A layout entry no top-level field carries after the import
  # (`carried_after/2`) lays nothing out, and the next field filed under that
  # name would inherit it (#2881). The export never writes one, so the file
  # was edited by hand: refused, as an unknown key is, rather than stored or
  # silently dropped. An entry at the defaults stores nothing, so it is never
  # a ghost. `FieldSection`'s create would refuse a new one anyway
  # (`Validations.SectionCarried`, #3061); checked here as well so the report
  # names the entry before anything is written, an update of a stored row
  # included.
  defp ghost_sections(%{sections: nil}, _carried), do: []

  defp ghost_sections(owner, carried) do
    for section <- owner.sections,
        not FieldSection.default?(section),
        not MapSet.member?(carried, section["name"]) do
      %{
        path: "#{owner.type}/section/#{section["name"]}",
        messages: ["no field of #{owner.type} is in this section, so its layout lays nothing out"]
      }
    end
  end

  # An owner without a `"sections"` key declares no layouts: none is touched,
  # but for a section the import's field writes leave empty (`left_behind/4`).
  defp section_ops(%{sections: nil}, _existing, _prune?), do: []

  # Matched by name within the owner, as fields are. The path cannot collide
  # with a field's: a field name never holds a `/`.
  #
  # An entry at the defaults (an accordion opening by itself) is what a
  # section with no row already renders, so the fields admin never stores
  # one (#2652): it creates nothing, and deletes whatever row the name has,
  # without `prune?` — the file says how that section is laid out.
  defp section_ops(owner, existing, prune?) do
    by_name = Map.new(existing, &{&1.name, &1})
    file_names = MapSet.new(owner.sections, & &1["name"])
    path = &"#{owner.type}/section/#{&1}"
    keys = section_keys() -- ["name"]

    present =
      Enum.flat_map(owner.sections, fn section ->
        case section_op(section, Map.get(by_name, section["name"]), path, keys) do
          nil -> []
          op -> [Map.put(op, :owner, owner.type)]
        end
      end)

    extra =
      for record <- existing, not MapSet.member?(file_names, record.name) do
        # The export leaves out a layout this release does not know (#3293),
        # so a prune does not read its absence as a deletion.
        delete? = prune? and not FieldSection.unloadable?(record)

        %{
          op: if(delete?, do: :delete, else: :untouched),
          kind: :section,
          path: path.(record.name),
          attrs: nil,
          changes: %{},
          existing: record,
          owner: owner.type
        }
      end

    present ++ extra
  end

  defp section_op(section, record, path, keys) do
    here = path.(section["name"])

    case {record, FieldSection.default?(section)} do
      {nil, true} ->
        nil

      {nil, false} ->
        %{op: :create, kind: :section, path: here, attrs: section, changes: %{}, existing: nil}

      {record, true} ->
        %{op: :delete, kind: :section, path: here, attrs: nil, changes: %{}, existing: record}

      {record, false} ->
        op_for(:section, here, section, record, diff(record, section, keys))
    end
  end

  defp type_op(%{kind: "dynamic", definition: %{} = definition, type: type}, types) do
    path = "type:#{type}"

    case Map.get(types, type) do
      nil ->
        [%{op: :create, kind: :type, path: path, attrs: definition, changes: %{}, existing: nil}]

      existing ->
        changes = diff(existing, Map.delete(definition, "name"), type_keys() -- ["name"])
        [op_for(:type, path, definition, existing, changes)]
    end
  end

  defp type_op(_owner, _types), do: []

  # A dynamic owner the site has only in the trash (archived, perhaps by a
  # `prune_types?` import): its name is still taken, so a create would fail on
  # the unique name. Refused up front with what to do instead.
  defp trashed_types(owners, types, scope) do
    wanted =
      for %{kind: "dynamic", type: name} <- owners, not Map.has_key?(types, name), do: name

    case wanted do
      [] ->
        []

      _some ->
        trashed = MapSet.new(CMS.list_archived_type_definitions!(scope), & &1.name)

        for name <- wanted, MapSet.member?(trashed, name) do
          %{
            path: "type:#{name}",
            messages: [
              "the type is in the trash; restore it under Types (Archived types) first, then import again"
            ]
          }
        end
    end
  end

  # The admin-defined types no owner of the file names (#2440), archived only
  # when asked: `prune?` stays inside the owners the file lists, so a partial
  # file run with it never reaches a type it does not mention.
  defp type_prunes(_owners, _types, false), do: []

  defp type_prunes(owners, types, true) do
    listed = MapSet.new(owners, & &1.type)

    for {name, type} <- Enum.sort_by(types, &elem(&1, 0)),
        not MapSet.member?(listed, name),
        do: %{
          op: :delete,
          kind: :type,
          path: "type:#{name}",
          attrs: nil,
          changes: %{},
          existing: type
        }
  end

  defp existing_top(owner, types, fields),
    do: existing_owned(owner, types, Enum.filter(fields, &is_nil(FieldDefinition.parent_id(&1))))

  # The stored rows (fields or section layouts) the owner holds.
  defp existing_owned(%{kind: "compiled", type: type}, _types, rows) do
    for row <- rows,
        is_atom(row.content_type) and not is_nil(row.content_type),
        Atom.to_string(row.content_type) == type,
        do: row
  end

  defp existing_owned(%{kind: "dynamic", type: type}, types, rows) do
    case Map.get(types, type) do
      nil -> []
      %{id: id} -> for row <- rows, row.type_definition_id == id, do: row
    end
  end

  defp field_ops(file_fields, existing, children_of, path, parent_ctx, prune?) do
    by_name = Map.new(existing, &{&1.name, &1})
    file_names = MapSet.new(file_fields, & &1["name"])

    present =
      Enum.flat_map(file_fields, fn field ->
        here = "#{path}.#{field["name"]}"
        record = Map.get(by_name, field["name"])
        {omitted, field} = Map.pop(field, :omitted, [])

        attrs =
          field
          |> Map.drop(Enum.map(@child_lists, &elem(&1, 0)))
          |> Map.drop(kept_unknown(record, field, omitted))

        own =
          case record do
            nil ->
              %{
                op: :create,
                kind: :field,
                path: here,
                attrs: attrs,
                changes: %{},
                existing: nil,
                parent: parent_ctx
              }

            record ->
              changes = diff(record, attrs, field_keys())
              op_for(:field, here, attrs, record, changes) |> Map.put(:parent, parent_ctx)
          end

        subs =
          Enum.flat_map(@child_lists, &child_ops(&1, field, record, here, children_of, prune?))

        [own | subs]
      end)

    extra =
      for record <- existing, not MapSet.member?(file_names, record.name) do
        %{
          op: if(prune?, do: :delete, else: :untouched),
          kind: :field,
          path: "#{path}.#{record.name}",
          attrs: nil,
          changes: %{},
          existing: record,
          parent: parent_ctx
        }
      end

    present ++ extra
  end

  # The keys the file leaves out whose stored value this release does not know
  # (#3890): the default it would otherwise take is this release's, and writing
  # it over an unknown delete rule, say, would let targets be purged. The
  # settings that depend on such a value are kept with it, unless the file
  # changes the field's type.
  @beside %{
    "format" => ~w(widget validation deliver_portable),
    "default_source" => ~w(default default_field)
  }

  defp kept_unknown(nil, _field, _omitted), do: []

  defp kept_unknown(record, field, omitted) do
    unknown = for setting <- FieldDefinition.unknown_settings(record), do: to_string(setting)
    kept = Enum.filter(unknown, &(&1 in omitted))

    beside =
      if field["field_type"] == to_string(record.field_type),
        do: Enum.flat_map(kept, &Map.get(@beside, &1, [])),
        else: []

    kept ++ Enum.filter(beside, &(&1 in omitted))
  end

  defp child_ops({key, _type}, field, record, here, children_of, prune?) do
    kids = Map.get(field, key, [])

    existing_kids =
      if record,
        do: children_of |> Map.get(record.id, []) |> Enum.filter(&kid_of?(&1, key)),
        else: []

    if kids == [] and existing_kids == [],
      do: [],
      else: field_ops(kids, existing_kids, children_of, here, {key, here}, prune?)
  end

  defp kid_of?(%{link_of_id: id}, "link_fields"), do: not is_nil(id)
  defp kid_of?(%{group_of_id: id}, "group_fields"), do: not is_nil(id)
  defp kid_of?(%{flex_of_id: id}, "item_types"), do: not is_nil(id)
  defp kid_of?(_kid, _key), do: false

  defp op_for(kind, path, attrs, record, changes) do
    %{
      op: if(changes == %{}, do: :unchanged, else: :update),
      kind: kind,
      path: path,
      attrs: attrs,
      changes: changes,
      existing: record
    }
  end

  defp diff(record, attrs, keys) do
    Enum.reduce(keys, %{}, fn key, acc ->
      current = jsonify(Map.get(record, String.to_existing_atom(key)))

      if Map.has_key?(attrs, key) and current != attrs[key],
        do: Map.put(acc, key, {current, attrs[key]}),
        else: acc
    end)
  end

  # --- report ----------------------------------------------------------------

  defp build_report(ops, scope, apply?) do
    ops = Enum.map(ops, &guard(&1, scope))
    counts = Enum.frequencies_by(ops, & &1.op)

    # A deleted parent takes its children along; their own rows are not
    # reported as separate deletions of data.
    blocked =
      for %{blocked: reason} = op <- ops, reason do
        # What a type change would lose, for a screen that words it itself.
        Map.merge(%{path: op.path, reason: reason}, Map.take(op, [:loss]))
      end

    %{
      dry_run?: not apply?,
      applied?: false,
      ops: ops,
      counts: counts,
      blocked: blocked,
      errors: for(%{uncounted: reason, path: path} <- ops, do: %{path: path, messages: [reason]}),
      untouched: for(op <- ops, op.op == :untouched, do: op.path)
    }
  end

  # Does this op drop values a record holds? A change of type, or of plain text
  # to formatted, is counted by the conversion it would run, and carries the
  # numbers as its limits.
  defp guard(%{kind: :field, op: :update, changes: changes} = op, scope)
       when is_map_key(changes, "field_type") or is_map_key(changes, "format") do
    from = op.existing
    to = updated(op, scope)
    formats? = SyncFieldValues.formats?(from, to)

    change = if formats?, do: "making it formatted text", else: "changing its type"

    # A type the field can't have is refused by the update itself.
    if to.field_type == from.field_type and not formats? do
      Map.put(op, :blocked, data_loss(op))
    else
      case SyncFieldValues.loss(from, to) do
        {:ok, lost} ->
          limits = %{"remove_at_most" => lost.removed, "rewrite_at_most" => lost.rewritten}
          loss = Map.take(lost, [:removed, :rewritten, :documents, :trashed])
          Map.merge(op, %{blocked: retype_loss(lost, change), limits: limits, loss: loss})

        {:error, reason} ->
          Map.merge(op, %{
            blocked: nil,
            uncounted: "what #{change} does to the stored values can't be told: " <> reason
          })
      end
    end
  end

  defp guard(op, _scope), do: Map.put(op, :blocked, data_loss(op))

  # The definition the update would store, with everything its changes settle.
  defp updated(op, scope) do
    op.existing
    |> Ash.Changeset.for_update(:update, update_params(op), scope)
    |> ClearWidget.definition()
  end

  defp retype_loss(%{removed: 0, rewritten: 0}, _change), do: nil

  defp retype_loss(lost, change) do
    losses =
      [
        lost.removed > 0 && "remove #{lost.removed} stored value(s) the new type can't hold",
        lost.rewritten > 0 && "rewrite #{lost.rewritten} that can't be converted back"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" and ")

    "#{change} would #{losses}, on #{lost.documents} record(s) " <>
      "(#{lost.trashed} in the trash)"
  end

  # A layout holds no values.
  defp data_loss(%{kind: :section}), do: nil

  # Archiving keeps the entries stored, but takes every one of them off the
  # site until the type is restored: guarded like a field's values (#2440).
  defp data_loss(%{kind: :type, op: :delete, existing: type}),
    do:
      if(entries_stored?(type),
        do:
          "archiving it takes its entries off the site (they stay stored; " <>
            "restore the type from the trash to bring them back)",
        else: nil
      )

  defp data_loss(%{op: :delete, existing: record}),
    do: if(holds_data?(record), do: "deleting it drops the values records hold", else: nil)

  defp data_loss(%{op: :update, existing: record, changes: changes}) do
    cond do
      match?({true, false}, changes["multiple"]) and holds_data?(record) ->
        "it stops being a list, so each record keeps only its first item"

      # A sub-field of an item type stores its value under the item's key or
      # under `_settings`; flipping the flag leaves stored values behind.
      Map.has_key?(changes, "item_setting") and holds_data?(record) ->
        "moving it between content and settings leaves the stored values where they were"

      true ->
        nil
    end
  end

  defp data_loss(_op), do: nil

  # Records hold a value under the field's key (a sub-field: under its
  # parent's). An item type, or a sub-field of one (#2282), has no key of its
  # own: its values are inside the items of its flexible field, so it holds
  # data when an item of the type exists (`FlexiblePath`). An orphaned owner has
  # no records. Any other we can't reach or read counts as holding data: "don't
  # know" must not let a blocked import through as "no data".
  defp holds_data?(record) do
    case item_scope(record) do
      %{} = item_type -> items_stored?(item_type)
      nil -> key_stored?(governing(record))
    end
  end

  # The item type whose items hold `record`'s values: itself, or the item type
  # a sub-field hangs off. Nested flexible fields need no further walk: the
  # path from the item type climbs to the top-level flexible field.
  defp item_scope(%{flex_of_id: id} = record) when not is_nil(id), do: record

  defp item_scope(%{group_of_id: id} = record) when not is_nil(id) do
    case parent_record(record, id) do
      %{flex_of_id: flex_id} = parent when not is_nil(flex_id) -> parent
      _plain_group -> nil
    end
  end

  defp item_scope(_record), do: nil

  defp items_stored?(item_type) do
    with {:ok, top, steps} <- FlexiblePath.item_path(item_type, item_type.org_id),
         {:orphaned, false} <- {:orphaned, FieldDefinition.orphaned?(top)},
         {:ok, table, filter, params} <- SyncFieldValues.target(top) do
      FlexiblePath.items_exist?(table, steps, {filter, params})
    else
      {:orphaned, true} -> false
      :error -> true
    end
  end

  # sobelow_skip ["SQL.Query"]
  defp key_stored?(record) do
    case SyncFieldValues.target(record) do
      {:ok, table, filter, params} ->
        # The live map or a pending working copy's held one (#2744): a
        # delete or a narrowing rewrites both, so a value only a draft holds
        # is data too.
        sql =
          "SELECT EXISTS (SELECT 1 FROM #{table} " <>
            "WHERE ((custom_fields ? $1 AND custom_fields -> $1 <> 'null'::jsonb) OR " <>
            "((working_fields -> 'custom_fields') ? $1 AND " <>
            "(working_fields -> 'custom_fields') -> $1 <> 'null'::jsonb))#{filter.(1)})"

        case Repo.query(sql, [record.name | params]) do
          {:ok, %{rows: [[false]]}} -> false
          _some_or_unreadable -> true
        end

      :error ->
        not FieldDefinition.orphaned?(record)
    end
  end

  # Any entry of the type, draft or archived, counts. Fails closed: a read that
  # failed must not let the archive through as "no entries".
  # sobelow_skip ["SQL.Query"]
  defp entries_stored?(type) do
    {:ok, table, filter, params} =
      SyncFieldValues.target(%{type_definition_id: type.id, org_id: type.org_id})

    case Repo.query("SELECT EXISTS (SELECT 1 FROM #{table} WHERE TRUE#{filter.(0)})", params) do
      {:ok, %{rows: [[false]]}} -> false
      _some_or_unreadable -> true
    end
  end

  defp governing(%{link_of_id: id} = record) when not is_nil(id), do: parent_record(record, id)
  defp governing(%{group_of_id: id} = record) when not is_nil(id), do: parent_record(record, id)
  defp governing(record), do: record

  defp parent_record(record, parent_id) do
    case CMS.get_field_definition(parent_id,
           actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
           tenant: record.org_id
         ) do
      {:ok, parent} -> parent
      _missing -> record
    end
  end

  # --- applying --------------------------------------------------------------

  defp execute(report, scope, apply?) do
    run = fn -> Repo.transaction(fn -> in_transaction(report, scope, apply?) end) end

    case AfterCommit.deferring(fn -> with_time_for(report.ops, run) end) do
      {:ok, _ids} ->
        {:ok, %{report | applied?: true}}

      {:error, :dry_run} ->
        {:ok, report}

      {:error, {:errors, errors}} ->
        {:error, %{report | errors: errors}}

      # An Ash action that fails inside our transaction aborts the whole of
      # it and surfaces its own error here, not through `Repo.rollback/1`.
      {:error, error} ->
        path = Process.get({__MODULE__, :current}, "document")
        {:error, %{report | errors: [%{path: path, messages: messages(error)}]}}
    end
  end

  # The limit of a transaction is that of the outermost one: a type change has
  # as long in here as on its own.
  defp with_time_for(ops, fun) do
    if Enum.any?(ops, &Map.has_key?(&1, :limits)),
      do: Repo.with_timeout(SyncFieldValues.retype_timeout(), fun),
      else: fun.()
  end

  defp in_transaction(report, scope, apply?) do
    with :ok <- lock_fields(report.ops, scope),
         {:ok, ids} <- run_ops(report.ops, scope) do
      if apply?, do: ids, else: Repo.rollback(:dry_run)
    else
      {:error, errors} -> Repo.rollback({:errors, errors})
    end
  end

  # Every stored definition this import writes, and the lock of each field whose
  # values it rewrites, up front and in one order: taken one by one in the
  # file's order, after rows an earlier field rewrote, they could wait for a
  # content save or another field change that waits for this import
  # (`KilnCMS.CMS.FieldValueLock`, "The lock order").
  defp lock_fields(ops, scope) do
    written = Enum.filter(ops, &(&1.kind == :field and &1.op in [:update, :delete]))
    {rewriting, others} = Enum.split_with(written, &rewrites_values?/1)

    opts = [also: Enum.map(others, & &1.existing), timeout: scope[:lock_timeout]]

    case rewriting |> Enum.map(& &1.existing) |> FieldValueLock.lock_fields(opts) do
      :ok -> :ok
      {:error, message} -> {:error, [%{path: "document", messages: [message]}]}
    end
  end

  # `multiple` may change without the file naming it (`Changes.ClearMultiple`
  # on a type change).
  defp rewrites_values?(%{op: :delete}), do: true

  defp rewrites_values?(%{changes: changes}),
    do: Enum.any?(["name", "field_type", "format", "multiple"], &Map.has_key?(changes, &1))

  defp run_ops(ops, scope) do
    # `section_layouts: :deferred`: a field write leaves the layouts alone
    # (`Changes.KeepSectionLayouts`); they are reconciled once, after every
    # write, so a swap of two sections does not prune one mid-import.
    # `private_copies: :deferred`: likewise, whether a public field copies a
    # private one is asked of what the import leaves, not of each write.
    context =
      Map.merge(AfterCommit.context(), %{
        section_layouts: :deferred,
        private_copies: :deferred
      })

    opts = [actor: scope[:actor], tenant: scope[:tenant], context: context]
    # Everything stored already, so a new field can find its stored owner.
    ids =
      for %{existing: existing, path: path} when not is_nil(existing) <- ops,
          into: %{},
          do: {path, existing}

    # Fields before sections (#3061): a layout may only be created for a
    # section some field is in, and a new section's first field arrives in
    # this same import. Section writes need only the owner the `:types`
    # phase stored; field writes never read a section.
    with {:ok, ids} <- run_phase(ops, :types, ids, opts),
         {:ok, ids} <- run_phase(ops, :fields, ids, opts),
         {:ok, ids} <- run_phase(ops, :sections, ids, opts),
         {:ok, ids} <- run_phase(ops, :rules, ids, opts),
         {:ok, ids} <- run_phase(ops, :deletes, ids, opts),
         :ok <- check_private_copies(ops, ids) do
      reconcile_section_layouts(ops, ids, opts)
    end
  end

  # What `Validations.DefaultSource` left to the end: a field this import made
  # private, or gave a private field's name, that a public field copies. In the
  # middle of the import it may be copied by a field that turns private, takes
  # another default or is deleted further on.
  defp check_private_copies(ops, ids) do
    errors =
      for %{kind: :field, op: op, existing: existing, path: path} <- ops,
          op in [:create, :update],
          %{private: true} = field <- [ids[path]],
          is_nil(existing) or not existing.private or existing.name != field.name,
          [_ | _] = copies <- [DefaultSource.public_copies(field, field.name, field.org_id)],
          do: %{path: path, messages: [DefaultSource.copied_message(copies)]}

    if errors == [], do: :ok, else: {:error, errors}
  end

  # The per-write prune deferred above, once every write has run, dry runs
  # included (#2881): a section a field left (moved to another section, or
  # deleted) keeps its layout only while some top-level field still carries
  # it, as in the fields admin. The candidates are those sections and the
  # file's own section names; `SectionLayouts.prune_names/2` reads what is
  # stored now, counting a field of an unregistered type as a carrier.
  defp reconcile_section_layouts(ops, ids, opts) do
    candidates = left_sections(ops) ++ file_sections(ops, ids)

    case SectionLayouts.prune_names(candidates, opts) do
      :ok -> {:ok, ids}
      {:error, error} -> {:error, [%{path: "sections", messages: messages(error)}]}
    end
  end

  defp left_sections(ops) do
    for %{kind: :field, existing: %{section: section} = record} = op <- ops,
        is_binary(section),
        leaves_section?(op),
        owner = SectionLayouts.owner_of(record),
        not is_nil(owner),
        do: {owner, [section]}
  end

  defp leaves_section?(%{op: :delete}), do: true
  defp leaves_section?(%{op: :update, changes: changes}), do: Map.has_key?(changes, "section")
  defp leaves_section?(_op), do: false

  # The sections the file lays out (not the rows it leaves untouched). A
  # section op's owner is the type's name; a dynamic type the import created
  # is in `ids` by now.
  defp file_sections(ops, ids) do
    for %{kind: :section, op: op, owner: type} = section_op <- ops,
        op != :untouched,
        owner = section_owner(type, ids),
        not is_nil(owner),
        do: {owner, [section_name(section_op)]}
  end

  defp section_name(%{existing: %{name: name}}), do: name
  defp section_name(%{attrs: %{"name" => name}}), do: name

  defp section_owner(type, ids) do
    case Map.get(ids, "type:#{type}") do
      %{id: id} ->
        {:dynamic, id}

      nil ->
        case Enum.find(ContentTypes.types(), &(Atom.to_string(&1) == type)) do
          nil -> nil
          atom -> {:compiled, atom}
        end
    end
  end

  defp run_phase(ops, phase, ids, opts) do
    ops
    |> Enum.filter(&in_phase?(&1, phase))
    |> order(phase)
    |> Enum.reduce_while({:ok, ids}, fn op, {:ok, ids} ->
      Process.put({__MODULE__, :current}, op.path)

      case run_op(op, phase, ids, opts) do
        {:ok, ids} -> {:cont, {:ok, ids}}
        {:error, error} -> {:halt, {:error, [%{path: op.path, messages: messages(error)}]}}
      end
    end)
  end

  # A field other fields' rules read cannot go first: delete the readers.
  defp order(ops, :deletes),
    do:
      Enum.sort_by(
        ops,
        &(is_nil(Map.get(&1.existing, :visible_when)) and
            is_nil(Map.get(&1.existing, :required_when)))
      )

  defp order(ops, _phase), do: ops

  defp in_phase?(%{kind: :type, op: op}, :types), do: op in [:create, :update]
  defp in_phase?(%{kind: :section, op: op}, :sections), do: op in [:create, :update]
  defp in_phase?(%{kind: :section, op: :delete}, :deletes), do: true
  defp in_phase?(%{kind: :field, op: op}, :fields), do: op in [:create, :update]
  defp in_phase?(%{kind: :field, op: op} = o, :rules), do: op in [:create, :update] and rules?(o)
  defp in_phase?(%{kind: :field, op: :delete}, :deletes), do: true
  defp in_phase?(%{kind: :type, op: :delete}, :deletes), do: true
  defp in_phase?(_op, _phase), do: false

  defp rules?(%{op: :create, attrs: attrs}), do: Enum.any?(@rules, &(attrs[&1] != nil))
  defp rules?(%{op: :update, changes: changes}), do: Enum.any?(@rules, &Map.has_key?(changes, &1))

  defp run_op(%{kind: :type, op: :create, attrs: attrs, path: path}, :types, ids, opts) do
    with {:ok, type} <- CMS.create_type_definition(attrs, opts) do
      {:ok, Map.put(ids, path, type)}
    end
  end

  defp run_op(
         %{kind: :type, op: :update, existing: existing, changes: changes, path: path},
         :types,
         ids,
         opts
       ) do
    with {:ok, type} <- CMS.update_type_definition(existing, wanted(changes), opts) do
      {:ok, Map.put(ids, path, type)}
    end
  end

  defp run_op(%{kind: :field, op: :create} = op, :fields, ids, opts) do
    with {:ok, scope_ids} <- owner_ids(op, ids),
         attrs = op.attrs |> Map.drop(@rules) |> Map.merge(scope_ids),
         {:ok, field} <- CMS.create_field_definition(attrs, opts) do
      {:ok, Map.put(ids, op.path, field)}
    end
  end

  defp run_op(%{kind: :field, op: :update, existing: record} = op, :fields, ids, opts) do
    case Map.drop(op.changes, @rules) do
      empty when empty == %{} ->
        {:ok, Map.put(ids, op.path, record)}

      _changes ->
        params = op |> update_params() |> Map.merge(Map.get(op, :limits, %{}))

        with {:ok, field} <- CMS.update_field_definition(record, params, opts) do
          {:ok, Map.put(ids, op.path, field)}
        end
    end
  end

  defp run_op(%{kind: :field} = op, :rules, ids, opts) do
    record = Map.get(ids, op.path) || op.existing
    params = Map.new(@rules, &{&1, op.attrs[&1]})

    with {:ok, field} <- CMS.update_field_definition(record, params, opts) do
      {:ok, Map.put(ids, op.path, field)}
    end
  end

  defp run_op(
         %{kind: :section, op: :create, attrs: attrs, owner: type} = op,
         :sections,
         ids,
         opts
       ) do
    owner =
      case Map.get(ids, "type:#{type}") do
        %{id: id} -> %{"type_definition_id" => id}
        nil -> %{"content_type" => type}
      end

    with {:ok, section} <- CMS.create_field_section(Map.merge(attrs, owner), opts) do
      {:ok, Map.put(ids, op.path, section)}
    end
  end

  defp run_op(%{kind: :section, op: :update, existing: record} = op, :sections, ids, opts) do
    with {:ok, section} <- CMS.update_field_section(record, wanted(op.changes), opts) do
      {:ok, Map.put(ids, op.path, section)}
    end
  end

  defp run_op(%{kind: :section, op: :delete, existing: record}, :deletes, ids, opts) do
    with :ok <- CMS.destroy_field_section(record, opts), do: {:ok, ids}
  end

  # The type's own destroy: an AshArchival soft delete (#2440).
  defp run_op(%{kind: :type, op: :delete, existing: type}, :deletes, ids, opts) do
    with :ok <- CMS.destroy_type_definition(type, opts), do: {:ok, ids}
  end

  defp run_op(%{kind: :field, op: :delete, existing: record}, :deletes, ids, opts) do
    # A parent's delete cascades to its children; they may already be gone.
    case CMS.get_field_definition(record.id, Keyword.take(opts, [:actor, :tenant])) do
      {:ok, current} ->
        with :ok <- CMS.destroy_field_definition(current, opts), do: {:ok, ids}

      _gone ->
        {:ok, ids}
    end
  end

  # What an update of a field writes in the `:fields` phase; its rules follow.
  defp update_params(%{existing: record, changes: changes, attrs: attrs}) do
    changes
    |> Map.drop(@rules)
    |> wanted()
    |> with_widget(attrs)
    |> narrow_held(record, changes)
  end

  defp wanted(changes), do: Map.new(changes, fn {key, {_from, to}} -> {key, to} end)

  # The file's editor widget (#2284) goes with every update of its field,
  # even when it equals the stored one: left out, a change the widget no
  # longer suits (`multiple` on a radios select) would silently clear it
  # (`Changes.ClearWidget`) instead of being refused, and the next import
  # would see the file and the site disagree again.
  defp with_widget(params, attrs) do
    case Map.fetch(attrs, "widget") do
      {:ok, widget} -> Map.put_new(params, "widget", widget)
      :error -> params
    end
  end

  # A held list (#2680) stays a list through every update but one that asks
  # to narrow it. A file that says it is not a list asks; the narrowing was
  # reported as blocked data loss (`data_loss/1`) unless it holds nothing.
  defp narrow_held(params, record, changes) do
    if match?({true, false}, changes["multiple"]) and FieldDefinition.held_list?(record),
      do: Map.put(params, "narrow_held_list?", true),
      else: params
  end

  # The ids that tie a new field to its owner, resolved from what the earlier
  # ops created (or the stored owner).
  defp owner_ids(%{parent: {key, parent_path}}, ids) do
    case Map.get(ids, parent_path) do
      nil ->
        {:error, "its parent field #{parent_path} was not found"}

      parent ->
        {:ok, %{owner_column(key) => parent.id}}
    end
  end

  defp owner_ids(%{path: path}, ids) do
    type = path |> String.split(".") |> hd()

    case Map.get(ids, "type:#{type}") do
      %{id: id} -> {:ok, %{"type_definition_id" => id}}
      nil -> {:ok, %{"content_type" => type}}
    end
  end

  defp owner_column("link_fields"), do: "link_of_id"
  defp owner_column("item_types"), do: "flex_of_id"
  defp owner_column("group_fields"), do: "group_of_id"

  defp messages(error) when is_binary(error), do: [error]

  defp messages(%{errors: errors}) when is_list(errors),
    do: Enum.map(errors, &Exception.message/1)

  defp messages(error), do: [Exception.message(error)]

  # --- text ------------------------------------------------------------------

  @doc "A plain-text rendering of a report: the diff, then what blocked or failed."
  @spec describe(report()) :: String.t()
  def describe(report) do
    lines =
      for op <- report.ops, op.op != :unchanged do
        line(op)
      end

    counts = report.counts

    summary =
      "#{Map.get(counts, :create, 0)} to create, #{Map.get(counts, :update, 0)} to update, " <>
        "#{Map.get(counts, :delete, 0)} to delete, #{Map.get(counts, :unchanged, 0)} unchanged" <>
        if(report.untouched == [],
          do: "",
          else: ", #{length(report.untouched)} not in the file (kept)"
        )

    blocked =
      for %{path: path, reason: reason} <- report.blocked, do: "BLOCKED #{path}: #{reason}"

    errors =
      for %{path: path, messages: ms} <- report.errors,
          do: "ERROR #{path}: #{Enum.join(ms, "; ")}"

    Enum.join(lines ++ [summary] ++ blocked ++ errors, "\n")
  end

  defp line(%{op: :create, kind: :section, path: path, attrs: attrs}),
    do: "+ #{path} (#{attrs["display"]})"

  defp line(%{op: :create, path: path, attrs: attrs}),
    do: "+ #{path} (#{attrs["field_type"] || "type"})"

  defp line(%{op: :update, path: path, changes: changes}),
    do: "~ #{path}: #{changes |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"

  defp line(%{op: :delete, kind: :type, path: path}), do: "- #{path} (archive)"
  defp line(%{op: :delete, path: path}), do: "- #{path}"
  defp line(%{op: :untouched, path: path}), do: "? #{path} (not in the file)"

  # --- command line glue (mix tasks and the release) ---------------------------

  @shell_opts [
    :actor,
    :org,
    :out,
    :apply,
    :prune,
    :prune_types,
    :allow_data_loss,
    :grants,
    :allow_widening
  ]
  # Flags that mean something to one document only (#2439): refused with the
  # other, so a flag is never silently ignored.
  @definition_flags [:prune, :prune_types, :allow_data_loss]
  @grant_flags [:allow_widening]

  @doc """
  `mix kiln.fields.export` for both the task and the release. With
  `grants: true` it writes the roles' field grants document
  (`KilnCMS.CMS.FieldGrantSync`) instead of the definitions.
  """
  @spec export_file(Path.t() | nil, keyword(), (String.t() -> any())) ::
          {:ok, map()} | {:error, String.t()}
  def export_file(path, opts, shell) do
    if Keyword.get(opts, :grants) == true,
      do: export_grants(path, Keyword.delete(opts, :grants), shell),
      else: export_definitions(path, Keyword.delete(opts, :grants), shell)
  end

  defp export_grants(path, opts, shell) do
    with {:ok, opts} <- known(opts),
         {:ok, scope} <- KilnCMS.Portability.CLI.scope(opts, shell),
         {:ok, doc} <- grants_forbidden(FieldGrantSync.export(scope), scope) do
      json = Jason.encode!(doc, pretty: true)

      if path do
        write(path, json)
        shell.("Wrote the field grants of #{length(doc["roles"])} role(s) to #{path}")
      else
        shell.(json)
      end

      {:ok, doc}
    end
  end

  defp export_definitions(path, opts, shell) do
    with {:ok, opts} <- known(opts),
         {:ok, scope} <- KilnCMS.Portability.CLI.scope(opts, shell),
         {:ok, doc} <- export(scope) |> forbidden() do
      json = Jason.encode!(doc, pretty: true)

      if path do
        write(path, json)
        shell.("Wrote #{count(doc)} field definition(s) to #{path}")
      else
        shell.(json)
      end

      {:ok, doc}
    end
  end

  @doc """
  `mix kiln.fields.import` for both the task and the release. A role field
  grants document (its `"format"`, #2439) goes to `KilnCMS.CMS.FieldGrantSync`.
  """
  @spec import_file(Path.t(), keyword(), (String.t() -> any())) ::
          {:ok, report()} | {:error, String.t()}
  def import_file(path, opts, shell) do
    with {:ok, opts} <- known(opts),
         {:ok, doc} <- read(path) do
      if is_map(doc) and doc["format"] == FieldGrantSync.format(),
        do: import_grants(doc, opts, shell),
        else: import_definitions(doc, opts, shell)
    end
  end

  defp import_grants(doc, opts, shell) do
    with :ok <- only_flags(opts, @definition_flags ++ [:grants], "a role field grants document"),
         {:ok, scope} <- KilnCMS.Portability.CLI.scope(opts, shell) do
      run_opts =
        scope ++
          [
            apply?: Keyword.get(opts, :apply, false) == true,
            allow_widening?: Keyword.get(opts, :allow_widening, false) == true
          ]

      case FieldGrantSync.import_doc(doc, run_opts) do
        {:error, :forbidden} ->
          {:error, FieldGrantSync.forbidden_message(scope[:actor])}

        {:ok, report} ->
          shell.(banner(report))
          shell.(FieldGrantSync.describe(report))
          {:ok, report}

        {:error, report} ->
          shell.(FieldGrantSync.describe(report))

          {:error,
           "Nothing was written. Fix the problems above, or pass --allow-widening for a blocked change."}
      end
    end
  end

  defp import_definitions(doc, opts, shell) do
    with :ok <- only_flags(opts, @grant_flags ++ [:grants], "a field definitions document"),
         {:ok, scope} <- KilnCMS.Portability.CLI.scope(opts, shell) do
      run_opts =
        scope ++
          [
            apply?: Keyword.get(opts, :apply, false) == true,
            prune?: Keyword.get(opts, :prune, false) == true,
            prune_types?: Keyword.get(opts, :prune_types, false) == true,
            allow_data_loss?: Keyword.get(opts, :allow_data_loss, false) == true
          ]

      report_import(import_doc(doc, run_opts), shell)
    end
  end

  defp banner(%{applied?: true}), do: "── APPLIED ──"
  defp banner(_report), do: "── DRY RUN — nothing was written ──"

  defp only_flags(opts, refused, document) do
    case for(flag <- refused, Keyword.get(opts, flag) not in [nil, false], do: flag) do
      [] ->
        :ok

      flags ->
        {:error,
         "#{Enum.map_join(flags, ", ", &("--" <> String.replace(to_string(&1), "_", "-")))} " <>
           "does not apply to #{document}"}
    end
  end

  defp grants_forbidden({:error, :forbidden}, scope),
    do: {:error, FieldGrantSync.forbidden_message(scope[:actor])}

  defp grants_forbidden(other, _scope), do: other

  defp report_import({:ok, report}, shell) do
    shell.(banner(report))

    shell.(describe(report))
    {:ok, report}
  end

  defp report_import({:error, :forbidden}, _shell),
    do: {:error, "That user cannot define fields (admin only)."}

  defp report_import({:error, report}, shell) do
    shell.(describe(report))

    {:error,
     "Nothing was written. Fix the problems above, or pass --allow-data-loss for a blocked change."}
  end

  defp known(opts) do
    case Keyword.keys(opts) -- @shell_opts do
      [] ->
        {:ok, opts}

      unknown ->
        {:error, "Unknown option(s) #{Enum.map_join(Enum.uniq(unknown), ", ", &inspect/1)}"}
    end
  end

  defp forbidden({:error, :forbidden}),
    do: {:error, "That user cannot define fields (admin only)."}

  defp forbidden(other), do: other

  defp count(doc), do: doc["owners"] |> Enum.map(&length(&1["fields"])) |> Enum.sum()

  # The path is the operator's own argument.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(path, json), do: File.write!(path, json)

  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    with {:ok, json} <- File.read(path),
         {:ok, doc} <- Jason.decode(json) do
      {:ok, doc}
    else
      {:error, %Jason.DecodeError{} = error} ->
        {:error, "#{path} is not valid JSON: #{Exception.message(error)}"}

      {:error, reason} ->
        {:error, "Could not read #{path}: #{inspect(reason)}"}
    end
  end
end
