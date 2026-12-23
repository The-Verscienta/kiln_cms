defmodule KilnCMS.CMS.FieldRetype.PlaceTest do
  @moduledoc "Finding the values of a nested field in one stored value (#3881)."
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldRetype.Place

  # Doubles a number, removes a text, and keeps the rest; collects what it saw.
  defp walk(value, place) do
    {outcome, seen} =
      Place.walk(value, place, [], fn
        leaf, seen when is_number(leaf) -> {{:put, leaf * 2}, [leaf | seen]}
        leaf, seen when is_binary(leaf) -> {:remove, [leaf | seen]}
        leaf, seen -> {:keep, [leaf | seen]}
      end)

    {outcome, Enum.reverse(seen)}
  end

  test "a top-level value is the one under the key" do
    assert walk(5, {:key, "size"}) == {{:put, 10}, [5]}
    assert walk("L", {:key, "size"}) == {:remove, ["L"]}
  end

  test "a group's rows, one or several, with what else they hold" do
    place = {:row, "box", "size"}

    assert walk(%{"size" => 5, "unit" => "m"}, place) ==
             {{:put, %{"size" => 10, "unit" => "m"}}, [5]}

    assert walk([%{"size" => 5}, %{"unit" => "m"}, %{"size" => "L", "unit" => "m"}], place) ==
             {{:put, [%{"size" => 10}, %{"unit" => "m"}, %{"unit" => "m"}]}, [5, "L"]}
  end

  test "a row left empty goes, and with the last one the list" do
    place = {:row, "box", "size"}

    assert walk([%{"size" => "L"}, %{"size" => 5}], place) ==
             {{:put, [%{"size" => 10}]}, ["L", 5]}

    assert walk([%{"size" => "L"}], place) == {:remove, ["L"]}
    assert walk(%{"size" => "L"}, place) == {:remove, ["L"]}
    # One that was empty before is not this change's to tidy.
    assert walk([%{}, %{"size" => 5}], place) == {{:put, [%{}, %{"size" => 10}]}, [5]}
  end

  test "a connection keeps everything but an emptied link map" do
    place = {:link, "refs", "dose"}

    assert walk(%{"id" => "a", "link" => %{"dose" => "L"}}, place) ==
             {{:put, %{"id" => "a"}}, ["L"]}

    assert walk([%{"id" => "a"}, %{"id" => "b", "link" => %{"dose" => 1, "n" => 2}}], place) ==
             {{:put, [%{"id" => "a"}, %{"id" => "b", "link" => %{"dose" => 2, "n" => 2}}]}, [1]}
  end

  test "items are reached by every step of the path" do
    place = {:item, [{"sections", "hero"}, {"rows", "row"}], "n", false}

    hero = fn rows -> %{"_type" => "hero", "_id" => "h", "rows" => rows} end
    row = fn n -> %{"_type" => "row", "_id" => "r", "n" => n} end

    assert walk([hero.([row.(1), %{"_type" => "cell", "n" => 1}])], place) ==
             {{:put, [hero.([row.(2), %{"_type" => "cell", "n" => 1}])]}, [1]}

    assert walk([%{"_type" => "quote", "rows" => [row.(1)]}], place) == {:keep, []}

    # The emptied item and its list go. The item around them stays.
    assert walk([hero.([row.("L")])], place) ==
             {{:put, [%{"_type" => "hero", "_id" => "h"}]}, ["L"]}
  end

  test "an emptied item with settings stays, for they are values too" do
    place = {:item, [{"sections", "hero"}], "n", false}
    item = %{"_type" => "hero", "_id" => "h", "n" => "L"}
    assert walk([item], place) == {:remove, ["L"]}

    assert walk([Map.put(item, "_settings", %{"wide" => true})], place) ==
             {{:put, [%{"_type" => "hero", "_id" => "h", "_settings" => %{"wide" => true}}]},
              ["L"]}
  end

  test "a setting is under the item's settings, and leaves the item whole" do
    place = {:item, [{"sections", "hero"}], "wide", true}

    assert walk([%{"_type" => "hero", "wide" => 1, "_settings" => %{"wide" => 2}}], place) ==
             {{:put, [%{"_type" => "hero", "wide" => 1, "_settings" => %{"wide" => 4}}]}, [2]}

    assert walk([%{"_type" => "hero", "_settings" => %{"wide" => "L"}}], place) ==
             {{:put, [%{"_type" => "hero"}]}, ["L"]}
  end

  test "a value of another shape holds nothing" do
    for place <- [
          {:row, "box", "size"},
          {:link, "refs", "dose"},
          {:item, [{"sections", "hero"}], "n", false}
        ],
        value <- ["text", 5, nil, [], ["text", 5], %{}, %{"link" => "text"}] do
      assert walk(value, place) == {:keep, []}
    end
  end
end
