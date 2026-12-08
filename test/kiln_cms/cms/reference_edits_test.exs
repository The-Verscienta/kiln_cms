defmodule KilnCMS.CMS.ReferenceEditsTest do
  @moduledoc """
  `ReferenceEdits.edit_value/3` against a stored value that names a target in
  upper case (#3358). The write path stores lower case and the edit's own ids
  are cast to it; a value written around the write path (raw SQL, a restored
  backup) may not be, and must still name the same target.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.ReferenceEdits

  @a "0b6f2c1e-6b0e-4c55-9a43-6f1b9d3e2a10"
  @b "7d2e9a44-1c3f-4b8e-8f20-5a6c7b8d9e01"
  @c "c3a1f5e2-9d8b-4a7c-b6e5-d4c3b2a1f0e9"

  defp item(id, extra \\ %{}), do: Map.merge(%{"id" => id, "type" => "page"}, extra)
  defp upper(id), do: String.upcase(id)
  defp ids({:ok, items}), do: Enum.map(items, & &1["id"])

  describe "a list field" do
    @list %{multiple: true}

    test "adding a target stored in upper case moves it, keeping its link values" do
      stored = [item(upper(@a), %{"link" => %{"role" => "lead"}}), item(@b)]

      assert {:ok, [b, a]} =
               ReferenceEdits.edit_value(@list, stored, {:add, [%{id: @a}], :end})

      assert b["id"] == @b
      assert a == item(@a, %{"link" => %{"role" => "lead"}})
    end

    test "removing takes out the upper-case item" do
      stored = [item(upper(@a)), item(@b)]
      assert ids(ReferenceEdits.edit_value(@list, stored, {:remove, [@a]})) == [@b]
    end

    test "moving and anchoring find the upper-case item" do
      stored = [item(@a), item(@b), item(upper(@c))]

      assert ids(ReferenceEdits.edit_value(@list, stored, {:move, @c, :start})) ==
               [@c, @a, @b]

      assert ids(ReferenceEdits.edit_value(@list, stored, {:move, @a, {:after, @c}})) ==
               [@b, upper(@c), @a]
    end
  end

  describe "a single field" do
    test "adding the stored target keeps its link values" do
      stored = item(upper(@a), %{"link" => %{"role" => "lead"}})

      assert ReferenceEdits.edit_value(%{}, stored, {:add, [%{id: @a}], :end}) ==
               {:ok, item(@a, %{"link" => %{"role" => "lead"}})}
    end

    test "removing the stored target clears it" do
      assert ReferenceEdits.edit_value(%{}, item(upper(@a)), {:remove, [@a]}) == {:ok, nil}
    end
  end
end
