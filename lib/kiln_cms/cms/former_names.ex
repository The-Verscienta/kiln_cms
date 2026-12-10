defmodule KilnCMS.CMS.FormerNames do
  @moduledoc """
  Moves the values a version stored under a field's former name to the
  field's current name (#3371).

  A rename moves the stored values of every record (`Changes.SyncFieldValues`),
  but versions are hash-chained (#671) and are never rewritten: a version
  saved before the rename still names the old key. Restored as it is, that key
  is undeclared, and `Changes.ApplyCustomFields.apply_restored/2` drops it. So
  `Changes.RestoreVersion` runs the restored map (and a published record's
  held copy) through `translate/2` first, against the definitions'
  `former_names` ledger (`Changes.RecordFormerName`).

  ## Which key moves

  A stored key moves to a field when:

    * no current definition declares the key — a declared name always means
      the field that has it now;
    * exactly one definition lists it among its former names. Two fields that
      were each once called `subtitle` leave no way to tell which one an old
      value belonged to, so the key stays put and the restore drops it, as it
      did before the ledger;
    * the map does not already hold a value under the field's current name.

  When a map holds several of one field's former names, the most recent one
  moves (the ledger is most recent first).

  The same rule applies one level down: the keys of a group's rows (group
  sub-fields), and the `_type` and keys of a flexible field's items (item types
  and their sub-fields), down to the nesting the definitions were loaded with.
  A link field's values (the `"link"` map of a reference's connections) are
  not translated.
  """

  alias KilnCMS.CMS.FieldDefinition

  @doc """
  `map` with each former key moved to its field's current name, per the
  rules in the moduledoc. Keys are compared as strings; anything that is not a
  map comes back unchanged.
  """
  @spec translate(term(), [FieldDefinition.t()]) :: term()
  def translate(map, defs) when is_map(map) and is_list(defs) do
    claims = claims(defs)

    Enum.reduce(defs, map, fn def, acc ->
      name = to_string(def.name)

      acc
      |> move_former(name, def, claims)
      |> nested(name, def)
    end)
  end

  def translate(value, _defs), do: value

  defp move_former(map, name, def, claims) do
    with false <- Map.has_key?(map, name),
         former when is_binary(former) <-
           Enum.find(def.former_names || [], &movable?(map, &1, def, claims)) do
      map |> Map.put(name, Map.fetch!(map, former)) |> Map.delete(former)
    else
      _kept -> map
    end
  end

  # former name => the definitions that list it, for every former name no
  # sibling declares now.
  defp claims(defs) do
    declared = MapSet.new(defs, &to_string(&1.name))

    defs
    |> Enum.flat_map(fn def -> Enum.map(def.former_names || [], &{&1, def.id}) end)
    |> Enum.reject(fn {former, _id} -> MapSet.member?(declared, former) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {former, ids} -> {former, Enum.uniq(ids)} end)
  end

  defp movable?(map, former, def, claims),
    do: Map.has_key?(map, former) and Map.get(claims, former) == [def.id]

  defp nested(map, name, def) do
    case Map.fetch(map, name) do
      {:ok, value} -> Map.put(map, name, translate_value(value, def))
      :error -> map
    end
  end

  defp translate_value(value, %{field_type: :group, group_fields: subs}) when is_list(subs),
    do: each_row(value, &translate(&1, subs))

  defp translate_value(value, %{field_type: :flexible, item_types: types}) when is_list(types),
    do: each_row(value, &translate_item(&1, types))

  defp translate_value(value, _def), do: value

  defp each_row(rows, fun) when is_list(rows), do: Enum.map(rows, fun)
  defp each_row(row, fun) when is_map(row), do: fun.(row)
  defp each_row(value, _fun), do: value

  # An item names its type in `_type`: an item type renamed since is matched
  # by the same rule as a key, then the item's own keys translate against
  # that type's sub-fields.
  defp translate_item(%{"_type" => type} = item, types) when is_binary(type) do
    claims = claims(types)

    current =
      Enum.find(types, &(to_string(&1.name) == type)) ||
        case Map.get(claims, type) do
          [id] -> Enum.find(types, &(&1.id == id))
          _none_or_ambiguous -> nil
        end

    case current do
      %{group_fields: subs} = item_type when is_list(subs) ->
        item
        |> Map.put("_type", to_string(item_type.name))
        |> translate(subs)

      %{} = item_type ->
        Map.put(item, "_type", to_string(item_type.name))

      nil ->
        item
    end
  end

  defp translate_item(item, _types), do: item
end
