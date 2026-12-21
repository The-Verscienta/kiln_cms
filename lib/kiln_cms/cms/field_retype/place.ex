defmodule KilnCMS.CMS.FieldRetype.Place do
  @moduledoc """
  Where in a record's `custom_fields` the values of a field are, for a change
  of its type (`KilnCMS.CMS.FieldRetype`, #3881):

    * `{:key, name}`: a top-level field, under a key of its own;
    * `{:row, group, name}`: a group's sub-field, in the object the group holds
      or in each object of its list;
    * `{:link, reference, name}`: a link field, in the `"link"` map of each
      connection the reference field holds;
    * `{:item, steps, name, setting?}`: a sub-field of an item type, in each
      item the path reaches (`KilnCMS.CMS.FlexiblePath`), or in the item's
      `_settings`.

  Every place is inside the value of one top-level key (`key/1`), so a record
  is converted by walking that value (`walk/4`) and writing it back whole.

  A map a removed value leaves empty goes as well, as when the field is
  deleted: a group's row, a connection's `"link"` map, an item with nothing but
  its `_id` and `_type`, and a list with nothing left in it. An item that still
  has settings stays, since they are values nobody agreed to lose.
  """

  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FlexiblePath

  @type t ::
          {:key, String.t()}
          | {:row, String.t(), String.t()}
          | {:link, String.t(), String.t()}
          | {:item, FlexiblePath.steps(), String.t(), boolean()}

  @typedoc "What becomes of a value: as `t:KilnCMS.CMS.FieldRetype.outcome/0`."
  @type outcome :: :keep | {:put, term()} | :remove

  @doc """
  The top-level definition whose records hold `definition`'s values, and the
  place of the values in them. Reads the parents from the registry.

  An error where the values cannot be reached: a parent is gone or could not be
  read, the items are nested too deep, or the parent is itself no field that
  can have the sub-field. An item type has items, and no value of its own.
  """
  @spec locate(FieldDefinition.t()) ::
          {:ok, FieldDefinition.t(), t()}
          | {:error, :gone | :too_deep | :unreadable | :unresolved}
  def locate(%{link_of_id: id} = definition) when not is_nil(id) do
    with {:ok, parent} <- FlexiblePath.fetch(id, definition.org_id),
         do: in_parent(parent, {:link, parent.name, definition.name})
  end

  def locate(%{group_of_id: id} = definition) when not is_nil(id) do
    with {:ok, parent} <- FlexiblePath.fetch(id, definition.org_id) do
      if FieldDefinition.item_type?(parent),
        do: in_items(parent, definition),
        else: in_parent(parent, {:row, parent.name, definition.name})
    end
  end

  def locate(%{flex_of_id: id}) when not is_nil(id), do: {:error, :unresolved}
  def locate(definition), do: {:ok, definition, {:key, definition.name}}

  defp in_parent(parent, place) do
    if FieldDefinition.top_level?(parent),
      do: {:ok, parent, place},
      else: {:error, :unresolved}
  end

  defp in_items(item_type, %{name: name, item_setting: setting?} = definition) do
    with {:ok, top, steps} <- FlexiblePath.item_path_detailed(item_type, definition.org_id),
         do: {:ok, top, {:item, steps, name, setting? == true}}
  end

  @doc "The top-level key of `custom_fields` the place is under."
  @spec key(t()) :: String.t()
  def key({:key, name}), do: name
  def key({:row, field, _name}), do: field
  def key({:link, field, _name}), do: field
  def key({:item, [{field, _type} | _steps], _name, _setting?}), do: field

  @doc """
  The names from the top-level field down to this one, with dots. For a
  reference it is the `field` of its edges (`KilnCMS.CMS.ContentLinks`).
  """
  @spec path(t()) :: String.t()
  def path({:key, name}), do: name
  def path({:row, field, name}), do: "#{field}.#{name}"
  def path({:link, field, name}), do: "#{field}.link.#{name}"

  def path({:item, steps, name, _setting?}),
    do: Enum.map_join(steps, ".", fn {field, type} -> "#{field}.#{type}" end) <> "." <> name

  @doc """
  The SQL predicate saying the map expression `m` holds a value at the place,
  and the parameters bound to its `$1…$n`. A row, connection or item that is no
  object holds none, and is no error.
  """
  @spec carries(t(), String.t()) :: {String.t(), [String.t()]}
  def carries({:key, name}, m), do: {"(#{m} ? $1::text)", [name]}
  def carries({:row, field, name}, m), do: {member(m, "$[*]"), [field, name]}
  def carries({:link, field, name}, m), do: {member(m, "$[*].link"), [field, name]}

  def carries({:item, steps, name, setting?}, m),
    do: FlexiblePath.carries_sql(steps, name, setting?, m)

  # The parentheses matter to the caller's OR, the NULL of an absent key does
  # not: it is not true either.
  defp member(m, objects) do
    "(jsonb_path_exists(#{m} -> $1::text, " <>
      "'lax #{objects} ? (@.type() == \"object\").keyvalue() ? (@.key == $k)', " <>
      "jsonb_build_object('k', $2::text)))"
  end

  @doc """
  Hands each value at the place, in `value` of the top-level key, to `fun` with
  the accumulator, and answers what the top-level key holds afterwards.
  """
  @spec walk(term(), t(), acc, (term(), acc -> {outcome(), acc})) :: {outcome(), acc}
        when acc: term()
  def walk(value, {:key, _name}, acc, fun), do: fun.(value, acc)

  def walk(value, {:row, _field, name}, acc, fun),
    do: each(value, acc, &(&1 |> member(name, &2, fun) |> unless_empty([])))

  def walk(value, {:link, _field, name}, acc, fun) do
    link = &(&1 |> member(name, &2, fun) |> unless_empty([]))
    each(value, acc, &member(&1, "link", &2, link))
  end

  # A flexible field holds a list: nothing else has items.
  def walk(value, {:item, steps, name, setting?}, acc, fun) when is_list(value),
    do: items(value, steps, {name, setting?}, acc, fun)

  def walk(_value, {:item, _steps, _name, _setting?}, acc, _fun), do: {:keep, acc}

  defp items(value, [{_field, type} | steps], leaf, acc, fun) when is_list(value) do
    each(value, acc, fn
      %{"_type" => ^type} = item, acc -> item(item, steps, leaf, acc, fun)
      _other_item, acc -> {:keep, acc}
    end)
  end

  defp items(_value, _steps, _leaf, acc, _fun), do: {:keep, acc}

  defp item(item, [], {name, true}, acc, fun),
    do: member(item, "_settings", acc, &(&1 |> member(name, &2, fun) |> unless_empty([])))

  defp item(item, [], {name, false}, acc, fun),
    do: item |> member(name, acc, fun) |> unless_empty(["_id", "_type"])

  defp item(item, [{field, _type} | _rest] = steps, leaf, acc, fun),
    do: member(item, field, acc, &items(&1, steps, leaf, &2, fun))

  # One object, or a list of them.
  defp each(list, acc, fun) when is_list(list) do
    {items, {changed?, acc}} =
      Enum.flat_map_reduce(list, {false, acc}, fn item, {changed?, acc} ->
        case fun.(item, acc) do
          {:keep, acc} -> {[item], {changed?, acc}}
          {{:put, new}, acc} -> {[new], {true, acc}}
          {:remove, acc} -> {[], {true, acc}}
        end
      end)

    cond do
      not changed? -> {:keep, acc}
      items == [] -> {:remove, acc}
      true -> {{:put, items}, acc}
    end
  end

  defp each(item, acc, fun), do: fun.(item, acc)

  # `fun` for the value under `key`, answered as what becomes of the map.
  defp member(map, key, acc, fun) when is_map_key(map, key) do
    case fun.(map[key], acc) do
      {:keep, acc} -> {:keep, acc}
      {{:put, new}, acc} -> {{:put, Map.put(map, key, new)}, acc}
      {:remove, acc} -> {{:put, Map.delete(map, key)}, acc}
    end
  end

  defp member(_other, _key, acc, _fun), do: {:keep, acc}

  defp unless_empty({{:put, map}, acc}, meta) when is_map(map),
    do: {if(Map.drop(map, meta) == %{}, do: :remove, else: {:put, map}), acc}

  defp unless_empty(kept, _meta), do: kept
end
