defmodule KilnCMS.CMS.RestoredValues do
  @moduledoc """
  What a version's stored field values become under today's field definitions
  when that version is restored (#3995): every value a field can still hold, and
  a list of what was left out.

  Used only by a version restore (`KilnCMS.CMS.Changes.ApplyCustomFields.apply_restored/3`
  with `refusals: :leave_out`). Every other write refuses a value its field
  cannot hold, publishing a working copy included.

  ## What comes back

  Each value goes through the coercion a save uses. A refused one is then:

    * converted the way a change of the field's type converts it
      (`KilnCMS.CMS.FieldRetype`). History does not record the type a value was
      saved under, so that is read off the value's shape;
    * taken apart, when it is a list, a group or flexible content: the items,
      sub-values and link details the field can hold stay;
    * left out otherwise. It is never replaced by the field's default.

  A row or an item goes as a whole when a value its sub-field **requires** is
  left out. One that merely has no value there, because the sub-field is newer,
  stays. The number of items is not judged: like the other constraints
  tightened since, that is for the next edit.

  ## Gone is not the same as hidden

  A media item, a document or a person that no longer exists is left out. One
  the restoring person may not read is not reported as gone: the read is made
  with `authorize_with: :error`, and its refusal stops the restore. So does any
  other failure of that read.

  ## What is reported

  One `t:entry/0` per field. The message names the field and which part of it
  was left out, never the value.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  require Ash.Query

  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldRetype
  alias KilnCMS.CMS.HeldSubFields
  alias KilnCMS.CMS.ReferenceSnapshots
  alias KilnCMS.CMS.ScalarLists

  @typedoc """
  Why a value was left out:

    * `:invalid` the field cannot hold it;
    * `:missing` the field is required and the version has no value for it;
    * `:gone` it names a record or a person that no longer exists;
    * `:taken` the field's values are unique and another record has this one;
    * `:undeclared` no field takes it any more.
  """
  @type reason :: :invalid | :missing | :gone | :taken | :undeclared

  @type entry :: %{field: String.t(), reason: reason(), message: String.t()}

  @typedoc "A part of a value that was left out; `nil` is the whole of it."
  @type problem :: {String.t() | nil, reason()}

  @typedoc """
  The write path's own answers for a definition and a value: `attempt` coerces
  it, without the constraints, and `blank?` says whether it is no value. The
  read options are the restoring person's, and `held_subs` the sub-fields of a
  type this release does not know (`KilnCMS.CMS.HeldSubFields`).
  """
  @type env :: %{
          blank?: (map(), term() -> boolean()),
          attempt: (map(), term() -> :skip | {:ok, term()} | {:error, term()} | {:errors, term()}),
          read_opts: keyword(),
          held_subs: HeldSubFields.t()
        }

  @record_types [:media, :reference]
  @list_types ScalarLists.types()
  @never_converted [:media, :reference, :group, :flexible, :user, :computed]

  # More parts than this are counted, not named.
  @named_parts 5

  @doc """
  The value to store for `definition` from a version's `raw` one, if any, and
  what was left out of it.
  """
  @spec bring_back(map(), term(), env()) :: {{:ok, term()} | :none, [problem()]}
  def bring_back(definition, raw, env) do
    definition = uncounted(definition)

    with false <- nothing?(definition, raw, env),
         {value, problems} when value != :none or problems != [] <-
           field(definition, raw, definition.name, env) do
      {value, problems}
    else
      _nothing -> absent(definition, env)
    end
  end

  @doc "The entry for `definition`, or `nil` when nothing was left out."
  @spec entry(map(), [problem()]) :: entry() | nil
  def entry(_definition, []), do: nil

  def entry(%{name: name, label: label}, problems) do
    %{
      field: name,
      reason: common_reason(problems),
      message: message("#{label} (#{name})", problems)
    }
  end

  @doc "The entry for a stored key that no field takes any more."
  @spec undeclared(String.t()) :: entry()
  def undeclared(key) do
    %{
      field: key,
      reason: :undeclared,
      message:
        dgettext("errors", "No field holds the value stored as “%{key}” any more", key: key)
    }
  end

  # ── One field ─────────────────────────────────────────────────────────────

  # Nothing in the version: the default, as on any restore, else blank. A
  # default the field itself would refuse is no value either.
  defp absent(definition, env) do
    case env.attempt.(%{definition | required: false}, nil) do
      {:ok, value} -> {{:ok, value}, []}
      _none when definition.required -> {:none, [{nil, :missing}]}
      _none -> {:none, []}
    end
  end

  defp nothing?(%{field_type: type}, raw, _env) when type in [:group, :flexible], do: blank?(raw)

  # An empty list says nothing for a field of one value either.
  defp nothing?(%{field_type: type}, [], _env)
       when type in @list_types or type in @record_types or type == :user,
       do: true

  defp nothing?(definition, raw, env), do: env.blank?.(definition, raw)

  defp field(%{field_type: :group} = definition, raw, path, env) do
    rows = raw |> List.wrap() |> Enum.with_index() |> Enum.reject(&blank?(elem(&1, 0)))
    several? = definition.multiple == true or length(rows) > 1

    rows =
      for {row, index} <- rows do
        at = if several?, do: "#{path}[#{index}]", else: path
        {at, row(row, definition, at, env)}
      end

    if definition.multiple == true, do: all(rows), else: rows |> first() |> unplaced(path)
  end

  defp field(%{field_type: :flexible} = definition, raw, path, env) when is_list(raw) do
    {results, _used} =
      raw
      |> Enum.with_index()
      |> Enum.reject(fn {item, _index} -> blank?(item) end)
      |> Enum.map_reduce(MapSet.new(), fn {item, index}, used ->
        at = "#{path}[#{index}]"
        {id, used} = item_id(item, used)
        {{at, item(item, id, definition, at, env)}, used}
      end)

    all(results)
  end

  defp field(%{field_type: :flexible}, _raw, _path, _env), do: {:none, [{nil, :invalid}]}

  defp field(%{field_type: type} = definition, raw, _path, env) when type in @record_types,
    do: records(definition, raw, env)

  defp field(%{field_type: type} = definition, raw, _path, env)
       when type in @list_types or type == :user do
    cond do
      Map.get(definition, :multiple) == true -> list(definition, raw, env)
      # Stored while the field held several: one of them stays.
      is_list(raw) -> raw |> numbered(&value(definition, &1, env)) |> first()
      true -> value(definition, raw, env)
    end
  end

  defp field(definition, raw, _path, env), do: value(definition, raw, env)

  # ── One value ─────────────────────────────────────────────────────────────

  defp value(definition, raw, env) do
    case env.attempt.(definition, raw) do
      {:ok, value} -> {{:ok, value}, []}
      _refused -> convert(definition, raw)
    end
  end

  # A person who left the site, or was erased.
  defp convert(%{field_type: :user}, raw),
    do: {:none, [{nil, if(uuid(raw), do: :gone, else: :invalid)}]}

  defp convert(%{field_type: type}, _raw) when type in @never_converted,
    do: {:none, [{nil, :invalid}]}

  defp convert(definition, raw) do
    case FieldRetype.convert(raw, guess(raw), definition) do
      {:ok, {:put, value}, tally} -> {{:ok, value}, lost(tally)}
      {:ok, :keep, tally} -> {{:ok, raw}, lost(tally)}
      _lost -> {:none, [{nil, :invalid}]}
    end
  end

  defp lost(%{removed: 0}), do: []
  defp lost(_tally), do: [{nil, :invalid}]

  # The type `raw` may have been saved under. Read as rich text where it is text
  # at all: markup has no place in any of the types that refuse text.
  defp guess(raw) when is_integer(raw), do: %{field_type: :integer, multiple: false}
  defp guess(raw) when is_float(raw), do: %{field_type: :float, multiple: false}
  defp guess(raw) when is_boolean(raw), do: %{field_type: :boolean, multiple: false}
  defp guess(raw) when is_list(raw), do: %{field_type: :string, multiple: true}

  defp guess(raw) when is_binary(raw) do
    text = String.trim(raw)

    cond do
      match?({:ok, _date}, Date.from_iso8601(text)) ->
        %{field_type: :date, multiple: false}

      match?({:ok, _at}, NaiveDateTime.from_iso8601(text)) ->
        %{field_type: :datetime, multiple: false}

      true ->
        %{field_type: :text, format: :rich, multiple: false}
    end
  end

  defp guess(_raw), do: %{field_type: :json, multiple: false}

  # ── Lists of values ───────────────────────────────────────────────────────

  defp list(definition, raw, env) do
    case env.attempt.(definition, raw) do
      {:ok, items} ->
        {{:ok, items}, []}

      _refused ->
        {result, problems} = raw |> numbered(&value(definition, &1, env)) |> all()
        {distinct(result, definition.field_type), problems}
    end
  end

  # Each item's result under its position, counted from 1.
  defp numbered(raw, fun) do
    raw
    |> List.wrap()
    |> Enum.reject(&empty?/1)
    |> Enum.with_index(1)
    |> Enum.map(fn {item, position} ->
      {dgettext("errors", "item %{position}", position: position), fun.(item)}
    end)
  end

  defp distinct({:ok, items}, type) do
    if type == :user or ScalarLists.distinct?(type),
      do: {:ok, Enum.uniq(items)},
      else: {:ok, items}
  end

  defp distinct(:none, _type), do: :none

  # Every result under its place: a list of what is left, and the problems. An
  # item of a list may itself have become several.
  defp all(results) do
    kept =
      Enum.flat_map(results, fn
        {_at, {{:ok, value}, _problems}} -> List.wrap(value)
        {_at, {:none, _problems}} -> []
      end)

    problems = Enum.flat_map(results, fn {at, {_value, problems}} -> placed(problems, at) end)
    {if(kept == [], do: :none, else: {:ok, kept}), problems}
  end

  # The first result with a value, for a field that holds one. The others were
  # stored too, so they are left out like any value.
  defp first(results) do
    case Enum.split_while(results, &match?({_at, {:none, _problems}}, &1)) do
      {[{_only, {:none, problems}}], []} ->
        {:none, problems}

      {none, []} ->
        {:none, Enum.flat_map(none, fn {at, {:none, problems}} -> placed(problems, at) end)}

      {before, [{_at, {value, problems}} | others]} ->
        skipped = Enum.flat_map(before, fn {at, {:none, problems}} -> placed(problems, at) end)
        {value, problems ++ skipped ++ Enum.map(others, fn {at, _result} -> {at, :invalid} end)}
    end
  end

  # A problem with the whole of a field needs no place in it.
  defp unplaced({value, problems}, path),
    do: {value, Enum.map(problems, fn {at, reason} -> {if(at != path, do: at), reason} end)}

  defp placed(problems, at), do: Enum.map(problems, fn {part, reason} -> {part || at, reason} end)

  # ── Media and references ──────────────────────────────────────────────────

  # Read as a save reads them. Only when that is refused is each one looked up,
  # to tell what is gone from what the field cannot hold.
  defp records(definition, raw, env) do
    several? = Map.get(definition, :multiple) == true

    # A single field handed a list keeps one, which the save would do unasked.
    case (several? or not is_list(raw)) && env.attempt.(definition, raw) do
      {:ok, value} -> {{:ok, value}, []}
      _refused -> known_records(definition, raw, several?, env)
    end
  end

  defp known_records(definition, raw, several?, env) do
    items = raw |> List.wrap() |> Enum.reject(&empty?/1)
    targets = Enum.map(items, &target(definition, &1))
    found = found(targets, env.read_opts)

    results =
      items
      |> Enum.zip(targets)
      |> numbered(fn {item, target} ->
        case standing(item, target, found) do
          :ok -> connection(definition, item, env)
          reason -> {:none, [{nil, reason}]}
        end
      end)

    cond do
      several? -> results |> all() |> once()
      is_list(raw) -> first(results)
      # An empty map, which names nothing.
      results == [] -> {:none, [{nil, :invalid}]}
      true -> results |> hd() |> elem(1)
    end
  end

  # A list names each record once.
  defp once({{:ok, snapshots}, problems}),
    do: {{:ok, Enum.uniq_by(snapshots, &{&1["type"], &1["id"]})}, problems}

  defp once(none), do: none

  # Looked up first: a type renamed since left its old name in the version, and
  # its documents are still found.
  defp standing(_item, reason, _found) when is_atom(reason), do: reason

  defp standing(item, {type, _id} = target, found) do
    cond do
      MapSet.member?(found, target) -> :ok
      of_another_kind?(item, type) -> :invalid
      true -> :gone
    end
  end

  # Stored when the field named something else (a document of another type, or a
  # media item). That record was not looked for, so nothing says it is gone.
  defp of_another_kind?(%{"type" => given}, type) when is_binary(given),
    do: given != to_string(type)

  defp of_another_kind?(%{"url" => _url}, type), do: type != :media
  defp of_another_kind?(_item, _type), do: false

  # What an item names: `{type, id}` (`:media` for a media item), or why that
  # cannot be said.
  defp target(%{field_type: :media}, item), do: with_id(:media, item)

  defp target(definition, item) do
    given = if is_map(item), do: item["type"]

    case FieldDefinition.reference_targets(definition) do
      [only] -> with_id(only, item)
      allowed -> if given in allowed, do: with_id(given, item), else: :invalid
    end
  end

  defp with_id(type, item) do
    case uuid(item) do
      nil -> :invalid
      id -> {type, id}
    end
  end

  # One read per type. A refusal raises, and so does any other failure.
  defp found(targets, read_opts) do
    read_opts = Keyword.put(read_opts, :authorize_with, :error)

    targets
    |> Enum.reject(&is_atom/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {type, ids} -> type |> ids(ids, read_opts) |> Enum.map(&{type, &1}) end)
    |> MapSet.new()
  end

  defp ids(:media, ids, read_opts) do
    query = Ash.Query.filter(KilnCMS.CMS.MediaItem, id in ^ids)

    read_opts
    |> Keyword.put(:query, query)
    |> KilnCMS.CMS.list_media_items!()
    |> Enum.map(& &1.id)
  end

  # A type that is gone took its documents with it.
  defp ids(type, ids, read_opts) do
    if ContentTypes.get(type, read_opts[:tenant]) do
      type
      |> ContentTypes.list!(
        Keyword.put(read_opts, :query, filter: [id: [in: ids]], select: [:id])
      )
      |> Enum.map(& &1.id)
    else
      []
    end
  end

  # A record that is there: what its field still refuses is a link detail, and
  # the connection stays without it.
  defp connection(definition, item, env) do
    single = %{definition | multiple: false}

    case env.attempt.(single, item) do
      {:ok, snapshot} -> {{:ok, snapshot}, []}
      _refused -> linked(single, item, env)
    end
  end

  defp linked(definition, item, env) do
    links = FieldDefinition.link_fields(definition)
    given = link_values(item)

    {values, problems} =
      Enum.reduce(links, {%{}, []}, fn link, {values, problems} ->
        {value, found} = bring_back(link, given[link.name], env)
        {put(values, link.name, value), problems ++ placed(found, link.label)}
      end)

    case env.attempt.(%{definition | link_fields: []}, item) do
      {:ok, snapshot} ->
        {{:ok, if(values == %{}, do: snapshot, else: Map.put(snapshot, "link", values))},
         problems}

      # The record was read a moment ago, so this is a read that failed, and a
      # failed read must not cost the value.
      _refused ->
        raise "a #{definition.field_type} value could not be checked while restoring a version"
    end
  end

  defp link_values(%{"link" => %{} = link}), do: link
  defp link_values(_item), do: %{}

  # ── Groups and flexible content ───────────────────────────────────────────

  # A held sub-field's value (`HeldSubFields`) comes back as it was saved.
  defp row(%{} = row, definition, path, env) do
    {held, row} = HeldSubFields.split(row, definition, env.held_subs)
    subs = definition |> FieldDefinition.group_fields() |> Conditions.apply_to(row)

    case with_held(sub_values(subs, row, path, env), held) do
      {:dropped, reason} -> {:none, [{path, reason}]}
      {values, problems} when values == %{} -> {:none, problems}
      {values, problems} -> {{:ok, values}, problems}
    end
  end

  defp row(_row, _definition, path, _env), do: {:none, [{path, :invalid}]}

  defp with_held({%{} = values, problems}, held), do: {Map.merge(values, held), problems}
  defp with_held(dropped, _held), do: dropped

  @item_meta ~w(_id _type _settings)

  defp item(%{} = item, id, definition, path, env) do
    type = definition |> FieldDefinition.item_types() |> Enum.find(&(&1.name == item["_type"]))
    if type, do: typed_item(item, id, type, path, env), else: {:none, [{path, :undeclared}]}
  end

  defp item(_item, _id, _definition, path, _env), do: {:none, [{path, :invalid}]}

  defp typed_item(item, id, type, path, env) do
    content = Map.drop(item, @item_meta)
    settings = if is_map(item["_settings"]), do: item["_settings"], else: %{}
    {held, content} = HeldSubFields.split(content, type, env.held_subs)
    {held_settings, settings} = HeldSubFields.split(settings, type, env.held_subs)

    # An item's conditions see its content and its settings together.
    {setting_subs, content_subs} =
      type
      |> FieldDefinition.group_fields()
      |> Conditions.apply_to(Map.merge(content, settings))
      |> Enum.split_with(& &1.item_setting)

    with {%{} = content, problems} <-
           content_subs |> sub_values(content, path, env) |> with_held(held),
         {%{} = settings, more} <-
           setting_subs
           |> sub_values(settings, path <> "._settings", env)
           |> with_held(held_settings) do
      if content == %{} and settings == %{},
        do: {:none, problems ++ more},
        else: {{:ok, assemble(content, settings, id, type)}, problems ++ more}
    else
      {:dropped, reason} -> {:none, [{path, reason}]}
    end
  end

  defp assemble(content, settings, id, type) do
    item = Map.merge(content, %{"_id" => id, "_type" => type.name})
    if settings == %{}, do: item, else: Map.put(item, "_settings", settings)
  end

  # The id a save would keep: a UUID no earlier item of the field has.
  defp item_id(item, used) do
    given = if is_map(item), do: item["_id"]

    id =
      case is_binary(given) && Ecto.UUID.cast(given) do
        {:ok, id} -> if MapSet.member?(used, id), do: Ash.UUID.generate(), else: id
        _none -> Ash.UUID.generate()
      end

    {id, MapSet.put(used, id)}
  end

  # The values a row keeps and what it leaves out, or `{:dropped, reason}` when
  # it cannot stand without one of them.
  defp sub_values(subs, given, path, env) do
    known = Enum.map(subs, & &1.name)

    undeclared =
      for {key, value} <- Enum.sort(given), key not in known, not blank?(value) do
        {"#{path}.#{key}", :undeclared}
      end

    Enum.reduce_while(subs, {%{}, undeclared}, fn sub, {values, problems} ->
      {value, found} = sub_value(sub, given[sub.name], "#{path}.#{sub.name}", env)

      case {value, found} do
        {:none, [{_part, reason} | _]} when sub.required and reason != :missing ->
          {:halt, {:dropped, reason}}

        _kept ->
          {:cont, {put(values, sub.name, value), problems ++ found}}
      end
    end)
  end

  # A flexible sub-field names its own items' places; any other holds one value.
  defp sub_value(%{field_type: :flexible} = sub, raw, path, env) do
    sub = uncounted(sub)

    if blank?(raw) do
      {:none, if(sub.required, do: [{"#{sub.label} (#{path})", :missing}], else: [])}
    else
      sub |> field(raw, path, env) |> at_place("#{sub.label} (#{path})")
    end
  end

  defp sub_value(sub, raw, path, env),
    do:
      sub
      |> Map.put(:multiple, false)
      |> bring_back(raw, env)
      |> at_place("#{sub.label} (#{path})")

  defp at_place({value, problems}, place), do: {value, placed(problems, place)}

  defp put(values, name, {:ok, value}), do: Map.put(values, name, value)
  defp put(values, _name, :none), do: values

  # ── Shapes ────────────────────────────────────────────────────────────────

  # How many items a field takes is for the next edit to judge.
  defp uncounted(definition),
    do: Map.merge(definition, %{min_items: nil, max_items: nil})

  defp uuid(%{"id" => id}), do: ReferenceSnapshots.canonical_id(id)
  defp uuid(id) when is_binary(id), do: id |> String.trim() |> ReferenceSnapshots.canonical_id()
  defp uuid(_value), do: nil

  defp empty?(value) when is_binary(value), do: String.trim(value) == ""
  defp empty?(value), do: value in [nil, [], %{}]

  # A row or an item holding nothing but blanks is one the editor had open.
  defp blank?(%{} = map) when not is_struct(map),
    do: map |> Map.drop(@item_meta -- ["_settings"]) |> Map.values() |> Enum.all?(&blank?/1)

  defp blank?(list) when is_list(list), do: Enum.all?(list, &blank?/1)
  defp blank?(value), do: empty?(value)

  # ── Words ─────────────────────────────────────────────────────────────────

  defp common_reason(problems) do
    case problems |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
      [reason] -> reason
      _several -> :invalid
    end
  end

  defp message(field, problems) do
    problems
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.sort()
    |> Enum.map_join(". ", fn {reason, parts} ->
      if nil in parts, do: whole(reason, field), else: parts(reason, field, named(parts))
    end)
  end

  defp named(parts) do
    parts = Enum.uniq(parts)
    {named, others} = Enum.split(parts, @named_parts)
    if others == [], do: Enum.join(named, ", "), else: Enum.join(named, ", ") <> ", …"
  end

  defp whole(:invalid, field),
    do: dgettext("errors", "%{field} can't hold the value that version has", field: field)

  defp whole(:missing, field),
    do:
      dgettext("errors", "%{field} is required, and that version has no value for it",
        field: field
      )

  defp whole(:gone, field),
    do: dgettext("errors", "%{field} names something that no longer exists", field: field)

  defp whole(:taken, field),
    do: dgettext("errors", "%{field} holds a value another record already uses", field: field)

  defp whole(:undeclared, field),
    do: dgettext("errors", "%{field} holds a value no field takes any more", field: field)

  defp parts(:gone, field, parts),
    do: dgettext("errors", "%{field}: no longer exists: %{parts}", field: field, parts: parts)

  defp parts(:missing, field, parts),
    do:
      dgettext("errors", "%{field}: required, but empty in that version: %{parts}",
        field: field,
        parts: parts
      )

  defp parts(:undeclared, field, parts),
    do:
      dgettext("errors", "%{field}: no field takes it any more: %{parts}",
        field: field,
        parts: parts
      )

  defp parts(_invalid, field, parts),
    do:
      dgettext("errors", "%{field}: can't be held by the field: %{parts}",
        field: field,
        parts: parts
      )
end
