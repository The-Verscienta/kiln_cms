defmodule KilnCMS.Blocks.Outline do
  @moduledoc """
  Where a block sits in the document outline, so the blocks that title
  themselves (gallery, accordion, FAQ, how-to and newsletter sign-up) render
  that title one level below the heading before them instead of always as an
  `<h2>` (#3290).

  A block on its own has no idea what came before it, so its `:web` render
  titles itself `<h2>`: right directly under the page title, which is the
  `<h1>`. Walking the list in order fixes that. The rule:

    * the level a title nests under starts at 1, the page title;
    * a heading block sets it to its own level, and a rich-text block to the
      level of its last heading, if it has any;
    * a titled block's title is one deeper than that, at most 6. It does not
      move the level itself, so two FAQs in a row are siblings;
    * a `columns` block hands its cells the level at the point it sits, and
      each cell is walked on its own from there. A heading inside a cell does
      not change the level for the blocks after the `columns` block: cells sit
      side by side, not one after the other.

  Every surface that renders a document goes through here: the fired `:web`
  artifact (`render_web/1`), the live page and previews
  (`KilnCMSWeb.BlockComponents.view_blocks/1`), the content editor's preview,
  time-travel preview, and the advisory walk (`Kiln.Advisory.Walk`), so the
  outline an author is warned about is the one that renders.
  """

  alias KilnCMS.Blocks

  # The blocks whose `:web` render takes a title level (`render_web/2`).
  @titled [
    Blocks.Accordion,
    Blocks.Faq,
    Blocks.Gallery,
    Blocks.HowTo,
    Blocks.NewsletterSignup
  ]

  @page_title_level 1
  @max_level 6

  @doc "The block modules that render a title at the level they are given."
  @spec titled() :: [module()]
  def titled, do: @titled

  @doc """
  Each block with its level: the title level for a titled block, and for every
  other block the level its content nests under (what a `columns` block hands
  its cells). `context` is the level the list starts under, the page title's
  unless a `columns` block passes its own.
  """
  @spec with_levels([struct()], 1..6) :: [{struct(), 1..6}]
  def with_levels(blocks, context \\ @page_title_level) do
    {placed, _context} =
      Enum.map_reduce(List.wrap(blocks), context, fn block, context ->
        {{block, level_for(block, context)}, next_context(block, context)}
      end)

    placed
  end

  @doc """
  The title level a titled block renders at under `context`: one deeper, at
  most 6.
  """
  @spec title_level(1..6) :: 2..6
  def title_level(context), do: min(context + 1, @max_level)

  @doc """
  The `:web` render of each block, in order, at its place in the outline.
  Same length and order as `blocks`.
  """
  @spec render_web_each([struct()], 1..6) :: [iodata()]
  def render_web_each(blocks, context \\ @page_title_level) do
    blocks |> with_levels(context) |> Enum.map(&render_placed/1)
  end

  @doc "The `:web` render of a block list: what the fired artifact carries."
  @spec render_web([struct()], 1..6) :: iodata()
  def render_web(blocks, context \\ @page_title_level), do: render_web_each(blocks, context)

  defp render_placed({%Blocks.Columns{} = block, level}),
    do: Blocks.Columns.render_web(block, level)

  defp render_placed({%module{} = block, level}) when module in @titled,
    do: module.render_web(block, level)

  defp render_placed({block, _level}), do: Blocks.render(block, :web)

  defp level_for(%module{}, context) when module in @titled, do: title_level(context)
  defp level_for(_block, context), do: context

  defp next_context(%Blocks.Heading{} = block, _context), do: Blocks.Heading.level(block)

  defp next_context(%Blocks.RichText{} = block, context),
    do: last_heading_level(block) || context

  defp next_context(_block, context), do: context

  # `body` first, `legacy_html` only when it is empty: the precedence the
  # block's own `:web` render uses.
  defp last_heading_level(%Blocks.RichText{body: [_ | _] = body}) do
    body
    |> Enum.map(fn
      %{} = node -> heading_level(node["style"])
      _node -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> List.last()
  end

  defp last_heading_level(%Blocks.RichText{legacy_html: html})
       when is_binary(html) and html != "" do
    case Floki.parse_fragment(html) do
      {:ok, nodes} ->
        nodes
        |> Floki.find("h1, h2, h3, h4, h5, h6")
        |> Enum.map(fn {tag, _attrs, _children} -> heading_level(tag) end)
        |> List.last()

      {:error, _reason} ->
        nil
    end
  end

  defp last_heading_level(_block), do: nil

  defp heading_level("h" <> digit) do
    case Integer.parse(digit) do
      {level, ""} when level in 1..6 -> level
      _ -> nil
    end
  end

  defp heading_level(_style), do: nil
end
