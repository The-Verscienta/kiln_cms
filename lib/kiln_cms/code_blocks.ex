defmodule KilnCMS.CodeBlocks do
  @moduledoc """
  Makes the code blocks in rendered rich text reachable from the keyboard
  (#2164).

  A content `<pre>` scrolls sideways when a line is wider than the column
  (`.kiln-block pre { overflow-x: auto }`), and a scroll container that holds
  no focusable element cannot be scrolled without a mouse or touch. Every
  content `<pre>` therefore gets `tabindex="0"`, so Tab reaches it and the
  arrow keys scroll it, and an accessible name, so a screen reader announces
  what took focus. Whether a block overflows depends on the reader's viewport,
  which the server cannot know, so all of them are made focusable rather than
  only the long ones.

  ## The markup

      <pre tabindex="0" role="group" aria-label="Code sample">
      <pre class="highlight" tabindex="0" role="group" aria-label="Code sample">

  `role="group"` because ARIA prohibits `aria-label` on an element with the
  generic role a bare `pre` has. Not `region`: that is a landmark, and a page
  of code samples would bury its real landmarks under a dozen same-named ones.
  The label is translated and carries no language name — the highlighted code
  says that already.

  ## Where it runs

  Once, at the end of `KilnCMS.Blocks.RichText.render(block, :web)`, over
  both of its branches (Portable Text and sanitized `legacy_html`). Those are
  the only two shapes of `<pre>` that leave it, which is all `focusable/2`
  matches. That one renderer feeds public delivery, every editor preview,
  fragments and columns children, and the fired `:web` artifacts (and through
  them feeds, newsletters and the static export).

  Not in `KilnCMS.Blocks.PortableText.to_html/1`: its output also seeds the
  editors and is compared for equality on the way back in, so presentation
  attributes added there would leak into stored prose. Not in the rich-text
  scrubber (`KilnCMS.HTMLSanitizer.RichText`) either: that still strips every
  attribute an author puts on a `<pre>` except `class="highlight"`, so these
  attributes are always the renderer's, never the author's.

  The `:json` artifact is data and carries the stored prose unchanged; a
  consumer rendering from it adds its own.

  ## Plugin blocks

  A plugin-contributed block (D18) renders its own `:web` HTML, which never
  passes through the rich-text renderer. `KilnCMS.Blocks.render/2` runs
  `plugin_focusable/2` over that HTML instead (#2466), so a plugin's `<pre>`
  takes focus and a name the same way, in delivery, every preview, `columns`
  cells and the fired `:web` artifact. A plugin does nothing to opt in.

  Plugin HTML is not scrubbed, so its `<pre>` can carry any attributes; that
  pass therefore reads any `<pre …>` start tag and only adds what the tag
  lacks. A tag that already has a `tabindex` is the plugin's own decision
  and is left as it is.

  ## Locale

  The label is translated in the calling process's Gettext locale. Delivery
  and firing render in the content's locale (`with_content_locale/2`), not the
  request's: the published-payload cache builds in another process, and a
  fired artifact is rendered by a worker, neither of which has the reader's
  locale.
  """

  use Gettext, backend: KilnCMSWeb.Gettext

  # The two `<pre>` start tags the renderers emit: PT's plain block and
  # `KilnCMS.Highlight`'s, which the scrubber also lets through from
  # `legacy_html`. A tag that already carries `tabindex` matches neither, so a
  # second pass changes nothing.
  @pre ~r/<pre( class="highlight")?>/

  @doc """
  Adds `tabindex="0"`, `role="group"` and an `aria-label` to every bare
  `<pre>` and `<pre class="highlight">` in `html`.

  HTML with no `<pre` comes back unchanged. The label is HTML-escaped.

      iex> KilnCMS.CodeBlocks.focusable("<pre><code>x</code></pre>", "Code")
      ~s(<pre tabindex="0" role="group" aria-label="Code"><code>x</code></pre>)
  """
  @spec focusable(String.t(), String.t()) :: String.t()
  def focusable(html, label \\ gettext("Code sample"))

  def focusable(html, label) when is_binary(html) and is_binary(label) do
    if String.contains?(html, "<pre") do
      label = escape(label)

      Regex.replace(@pre, html, fn _tag, class ->
        ~s(<pre#{class} tabindex="0" role="group" aria-label="#{label}">)
      end)
    else
      html
    end
  end

  # Either a span whose text is not markup (a comment, or the content of a
  # `script`, `style`, `textarea` or `title` element), kept as it is so a
  # `"<pre>"` in a script's string stays valid JavaScript; or any `<pre>` start
  # tag, attributes and all. A quoted attribute value may hold a `>`, so the
  # attributes are read value by value rather than up to the first `>`.
  # `(?=[\s>/])` keeps `<prefix>` and `<pre-x>` out.
  @any_pre ~r{(<!--.*?-->|<(script|style|textarea|title)\b.*?</\2\s*>)|<pre(?=[\s>/])((?:[^>"']|"[^"]*"|'[^']*')*?)(\s*/?)>}is

  @doc """
  The pass for a plugin block's `:web` HTML (#2466): adds `tabindex="0"`,
  `role="group"` and an `aria-label` to every `<pre>` start tag, whatever
  other attributes it has. Text that is not markup (comments, and the
  content of `script`, `style`, `textarea` and `title`) is left alone.

  It only adds what is missing. A tag that already has a `tabindex` is left
  alone; one with its own `role` keeps it; one with an `aria-label` or
  `aria-labelledby` keeps its name. A second pass changes nothing. The label
  is HTML-escaped.

      iex> KilnCMS.CodeBlocks.plugin_focusable(~s(<pre class="x"><code>y</code></pre>), "Code")
      ~s(<pre class="x" tabindex="0" role="group" aria-label="Code"><code>y</code></pre>)
  """
  @spec plugin_focusable(String.t(), String.t()) :: String.t()
  def plugin_focusable(html, label \\ gettext("Code sample"))

  def plugin_focusable(html, label) when is_binary(html) and is_binary(label) do
    if Regex.match?(~r/<pre/i, html) do
      Regex.replace(@any_pre, html, fn
        match, kept, _element, _attrs, _close when kept != "" -> match
        tag, _kept, _element, attrs, close -> name_pre(tag, attrs, close, label)
      end)
    else
      html
    end
  end

  defp name_pre(tag, attrs, close, label) do
    names = attr_names(attrs)

    if "tabindex" in names do
      tag
    else
      added = [
        ~s( tabindex="0"),
        if("role" in names, do: [], else: ~s( role="group")),
        if("aria-label" in names or "aria-labelledby" in names,
          do: [],
          else: ~s( aria-label="#{escape(label)}")
        )
      ]

      # Keep the tag's own spelling of `pre` (`<PRE` stays `<PRE`).
      IO.iodata_to_binary([binary_part(tag, 0, 4), attrs, added, close, ">"])
    end
  end

  # The attribute names in a start tag's attribute text, lowercased. Every
  # `=value`, quoted or not, is dropped first, so neither `title="tabindex"`
  # nor `data-x=tabindex` names a `tabindex`.
  defp attr_names(attrs) do
    ~r/\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'>]*)/
    |> Regex.replace(attrs, " ")
    |> String.split(~r/[\s\/]+/, trim: true)
    |> Enum.map(&String.downcase/1)
  end

  @doc """
  Runs `fun` with the Gettext locale set to `locale` — a content record's
  locale — so the labels `focusable/2` writes are in the language of the
  content around them. A `nil` or unsupported locale falls back to the
  site's default (`KilnCMS.I18n.normalize/1`).
  """
  @spec with_content_locale(String.t() | nil, (-> result)) :: result when result: term()
  def with_content_locale(locale, fun) when is_function(fun, 0) do
    Gettext.with_locale(KilnCMSWeb.Gettext, KilnCMS.I18n.normalize(locale), fun)
  end

  defp escape(label), do: label |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
