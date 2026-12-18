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

  describe "a list (#2679)" do
    defp tags,
      do: %{
        field_type: :select,
        name: "tags",
        multiple: true,
        options: ["veg", "hot"],
        option_labels: %{"veg" => "Vegetarian"}
      }

    test "the cell joins the items as the single field shows each" do
      fields = %{"tags" => ["veg", "hot"]}
      assert FieldCells.cell(FieldCells.empty(), tags(), fields) == "Vegetarian, hot"
    end

    test "a long list is shortened to the column" do
      items = for n <- 1..40, do: "phrase #{n}"
      definition = %{field_type: :string, name: "p", multiple: true}
      cell = FieldCells.cell(FieldCells.empty(), definition, %{"p" => items})

      assert String.length(cell) == 80
      assert String.ends_with?(cell, "…")
    end

    test "blank, empty and stale bare values" do
      definition = %{field_type: :integer, name: "n", multiple: true}

      assert FieldCells.cell(FieldCells.empty(), definition, %{"n" => []}) == "—"
      assert FieldCells.cell(FieldCells.empty(), definition, %{"n" => [""]}) == "—"
      # Stored before the field was a list: one item.
      assert FieldCells.value(FieldCells.empty(), definition, %{"n" => 7}) == {:list, [7]}
    end

    test "people resolve by name, someone gone as Unavailable" do
      [here, gone] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      labels = %{FieldCells.empty() | people: %{here => "Ana"}}
      definition = %{field_type: :user, name: "owners", multiple: true}
      fields = %{"owners" => [here, gone]}

      assert FieldCells.cell(labels, definition, fields) == "Ana, Unavailable"

      assert labels |> FieldCells.value(definition, fields) |> FieldCells.csv_value() ==
               "Ana; Unavailable"

      assert labels
             |> FieldCells.value(definition, fields)
             |> FieldCells.json_value(definition) == ["Ana", "Unavailable"]
    end

    test "the CSV joins with \"; \" and guards every text item" do
      definition = %{field_type: :string, name: "p", multiple: true}
      value = FieldCells.value(FieldCells.empty(), definition, %{"p" => ["ok", "=SUM(A1)", "-x"]})

      assert FieldCells.csv_value(value) == "ok; '=SUM(A1); '-x"
      # The cell as written: quoted for the CSV, its first item guarded too.
      first = FieldCells.value(FieldCells.empty(), definition, %{"p" => ["@cmd", "b"]})
      assert first |> FieldCells.csv_value() |> KilnCMSWeb.CSV.field() == "'@cmd; b"
    end

    test "numbers stay numbers in the JSON and plain in the CSV" do
      definition = %{field_type: :integer, name: "n", multiple: true}
      value = FieldCells.value(FieldCells.empty(), definition, %{"n" => [-5, 3]})

      assert FieldCells.csv_value(value) == "-5; 3"
      assert FieldCells.json_value(value, definition) == [-5, 3]
    end
  end
end
