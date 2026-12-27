defmodule KilnCMS.CMS.HiddenReferencesTest do
  @moduledoc """
  `HiddenReferences.carry/4` on its own: lists far longer than a field takes,
  compared before anything has judged their length, and items only some of which
  carry an id.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.HiddenReferences

  defp snapshot(id), do: %{"id" => id, "type" => "post", "slug" => "s", "title" => "T"}

  defp rows(max_items) do
    link = %{name: "link", field_type: :reference, multiple: false}
    row = %{name: "row", field_type: :group, group_fields: [link]}
    %{name: "rows", field_type: :flexible, max_items: max_items, item_types: [row]}
  end

  defp carry(definition, supplied, stored, readable) do
    HiddenReferences.carry(
      %{definition.name => supplied},
      %{definition.name => stored},
      [definition],
      MapSet.new(readable)
    )
  end

  test "more items without ids than the field takes are not compared" do
    held = %{"_type" => "row", "note" => "held", "link" => snapshot(Ash.UUID.generate())}
    sent = Map.delete(held, "link")
    more = &for n <- 1..&1, do: %{"_type" => "row", "note" => "n#{n}"}

    for {max, limit} <- [{nil, 100}, {3, 3}] do
      assert {%{"rows" => [%{"link" => {:kept, _}} | _]}, []} =
               carry(rows(max), [sent | more.(limit - 1)], [held], [])

      assert {_supplied, [%{name: "rows"}]} = carry(rows(max), [sent | more.(limit)], [held], [])
    end
  end

  test "an item that names itself never takes over another item's reference" do
    [a, b] = for _n <- 1..2, do: Ash.UUID.generate()

    held = %{"_type" => "row", "_id" => a, "link" => snapshot(Ash.UUID.generate())}
    other = %{"_type" => "row", "_id" => b, "note" => "b"}
    edited = %{other | "note" => "b, edited"}
    new = %{"_type" => "row", "note" => "new"}

    # `held` is gone, `other` edited and an item without an id added.
    assert {_supplied, [%{name: "rows"}]} = carry(rows(nil), [edited, new], [held, other], [])

    # With nothing hidden in the item it is no matter.
    assert {%{"rows" => [^edited, ^new]}, []} =
             carry(rows(nil), [edited, new], [Map.delete(held, "link"), other], [])
  end

  test "a long list of references costs in proportion to its length" do
    definition = %{name: "sees", field_type: :reference, multiple: true}

    cost = fn n ->
      ids = for _n <- 1..n, do: Ash.UUID.generate()
      readable = Enum.take_every(ids, 2)
      stored = Enum.map(ids, &snapshot/1)
      {:reductions, before} = Process.info(self(), :reductions)
      {%{"sees" => woven}, []} = carry(definition, Enum.reverse(readable), stored, readable)
      {:reductions, later} = Process.info(self(), :reductions)
      assert length(woven) == n
      later - before
    end

    assert cost.(4_000) < 8 * cost.(1_000)
  end
end
