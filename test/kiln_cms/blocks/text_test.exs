defmodule KilnCMS.Blocks.TextTest do
  @moduledoc """
  A block's optional title read from an uncast draft (#3557): the content
  editor builds block structs from its form params, so the gallery, accordion,
  FAQ and how-to serializers can meet a map, a list or a number where a string
  belongs. Each reads it as no title, or a number as its text, instead of
  raising.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Blocks
  alias KilnCMS.Blocks.{Accordion, Faq, Gallery, HowTo, Text}

  doctest Text

  # {struct with a title of `value`, the title's field} for each block.
  defp blocks_titled(value) do
    [
      %Gallery{
        _type: "gallery",
        title: value,
        images: [%{"url" => "/a.jpg", "alt" => "Cat", "caption" => ""}]
      },
      %Accordion{_type: "accordion", title: value, panels: [%{"title" => "P", "content" => "C"}]},
      %Faq{_type: "faq", title: value, items: [%{"question" => "Q?", "answer" => "A."}]},
      %HowTo{_type: "how_to", name: value, steps: [%{"name" => "", "text" => "Step."}]}
    ]
  end

  defp web(block), do: block |> Blocks.render(:web) |> IO.iodata_to_binary()

  describe "optional/1" do
    test "a float is its text, and a boolean or nil is no text" do
      assert Text.optional(1.5) == "1.5"
      assert Text.optional(true) == nil
      assert Text.optional(nil) == nil
    end
  end

  describe "a non-string title" do
    for value <- [%{"en" => "x"}, ["x"], true] do
      @value value

      test "#{inspect(value)} renders as no title on every surface" do
        for block <- blocks_titled(@value) do
          module = block.__struct__

          refute web(block) =~ "<h2>", "#{inspect(module)} :web"
          refute module.to_markdown(block) =~ ~r/^## /m, "#{inspect(module)} to_markdown"
          refute Blocks.search_text(block) =~ "x", "#{inspect(module)} search_text"
          assert Blocks.search_text(block) != ""
        end
      end
    end

    # The three paths #3557 names, one test per type: a map title must not
    # raise in any of them.
    for type <- [Gallery, Accordion, Faq, HowTo] do
      @type_module type

      test "#{inspect(type)} takes a map title in search_text/1, to_markdown/1 and :web" do
        block = Enum.find(blocks_titled(%{"en" => "x"}), &(&1.__struct__ == @type_module))

        assert is_binary(@type_module.search_text(block))
        assert is_binary(@type_module.to_markdown(block))
        assert is_binary(block |> @type_module.render(:web) |> IO.iodata_to_binary())
      end
    end

    test "a number is the title's text" do
      for block <- blocks_titled(2026) do
        module = block.__struct__

        assert web(block) =~ "<h2>2026</h2>", "#{inspect(module)} :web"
        assert module.to_markdown(block) =~ ~r/\A## 2026\n/, "#{inspect(module)} to_markdown"
        assert Blocks.search_text(block) =~ ~r/\A2026 /, "#{inspect(module)} search_text"
      end
    end

    test "a blank title is no title, and a string one is trimmed" do
      for block <- blocks_titled("   ") do
        refute web(block) =~ "<h2>"
        refute block.__struct__.to_markdown(block) =~ ~r/^## /m
      end

      for block <- blocks_titled("  Kiln  ") do
        assert web(block) =~ "<h2>Kiln</h2>"
        assert block.__struct__.to_markdown(block) =~ ~r/\A## Kiln\n/
      end
    end

    test "a how-to's description is read the same way" do
      block = %HowTo{
        _type: "how_to",
        name: "Brew",
        description: %{"en" => "x"},
        steps: [%{"name" => "", "text" => "Boil."}]
      }

      assert web(block) =~ "<h2>Brew</h2>"
      refute web(block) =~ "<p>"
      assert HowTo.to_markdown(block) == "## Brew\n\n1. Boil."
      assert Blocks.search_text(block) == "Brew  Boil."

      assert HowTo.to_markdown(%{block | description: 7}) == "## Brew\n\n7\n\n1. Boil."
    end
  end
end
