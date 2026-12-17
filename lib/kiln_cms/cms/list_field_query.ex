defmodule KilnCMS.CMS.ListFieldQuery do
  @moduledoc """
  The content list's custom-field conditions and field sort (#2293), turned
  into the read arguments the `CustomFieldQuery` preparation understands.

  This is the **only** place the list names `custom_filter` / `custom_sort`:
  the list holds `%{field:, op:, value:}` conditions, all of which apply,
  and a `{name, dir}` sort, and `arguments/3` is the one function that knows
  how they spell as API arguments. When that vocabulary moves (#2292) this
  body is what changes.

  A condition's `op` is the list's own, per field type (`ops/1`):

  | type | ops |
  |------|-----|
  | `string`, `url` | `eq`, `contains`, `null` |
  | `text` | `contains`, `null` |
  | `integer`, `float` | `eq`, `gt`, `gte`, `lt`, `lte`, `null` |
  | `boolean` | `eq`, `null` |
  | `date` | `eq`, `gte`, `lte`, `null` |
  | `datetime` | `gte`, `lte`, `null` (whole days, inclusive) |
  | `select` | `eq`, `null` |
  | `reference`, `user`, `media` | `eq` (an id), `null` |
  | `email`, `telephone`, `slug` | `eq`, `contains`, `null` |
  | `color` | `eq`, `null` |
  | `time` | `eq`, `gte`, `lte`, `null` |
  | a list (`list_field?/1`) | `has`, `has_none`, `count`, `null` |
  | a list of date-times | `count`, `null` |

  A **list** (#2679) is a `multiple` scalar field (`KilnCMS.CMS.ScalarLists`:
  phrases, terms, numbers, dates, links, …) or a `:user` field holding several
  people (`KilnCMS.CMS.PeopleLists`). `has` keeps the rows whose list holds
  the value, `has_none` those whose list does not (a row with no value
  included), and `count` those holding exactly that many items; the value of
  `has`/`has_none` is checked as one item of the list's type, and `count`'s is
  a whole number. A list of date-times offers no `has`: the list asks by
  whole days and an item is one instant. Lists are never sortable.

  `contains` is a case-insensitive substring match: the value is wrapped in
  `%…%` here with `\\`, `%` and `_` escaped, so `50%` finds "50%" and not
  "50 anything". `null` takes `true` (no value) or `false` (has a value).

  A value is at most `max_value_length/0` characters and is checked by
  `cast/3` against the field (an integer parses, a select value is one of its
  options unless it allows custom values, a date is ISO 8601, an id is a UUID).
  A `datetime` condition is by whole days: `gte` starts at the day's start,
  `lte` runs up to the start of the next day.

  A plugin field type (#3412) is listed by the core type its
  `c:Kiln.FieldType.graphql_kind/1` maps to (`list_type/1`): `:int` as
  `integer`, `:float` as `float`, `:boolean` as `boolean`, `:date` as `date`,
  and `:string` or `:datetime` as `string` (a plugin's date-time spelling is its
  own, so it is matched as text). A plugin type with no such kind (`:json`, or
  none), or whose `graphql_kind/1` raises (logged once per module), has no
  conditions and no sort. The console checks the value as that
  core type, so "ten" is refused for an `:int` plugin field; the API's
  `custom_filter` (`KilnCMS.CMS.Preparations.CustomFieldQuery`) does the
  comparing, as the kind's value.

  `sortable?/1` says which fields the list can order by: a single-valued
  `string`, `text`, `integer`, `float`, `boolean`, `date`, `datetime`, `url`, `select`,
  `email`, `telephone`, `color`, `slug`, `time`, `reference` or `media`. The sort is passed as `custom_sort` (`name`, or `-name` for
  descending), and rows without a value come last either way.

  A `reference` or `media` field orders by its target's **current** title (a
  media item's current filename), the key the API's `custom_sort` uses
  (`KilnCMS.CMS.Preparations.CustomFieldQuery.Relations.sort_key/2`, #2444),
  read as the console user: a target they cannot read has no key and sorts
  with the unset rows. `sort_basis/1` names that key for the sort menu, since
  the list's own column shows the label stored with the referrer, which lags a
  rename.

  The URL and saved-view spelling of these conditions (`cf`, `sort=field:…`)
  is `KilnCMSWeb.EditorLive.Filters`.
  """

  require Logger

  alias KilnCMS.CMS.{FieldKind, FieldTypes, FieldValue}

  @max_value_length 100
  @format_types [:email, :telephone, :color, :slug, :time]

  # The list types the content list filters (#2679), and their ops.
  @list_types KilnCMS.CMS.ScalarLists.types() ++ [:user]
  @list_ops ~w(has has_none count null)
  @instant_list_ops ~w(count null)

  @ops %{
    string: ~w(eq contains null),
    url: ~w(eq contains null),
    text: ~w(contains null),
    integer: ~w(eq gt gte lt lte null),
    float: ~w(eq gt gte lt lte null),
    boolean: ~w(eq null),
    date: ~w(eq gte lte null),
    datetime: ~w(gte lte null),
    select: ~w(eq null),
    reference: ~w(eq null),
    user: ~w(eq null),
    media: ~w(eq null),
    email: ~w(eq contains null),
    telephone: ~w(eq contains null),
    color: ~w(eq null),
    slug: ~w(eq contains null),
    time: ~w(eq gte lte null)
  }

  # What a sort can order by one short key. `user` is an id, so its order
  # means nothing to an editor; the rest are refused by the preparation.
  @sortable ~w(string text integer float boolean date datetime url select email telephone color slug time reference media)a

  @typedoc "One condition: a field name, an op from `ops/1`, a canonical value."
  @type condition :: %{field: String.t(), op: String.t(), value: String.t()}

  @typedoc "A field sort: the field name and its direction."
  @type sort :: {String.t(), :asc | :desc} | nil

  @doc "The longest value a condition holds, in characters."
  @spec max_value_length() :: pos_integer()
  def max_value_length, do: @max_value_length

  # A plugin type's GraphQL kind, as the core type the list treats it as.
  @plugin_kinds %{
    int: :integer,
    float: :float,
    boolean: :boolean,
    date: :date,
    string: :string,
    datetime: :string
  }

  @doc """
  The type the list treats the field `definition` describes as: a type the
  list knows is itself; a plugin type is the core type its
  `c:Kiln.FieldType.graphql_kind/1` maps to (`:int` → `:integer`, `:float`,
  `:boolean`, `:date`, and `:string` or `:datetime` → `:string`); anything
  else (a composite or JSON type, a plugin type with no scalar kind) is `nil`,
  and has no conditions or sort.
  """
  @spec list_type(map()) :: atom() | nil
  def list_type(%{field_type: type} = definition) when is_atom(type) do
    cond do
      Map.has_key?(@ops, type) -> type
      type in FieldTypes.reserved() -> nil
      true -> plugin_list_type(definition)
    end
  end

  def list_type(_definition), do: nil

  # A plugin's `graphql_kind/1` is third-party code run on every list render,
  # export and column save: one that raises means "no scalar kind" (the field
  # is not offered) rather than a crashed list, and is logged once per module.
  defp plugin_list_type(%{field_type: type} = definition) do
    Map.get(@plugin_kinds, FieldKind.item_kind_for(definition))
  rescue
    exception ->
      warn_once(FieldTypes.get(type), exception)
      nil
  end

  defp warn_once(module, exception) do
    key = {__MODULE__, :raising_graphql_kind, module}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{inspect(module)}.graphql_kind/1 raised #{inspect(exception.__struct__)}; " <>
          "the content list does not offer its fields as filters, sorts or columns"
      )
    end
  end

  @doc """
  The ops a condition may use on a field: `field` is a definition (its
  `list_type/1`) or a type the list knows.
  """
  @spec ops(map() | atom() | nil) :: [String.t()]
  def ops(%{multiple: true} = definition) do
    cond do
      not list_field?(definition) -> []
      list_type(definition) == :datetime -> @instant_list_ops
      true -> @list_ops
    end
  end

  def ops(%{} = definition), do: definition |> list_type() |> ops()
  def ops(field_type), do: Map.get(@ops, field_type, [])

  @doc """
  Whether `definition` is a list the content list can show and filter
  (#2679): a `multiple` scalar field (`KilnCMS.CMS.ScalarLists.types/0`) or
  a `:user` field holding several people, whose items have a type the list
  knows (`list_type/1`). A held list (`KilnCMS.CMS.FieldDefinition.held_list?/1`)
  is not.
  """
  @spec list_field?(map()) :: boolean()
  def list_field?(%{field_type: type, multiple: true} = definition) when type in @list_types,
    do: list_type(definition) != nil

  def list_field?(_definition), do: false

  @doc "Whether the list can sort by the field `definition` describes."
  @spec sortable?(map()) :: boolean()
  def sortable?(%{field_type: _type} = definition),
    do: list_type(definition) in @sortable and Map.get(definition, :multiple) != true

  def sortable?(_definition), do: false

  @doc """
  What a sort by the field orders by, when that is not the value the list
  shows: `:title` for a reference, `:filename` for media, `nil` otherwise.
  """
  @spec sort_basis(map()) :: :title | :filename | nil
  def sort_basis(%{field_type: :reference}), do: :title
  def sort_basis(%{field_type: :media}), do: :filename
  def sort_basis(_definition), do: nil

  @doc """
  The canonical value for `raw` as a `op` condition on `definition`, or
  `:error` when it is not a value that field can hold.
  """
  @spec cast(map(), String.t(), term()) :: {:ok, String.t()} | :error
  def cast(%{field_type: _type, multiple: true} = definition, op, raw) when is_binary(raw) do
    raw = String.trim(raw)

    cond do
      op not in ops(definition) -> :error
      raw == "" or String.length(raw) > @max_value_length -> :error
      op == "null" -> if raw in ~w(true false), do: {:ok, raw}, else: :error
      op == "count" -> cast_count(raw)
      true -> cast_value(list_type(definition), Map.put(definition, :multiple, false), raw)
    end
  end

  def cast(%{field_type: _type} = definition, op, raw) when is_binary(raw) do
    raw = String.trim(raw)
    type = list_type(definition)

    cond do
      op not in ops(type) -> :error
      raw == "" or String.length(raw) > @max_value_length -> :error
      op == "null" -> if raw in ~w(true false), do: {:ok, raw}, else: :error
      op == "contains" -> {:ok, raw}
      true -> cast_value(type, definition, raw)
    end
  end

  def cast(_definition, _op, _raw), do: :error

  defp cast_count(raw) do
    case Integer.parse(raw) do
      {count, ""} when count >= 0 -> {:ok, Integer.to_string(count)}
      _ -> :error
    end
  end

  defp cast_value(type, _definition, raw) when type in [:string, :text, :url],
    do: {:ok, raw}

  # A format type's own `cast/2` is the canonical spelling (a colour's case, a
  # time's padding, an email's domain), so a condition matches what is stored
  # — the same spelling a `custom_filter` operand is tidied to (`FieldValue`).
  defp cast_value(type, definition, raw) when type in @format_types do
    case FieldValue.canonical(definition, raw) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _none -> :error
    end
  end

  defp cast_value(:integer, _definition, raw) do
    case Integer.parse(raw) do
      {integer, ""} -> {:ok, Integer.to_string(integer)}
      _ -> :error
    end
  end

  defp cast_value(:float, _definition, raw) do
    case Kiln.FieldType.parse_float(raw) do
      {float, ""} -> {:ok, Float.to_string(float)}
      _ -> :error
    end
  end

  defp cast_value(:boolean, _definition, raw),
    do: if(raw in ~w(true false), do: {:ok, raw}, else: :error)

  defp cast_value(type, _definition, raw) when type in [:date, :datetime] do
    case Date.from_iso8601(raw) do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _ -> :error
    end
  end

  defp cast_value(:select, definition, raw) do
    if raw in List.wrap(Map.get(definition, :options)) or
         Map.get(definition, :allow_custom) == true,
       do: {:ok, raw},
       else: :error
  end

  defp cast_value(type, _definition, raw) when type in [:reference, :user, :media] do
    case Ecto.UUID.cast(raw) do
      {:ok, id} -> {:ok, id}
      :error -> :error
    end
  end

  @doc """
  The read arguments for `conditions` and `sort`: a map holding
  `:custom_filter` and/or `:custom_sort`, and nothing for what is empty, so a
  list with neither passes no arguments at all. `definitions` are the field
  definitions the conditions were validated against (a condition's type picks
  how its value is spelled).

  Every condition applies. Two on the same field that spell as the same API
  op (two `contains`, or two datetime `lte`, which both become `lt`) cannot
  share the field's map, so the first stays there and each later one goes in
  a top-level `"_and"` list of `%{field => %{op => value}}`, in input order.
  An exact repeat is dropped, and there is no `"_and"` key when nothing
  repeats.
  """
  @spec arguments([condition()], sort(), [map()]) :: map()
  def arguments(conditions, sort, definitions) do
    types = Map.new(definitions, &{&1.name, list_type(&1)})

    %{}
    |> put_filter(conditions, types)
    |> put_sort(sort)
  end

  defp put_filter(args, [], _types), do: args

  # The first operand for a field and API op goes in the field's flat map; a
  # later one with the same pair would overwrite it there, so it goes in the
  # `_and` group instead (a field name starts with a letter, so `_and` cannot
  # be one). Every member of a `custom_filter` is ANDed, so no condition is
  # lost whoever built the list.
  defp put_filter(args, conditions, types) do
    {flat, repeats} =
      conditions
      |> Enum.flat_map(fn %{field: field, op: op, value: value} ->
        for {api_op, api_value} <- spell(Map.get(types, field), op, value),
            do: {field, api_op, api_value}
      end)
      |> Enum.uniq()
      |> Enum.reduce({%{}, []}, fn {field, api_op, api_value}, {flat, repeats} ->
        if flat |> Map.get(field, %{}) |> Map.has_key?(api_op),
          do: {flat, [%{field => %{api_op => api_value}} | repeats]},
          else:
            {Map.update(flat, field, %{api_op => api_value}, &Map.put(&1, api_op, api_value)),
             repeats}
      end)

    filter = if repeats == [], do: flat, else: Map.put(flat, "_and", Enum.reverse(repeats))
    Map.put(args, :custom_filter, filter)
  end

  defp put_sort(args, nil), do: args
  defp put_sort(args, {name, :asc}), do: Map.put(args, :custom_sort, name)
  defp put_sort(args, {name, :desc}), do: Map.put(args, :custom_sort, "-" <> name)

  # A datetime is stored offset-less and the list asks by whole days: from the
  # start of the first day, up to (not including) the start of the day after
  # the last.
  defp spell(:datetime, "gte", date), do: [{"gte", day_start(date)}]

  defp spell(:datetime, "lte", date),
    do: [{"lt", date |> Date.from_iso8601!() |> Date.add(1) |> day_start()}]

  defp spell(_type, "contains", text), do: [{"ilike", "%" <> escape_like(text) <> "%"}]
  defp spell(_type, op, value), do: [{op, value}]

  defp day_start(%Date{} = date), do: day_start(Date.to_iso8601(date))
  defp day_start(iso), do: iso <> "T00:00:00"

  defp escape_like(text), do: String.replace(text, ~r/([\\%_])/, "\\\\\\1")
end
