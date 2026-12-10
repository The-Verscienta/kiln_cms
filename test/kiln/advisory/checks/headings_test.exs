defmodule Kiln.Advisory.Checks.HeadingsTest do
  use ExUnit.Case, async: true

  alias Kiln.Advisory.Body
  alias Kiln.Advisory.Checks.Headings
  alias Kiln.Advisory.Context
  alias Kiln.Advisory.Walk

  defp heading(level, text), do: %{"_type" => "heading", "text" => text, "level" => level}
  defp faq(title), do: %{"_type" => "faq", "title" => title}

  defp prose do
    text = String.duplicate("kiln firing prose ", 150)

    %{
      "_type" => "rich_text",
      "body" => [%{"_type" => "block", "style" => "normal", "children" => [%{"text" => text}]}]
    }
  end

  defp findings(%Body{} = body) do
    %{} |> Context.new(body) |> Headings.check() |> Enum.filter(&is_map/1)
  end

  defp findings(blocks), do: blocks |> Walk.compute() |> findings()

  defp find(blocks, code), do: blocks |> findings() |> Enum.find(&(&1.code == code))

  describe "block titles in the outline" do
    test "a long page sectioned by block titles has headings" do
      refute find([prose(), faq("Questions")], :no_headings)
      assert find([prose(), faq(nil)], :no_headings)
    end

    test "a block title between two headings closes a gap" do
      # H1 → H3 alone skips a level; the FAQ's H2 is rendered between them.
      refute find([heading(1, "Top"), faq("Q"), heading(3, "Sub")], :heading_levels_skipped)
    end

    # A block title nests one level under the heading before it (#3290). It
    # used to render as H2 wherever it sat, so after an H3 it made the page
    # read H2 → H4 here.
    test "a block title after a deeper heading opens no gap" do
      blocks = [heading(2, "A"), heading(3, "B"), faq("Q"), heading(4, "C")]

      refute find(blocks, :heading_levels_skipped)
    end

    test "a block title takes no part in anchor numbering" do
      # The FAQ's `<h2>` carries no id, so the heading keeps `#setup`.
      refute find([faq("Setup"), heading(2, "Setup")], :heading_anchor_renamed)
    end

    test "a body built without an outline is judged by its headings" do
      body = %Body{
        word_count: 500,
        headings: [%{level: 2, text: "A"}, %{level: 4, text: "B"}]
      }

      assert [%{code: :heading_levels_skipped, args: %{from: 2, to: 4, indexes: []}}] =
               findings(body)
    end
  end

  describe "the first heading, under the page title's H1" do
    test "is flagged at H3 or deeper, at the heading itself" do
      for level <- 3..6 do
        finding = find([prose(), heading(level, "Deep")], :heading_starts_too_deep)

        assert finding.severity == :warning
        assert finding.args == %{to: level, indexes: [1]}
      end
    end

    test "is fine at H2, whether a heading or a block title comes first" do
      refute find([heading(2, "A"), heading(3, "B")], :heading_starts_too_deep)
      refute find([faq("Q"), heading(3, "B")], :heading_starts_too_deep)
    end

    test "at H1 is the other finding, not this one" do
      refute find([heading(1, "Top")], :heading_starts_too_deep)
    end

    test "is not judged when there are no headings" do
      assert findings([]) == []
    end
  end

  describe "level-1 headings in the body" do
    test "are reported once, with the count and each block once" do
      rich = %{
        "_type" => "rich_text",
        "body" =>
          for text <- ["One", "Two"] do
            %{"_type" => "block", "style" => "h1", "children" => [%{"text" => text}]}
          end
      }

      blocks = [heading(2, "Intro"), rich, heading(1, "Three")]

      assert [finding] = Enum.filter(findings(blocks), &(&1.code == :heading_level_one))
      assert finding.severity == :warning
      assert finding.args == %{count: 3, to: 1, indexes: [1, 2]}
    end

    test "are not reported when the body starts at H2" do
      refute find([heading(2, "A"), faq("Q")], :heading_level_one)
    end
  end

  describe "both panels" do
    test "have their own sentence for each new finding" do
      for {blocks, code} <- [
            {[heading(3, "Deep")], :heading_starts_too_deep},
            {[heading(1, "Top")], :heading_level_one}
          ] do
        finding = find(blocks, code)

        # nil lenses: the finding shows in every panel.
        assert finding.lenses == nil

        seo = KilnCMSWeb.SeoComponents.finding_message(finding, false)
        a11y = KilnCMSWeb.AccessibilityComponents.finding_message(finding, false)

        assert seo =~ "H1"
        assert a11y =~ "H1"
        assert seo != a11y
      end
    end
  end
end
