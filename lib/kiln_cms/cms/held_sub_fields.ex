defmodule KilnCMS.CMS.HeldSubFields do
  @moduledoc """
  The values inside a group's rows and a flexible field's items whose sub-field
  is of a type this release does not know: a removed plugin's, or a newer
  release's after a rollback.

  Such a sub-field is left out of every ordinary read
  (`KilnCMS.CMS.Preparations.RegisteredFieldTypes`), so its parent's definition
  does not list it, the editor does not show it, and a save that rebuilt the
  rows from what was posted would erase it from each of them. A top-level field
  of an unknown type is **held** (`KilnCMS.CMS.Changes.ApplyCustomFields`, "A
  field type this release does not know"); this is the same promise one level
  down. The value is never coerced or checked, only carried.

  An item of a flexible field is matched to its stored self by `_id`. A group's
  rows have no identity, so a held value stays with a row that is otherwise
  unchanged, wherever it moved to, and one that sits in a row by itself keeps
  that row. A write that would leave a held value with no
  row to sit in is refused, not guessed at: the way out is to bring the type
  back or to delete the sub-field, which removes its values on purpose.

  Core internals, not part of the overlay contract.
  """

  require Ash.Query

  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldValue

  @item_meta ["_id", "_type", "_settings"]

  @typedoc "The held sub-fields' names, by the id of the group or item type they belong to."
  @type t :: %{optional(String.t()) => [String.t()]}

  @doc """
  The held sub-fields of `definitions` that `values` (`custom_fields` maps) may
  hold a value for.

  Reads nothing for a map whose every key is declared, which is every map until
  a type goes missing: this runs on each content write. The read itself is made
  as the definitions' own is, and raises when refused, because "none are held"
  would erase values.
  """
  @spec find([map()], [map()], term()) :: t()
  def find(definitions, values, tenant) do
    parents =
      for definition <- definitions,
          definition.field_type in [:group, :flexible],
          values <- values,
          parent <- undeclaring(definition, Map.get(values, definition.name)),
          uniq: true,
          do: parent

    if parents == [], do: %{}, else: read(parents, tenant)
  end

  defp read(parents, tenant) do
    KilnCMS.CMS.list_field_definitions!(
      actor: KilnCMS.CMS.Bookkeeping.system(),
      authorize_with: :error,
      tenant: tenant,
      context: FieldDefinition.all_types_context(),
      query: Ash.Query.filter(FieldDefinition, group_of_id in ^parents)
    )
    |> Enum.filter(&FieldDefinition.unknown_type?/1)
    |> Enum.group_by(& &1.group_of_id, & &1.name)
  end

  # The ids of the groups and item types with a key in `value` that they do not
  # declare.
  defp undeclaring(%{field_type: :group} = definition, value) do
    names = names(definition)

    for %{} = row <- List.wrap(value),
        not is_struct(row),
        Enum.any?(Map.keys(row), &(to_string(&1) not in names)),
        uniq: true,
        do: definition.id
  end

  defp undeclaring(%{field_type: :flexible} = definition, value) do
    types = Map.new(FieldDefinition.item_types(definition), &{&1.name, &1})

    Enum.flat_map(items(value), fn item ->
      case types[item["_type"]] do
        nil -> []
        type -> undeclaring_item(type, flat(item))
      end
    end)
  end

  defp undeclaring_item(type, values) do
    names = names(type)
    own = if Enum.any?(Map.keys(values), &(to_string(&1) not in names)), do: [type.id], else: []

    own ++
      for %{field_type: :flexible} = sub <- FieldDefinition.group_fields(type),
          id <- undeclaring(sub, Map.get(values, sub.name)),
          do: id
  end

  defp names(definition), do: definition |> FieldDefinition.group_fields() |> Enum.map(& &1.name)

  @doc "`row` as its held values and the rest, for the group or item type `parent`."
  @spec split(map(), map(), t()) :: {map(), map()}
  def split(row, parent, held), do: Map.split(row, Map.get(held, Map.get(parent, :id), []))

  @doc """
  A group's coerced `rows` with the held values of the `stored` ones, or
  `:error` when one would be lost, or was sent and is not a stored one.

  `rows` may carry held values themselves (a client writing back what it read).
  A stored row with nothing but held values shows as a blank one, which a save
  drops before it gets here: it is put back where it was. A group that is one
  object has nothing to match, so its held values stay whatever else changes.
  """
  @spec carry_rows([map()], [map()], map(), t()) :: {:ok, [map()]} | :error
  def carry_rows(rows, stored, group, held) do
    subs = Map.new(FieldDefinition.group_fields(group), &{&1.name, &1})
    rows = Enum.map(rows, &split(&1, group, held))
    pool = for row <- stored, is_map(row), not is_struct(row), do: split(row, group, held)

    case {group, rows, pool} do
      {%{multiple: false}, [], [{values, _rest}]} ->
        {:ok, if(values == %{}, do: [], else: [values])}

      {%{multiple: false}, [{sent, rest}], [{values, _rest}]}
      when sent == %{} or sent == values ->
        {:ok, [Map.merge(rest, values)]}

      _rows ->
        with :error <- in_place(rows, pool, subs), do: matched(rows, pool, subs)
    end
  end

  # The rows as they stand, when each is the stored one in its place.
  defp in_place([], [], _subs), do: {:ok, []}

  defp in_place([{sent, rest} | rows] = all, [{values, stored} | pool], subs) do
    cond do
      (sent == %{} or sent == values) and same?(rest, stored, subs) ->
        with {:ok, done} <- in_place(rows, pool, subs),
             do: {:ok, [Map.merge(rest, values) | done]}

      stored == %{} ->
        with {:ok, done} <- in_place(all, pool, subs),
             do: {:ok, if(values == %{}, do: done, else: [values | done])}

      true ->
        :error
    end
  end

  defp in_place([], [{values, stored} | pool], subs) when stored == %{} do
    with {:ok, done} <- in_place([], pool, subs),
         do: {:ok, if(values == %{}, do: done, else: [values | done])}
  end

  defp in_place(_rows, _pool, _subs), do: :error

  defp matched(rows, pool, subs) do
    pool =
      for {{values, stored}, index} <- Enum.with_index(pool),
          values != %{},
          do: {values, stored, index}

    # The rows that say which value is theirs first, so a row that says
    # nothing cannot take it.
    {rows, pool} = Enum.map_reduce(rows, pool, &claim_sent(&1, &2, subs))
    {rows, pool} = Enum.map_reduce(rows, pool, &claim_same(&1, &2, subs))

    if :error in rows or Enum.any?(pool, fn {_values, stored, _index} -> stored != %{} end),
      do: :error,
      else: {:ok, put_back(rows, pool)}
  end

  # In stored order, so each lands where it was.
  defp put_back(rows, pool) do
    Enum.reduce(pool, rows, fn {values, _none, index}, rows ->
      List.insert_at(rows, min(index, length(rows)), values)
    end)
  end

  defp claim_sent({values, _rest} = row, pool, _subs) when values == %{}, do: {row, pool}

  defp claim_sent({values, rest}, pool, subs) do
    claimed =
      Enum.find(pool, fn {held, stored, _index} ->
        held == values and same?(rest, stored, subs)
      end) || Enum.find(pool, fn {held, _stored, _index} -> held == values end)

    if claimed,
      do: {Map.merge(rest, values), List.delete(pool, claimed)},
      else: {:error, pool}
  end

  defp claim_same({_none, rest}, pool, subs) do
    claimed =
      Enum.find(pool, fn {_held, stored, _index} -> stored == rest end) ||
        Enum.find(pool, fn {_held, stored, _index} -> same?(rest, stored, subs) end)

    case claimed do
      nil -> {rest, pool}
      {values, _stored, _index} -> {Map.merge(rest, values), List.delete(pool, claimed)}
    end
  end

  defp claim_same(done, pool, _subs), do: {done, pool}

  # Whether a coerced row is the stored one. A sub-field added since the row was
  # stored brings its default, and an untouched checkbox always posts "no":
  # neither is a change anybody made.
  defp same?(rest, stored, subs) do
    Map.take(rest, Map.keys(stored)) == stored and
      Enum.all?(Map.drop(rest, Map.keys(stored)), fn {name, value} ->
        unasked?(subs[name], value)
      end)
  end

  defp unasked?(%{field_type: :boolean}, false), do: true
  defp unasked?(%{default: nil}, _value), do: false

  defp unasked?(%{default: default} = sub, value),
    do: match?({:ok, ^value}, FieldValue.coerce(default, sub))

  defp unasked?(_undeclared, _value), do: false

  @doc """
  The names of the held sub-fields a flexible field's `item` has a value for,
  itself or in an item nested in it.
  """
  @spec item_names(map(), map(), t()) :: [String.t()]
  def item_names(_definition, _item, held) when held == %{}, do: []

  def item_names(definition, item, held) do
    case Enum.find(FieldDefinition.item_types(definition), &(&1.name == item["_type"])) do
      nil ->
        []

      type ->
        values = flat(item)
        {own, _rest} = split(values, type, held)

        nested =
          for %{field_type: :flexible} = sub <- FieldDefinition.group_fields(type),
              inner <- items(Map.get(values, sub.name)),
              name <- item_names(sub, inner, held),
              do: name

        Enum.uniq(Map.keys(own) ++ nested)
    end
  end

  defp items(value), do: value |> List.wrap() |> Enum.filter(&(is_map(&1) and not is_struct(&1)))

  # An item's content and its settings together, without the keys that carry
  # the item itself.
  defp flat(item) do
    settings = if is_map(item["_settings"]), do: item["_settings"], else: %{}
    item |> Map.drop(@item_meta) |> Map.merge(settings)
  end
end
