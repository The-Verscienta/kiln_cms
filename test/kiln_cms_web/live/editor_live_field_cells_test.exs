defmodule KilnCMSWeb.EditorLive.FieldCellsTest do
  @moduledoc """
  `FieldCells.value/3` resolves a reference cell from the page's label lookup,
  which `ReferenceSnapshots.ids/1` keys by the target's lower-case id.
  """
  use ExUnit.Case, async: true

  alias KilnCMSWeb.EditorLive.FieldCells

  defp reference, do: %{field_type: :reference, name: "hero"}

  # #3627: a stored id in upper case names the same target.
  test "a reference stored in upper case resolves to its target's label" do
    id = Ecto.UUID.generate()
    labels = %{FieldCells.empty() | refs: %{id => "About us"}}

    assert FieldCells.value(labels, reference(), %{"hero" => %{"id" => String.upcase(id)}}) ==
             %{id: id, label: "About us"}

    assert FieldCells.value(labels, reference(), %{"hero" => %{"id" => "abcdefghijklmnop"}}) ==
             :unavailable
  end
end
