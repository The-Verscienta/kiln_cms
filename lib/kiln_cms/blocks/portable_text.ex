defmodule KilnCMS.Blocks.PortableText do
  @moduledoc """
  Portable Text — the canonical rich-prose representation (Kiln v2 — decision D12).

  Prose is stored as a structured array of *block* maps, each holding *span*
  children whose formatting is carried as data (`marks`), not tags. This is plain
  Portable Text JSON (string keys: `_type`, `_key`, `style`, `children`,
  `markDefs`), so it serializes straight to/from jsonb.

  TipTap is an **interchange layer**: `from_tiptap/1` converts the editor's JSON to
  PT on save; `to_html/1` renders PT for the web surface; `to_plain_text/1` feeds
  search/embeddings.

  ## Coverage
  Block styles: paragraph (`normal`), `h1`–`h6`, `blockquote`, `code`
  (TipTap codeBlock). Lists: bullet/ordered, nested (PT `listItem` +
  `level`). Marks: bold→strong, italic→em, code, strike, underline, and link
  annotations (via `markDefs`). Hard breaks become `\n` inside a span;
  horizontal rules become a standalone `%{"_type" => "hr"}` item. Tables
  (#475) become `%{"_type" => "table", "rows" => [%{"cells" => [...]}]}` items
  whose cells carry their own spans/markDefs plus `header`/`colspan`/`rowspan`.
  **Follow-up:** embedded typed objects inside prose are not converted.
  """

  @typedoc "A Portable Text block map (string keys)."
  @type pt_block :: %{optional(String.t()) => term()}

  # The deepest list nesting a renderer that lays a list out by `level` will
  # honor. A deeper item renders at this depth. Well above anything the editor
  # or an import produces in practice.
  @max_list_level 10

  @doc "The deepest list `level` that `list_level/1` returns."
  @spec max_list_level() :: pos_integer()
  def max_list_level, do: @max_list_level

  @doc """
  A list item's `level`, as a renderer should use it: an integer from 1 to
  `max_list_level/0`. A missing or non-integer level is 1; anything outside
  the range is clamped to the nearest bound.
  """
  @spec list_level(pt_block()) :: pos_integer()
  def list_level(%{"level" => level}) when is_integer(level),
    do: level |> max(1) |> min(@max_list_level)

  def list_level(_item), do: 1

  # ── TipTap → Portable Text ────────────────────────────────────────────────

  @doc "Convert TipTap JSON (string or decoded map) to a list of PT block maps."
  @spec from_tiptap(binary() | map() | list() | nil) :: [pt_block()]
  def from_tiptap(json) when is_binary(json), do: json |> Jason.decode!() |> from_tiptap()

  def from_tiptap(%{"content" => content}) when is_list(content) do
    {blocks, _next_key} =
      Enum.reduce(content, {[], 0}, fn node, {acc, key} ->
        {emitted, key} = blocks_from_node(node, key)
        {acc ++ emitted, key}
      end)

    blocks
  end

  # Already Portable Text (idempotent).
  def from_tiptap(list) when is_list(list), do: list
  def from_tiptap(_), do: []

  # ── stored TipTap HTML → Portable Text ─────────────────────────────────────

  @doc """
  Convert stored TipTap **HTML** (a `rich_text` block's transitional
  `legacy_html`) to a list of PT block maps (#1106).

  Goes through TipTap's own JSON shape and `from_tiptap/1` rather than building
  PT directly, so a `<p>`, `<h2>`, `<ul><li>`, `<blockquote>`, `<pre><code>`,
  `<hr>`, `<table>` and every inline mark (`<strong>`/`<b>`, `<em>`/`<i>`,
  `<u>`, `<s>`/`<del>`/`<strike>`, `<code>`, `<a href>`, `<br>`) land in the
  exact PT the editor would have saved for the same document — same block
  styles, same mark names, same `markDefs` link shape, same `b0`/`b1` keys.
  That is what makes it usable both as the Phase C data migration and by the
  XLIFF exporter: a unit cut from a converted `legacy_html` is addressed like a
  unit cut from a body the editor wrote.

  Coverage is the editor's, and so are the gaps: an `<img>` inside prose is
  dropped, exactly as `from_tiptap/1` drops an embedded object (images are
  their own block in Kiln, not prose); an unknown block-level element
  contributes its inline text as a paragraph, an unknown inline element its
  children unmarked; comments and scripts are dropped. Whitespace-only text
  between blocks is ignored. Malformed HTML parses as Floki parses it —
  leniently — rather than raising.

  `nil`/blank → `[]`.
  """
  @spec from_html(binary() | nil) :: [pt_block()]
  def from_html(nil), do: []

  def from_html(html) when is_binary(html) do
    if String.trim(html) == "" do
      []
    else
      case Floki.parse_fragment(keep_inline_gaps(html)) do
        {:ok, nodes} -> from_tiptap(%{"type" => "doc", "content" => html_blocks(nodes)})
        {:error, _reason} -> []
      end
    end
  end

  # mochiweb (Floki's parser) drops a whitespace-only text node between two
  # tags — so `<em>b</em> <a>c</a>` would come back as "bc". A single space
  # between tags on one line is prose (TipTap serializes inline runs that way);
  # a run holding a newline is markup formatting between blocks and can go.
  # `&#32;` is decoded to a space *after* the drop and survives.
  defp keep_inline_gaps(html), do: Regex.replace(~r/>[ \t]+</, html, ">&#32;<")

  @html_block_tags ~w(p h1 h2 h3 h4 h5 h6 blockquote ul ol pre hr table div section article
                     header footer aside main figure figcaption details summary address dl dt dd)

  @html_marks %{
    "strong" => "bold",
    "b" => "bold",
    "em" => "italic",
    "i" => "italic",
    "u" => "underline",
    "s" => "strike",
    "del" => "strike",
    "strike" => "strike",
    "code" => "code"
  }

  # Top-level nodes → TipTap block nodes. Loose inline content between block
  # elements (a bare text node, a `<strong>` at the top) is gathered into a
  # paragraph, as TipTap itself would on paste.
  defp html_blocks(nodes) do
    {blocks, pending} =
      Enum.reduce(nodes, {[], []}, fn node, {blocks, pending} ->
        if block_node?(node) do
          {blocks ++ flush_inline(pending) ++ html_block(node), []}
        else
          {blocks, pending ++ [node]}
        end
      end)

    blocks ++ flush_inline(pending)
  end

  defp block_node?({tag, _attrs, _children}), do: tag in @html_block_tags
  defp block_node?(_text_or_comment), do: false

  defp flush_inline([]), do: []

  defp flush_inline(nodes) do
    case html_inline(nodes, []) do
      [] -> []
      inline -> [%{"type" => "paragraph", "content" => inline}]
    end
  end

  defp html_block({"p", _attrs, children}), do: [paragraph(children)]

  defp html_block({"h" <> level, _attrs, children}) when level in ~w(1 2 3 4 5 6) do
    [
      %{
        "type" => "heading",
        "attrs" => %{"level" => String.to_integer(level)},
        "content" => html_inline(children, [])
      }
    ]
  end

  defp html_block({"blockquote", _attrs, children}),
    do: [%{"type" => "blockquote", "content" => paragraphs_from(children)}]

  defp html_block({tag, _attrs, children}) when tag in ["ul", "ol"] do
    type = if tag == "ol", do: "orderedList", else: "bulletList"

    items =
      children
      |> Enum.filter(&match?({"li", _, _}, &1))
      |> Enum.map(fn {"li", _attrs, li_children} -> list_item(li_children) end)

    [%{"type" => type, "content" => items}]
  end

  defp html_block({"pre", _attrs, children}) do
    # `<pre><code class="language-x">…</code></pre>` is TipTap's code block;
    # the text is taken verbatim, marks and all inner tags flattened.
    {inner, language} =
      case children do
        [{"code", attrs, inner}] -> {inner, code_language(attrs)}
        other -> {other, nil}
      end

    node = %{
      "type" => "codeBlock",
      "content" => [%{"type" => "text", "text" => Floki.text(inner)}]
    }

    [if(language, do: Map.put(node, "attrs", %{"language" => language}), else: node)]
  end

  defp html_block({"hr", _attrs, _children}), do: [%{"type" => "horizontalRule"}]

  defp html_block({"table", _attrs, children}) do
    rows =
      children
      |> Enum.flat_map(fn
        {section, _attrs, rows} when section in ["thead", "tbody", "tfoot"] -> rows
        row -> [row]
      end)
      |> Enum.filter(&match?({"tr", _, _}, &1))
      |> Enum.map(fn {"tr", _attrs, cells} -> table_row(cells) end)

    [%{"type" => "table", "content" => rows}]
  end

  # Any other block-level container: its own block children become blocks; its
  # loose inline content becomes a paragraph. `<figure>`/`<div>` wrappers around
  # prose fall out this way rather than being dropped.
  defp html_block({_tag, _attrs, children}), do: html_blocks(children)

  defp paragraph(children), do: %{"type" => "paragraph", "content" => html_inline(children, [])}

  # A container whose children TipTap requires to be paragraphs (blockquote,
  # list item): block children pass through, loose inline is wrapped.
  defp paragraphs_from(children) do
    case html_blocks(children) do
      [] -> [%{"type" => "paragraph", "content" => []}]
      blocks -> blocks
    end
  end

  defp list_item(children) do
    {nested, rest} = Enum.split_with(children, &match?({tag, _, _} when tag in ["ul", "ol"], &1))

    %{
      "type" => "listItem",
      "content" => paragraphs_from(rest) ++ Enum.flat_map(nested, &html_block/1)
    }
  end

  defp table_row(cells) do
    content =
      cells
      |> Enum.filter(&match?({tag, _, _} when tag in ["td", "th"], &1))
      |> Enum.map(fn {tag, attrs, children} ->
        %{
          "type" => if(tag == "th", do: "tableHeader", else: "tableCell"),
          "attrs" => cell_attrs(attrs),
          "content" => paragraphs_from(children)
        }
      end)

    %{"type" => "tableRow", "content" => content}
  end

  defp cell_attrs(attrs) do
    Enum.reduce(["colspan", "rowspan"], %{}, fn key, acc ->
      case span_attr(attrs, key) do
        n when is_integer(n) -> Map.put(acc, key, n)
        nil -> acc
      end
    end)
  end

  # `colspan`/`rowspan` as an integer greater than one, else nil.
  defp span_attr(attrs, key) do
    with {_, value} <- List.keyfind(attrs, key, 0),
         {n, _rest} when n > 1 <- Integer.parse(value) do
      n
    else
      _ -> nil
    end
  end

  defp code_language(attrs) do
    case List.keyfind(attrs, "class", 0) do
      {_, class} ->
        class
        |> String.split()
        |> Enum.find_value(fn
          "language-" <> lang -> lang
          _ -> nil
        end)

      nil ->
        nil
    end
  end

  # Inline children → TipTap inline nodes (`text` with `marks`, `hardBreak`).
  # `marks` accumulate down the tree so `<strong><em>x</em></strong>` is one
  # text node with both.
  defp html_inline(nodes, marks) do
    Enum.flat_map(nodes, fn
      text when is_binary(text) ->
        if text == "", do: [], else: [text_node(text, marks)]

      {"br", _attrs, _children} ->
        [%{"type" => "hardBreak"}]

      {"a", attrs, children} ->
        case List.keyfind(attrs, "href", 0) do
          {_, href} when is_binary(href) and href != "" ->
            html_inline(children, marks ++ [%{"type" => "link", "attrs" => %{"href" => href}}])

          _ ->
            html_inline(children, marks)
        end

      {tag, _attrs, children} when is_map_key(@html_marks, tag) ->
        html_inline(children, marks ++ [%{"type" => Map.fetch!(@html_marks, tag)}])

      # A block element nested where only inline is expected (a `<p>` inside a
      # `<li>` handled by `paragraphs_from/1` never reaches here; a stray one
      # elsewhere contributes its text).
      {_tag, _attrs, children} ->
        html_inline(children, marks)

      # Comments, doctype, PI: nothing.
      _other ->
        []
    end)
  end

  defp text_node(text, []), do: %{"type" => "text", "text" => text}
  defp text_node(text, marks), do: %{"type" => "text", "text" => text, "marks" => marks}

  # One TipTap node can emit several PT blocks (each list item is its own PT
  # block), so nodes return {blocks, next_key}.
  defp blocks_from_node(%{"type" => "blockquote"} = node, key) do
    # Blockquotes wrap paragraphs in TipTap, and a PT block is one run of
    # spans: flatten their inline content with a line break between
    # paragraphs, the way a table cell does. Concatenating them ran the last
    # word of one paragraph into the first of the next — "onetwo" — which the
    # #1537 backfill corpus caught converting stored `legacy_html`.
    {children, defs} = node |> cell_inline() |> spans_and_defs()
    {[pt_block("blockquote", key, children, defs)], key + 1}
  end

  defp blocks_from_node(%{"type" => list} = node, key) when list in ["bulletList", "orderedList"],
    do: list_items(node, list_kind(list), 1, key)

  defp blocks_from_node(%{"type" => "codeBlock"} = node, key) do
    {children, defs} = spans_and_defs(node["content"] || [])
    block = "code" |> pt_block(key, children, defs) |> put_language(node)
    {[block], key + 1}
  end

  defp blocks_from_node(%{"type" => "horizontalRule"}, key),
    do: {[%{"_type" => "hr", "_key" => "b#{key}"}], key + 1}

  # Tables (#475): one PT item per table — rows of cells, each cell carrying
  # its own spans + markDefs (and `header`/`colspan`/`rowspan` where they
  # differ from the default). Not a PT text block: no `style`, no top-level
  # `children`.
  defp blocks_from_node(%{"type" => "table"} = node, key) do
    rows =
      node["content"]
      |> node_children()
      |> Enum.filter(&(&1["type"] == "tableRow"))
      |> Enum.map(&table_row_from/1)

    {[%{"_type" => "table", "_key" => "b#{key}", "rows" => rows}], key + 1}
  end

  defp blocks_from_node(%{"type" => type} = node, key) do
    {children, defs} = spans_and_defs(node["content"] || [])
    {[pt_block(style_for(type, node), key, children, defs)], key + 1}
  end

  defp blocks_from_node(_other, key), do: {[pt_block("normal", key, [], [])], key + 1}

  defp list_kind("orderedList"), do: "number"
  defp list_kind(_), do: "bullet"

  # TipTap: bulletList > listItem[] > (paragraph + optional nested list).
  # PT: one block per item with `listItem` + `level`; nesting via level.
  defp list_items(%{"content" => items}, kind, level, key) do
    Enum.reduce(node_children(items), {[], key}, fn item, {acc, key} ->
      # Several paragraphs in one item keep a line break between them, as in
      # a blockquote.
      inline =
        item["content"]
        |> node_children()
        |> Enum.filter(&(&1["type"] == "paragraph"))
        |> Enum.map(&(&1["content"] || []))
        |> Enum.reject(&(&1 == []))
        |> Enum.intersperse([%{"type" => "hardBreak"}])
        |> List.flatten()

      {children, defs} = spans_and_defs(inline)

      item_block =
        "normal"
        |> pt_block(key, children, defs)
        |> Map.merge(%{"listItem" => kind, "level" => level})

      {nested, key} =
        item["content"]
        |> node_children()
        |> Enum.filter(&(&1["type"] in ["bulletList", "orderedList"]))
        |> Enum.reduce({[], key + 1}, fn sub, {sub_acc, key} ->
          {emitted, key} = list_items(sub, list_kind(sub["type"]), level + 1, key)
          {sub_acc ++ emitted, key}
        end)

      {acc ++ [item_block | nested], key}
    end)
  end

  defp list_items(_node, _kind, _level, key), do: {[], key}

  defp table_row_from(row) do
    cells =
      row["content"]
      |> node_children()
      |> Enum.filter(&(&1["type"] in ["tableCell", "tableHeader"]))
      |> Enum.map(&table_cell_from/1)

    %{"cells" => cells}
  end

  # A container's child nodes, keeping only maps. The editor's JSON arrives
  # through a client-controlled hidden input, so an entry under a list, list
  # item, table or row may be a string or a number, and `entry["type"]` on
  # one raises (#3390).
  defp node_children(content), do: content |> List.wrap() |> Enum.filter(&is_map/1)

  # Cell content is block-level in TipTap (`block+`); PT cells store flat
  # spans. Paragraphs contribute their inline content directly and every other
  # block a cell can legally hold (list, heading, code block, blockquote,
  # pasted nested table) is flattened to its text, line by line — nothing an
  # editor or API client puts in a cell is silently discarded.
  defp table_cell_from(cell) do
    inline =
      cell["content"]
      |> List.wrap()
      |> Enum.map(&cell_inline/1)
      |> Enum.reject(&(&1 == []))
      |> Enum.intersperse([%{"type" => "hardBreak"}])
      |> List.flatten()

    {children, defs} = spans_and_defs(inline)

    %{"header" => cell["type"] == "tableHeader", "children" => children, "markDefs" => defs}
    |> put_cell_span(cell, "colspan")
    |> put_cell_span(cell, "rowspan")
  end

  # Nodes whose children are already inline hand them over as-is; container
  # nodes recurse with a line break between each child block.
  defp cell_inline(%{"type" => leaf} = node) when leaf in ["paragraph", "heading", "codeBlock"],
    do: node["content"] || []

  defp cell_inline(%{"type" => inline} = node) when inline in ["text", "hardBreak"], do: [node]

  defp cell_inline(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(&cell_inline/1)
    |> Enum.reject(&(&1 == []))
    |> Enum.intersperse([%{"type" => "hardBreak"}])
    |> List.flatten()
  end

  defp cell_inline(_other), do: []

  # Only store col/rowspan when they differ from the default 1.
  defp put_cell_span(pt_cell, %{"attrs" => attrs}, key) when is_map(attrs) do
    case attrs[key] do
      n when is_integer(n) and n > 1 -> Map.put(pt_cell, key, n)
      _ -> pt_cell
    end
  end

  defp put_cell_span(pt_cell, _cell, _key), do: pt_cell

  # TipTap's codeBlock carries its language tag as a node attr (#503); keep it
  # on the PT block (normalized) so it round-trips to `:json` and fire-time
  # highlighting. Absent/implausible tags are dropped, not stored.
  defp put_language(block, %{"attrs" => %{"language" => language}}) do
    case KilnCMS.Highlight.normalize(language) do
      nil -> block
      tag -> Map.put(block, "language", tag)
    end
  end

  defp put_language(block, _node), do: block

  defp pt_block(style, idx, children, defs) do
    %{
      "_type" => "block",
      "_key" => "b#{idx}",
      "style" => style,
      "children" => children,
      "markDefs" => defs
    }
  end

  defp style_for("heading", %{"attrs" => %{"level" => level}}) when level in 1..6,
    do: "h#{level}"

  defp style_for("heading", _), do: "h2"
  defp style_for(_other, _node), do: "normal"

  # A node's `content` is client-controlled JSON as well (#2768).
  defp spans_and_defs(content) when not is_list(content), do: {[], []}

  defp spans_and_defs(content) do
    {spans, defs, _next} =
      Enum.reduce(content, {[], [], 0}, fn node, {spans, defs, key_idx} ->
        {span, new_defs, key_idx} = span_from(node, key_idx)
        {[span | spans], defs ++ new_defs, key_idx}
      end)

    {Enum.reverse(spans), defs}
  end

  defp span_from(%{"type" => "text"} = node, key_idx) do
    # The editor's JSON arrives through a client-controlled hidden input, so
    # `marks` may be anything (#2768).
    marks = if is_list(node["marks"]), do: node["marks"], else: []

    {marks, defs, key_idx} =
      marks
      |> Enum.reduce({[], [], key_idx}, fn
        %{"type" => "link", "attrs" => %{"href" => href}}, {marks, defs, idx} ->
          key = "lk#{idx}"
          {[key | marks], [%{"_key" => key, "_type" => "link", "href" => href} | defs], idx + 1}

        %{"type" => type}, {marks, defs, idx} ->
          {[map_mark(type) | marks], defs, idx}

        _other, acc ->
          acc
      end)

    span = %{"_type" => "span", "text" => node["text"] || "", "marks" => Enum.reverse(marks)}
    {span, Enum.reverse(defs), key_idx}
  end

  defp span_from(%{"type" => "hardBreak"}, key_idx),
    do: {%{"_type" => "span", "text" => "\n", "marks" => []}, [], key_idx}

  defp span_from(_other, key_idx),
    do: {%{"_type" => "span", "text" => "", "marks" => []}, [], key_idx}

  defp map_mark("bold"), do: "strong"
  defp map_mark("italic"), do: "em"
  defp map_mark("code"), do: "code"
  defp map_mark("strike"), do: "strike"
  defp map_mark("underline"), do: "underline"
  defp map_mark(other), do: other

  # ── Sanitization (cast-time, defense-in-depth) ────────────────────────────

  @doc """
  Strip link `markDefs` whose `href` fails the URL allowlist, so malicious
  schemes (`javascript:`, `data:`, …) are never persisted in a `body`. The web
  renderer already drops them at output time; this keeps stored prose clean for
  any other consumer (typed renderers, exports).
  """
  @spec sanitize_body([pt_block()] | term()) :: [pt_block()] | term()
  def sanitize_body(blocks) when is_list(blocks), do: Enum.map(blocks, &sanitize_block/1)
  def sanitize_body(other), do: other

  # Table items (#475) are canonicalized whole at cast time so malformed API
  # input can neither crash the cast nor persist as poison that breaks every
  # later render: rows/cells must be maps (anything else is dropped), markDefs
  # are scrubbed at both the item and cell level, and col/rowspan must be
  # positive integers — numeric strings are coerced (DOM getAttribute hands
  # clients strings), anything else is dropped so `:web` and `:json` can never
  # disagree about the same stored cell.
  defp sanitize_block(%{"_type" => "table"} = block) do
    rows =
      block["rows"]
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn row ->
        cells =
          row["cells"]
          |> List.wrap()
          |> Enum.filter(&is_map/1)
          |> Enum.map(&sanitize_cell/1)

        Map.put(row, "cells", cells)
      end)

    block |> Map.put("rows", rows) |> sanitize_mark_defs()
  end

  # Code-block language tags (#503) must be plausible whatever wrote them —
  # the editor normalizes at capture, but the write API can post arbitrary PT.
  defp sanitize_block(%{"language" => language} = block) do
    block =
      case KilnCMS.Highlight.normalize(language) do
        nil -> Map.delete(block, "language")
        tag -> Map.put(block, "language", tag)
      end

    sanitize_mark_defs(block)
  end

  defp sanitize_block(block), do: sanitize_mark_defs(block)

  defp sanitize_cell(cell) do
    cell
    |> sanitize_mark_defs()
    |> sanitize_cell_span("colspan")
    |> sanitize_cell_span("rowspan")
  end

  defp sanitize_cell_span(cell, key) do
    case cell[key] do
      n when is_integer(n) and n > 1 ->
        cell

      n when is_binary(n) ->
        case Integer.parse(n) do
          {int, ""} when int > 1 -> Map.put(cell, key, int)
          _ -> Map.delete(cell, key)
        end

      _absent_or_invalid ->
        Map.delete(cell, key)
    end
  end

  defp sanitize_mark_defs(%{"markDefs" => defs} = item) when is_list(defs),
    do: Map.put(item, "markDefs", Enum.map(defs, &sanitize_def/1))

  defp sanitize_mark_defs(item), do: item

  defp sanitize_def(%{"_type" => "link", "href" => href} = def),
    do: Map.put(def, "href", KilnCMS.HTMLSanitizer.safe_href(href) || "")

  defp sanitize_def(def), do: def

  # ── Shape repair (read side) ───────────────────────────────────────────────

  @doc """
  Repair a stored body's shape for reading — see
  `KilnCMS.Blocks.PortableText.Shape`. Every renderer here calls it first.
  Total and idempotent; a valid body comes back unchanged.
  """
  @spec repair_body(term()) :: term()
  defdelegate repair_body(blocks), to: KilnCMS.Blocks.PortableText.Shape

  # ── Portable Text → HTML (web surface) ────────────────────────────────────

  @doc "Render PT blocks to an HTML string."
  @spec to_html([pt_block()] | nil) :: String.t()
  def to_html(blocks) when is_list(blocks) do
    blocks
    |> repair_body()
    |> chunk_list_runs()
    |> Enum.map_join(fn
      [%{"listItem" => _} | _] = items -> list_to_html(items, 1)
      other -> Enum.map_join(other, &block_to_html/1)
    end)
  end

  def to_html(_), do: ""

  # Group consecutive list items into runs: first chunk on the list/non-list
  # boundary, then split each list chunk where a LEVEL-1 item changes kind (a
  # bullet list followed by a numbered list stays two lists). Deeper items
  # always follow their preceding level-1 item, whatever their kind.
  defp chunk_list_runs(blocks) do
    blocks
    |> Enum.chunk_by(&match?(%{"listItem" => _}, &1))
    |> Enum.flat_map(fn
      [%{"listItem" => _} | _] = items -> split_kind_runs(items)
      other -> [other]
    end)
  end

  defp split_kind_runs(items) do
    {runs, _kind} =
      Enum.reduce(items, {[], nil}, fn item, {runs, kind} ->
        level1? = (item["level"] || 1) == 1

        cond do
          runs == [] -> {[[item]], item["listItem"]}
          not level1? -> {prepend_to_head_run(runs, item), kind}
          item["listItem"] == kind -> {prepend_to_head_run(runs, item), kind}
          true -> {[[item] | runs], item["listItem"]}
        end
      end)

    runs |> Enum.map(&Enum.reverse/1) |> Enum.reverse()
  end

  defp prepend_to_head_run([run | rest], item), do: [[item | run] | rest]

  defp list_to_html([], _level), do: ""

  defp list_to_html([first | _] = items, level) do
    kind = first["listItem"]
    tag = if kind == "number", do: "ol", else: "ul"

    inner =
      items
      |> chunk_items(level)
      |> Enum.map_join(fn {item, nested} ->
        defs = item["markDefs"] || []
        text = Enum.map_join(item["children"] || [], &line_span_to_html(&1, defs))
        "<li>#{text}#{list_to_html(nested, level + 1)}</li>"
      end)

    "<#{tag}>#{inner}</#{tag}>"
  end

  # Pair each level-N item with the deeper items that follow it (its sublist).
  defp chunk_items(items, level) do
    items
    |> Enum.chunk_while(nil, &chunk_item_step(&1, &2, level), &chunk_item_after/1)
  end

  # First item (whatever its level) opens a pair; a later item at or above the
  # chunk level closes the current pair and opens the next; deeper items join
  # the current pair's sublist.
  defp chunk_item_step(item, nil, _level), do: {:cont, {item, []}}

  defp chunk_item_step(item, {head, nested}, level) do
    if (item["level"] || 1) <= level do
      {:cont, {head, Enum.reverse(nested)}, {item, []}}
    else
      {:cont, {head, [item | nested]}}
    end
  end

  defp chunk_item_after(nil), do: {:cont, nil}
  defp chunk_item_after({head, nested}), do: {:cont, {head, Enum.reverse(nested)}, nil}

  defp block_to_html(%{"_type" => "hr"}), do: "<hr/>"

  # Tables (#475): a leading all-header row becomes <thead> with `scope="col"`;
  # header cells in later rows are row headers (`scope="row"`). The scroll
  # wrapper keeps narrow screens usable without `display: block` on the table
  # itself, which would strip its implicit ARIA table semantics.
  defp block_to_html(%{"_type" => "table"} = block) do
    {head, body} =
      case table_rows(block) do
        [first | rest] = rows ->
          if header_row?(first), do: {[first], rest}, else: {[], rows}

        [] ->
          {[], []}
      end

    head_html = if head == [], do: "", else: "<thead>#{table_rows_to_html(head, true)}</thead>"

    ~s(<div class="kiln-table-wrap"><table>#{head_html}<tbody>#{table_rows_to_html(body, false)}</tbody></table></div>)
  end

  # Code blocks (#503): a known language renders through Makeup at fire time;
  # a tagged-but-unknown language keeps today's escaped plain <pre> but carries
  # the `language-…` class so client-side highlighters (and the editor's HTML
  # hydration) still see the tag. Untagged blocks render exactly as before.
  # Makeup can only tokenize plain text, so spans carrying marks or link
  # annotations (API-authored PT) keep the span renderer instead of having
  # their formatting silently dropped.
  defp block_to_html(%{"style" => "code"} = block), do: code_block_to_html(block)

  defp block_to_html(%{} = block) do
    defs = block["markDefs"] || []
    inner = Enum.map_join(block["children"] || [], &line_span_to_html(&1, defs))
    wrap(block["style"] || "normal", inner)
  end

  # Second layer behind `repair_body/1` (#2768): nothing that is not a map
  # renders.
  defp block_to_html(_other), do: ""

  defp code_block_to_html(block) do
    language = KilnCMS.Highlight.normalize(block["language"])
    children = block["children"] |> List.wrap() |> Enum.filter(&is_map/1)
    plain? = Enum.all?(children, &((&1["marks"] || []) == []))
    code = Enum.map_join(children, &span_text/1)

    case plain? && language && KilnCMS.Highlight.highlight(code, language) do
      {:ok, html} -> html
      _unknown -> plain_code_html(block, language, plain?, code)
    end
  end

  defp plain_code_html(_block, language, true = _plain?, code),
    do: "<pre><code#{language_class(language)}>#{esc(code)}</code></pre>"

  defp plain_code_html(block, language, false = _plain?, _code) do
    defs = block["markDefs"] || []
    inner = block["children"] |> List.wrap() |> Enum.map_join(&span_to_html(&1, defs))
    "<pre><code#{language_class(language)}>#{inner}</code></pre>"
  end

  # `language` is nil or already normalized (safe charset), never raw input.
  defp language_class(nil), do: ""
  defp language_class(language), do: ~s( class="language-#{language}")

  defp header_row?(%{"cells" => [_ | _] = cells}), do: Enum.all?(cells, & &1["header"])
  defp header_row?(_row), do: false

  # Rows/cells are map-filtered here as well as at cast time so table items
  # stored before the sanitize hardening can't crash rendering or search.
  defp table_rows(block), do: block["rows"] |> List.wrap() |> Enum.filter(&is_map/1)

  defp table_cells(row), do: row["cells"] |> List.wrap() |> Enum.filter(&is_map/1)

  defp table_rows_to_html(rows, head_row?) do
    Enum.map_join(rows, fn row ->
      "<tr>#{Enum.map_join(table_cells(row), &cell_to_html(&1, head_row?))}</tr>"
    end)
  end

  defp cell_to_html(cell, head_row?) do
    defs = cell["markDefs"] || []
    inner = Enum.map_join(cell["children"] || [], &line_span_to_html(&1, defs))
    spans = span_attrs(cell)

    if cell["header"] do
      scope = if head_row?, do: "col", else: "row"
      ~s(<th scope="#{scope}"#{spans}>#{inner}</th>)
    else
      "<td#{spans}>#{inner}</td>"
    end
  end

  # A line-break span (the editor's hardBreak) renders as <br/> so the break
  # survives HTML whitespace collapsing and round-trips through the editor as a
  # hardBreak, instead of silently merging the lines into one. Table cells did
  # this first (#475); paragraphs, headings, quotes and list items rendered a
  # bare newline, which every browser shows as a space — found running the
  # #1537 backfill corpus, where it was the one thing a `<br>` in stored
  # `legacy_html` could not survive. Code blocks keep their own renderer, where
  # a newline is a newline.
  defp line_span_to_html(%{"text" => "\n"} = span, _defs) do
    if (span["marks"] || []) == [], do: "<br/>", else: "\n"
  end

  defp line_span_to_html(span, defs), do: span_to_html(span, defs)

  defp span_attrs(cell) do
    for key <- ["colspan", "rowspan"], n = cell[key], is_integer(n) and n > 1, into: "" do
      ~s( #{key}="#{n}")
    end
  end

  defp wrap("blockquote", inner), do: "<blockquote>#{inner}</blockquote>"

  defp wrap("h" <> level, inner) when level in ["1", "2", "3", "4", "5", "6"],
    do: "<h#{level}>#{inner}</h#{level}>"

  defp wrap(_normal, inner), do: "<p>#{inner}</p>"

  defp span_to_html(%{} = span, defs) do
    text = esc(span_text(span))
    Enum.reduce(span["marks"] || [], text, &apply_mark(&1, &2, defs))
  end

  defp span_to_html(_other, _defs), do: ""

  defp apply_mark("strong", acc, _defs), do: "<strong>#{acc}</strong>"
  defp apply_mark("em", acc, _defs), do: "<em>#{acc}</em>"
  defp apply_mark("code", acc, _defs), do: "<code>#{acc}</code>"
  defp apply_mark("strike", acc, _defs), do: "<s>#{acc}</s>"
  defp apply_mark("underline", acc, _defs), do: "<u>#{acc}</u>"

  defp apply_mark(key, acc, defs) do
    case Enum.find(defs, &(is_map(&1) and &1["_key"] == key)) do
      %{"_type" => "link", "href" => href} ->
        # Allowlist the URL scheme so fired `:web` HTML (consumed via innerHTML by
        # headless clients) cannot carry `javascript:`/`data:` links. A rejected
        # href degrades to the plain text rather than a live anchor.
        case KilnCMS.HTMLSanitizer.safe_href(href) do
          nil -> acc
          safe -> ~s(<a href="#{esc(safe)}">#{acc}</a>)
        end

      _ ->
        acc
    end
  end

  @doc "Render PT blocks as Markdown — see `KilnCMS.Blocks.PortableText.Markdown`."
  @spec to_markdown([pt_block()] | nil) :: String.t()
  defdelegate to_markdown(blocks), to: KilnCMS.Blocks.PortableText.Markdown

  # ── Portable Text → plain text (search / embeddings) ──────────────────────

  @doc "Flatten PT blocks to plain text."
  @spec to_plain_text([pt_block()] | nil) :: String.t()
  def to_plain_text(blocks) when is_list(blocks) do
    blocks
    |> repair_body()
    |> Enum.map(&block_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  def to_plain_text(_), do: ""

  # Table text: cells joined by spaces, rows by newlines (#475).
  defp block_text(%{"_type" => "table"} = block) do
    block
    |> table_rows()
    |> Enum.map_join("\n", fn row ->
      row
      |> table_cells()
      |> Enum.map_join(" ", fn cell ->
        cell["children"] |> List.wrap() |> Enum.map_join(&span_text/1)
      end)
    end)
    |> String.trim()
  end

  defp block_text(%{} = block) do
    block["children"]
    |> List.wrap()
    |> Enum.map_join(&span_text/1)
    |> String.trim()
  end

  # Second layer behind `repair_body/1` (#2768).
  defp block_text(_other), do: ""

  # A span's text — or an inline object's, which `repair_body/1` leaves as it
  # is — as a string; a map or list reads as nothing.
  defp span_text(%{"text" => text}) when is_binary(text), do: text

  defp span_text(%{"text" => text}) when is_number(text) or is_boolean(text),
    do: to_string(text)

  defp span_text(_span), do: ""

  defp esc(value) do
    value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end

  # ── faithful conversion of stored HTML ─────────────────────────────────────

  @doc """
  `from_html/1`, but only when a reader could not tell the difference —
  `{:ok, body}`, or `{:error, reason}` naming what would change (#1537).

  `from_html/1` is lossy by design (see its doc), which is fine for a
  translator's working copy and wrong for rewriting stored prose. Faithful
  means:

    * the same words, in the same order, with a break wherever there was one
      (whitespace runs aside: a separator stands in for every element boundary,
      so two paragraphs run together are caught, while a paragraph break inside
      a list item or quote may come out as a line break, which is how Portable
      Text holds one); and
    * the same text under every element that carries meaning — each mark, each
      link (by href), each heading level, list, list item, quote, code block (by
      language), table cell (by span) — and the same number of rules and images.

  Wrappers are not compared: a `<div>` becomes a `<p>`, a quote's inner `<p>`
  becomes the quote itself, and `<b>x <i>y</i></b>` splits into separately
  marked runs, which changes markup, not what is read.

  Compared against the **sanitized** HTML (`KilnCMS.HTMLSanitizer.sanitize_rich_text/1`)
  — what every reader of a `legacy_html` block has been shown — so markup the
  sanitizer already strips is not "lost" by converting. The body returned is
  sanitized too.
  """
  @spec from_html_faithful(binary()) :: {:ok, [pt_block()]} | {:error, String.t()}
  def from_html_faithful(html) when is_binary(html) do
    sanitized = KilnCMS.HTMLSanitizer.sanitize_rich_text(html)
    body = sanitized |> from_html() |> sanitize_body()

    with {:ok, before} <- Floki.parse_fragment(sanitized),
         {:ok, after_} <- Floki.parse_fragment(to_html(body)) do
      {before_features, after_features} = {features(before), features(after_)}

      cond do
        words(before) != words(after_) ->
          {:error, "text would change"}

        before_features != after_features ->
          {:error, "markup would change: " <> feature_diff(before_features, after_features)}

        true ->
          {:ok, body}
      end
    else
      _ -> {:error, "unparseable HTML"}
    end
  end

  defp words(nodes) do
    nodes |> Floki.text(sep: " ") |> String.replace(~r/\s+/u, " ") |> String.trim()
  end

  @feature_aliases %{"b" => "strong", "i" => "em", "del" => "s", "strike" => "s"}
  @structural ~w(p br div span section article header footer aside main table tbody thead tfoot tr)
  @void ~w(hr img)

  # feature → the text under it, concatenated in document order (whitespace
  # dropped), or for a void element, how many there are.
  defp features(nodes) do
    nodes
    |> Floki.find("*")
    |> Enum.map(fn {tag, attrs, _children} = node ->
      tag = Map.get(@feature_aliases, tag, tag)
      {feature(tag, attrs), if(tag in @void, do: 1, else: squeeze(Floki.text([node])))}
    end)
    |> Enum.reject(fn {feature, _value} -> feature in @structural end)
    |> Enum.reduce(%{}, fn
      {feature, count}, acc when is_integer(count) ->
        Map.update(acc, feature, count, &(&1 + count))

      {feature, text}, acc ->
        Map.update(acc, feature, text, &(&1 <> text))
    end)
  end

  defp squeeze(text), do: String.replace(text, ~r/\s+/u, "")

  # The attributes the sanitizer lets through that change what a reader sees:
  # where a link goes, how far a cell spans, what language a code block is.
  defp feature("a", attrs), do: {"a", html_attr(attrs, "href")}
  defp feature("code", attrs), do: {"code", html_attr(attrs, "class")}

  defp feature(cell, attrs) when cell in ["td", "th"],
    do: {cell, html_attr(attrs, "colspan") || "1", html_attr(attrs, "rowspan") || "1"}

  defp feature(tag, _attrs), do: tag

  defp html_attr(attrs, name) do
    Enum.find_value(attrs, fn
      {^name, value} -> value
      _ -> nil
    end)
  end

  defp feature_diff(before, after_) do
    (Map.keys(before) ++ Map.keys(after_))
    |> Enum.uniq()
    |> Enum.reject(&(Map.get(before, &1) == Map.get(after_, &1)))
    |> Enum.map_join(", ", &feature_name/1)
  end

  defp feature_name({"a", href}), do: "<a href=#{inspect(href)}>"
  defp feature_name({"code", class}), do: "<code class=#{inspect(class)}>"

  defp feature_name({cell, colspan, rowspan}),
    do: "<#{cell} colspan=#{colspan} rowspan=#{rowspan}>"

  defp feature_name(tag), do: "<#{tag}>"
end
