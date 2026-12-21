defmodule KilnCMS.CMS.HiddenReferences do
  @moduledoc """
  Keeps the `:reference` values a writer cannot see on a `custom_fields` write
  built from what they were served.

  A reader below editor gets a masked map (`ReferenceSnapshots.mask/2`): a
  reference to a document they cannot read is `nil` where it stood alone and
  gone from a list, also inside the items of a `:flexible` field. A client that
  sends back the map it read would therefore clear what it was never shown.
  `carry/4` compares each supplied value with that masked view:

    * a value equal to the view was not edited: the field leaves the payload,
      so the write keeps what is stored;
    * an edited list gets its hidden references back, each behind the item it
      stood behind;
    * an edited item gets its hidden references back where the payload has none.
      Items are matched by `_id`, or, where the payload leaves the ids out, by
      what they hold and their order. An item that is gone from the payload was
      removed, and its references with it.

  Items that match nothing, where a hidden reference is at stake, are not
  guessed at: the field is reported instead, and the write refused. So is a
  payload that leaves the ids out and has both an item gone, with a hidden
  reference in it, and one that is new: it may be the same item, moved. An item
  replaced by another in the same place reads as that item edited, and takes over
  its hidden references. A client that moves or replaces items sends each one's
  `_id`, a new UUID for a new item.

  Items without ids are compared only up to the number the field takes: the
  comparison costs the square of the length, and nothing has judged the
  payload's yet.

  A carried reference is wrapped as `{:kept, snapshot}`. `ApplyCustomFields`
  stores it as it is, without the read as the writer that a supplied one must
  pass. No payload can spell the tuple, so naming a hidden document is still
  refused.

  A snapshot-shaped object in a `:json` field is masked too, and is kept only
  while the whole value is sent back unedited: no definition says what it is.
  """

  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.ReferenceSnapshots

  @doc """
  `supplied` with the hidden references of `stored` put back, and the
  definitions whose items could not be matched. `readable` is the `MapSet` of
  document ids the writer may read.
  """
  @spec carry(map(), map(), [map()], MapSet.t()) :: {map(), [map()]}
  def carry(supplied, stored, definitions, readable) do
    definitions
    |> Enum.filter(&(Map.has_key?(supplied, &1.name) and Map.has_key?(stored, &1.name)))
    |> Enum.reduce({supplied, []}, fn %{name: name} = definition, {supplied, unmatched} ->
      case carry_value(definition, supplied[name], stored[name], readable) do
        :unedited -> {Map.delete(supplied, name), unmatched}
        {:ok, value} -> {Map.put(supplied, name, value), unmatched}
        :unmatched -> {supplied, [definition | unmatched]}
      end
    end)
  end

  defp carry_value(definition, supplied, stored, readable) do
    view = view(stored, readable)

    cond do
      view == stored -> {:ok, supplied}
      same?(supplied, view) -> :unedited
      true -> {:ok, put_back(definition, supplied, stored, readable)}
    end
  catch
    :unmatched -> :unmatched
  end

  defp put_back(%{field_type: :reference} = definition, supplied, stored, readable) do
    cond do
      Map.get(definition, :multiple) -> weave(supplied, stored, readable)
      hidden?(stored, readable) and blank?(supplied) -> {:kept, stored}
      true -> supplied
    end
  end

  defp put_back(%{field_type: :flexible} = definition, supplied, stored, readable)
       when is_list(supplied) and is_list(stored) do
    types = Map.new(FieldDefinition.item_types(definition), &{&1.name, &1})

    supplied
    |> pair(stored, readable, ApplyCustomFields.flexible_max_items(definition))
    |> Enum.map(fn
      {%{"_type" => type} = item, %{"_type" => type} = held} when is_map_key(types, type) ->
        put_back_item(FieldDefinition.group_fields(types[type]), item, held, readable)

      {item, _held} ->
        item
    end)
  end

  defp put_back(_definition, supplied, _stored, _readable), do: supplied

  # A setting is never a reference (`Validations.GroupField`), so an item's own
  # keys are all there is.
  defp put_back_item(subs, item, held, readable) do
    Enum.reduce(subs, item, fn %{name: name} = sub, item ->
      with {:ok, stored} <- Map.fetch(held, name),
           true <- hides?(stored, readable) do
        # A sub-field holds one value, whatever its definition says.
        value = put_back(Map.put(sub, :multiple, false), item[name], stored, readable)
        Map.put(item, name, value)
      else
        _nothing_hidden -> item
      end
    end)
  end

  # ── a list of references ──────────────────────────────────────────────────

  # Each hidden reference goes back behind the nearest item before it that the
  # payload still has, or first. One pass over each list: nothing has judged
  # their length.
  defp weave(supplied, stored, readable) do
    supplied = supplied |> List.wrap() |> Enum.reject(&blank?/1)
    present = supplied |> Enum.map(&target/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

    {_behind, hidden} =
      stored
      |> List.wrap()
      |> Enum.reduce({nil, %{}}, fn item, {behind, hidden} ->
        id = target(item)

        cond do
          hidden?(item, readable) ->
            {behind, Map.update(hidden, behind, [{:kept, item}], &[{:kept, item} | &1])}

          MapSet.member?(present, id) ->
            {id, hidden}

          true ->
            {behind, hidden}
        end
      end)

    {first, hidden} = Map.pop(hidden, nil, [])

    {woven, _hidden} =
      Enum.flat_map_reduce(supplied, hidden, fn item, hidden ->
        {behind, hidden} = Map.pop(hidden, target(item), [])
        {[item | Enum.reverse(behind)], hidden}
      end)

    Enum.reverse(first) ++ woven
  end

  # What a list item points at, whichever way it is spelled.
  defp target(%{"id" => id}), do: target(id)
  defp target(id) when is_binary(id), do: ReferenceSnapshots.canonical_id(id) || id
  defp target(_item), do: nil

  # ── items ─────────────────────────────────────────────────────────────────

  # Each supplied item with the stored one it stands for, or `nil`.
  defp pair(supplied, stored, readable, max) do
    supplied = Enum.map(supplied, &stringify/1)

    cond do
      Enum.all?(supplied, &is_binary(item_id(&1))) ->
        by_id = Map.new(stored, &{item_id(&1), &1})
        Enum.map(supplied, &{&1, by_id[item_id(&1)]})

      length(supplied) > max ->
        throw(:unmatched)

      true ->
        pair_in_order(supplied, stored, readable)
    end
  end

  # Items without ids: those that read alike are the same ones, and between two
  # of these an equal number of others are the same ones edited.
  defp pair_in_order(supplied, stored, readable) do
    comparable = fn items -> Enum.map(items, &(&1 |> comparable() |> without_id())) end

    {pairs, {_supplied, _stored, lost?}} =
      stored
      |> view(readable)
      |> comparable.()
      |> List.myers_difference(comparable.(supplied))
      |> gaps()
      |> Enum.flat_map_reduce({supplied, stored, false}, fn {gone, come},
                                                            {supplied, stored, lost?} ->
        {items, supplied} = Enum.split(supplied, come)
        {held, stored} = Enum.split(stored, gone)
        {pairs, lost_here?} = pair_gap(items, held, readable)
        {pairs, {supplied, stored, lost? or lost_here?}}
      end)

    if (lost? and Enum.any?(pairs, fn {_item, held} -> is_nil(held) end)) or
         Enum.any?(pairs, &other_item?(&1, readable)),
       do: throw(:unmatched),
       else: pairs
  end

  # In a payload that names only some items, a pair whose ids say it is not one.
  defp other_item?({_item, nil}, _readable), do: false

  defp other_item?({item, held}, readable) do
    id = item_id(item)
    is_binary(id) and id != item_id(held) and hides?(held, readable)
  end

  # The pairs, and whether a stored item that hides something is in none.
  defp pair_gap(items, held, _readable) when length(items) == length(held),
    do: {Enum.zip(items, held), false}

  defp pair_gap(items, held, readable),
    do: {Enum.map(items, &{&1, nil}), hides?(held, readable)}

  # The edit script as `{stored, supplied}` counts, a removal and an addition
  # beside each other taken together.
  defp gaps(script) do
    script
    |> Enum.chunk_by(fn {kind, _items} -> kind == :eq end)
    |> Enum.map(fn chunk ->
      Enum.reduce(chunk, {0, 0}, fn
        {:eq, items}, {gone, come} -> {gone + length(items), come + length(items)}
        {:del, items}, {gone, come} -> {gone + length(items), come}
        {:ins, items}, {gone, come} -> {gone, come + length(items)}
      end)
    end)
  end

  defp item_id(%{"_id" => id}), do: id
  defp item_id(_item), do: nil

  # ── reading and comparing ─────────────────────────────────────────────────

  # The value as the writer was served it, a list's hidden items gone.
  defp view(stored, readable),
    do: %{"value" => stored} |> ReferenceSnapshots.mask(readable) |> Map.fetch!("value")

  defp hidden?(value, readable),
    do: ReferenceSnapshots.snapshot?(value) and view(value, readable) == nil

  defp hides?(value, readable), do: view(value, readable) != value

  defp same?(supplied, view), do: comparable(supplied) == comparable(view)

  # A blank key and a missing one say the same. A snapshot is served with its
  # target's current slug and title, which may not be the stored ones.
  defp comparable(value) when is_map(value) and not is_struct(value) do
    value = stringify(value)

    value =
      if ReferenceSnapshots.snapshot?(value), do: Map.drop(value, ["slug", "title"]), else: value

    for {key, child} <- value, not blank?(child), into: %{}, do: {key, comparable(child)}
  end

  defp comparable(list) when is_list(list), do: Enum.map(list, &comparable/1)
  defp comparable(value), do: if(blank?(value), do: nil, else: value)

  defp without_id(%{} = item), do: Map.delete(item, "_id")
  defp without_id(item), do: item

  defp blank?(value), do: value in [nil, "", [], %{}]

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp stringify(other), do: other
end
