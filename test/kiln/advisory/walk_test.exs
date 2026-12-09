defmodule Kiln.Advisory.WalkTest do
  use ExUnit.Case, async: true

  alias Kiln.Advisory.Body
  alias Kiln.Advisory.Walk
  alias KilnCMS.CMS.TypedBlocks

  defp para(text),
    do: %{"_type" => "block", "style" => "normal", "children" => [%{"text" => text}]}

  defp rich(blocks), do: %{"_type" => "rich_text", "body" => blocks}

  describe "compute/1 is total" do
    test "handles nil, an empty list, and unknown blocks without raising" do
      for input <- [nil, [], [%{"_type" => "who_knows", "wat" => 1}], "not a list"] do
        assert %Body{} = Walk.compute(input)
      end
    end

    # The walk moved off `Body` when `Body` went into kiln_plugin (#1909); the
    # deprecated delegates keep an overlay that called them working. Called
    # through `apply/3` so the deprecation warning doesn't fail a
    # --warnings-as-errors build (Elixir 1.20 sees through a variable module).
    test "Body's deprecated delegates reach the walk" do
      blocks = [rich([para("One two three.")])]

      assert deprecated(:compute, [blocks]) == Walk.compute(blocks)

      typed = TypedBlocks.to_typed(blocks)
      assert deprecated(:from_typed, [typed]) == Walk.from_typed(typed)

      assert deprecated(:from_indexed, [[{hd(typed), 3}]]) ==
               Walk.from_indexed([{hd(typed), 3}])
    end
  end

  describe "a malformed Portable Text body (#2768)" do
    # Fails on the code before #2768: `&1["text"]` on a binary child, and
    # `to_string/1` on a map text, raised.
    test "binary children and a map text read as no text, not a crash" do
      link = %{"_key" => "lk", "_type" => "link", "href" => "/about"}

      blocks = [
        rich([
          para("Still counted here."),
          %{"_type" => "block", "style" => "normal", "children" => ["loose", nil]},
          %{
            "_type" => "block",
            "style" => "h2",
            "markDefs" => [link],
            "children" => [%{"text" => %{}, "marks" => ["lk"]}, %{"text" => "Heading"}]
          }
        ])
      ]

      stats = Walk.compute(blocks)

      assert stats.first_paragraph == "Still counted here."
      assert [%{level: 2, text: "Heading"}] = stats.headings
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp deprecated(fun, args), do: apply(Body, fun, args)

  describe "document order" do
    test "first_paragraph is the FIRST paragraph, not the last" do
      blocks = [
        rich([para("Alpha comes first."), para("Beta is second."), para("Gamma is last here.")])
      ]

      stats = Walk.compute(blocks)

      assert stats.first_paragraph == "Alpha comes first."
      # Per-paragraph word counts stay in document order too — 3, 3, 4.
      assert stats.paragraph_word_counts == [3, 3, 4]
    end

    test "headings are returned in document order with their levels" do
      blocks = [
        %{"_type" => "heading", "text" => "Top", "level" => 1},
        rich([%{"_type" => "block", "style" => "h3", "children" => [%{"text" => "Nested"}]}]),
        %{"_type" => "heading", "text" => "Second", "level" => 2}
      ]

      # Each carries the top-level index it lives in — what the editor's
      # click-to-locate scrolls to when a check names the heading.
      assert Walk.compute(blocks).headings == [
               %{level: 1, text: "Top", index: 0},
               %{level: 3, text: "Nested", index: 1},
               %{level: 2, text: "Second", index: 2}
             ]
    end
  end

  describe "headings in a rich text block stored as legacy_html" do
    defp legacy(html), do: %{"_type" => "rich_text", "legacy_html" => html}

    test "are collected in document order, with their levels and block index" do
      blocks = [
        %{"_type" => "heading", "text" => "Top", "level" => 1},
        legacy("<h2>Setup &amp; <em>use</em></h2><p>Prose.</p><h3>Detail</h3><h2>After</h2>")
      ]

      assert Walk.compute(blocks).headings == [
               %{level: 1, text: "Top", index: 0},
               %{level: 2, text: "Setup & use", index: 1},
               %{level: 3, text: "Detail", index: 1},
               %{level: 2, text: "After", index: 1}
             ]
    end

    # What `PortableText.from_html/1` would lose, and the reason it isn't used.
    test "include ones inside a list item or a quote" do
      html =
        "<ul><li><h3>In a list</h3></li></ul><blockquote><h4>In a quote</h4></blockquote>"

      assert [%{level: 3, text: "In a list"}, %{level: 4, text: "In a quote"}] =
               Walk.compute([legacy(html)]).headings
    end

    test "inside a column report against the columns block" do
      blocks = [
        rich([para("First.")]),
        %{
          "_type" => "columns",
          "layout" => "1-1",
          "columns" => [%{"blocks" => [legacy("<h2>Nested</h2>")]}]
        }
      ]

      assert Walk.compute(blocks).headings == [%{level: 2, text: "Nested", index: 1}]
    end

    test "count as empty when they have no text, and markup shown as code is not one" do
      body = Walk.compute([legacy("<h2><br></h2><pre><code>&lt;h2&gt;x&lt;/h2&gt;</code></pre>")])

      assert body.headings == []
      assert body.empty_headings == [0]
    end

    test "are ignored when the block has a body, as they are when it renders" do
      block = Map.put(rich([para("Current.")]), "legacy_html", "<h2>Stale</h2>")

      assert Walk.compute([block]).headings == []
    end

    test "blank, plain or malformed HTML contributes nothing rather than raising" do
      assert [%{text: "Unclosed"}] = Walk.compute([legacy("<h2>Unclosed")]).headings

      for value <- [nil, "", "plain", "<"] do
        assert Walk.compute([legacy(value)]).headings == []
      end
    end
  end

  describe "outline" do
    @titled [
      {"gallery", "title"},
      {"accordion", "title"},
      {"faq", "title"},
      {"how_to", "name"},
      {"newsletter_signup", "heading"}
    ]

    test "adds block titles to the headings, in document order" do
      blocks = [
        %{"_type" => "heading", "text" => "Intro", "level" => 2},
        %{"_type" => "faq", "title" => " Questions "},
        rich([%{"_type" => "block", "style" => "h3", "children" => [%{"text" => "Detail"}]}]),
        legacy("<h4>Deeper</h4>")
      ]

      assert Walk.compute(blocks).outline == [
               %{level: 2, text: "Intro", index: 0},
               # One level under the heading before it, as it renders (#3290).
               %{level: 3, text: "Questions", index: 1},
               %{level: 3, text: "Detail", index: 2},
               %{level: 4, text: "Deeper", index: 3}
             ]
    end

    # `headings` feeds anchor numbering, the keyphrase check and the AI
    # prompts. A block title has no anchor, so it must stay out of that list.
    for {type, field} <- @titled do
      test "a #{type} #{field} is in the outline at H2 but not in headings" do
        body = Walk.compute([%{"_type" => unquote(type), unquote(field) => "Section"}])

        assert body.outline == [%{level: 2, text: "Section", index: 0}]
        assert body.headings == []
      end

      test "a blank #{type} #{field} is neither an outline entry nor an empty heading" do
        for value <- [nil, "", "   "] do
          body = Walk.compute([%{"_type" => unquote(type), unquote(field) => value}])

          assert body.outline == []
          assert body.empty_headings == []
        end
      end

      # The outline is only right while the block really renders that `<h2>`.
      test "a #{type} #{field} renders as an h2" do
        [block] =
          TypedBlocks.to_typed([%{"_type" => unquote(type), unquote(field) => "Section"}])

        html = block |> KilnCMS.Blocks.render(:web) |> IO.iodata_to_binary()
        assert html =~ "<h2>Section</h2>"
      end
    end

    # `to_typed/1` builds its structs without a cast, so the walk sees whatever
    # a raw map holds.
    test "a title missing or not a string does not raise" do
      for {type, field} <- @titled do
        assert Walk.compute([%{"_type" => type}]).outline == []

        assert Walk.compute([%{"_type" => type, field => 2026}]).outline ==
                 [%{level: 2, text: "2026", index: 0}]
      end

      # Only this block's search text accepts a map; the others raise on one
      # before the walk starts.
      signup = %{"_type" => "newsletter_signup", "heading" => %{"en" => "News"}}
      assert Walk.compute([signup]).outline == []
    end

    test "a block title is judged at the level it renders at (#3290)" do
      blocks = [
        %{"_type" => "heading", "text" => "Intro", "level" => 3},
        %{"_type" => "faq", "title" => "Questions"},
        %{"_type" => "accordion", "title" => "More"},
        legacy("<h5>Deep</h5>"),
        %{"_type" => "how_to", "name" => "Steps"},
        %{"_type" => "heading", "text" => "Top", "level" => 1},
        %{"_type" => "gallery", "title" => "Photos"}
      ]

      assert blocks |> Walk.compute() |> Map.fetch!(:outline) |> Enum.map(&{&1.text, &1.level}) ==
               [
                 {"Intro", 3},
                 {"Questions", 4},
                 {"More", 4},
                 {"Deep", 5},
                 {"Steps", 6},
                 {"Top", 1},
                 {"Photos", 2}
               ]

      # The walk and the fired render agree on every title's level.
      html =
        blocks
        |> TypedBlocks.to_typed()
        |> KilnCMS.Blocks.Outline.render_web()
        |> IO.iodata_to_binary()

      assert html =~ "<h4>Questions</h4>"
      assert html =~ "<h4>More</h4>"
      assert html =~ "<h6>Steps</h6>"
      assert html =~ "<h2>Photos</h2>"
    end

    test "a title in a column nests under the heading before the grid" do
      columns = %{
        "_type" => "columns",
        "layout" => "1-1",
        "columns" => [
          %{"blocks" => [%{"_type" => "faq", "title" => "Left"}]},
          %{
            "blocks" => [
              %{"_type" => "heading", "text" => "Cell", "level" => 4},
              %{"_type" => "faq", "title" => "Right"}
            ]
          }
        ]
      }

      blocks = [
        %{"_type" => "heading", "text" => "Intro", "level" => 2},
        columns,
        %{"_type" => "faq", "title" => "After"}
      ]

      assert blocks |> Walk.compute() |> Map.fetch!(:outline) |> Enum.map(&{&1.text, &1.level}) ==
               [{"Intro", 2}, {"Left", 3}, {"Cell", 4}, {"Right", 5}, {"After", 3}]
    end

    test "a title inside a column reports against the columns block" do
      columns = %{
        "_type" => "columns",
        "layout" => "1-1",
        "columns" => [%{"blocks" => [%{"_type" => "gallery", "title" => "Photos"}]}]
      }

      assert Walk.compute([rich([para("First.")]), columns]).outline ==
               [%{level: 2, text: "Photos", index: 1}]
    end
  end

  describe "images" do
    test "blank and whitespace-only alt both count as missing, by top-level index" do
      blocks = [
        para("ignored — not a rich_text wrapper"),
        %{"_type" => "image", "url" => "/a.jpg", "alt" => "Described"},
        %{"_type" => "image", "url" => "/b.jpg", "alt" => ""},
        %{"_type" => "image", "url" => "/c.jpg", "alt" => "   "}
      ]

      stats = Walk.compute(blocks)

      assert stats.image_count == 3
      assert stats.images_missing_alt == [2, 3]
    end

    test "gallery images count one by one, by the gallery's own index" do
      blocks = [
        %{"_type" => "heading", "text" => "Photos", "level" => 2},
        %{
          "_type" => "gallery",
          "images" => [
            %{"url" => "/a.jpg", "alt" => "Described"},
            %{"url" => "/b.jpg", "alt" => "  ", "media_id" => "b-id"},
            %{"url" => "/c.jpg"}
          ]
        }
      ]

      stats = Walk.compute(blocks)

      assert stats.image_count == 3
      assert stats.images_missing_alt == [1, 1]
    end

    test "each undescribed image carries its media id, nil when it has none" do
      blocks = [
        %{"_type" => "image", "url" => "/a.jpg", "alt" => "Described", "media_id" => "a-id"},
        %{"_type" => "image", "url" => "/b.jpg", "media_id" => "b-id"},
        %{"_type" => "image", "url" => "/c.jpg", "media_id" => ""},
        %{"_type" => "gallery", "images" => [%{"media_id" => "d-id"}, %{"url" => "/e.jpg"}]}
      ]

      assert Walk.compute(blocks).undescribed_images == [
               %{index: 1, media_id: "b-id"},
               %{index: 2, media_id: nil},
               %{index: 3, media_id: "d-id"},
               %{index: 3, media_id: nil}
             ]
    end
  end

  describe "videos" do
    test "counts those with a source, and names those with no captions track" do
      blocks = [
        %{"_type" => "video"},
        %{"_type" => "video", "media_id" => "a"},
        %{"_type" => "video", "media_id" => "b", "captions_media_id" => "vtt"},
        %{
          "_type" => "columns",
          "columns" => [
            %{"blocks" => [%{"_type" => "video", "url" => "https://example.com/a.mp4"}]},
            %{"blocks" => [%{"_type" => "video", "media_id" => "c"}]}
          ]
        }
      ]

      stats = Walk.compute(blocks)

      assert stats.video_count == 4
      # One entry per video, each against its top-level block.
      assert stats.videos_missing_captions == [1, 3, 3]
    end

    test "from_indexed/1 reports against the index the block carries" do
      [inlined, own] =
        TypedBlocks.to_typed([
          %{"_type" => "video", "media_id" => "a"},
          %{"_type" => "video", "media_id" => "b"}
        ])

      assert Walk.from_indexed([{inlined, 2}, {own, 5}]).videos_missing_captions == [2, 5]
    end
  end

  describe "nested columns" do
    test "children contribute headings and images, attributed to the top-level index" do
      blocks = [
        para("filler"),
        %{
          "_type" => "columns",
          "layout" => "1-1",
          "columns" => [
            %{"blocks" => [%{"_type" => "heading", "text" => "In a column", "level" => 2}]},
            %{"blocks" => [%{"_type" => "image", "url" => "/n.jpg", "alt" => ""}]}
          ]
        }
      ]

      stats = Walk.compute(blocks)

      assert stats.headings == [%{level: 2, text: "In a column", index: 1}]
      assert stats.image_count == 1
      # Attributed to the columns block's own slot, which is what the editor
      # can actually scroll to.
      assert stats.images_missing_alt == [1]
    end

    test "a gallery in a column, at any depth, reports against the top-level index" do
      gallery = %{"_type" => "gallery", "images" => [%{"url" => "/g.jpg", "media_id" => "g"}]}
      columns = &%{"_type" => "columns", "columns" => [%{"blocks" => &1}]}

      stats = Walk.compute([para("filler"), columns.([gallery]), columns.([columns.([gallery])])])

      assert stats.image_count == 2
      assert stats.images_missing_alt == [1, 2]

      assert stats.undescribed_images == [
               %{index: 1, media_id: "g"},
               %{index: 2, media_id: "g"}
             ]
    end
  end

  describe "internal links" do
    test "collects same-origin hrefs from markDefs, deduped, ignoring external ones" do
      blocks = [
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [%{"text" => "See here"}],
            "markDefs" => [
              %{"_type" => "link", "href" => "/guides/firing"},
              %{"_type" => "link", "href" => "https://example.com/away"},
              %{"_type" => "link", "href" => "mailto:a@b.c"}
            ]
          },
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [%{"text" => "Again"}],
            "markDefs" => [%{"_type" => "link", "href" => "/guides/firing"}]
          }
        ])
      ]

      assert Walk.compute(blocks).internal_link_paths == ["/guides/firing"]
    end

    test "finds links nested inside table cells" do
      blocks = [
        rich([
          %{
            "_type" => "table",
            "rows" => [
              %{
                "cells" => [
                  %{
                    "children" => [%{"text" => "cell"}],
                    "markDefs" => [%{"_type" => "link", "href" => "/in/a/table"}]
                  }
                ]
              }
            ]
          }
        ])
      ]

      assert Walk.compute(blocks).internal_link_paths == ["/in/a/table"]
    end
  end

  describe "link text (#495)" do
    test "pairs each link with the text a reader actually sees" do
      blocks = [
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [
              %{"text" => "Read ", "marks" => []},
              %{"text" => "our refund policy", "marks" => ["k1"]},
              %{"text" => " or ", "marks" => []},
              %{"text" => "click here", "marks" => ["k2"]}
            ],
            "markDefs" => [
              %{"_type" => "link", "_key" => "k1", "href" => "/refunds"},
              %{"_type" => "link", "_key" => "k2", "href" => "/help"}
            ]
          }
        ])
      ]

      assert [
               %{text: "our refund policy", href: "/refunds", index: 0},
               %{text: "click here", href: "/help", index: 0}
             ] = Walk.compute(blocks).links
    end

    test "joins spans that share one annotation, and ignores other marks" do
      blocks = [
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [
              %{"text" => "the ", "marks" => ["k1"]},
              %{"text" => "annual", "marks" => ["k1", "strong"]},
              %{"text" => " report", "marks" => ["k1"]},
              %{"text" => " (2024)", "marks" => ["em"]}
            ],
            "markDefs" => [%{"_type" => "link", "_key" => "k1", "href" => "/report"}]
          }
        ])
      ]

      assert [%{text: "the annual report"}] = Walk.compute(blocks).links
    end

    test "an annotation with no matching span yields empty text, not a dropped link" do
      # An orphaned markDef is exactly the "empty link" defect worth
      # reporting, so losing it here would hide it.
      blocks = [
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [%{"text" => "nothing linked", "marks" => []}],
            "markDefs" => [%{"_type" => "link", "_key" => "orphan", "href" => "/x"}]
          }
        ])
      ]

      assert [%{text: "", href: "/x"}] = Walk.compute(blocks).links
    end

    test "attributes a link to its TOP-LEVEL block index" do
      blocks = [
        para("first") |> then(&rich([&1])),
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [%{"text" => "go", "marks" => ["k"]}],
            "markDefs" => [%{"_type" => "link", "_key" => "k", "href" => "/x"}]
          }
        ])
      ]

      assert [%{index: 1}] = Walk.compute(blocks).links
    end

    test "internal_link_paths is still derived from the same walk" do
      blocks = [
        rich([
          %{
            "_type" => "block",
            "style" => "normal",
            "children" => [%{"text" => "a", "marks" => ["k1"]}],
            "markDefs" => [
              %{"_type" => "link", "_key" => "k1", "href" => "/internal"},
              %{"_type" => "link", "_key" => "k2", "href" => "https://example.com"}
            ]
          }
        ])
      ]

      body = Walk.compute(blocks)
      assert body.internal_link_paths == ["/internal"]
      assert length(body.links) == 2
    end
  end

  describe "empty headings (#495)" do
    test "a blank heading block is recorded rather than silently dropped" do
      blocks = [
        %{"_type" => "heading", "level" => 2, "text" => "Real heading"},
        %{"_type" => "heading", "level" => 2, "text" => "   "}
      ]

      body = Walk.compute(blocks)

      assert body.empty_headings == [1]
      # It stays OUT of `headings`, so the level-order check isn't judging a
      # heading with no text.
      assert [%{text: "Real heading"}] = body.headings
    end

    test "a blank Portable Text heading counts too" do
      blocks = [
        rich([%{"_type" => "block", "style" => "h2", "children" => [%{"text" => ""}]}])
      ]

      assert Walk.compute(blocks).empty_headings == [0]
    end

    test "from_indexed/1 reports against the index each block carries" do
      [inlined_a, inlined_b, heading, rich] =
        TypedBlocks.to_typed([
          %{"_type" => "heading", "level" => 2, "text" => "From a fragment"},
          %{"_type" => "heading", "level" => 2, "text" => " "},
          %{"_type" => "heading", "level" => 2, "text" => "Host heading"},
          rich([%{"_type" => "block", "style" => "h2", "children" => [%{"text" => ""}]}])
        ])

      # Two blocks inlined from the fragment at 0, then the host's own 1 and 2.
      body = Walk.from_indexed([{inlined_a, 0}, {inlined_b, 0}, {heading, 1}, {rich, 2}])

      assert body.empty_headings == [0, 2]
      assert Enum.map(body.headings, & &1.index) == [0, 1]
    end

    test "no empty headings on a well-formed document" do
      blocks = [%{"_type" => "heading", "level" => 2, "text" => "Fine"}]

      assert Walk.compute(blocks).empty_headings == []
    end
  end

  describe "syllable counting" do
    test "every word scores at least one syllable" do
      # An earlier whole-text version lost the per-word floor, scoring these
      # (whose only vowel is a silent trailing e) as ZERO — which inflated
      # Flesch ~17 points and silenced the readability warning entirely.
      for word <- ~w(the he she be we me) do
        assert Body.syllable_count(word) == 1, "#{word} should be 1 syllable"
      end
    end

    test "counts vowel groups and drops a silent trailing e" do
      assert Body.syllable_count("kiln") == 1
      assert Body.syllable_count("firing") == 2
      assert Body.syllable_count("make") == 1
      assert Body.syllable_count("pottery") == 3
    end
  end

  describe "tokenize/1" do
    test "splits on punctuation so firing. matches firing" do
      assert Body.tokenize(Body.fold("The kiln firing. Done!")) ==
               ~w(the kiln firing done)
    end
  end

  describe "sentences and words" do
    test "splits on terminators and counts words" do
      assert Body.sentences("One. Two! Three? Four") == ["One.", "Two!", "Three?", "Four"]
      assert Body.count_words("  a  b \n c ") == 3
      assert Body.count_words("") == 0
    end
  end
end
