defmodule Kiln.Advisory.Checks.Headings do
  @moduledoc """
  Heading structure: are there any, do the levels descend without gaps from
  the page title, and does each one actually say something?

  Presence and levels are judged on `body.outline`, which includes the block
  titles the page renders, at the level they render at
  (`KilnCMS.Blocks.Outline`). Anchors are judged on `body.headings`, because
  a block title has none.

  The page title is taken to be the `<h1>` on every surface. The content
  templates, previews, newsletter email and `:llm` Markdown all write it above
  the body. The fired `:web` HTML is a fragment with no title, for a page whose
  consumer supplies one.

  Lives in the neutral `Kiln.Advisory` namespace rather than under SEO because
  it is one of the checks #495's accessibility panel needs verbatim — a skipped
  level breaks the document outline a screen-reader user navigates by, which is
  the same defect search engines penalize. Registering it once means the two
  features cannot disagree about what a heading problem is.
  """
  use Kiln.Advisory

  alias Kiln.Advisory.Context
  alias KilnCMS.HeadingAnchors

  # Below this a page is short enough to read straight through, so demanding
  # section headings would be noise.
  @headings_expected_from 300

  @impl Kiln.Advisory
  def check(%Context{body: body}) do
    outline = outline(body)

    [
      headings_present(body, outline),
      first_level(outline),
      heading_order(outline),
      level_one(outline),
      empty_headings(body),
      anchors_renamed(body)
    ]
  end

  # A body built without the walk (a test fixture, or a plugin's own) may set
  # only `headings`.
  defp outline(%{outline: [], headings: headings}), do: headings
  defp outline(%{outline: outline}), do: outline

  defp headings_present(%{word_count: count}, _outline) when count < @headings_expected_from,
    do: :n_a

  defp headings_present(_body, []), do: finding(:warning, :no_headings)
  defp headings_present(_body, _outline), do: :ok

  # The gap `heading_order/1` can't see, because the page title above the body
  # isn't in the outline. `to` is the level to locate, as it is there. A body
  # that opens at H1 is `level_one/1`'s finding.
  defp first_level([]), do: :n_a

  defp first_level([%{level: level} = first | _]) when level > 2 do
    finding(:warning, :heading_starts_too_deep, :body, %{to: level, indexes: indexes([first])})
  end

  defp first_level(_outline), do: :ok

  defp level_one([]), do: :n_a

  defp level_one(outline) do
    case Enum.filter(outline, &(&1.level == 1)) do
      [] ->
        :ok

      found ->
        finding(:warning, :heading_level_one, :body, %{
          count: length(found),
          to: 1,
          indexes: indexes(found)
        })
    end
  end

  # Where to jump, each block once. A heading built without an index has
  # nowhere to jump.
  defp indexes(headings),
    do: headings |> Enum.flat_map(&List.wrap(Map.get(&1, :index))) |> Enum.uniq()

  defp heading_order([]), do: :n_a

  # The finding lands on the heading that *did* the skipping (the `to` one):
  # that is the one the author edits to fix it, and `indexes` is what the
  # editor's click-to-locate reads. A heading built without an index (a test
  # fixture, or a plugin's own body) just has nowhere to jump.
  defp heading_order(outline) do
    case skipped_level(outline) do
      nil ->
        :ok

      {from, to} ->
        finding(:warning, :heading_levels_skipped, :body, %{
          from: from.level,
          to: to.level,
          indexes: indexes([to])
        })
    end
  end

  # An empty heading renders as a gap and announces to a screen reader as an
  # unlabelled landmark — a heading that says nothing while still structuring
  # the document. `Kiln.Advisory.Body` records these separately rather than
  # putting them in `headings`, so the order check above isn't judging the
  # level of a heading with no text.
  defp empty_headings(%{empty_headings: []}), do: :ok

  defp empty_headings(%{empty_headings: indexes}) do
    # `count` is how many empty headings there are; `indexes` is where to jump,
    # de-duplicated — one rich-text block can hold several, and three jump
    # links to the same block is two too many. `Checks.LinkText` does the same.
    finding(:warning, :headings_empty, :body, %{
      count: length(indexes),
      indexes: Enum.uniq(indexes)
    })
  end

  # A heading's `#link` on the public page is its slug, unless something got
  # there first — an earlier heading with the same words, or an id the page
  # layout owns (`HeadingAnchors.reserved_ids/0`) — in which case it is
  # numbered. The page never carries a duplicate id; this tells the author the
  # link someone would share is `#main-1`, not the `#main` they'd guess.
  #
  # Info, not a warning: repeated sub-headings ("Example", "Example") are
  # ordinary and numbering them is correct. SEO panel only — it's about links
  # into the page, which a screen-reader outline doesn't depend on.
  defp anchors_renamed(%{headings: []}), do: :n_a

  defp anchors_renamed(%{headings: headings}) do
    renamed =
      headings
      |> Enum.zip(HeadingAnchors.ids(Enum.map(headings, & &1.text)))
      |> Enum.filter(fn {heading, id} -> id && id != HeadingAnchors.slug(heading.text) end)

    case renamed do
      [] ->
        :ok

      [{first, anchor} | _] ->
        :info
        |> finding(:heading_anchor_renamed, :body, %{
          count: length(renamed),
          example: first.text,
          anchor: anchor,
          slug: HeadingAnchors.slug(first.text),
          indexes: renamed |> Enum.map(&elem(&1, 0)) |> indexes()
        })
        |> lensed([:seo])
    end
  end

  defp skipped_level(headings) do
    headings
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn [a, b] -> if b.level - a.level > 1, do: {a, b} end)
  end
end
