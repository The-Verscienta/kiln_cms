defmodule KilnCMS.Ask.Answer do
  @moduledoc ~S"""
  The one path from a generator's output to the `answer` field of `/api/ask`.

  **The answer is plain text.** UTF-8, paragraphs separated by `"\n\n"`, no
  HTML, and no Markdown link, image, heading or fence syntax. Citations are
  `[n]` markers only, where `n` indexes the `sources` array the same response
  carries. A client renders it as text and builds any link from
  `sources[].url` itself.

  The model's output is untrusted model output. The prompt asks for plain
  prose (`KilnCMS.Ask.Prompt`); this module normalizes whatever comes back:

    1. **Canonicalise.** CR/LF to `\n`; control and format characters removed
       (`\n`, ZWNJ and ZWJ are kept: they are orthography in Persian, Arabic and
       the Indic scripts); then tags stripped, entities decoded and tags
       stripped again, until nothing changes (each round shortens the text;
       a hard cap of 32 rounds, after which any entity that would
       still decode is removed). `&amp;amp;lt;img&amp;amp;gt;` cannot decode
       into markup after the last strip.
    2. **Structure.** Heading and quote markers, fence lines (their contents
       stay) and *paired* emphasis or inline-code marks are removed. An
       unpaired `*`, `_` or backtick stays as a literal character. List
       markers stay.
    3. **Links.** `![alt](dest)` becomes `alt` and `[label](dest)` becomes
       `label`, or `[n]` when the label is a number. Any `](` left over is
       broken apart, and every `]:` loses its colon, so no reference
       definition can form.
    4. **Link-like text.** Only the link span is cut out; the text around it
       stays, which matters for scripts written without spaces. A span is:
         * a scheme followed by `/` or `\` (`https://x`, `https:/x`, `foo://x`),
           or one of a fixed list of schemes followed by anything
           (`mailto:`, `tel:`, `data:`, `javascript:` …), not preceded by a
           letter or digit. `::` is never a scheme, so
           `std::vector`, `Note:the oven`, `locale:en`, `ask.ex:113` and
           `12:30:00Z` are prose;
         * `//host` or `\\host`, and `www.` followed by a host;
         * an e-mail address or `@host` with a dotted domain, as GFM
           autolinks one;
         * an IPv4 address followed by `/` or `:port`;
         * a bare domain whose last label is a top-level domain a fuzzy
           linkifier recognises (every two-letter country code and the common
           generic ones), with its port and path.

       A span survives only when the same span appears in a retrieved
       source's title or excerpt (exact equality after the same
       canonicalisation, trailing punctuation ignored). `javascript:`,
       `vbscript:`, `data:` and `file:` spans are removed even then. A plain
       relative path such as `/blog/x` is not a link and is left alone.
    5. **`<`.** A `<` directly followed by anything but a space gets a space
       after it (one before a line break is removed), so no tag or autolink
       can start, even in a lax Markdown parser. `x < y` is unchanged;
       `x <= y` becomes `x < = y`.
    6. **Whitespace and length.** Runs collapsed, at most one blank line in a
       row, trimmed, then cut to `KilnCMS.Ask.max_output_chars/0`.

  A final check runs the link, markup, control-character and length
  invariants on the finished string. If one fails, the pipeline runs once more
  over its own output; if it still fails, the answer is dropped
  (`{:error, :empty}`), which `KilnCMS.Ask` reports as `generation: :failed`.

  Grounded spans are swapped for placeholders while step 2 runs, so a path
  such as `/_next/_static` keeps its underscores.

  ## Limits

    * Tag stripping is `KilnCMS.PlainText.strip_tags/1`: `a<b and c>d` reads
      `<b and c>` as a tag and drops it.
    * Emphasis is removed by pairs, so `__init__` comes out as `init`.
    * A bare file name whose extension is a country code (`README.md`,
      `setup.py`) is a domain to a fuzzy linkifier, and is removed unless a
      source has it.

  This deliberately differs from `KilnCMS.Assist.Suggestion`, which decodes
  once and keeps bare URLs: an assist suggestion goes to a signed-in editor
  who reviews it, and this answer goes to an anonymous caller and whatever
  front end renders it.

  Each call emits `[:kiln_cms, :ask, :answer_sanitized]` with byte counts and
  whether anything changed. Never the text itself.
  """

  require Logger

  alias KilnCMS.PlainText

  @max_rounds 32

  # Schemes that make a link without a following `/`.
  @schemes ~w(javascript vbscript data file mailto tel sms callto intent ftp ftps irc ircs
              news nntp xmpp sip sips skype magnet geo ws wss market itms facetime)

  # Top-level domains a fuzzy linkifier (linkify-it) turns a bare `name.tld`
  # into a link for: the two-letter country codes it lists, and the generic
  # ones in common use.
  @country_tlds "a[cdefgilmnoqrstuwxz]|b[abdefghijmnorstvwyz]|c[acdfghiklmnoruvwxyz]|" <>
                  "d[ejkmoz]|e[cegrstu]|f[ijkmor]|g[abdefghilmnpqrstuwy]|h[kmnrtu]|" <>
                  "i[delmnoqrst]|j[emop]|k[eghimnprwyz]|l[abcikrstuvy]|" <>
                  "m[acdeghklmnopqrstuvwxyz]|n[acefgilopruz]|om|p[aefghklmnrstwy]|qa|" <>
                  "r[eosuw]|s[abcdeghijklmnortuvxyz]|t[cdfghjklmnortvwz]|u[agksyz]|" <>
                  "v[aceginu]|w[fs]|y[et]|z[amw]"
  @generic_tlds ~w(com net org edu gov mil int info biz name pro aero coop museum asia mobi
                   jobs tel travel xxx web app dev xyz online site shop store tech cloud blog
                   news live page link click top club space website icu vip art agency bank
                   email digital network media studio design shop zone world today life
                   рф)

  # ASCII printable, no space, `"`, `<` or `>`: the tail of a link. Ends at
  # the first non-ASCII character, so a URL inside text written without
  # spaces is cut out without the words after it.
  @tail ~S'[!#-;=?-~]*'
  @label ~S'[\p{L}\p{N}][\p{L}\p{N}\-]*'

  @link_span Regex.compile!(
               Enum.join(
                 [
                   # scheme followed by a slash or backslash, wherever it starts:
                   # a linkifier finds `http://` after any character
                   ~S'[a-z][a-z0-9+.\-]+:[/\\]' <> @tail,
                   # a listed scheme; `javascript:` and `vbscript:` even alone
                   ~S'(?<![a-z0-9])(?:' <>
                     Enum.join(@schemes, "|") <> ~S'):(?![:\s])[!#-;=?-~]+',
                   ~S'(?<![a-z0-9])(?:java|vb)script:',
                   # //host and \\host
                   ~S'(?<![\p{L}\p{N}:/])(?://|\\\\)[\p{L}\p{N}]' <> @tail,
                   # www. followed by anything a lax linkifier keeps going on
                   ~S'www[.\x{3002}\x{FF0E}][^\s<>]' <> @tail,
                   # e-mail address (GFM: any dotted domain), or @host
                   ~S'(?<![\p{L}\p{N}._%+\-])[\p{L}\p{N}._%+\-]*@(?:[\p{L}\p{N}_\-]+\.)+' <>
                     ~S'[\p{L}\p{N}_\-]+(?:[/?#]' <> @tail <> ")?",
                   # IPv4 with a path or a port
                   ~S'(?<![\p{L}\p{N}.])\d{1,3}(?:\.\d{1,3}){3}(?=[/:][!-~])' <> @tail,
                   # bare domain with a linkifiable TLD
                   ~S'(?<![\p{L}\p{N}_.@\-/\\])(?:' <>
                     @label <>
                     ~S'\.)+(?:' <>
                     Enum.join(@generic_tlds, "|") <>
                     "|" <>
                     @country_tlds <>
                     ~S')(?![\p{L}\p{N}\-])(?::\d{1,5})?(?:[/?#]' <> @tail <> ")?"
                 ],
                 "|"
               ),
               "iu"
             )

  # Schemes never kept, grounded or not.
  @refused_scheme ~r/^(?:javascript|vbscript|data|file):/iu

  # Punctuation after a span that is not part of it: "(see https://x)."
  @trailing_edge ~r/[.,;:!?)\]}>"'\x{BB}\x{201D}\x{2019}\x{FF09}\x{300D}\x{3011}\x{300F}\x{3009}\x{300B}]+$/u

  # Control and format characters, except the line break, ZWNJ and ZWJ. The
  # two private-use characters are the placeholder delimiters below; removing
  # them from the input means only this module can write a placeholder.
  @control ~r/(?![\n\x{200C}\x{200D}])[\p{Cc}\p{Cf}\x{E000}\x{E001}]/u
  @placeholder ~r/\x{E000}(\d+)\x{E001}/u

  @entity ~r/&(?:#[0-9]+|#[xX][0-9A-Fa-f]+|[A-Za-z]+);/u

  # A CommonMark link destination with an optional title: `<...>`, or a run
  # with one level of balanced parentheses, so `f(x)` inside a destination
  # does not end it at the first `)`.
  @destination ~S{\(\s*(?:<[^>\n]*>|(?:[^\s()]|\([^\s()]*\))*)(?:\s+(?:"[^"\n]*"|'[^'\n]*'|\([^()\n]*\)))?\s*\)}
  @image Regex.compile!("!\\[([^\\[\\]\\n]*)\\]" <> @destination, "u")
  @link Regex.compile!("\\[([^\\[\\]\\n]*)\\]" <> @destination, "u")
  @link_tail Regex.compile!("\\]" <> @destination, "u")

  # One paired mark each for `*`, `_` and a backtick, not after a letter or a
  # digit (so `snake_case` stays), with no space just inside either mark.
  @single_marks for mark <- [~S"\*", "_", "`"],
                    do:
                      Regex.compile!(
                        "(?<![\\p{L}\\p{N}])#{mark}(?!\\s)([^\\n#{mark}]+?)(?<!\\s)#{mark}",
                        "u"
                      )

  # The invariants the final check holds the finished string to.
  #
  # `@tag_start` is wider than what a browser reads as a tag start (an ASCII
  # letter, `!`, `/`, `?`): lax Markdown parsers take `<` and any word
  # character for HTML, and `<x:/y>` or `<x@y>` for a link, whatever `x` is.
  # A `<` followed by a space, or ending the text, starts neither anywhere;
  # one followed by a line break can still open an autolink there.
  @tag_start ~r/<(?! |\z)/u
  @definition ~r/\]:/u

  @typedoc "A retrieved source, as `KilnCMS.Ask` builds it (atom or string keys)."
  @type source :: map()

  @doc """
  `text` as a plain-text answer grounded in `sources`, or `{:error, :empty}`
  when nothing is left.

  Options: `:max_chars` (defaults to `KilnCMS.Ask.max_output_chars/0`).
  """
  @spec normalize(String.t(), [source()], keyword()) :: {:ok, String.t()} | {:error, :empty}
  def normalize(text, sources, opts \\ []) when is_binary(text) and is_list(sources) do
    max = Keyword.get_lazy(opts, :max_chars, &KilnCMS.Ask.max_output_chars/0)
    grounded = grounded_spans(sources)

    first = run(text, grounded, max)

    {answer, rerun?} =
      if valid?(first, grounded, max) do
        {first, false}
      else
        second = run(first, grounded, max)
        {if(valid?(second, grounded, max), do: second, else: ""), true}
      end

    emit(text, answer, rerun?)

    case answer do
      "" -> {:error, :empty}
      answer -> {:ok, answer}
    end
  end

  @doc """
  `normalize/3` over a generator's return value. `{:error, reason}` passes
  through; any other shape is `{:error, {:unexpected, value}}`. Never raises:
  a failure inside the normalizer is `{:error, :empty}`.
  """
  @spec normalize_result(term(), [source()], keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def normalize_result(result, sources, opts \\ [])

  def normalize_result({:ok, text}, sources, opts) when is_binary(text) do
    normalize(text, sources, opts)
  rescue
    # The boundary between untrusted model output and a public endpoint that
    # is documented to degrade, not fail: a regex engine limit on some input
    # must cost the answer, never the request. The text is not logged.
    error ->
      Logger.error("Ask answer normalization failed: #{inspect(error.__struct__)}")
      {:error, :empty}
  end

  def normalize_result({:error, reason}, _sources, _opts), do: {:error, reason}
  def normalize_result(other, _sources, _opts), do: {:error, {:unexpected, other}}

  # --- pipeline ----------------------------------------------------------------

  defp run(text, grounded, max) do
    {protected, saved} =
      text
      |> pre_clamp(max)
      |> canonicalise()
      |> protect(grounded)

    protected
    |> strip_structure()
    |> collapse_links()
    |> restore(saved)
    |> drop_links(grounded)
    |> whitespace()
    |> neutralise_angle()
    |> String.slice(0, max)
    |> String.trim()
  end

  # Bounds the work the regexes below can do on a model that ignores the
  # length rule: a generous margin over the final cut, applied first. The byte
  # cut comes before the character one so a megabyte of combining marks (one
  # grapheme) is not handed to `String.slice/3` whole.
  defp pre_clamp(text, max) do
    limit = div(max * 5, 4)
    bytes = limit * 16

    text =
      if byte_size(text) > bytes,
        do: binary_part(text, 0, bytes),
        else: text

    text
    |> String.replace_invalid("")
    |> String.slice(0, limit)
  end

  defp canonicalise(text) do
    text
    |> String.replace(~r/\r\n?|\x{85}/u, "\n")
    |> String.replace(~r/[\t\x0B\f]/u, " ")
    |> strip_control()
    |> detag(@max_rounds)
  end

  # Tags out, entities decoded, tags out again, until nothing changes. A
  # round that changes anything shortens the text, so this ends; the cap only
  # bounds the cost, and whatever would still decode after it is removed.
  # Decoding after the strip is what lets `&lt;b&gt;` reach the next strip as
  # `<b>` instead of surviving as markup.
  defp detag(text, 0) do
    if PlainText.decode_entities(text) == text,
      do: text,
      else: text |> String.replace(@entity, "") |> PlainText.strip_tags()
  end

  defp detag(text, rounds) do
    next =
      text
      |> PlainText.strip_tags()
      |> PlainText.decode_entities()
      |> strip_control()
      |> PlainText.strip_tags()

    if next == text, do: text, else: detag(next, rounds - 1)
  end

  defp strip_control(text), do: String.replace(text, @control, "")

  # Emphasis is matched within one line, and the text between two marks may
  # not contain the mark itself, so each opening mark scans only to the next
  # one: a line of unpaired marks costs linear time, not quadratic. Emphasis
  # that nests the same mark keeps its inner marks, which is harmless.
  defp strip_structure(text) do
    text
    |> String.replace(~r/^[ \t]*(?:[#]{1,6}[ \t]+|(?:>[ \t]?)+)/mu, "")
    |> strip_fences()
    |> String.replace(~r/\*\*(?=\S)([^\n*]+?)(?<=\S)\*\*/u, "\\1")
    |> String.replace(~r/__(?=\S)([^\n_]+?)(?<=\S)__/u, "\\1")
    |> then(&Enum.reduce(@single_marks, &1, fn re, acc -> Regex.replace(re, acc, "\\1") end))
    |> strip_fences()
  end

  # As in `KilnCMS.Assist.Suggestion`: the fence lines go, the prose inside
  # them stays. Run again after emphasis removal, which can leave one behind.
  defp strip_fences(text), do: String.replace(text, ~r/^[ \t]*(?:```|~~~)[^\n]*$/mu, "")

  defp collapse_links(text) do
    text
    |> then(&Regex.replace(@image, &1, "\\1"))
    |> then(&Regex.replace(@link, &1, fn _match, label -> link_label(label) end))
    |> then(&Regex.replace(@link_tail, &1, "]"))
    |> String.replace("](", "] (")
    # A reference definition starts `[label]:`. The colon goes wherever a `]`
    # is followed by one — in a list item, a quote, a heading, after an
    # escaped bracket — whether or not a destination follows, so no label
    # parsing has to agree with a renderer's.
    |> String.replace(~r/\]:+/u, "]")
  end

  defp link_label(label) do
    trimmed = String.trim(label)
    if Regex.match?(~r/^\d+$/u, trimmed), do: "[" <> trimmed <> "]", else: label
  end

  # Cuts each ungrounded span out and keeps the punctuation after it.
  defp drop_links(text, grounded) do
    Regex.replace(@link_span, text, fn span ->
      {core, trailing} = split_span(span)
      if grounded?(core, grounded), do: span, else: trailing
    end)
  end

  # A bare `javascript:` is all scheme; its colon is not trailing punctuation.
  defp split_span(span) do
    if Regex.match?(~r/^[a-z][a-z0-9+.\-]*:$/iu, span), do: {span, ""}, else: split_edge(span)
  end

  # Trailing punctuation is not part of the span, except a `)` that closes a
  # `(` inside it: `javascript:void(0)` ends with its own parenthesis.
  defp split_edge(span) do
    case Regex.run(@trailing_edge, span, return: :index) do
      [{at, _length}] ->
        core = binary_part(span, 0, at)
        trailing = binary_part(span, at, byte_size(span) - at)
        rebalance(core, trailing)

      nil ->
        {span, ""}
    end
  end

  defp rebalance(core, ")" <> rest = trailing) do
    if count(core, "(") > count(core, ")"),
      do: rebalance(core <> ")", rest),
      else: {core, trailing}
  end

  defp rebalance(core, trailing), do: {core, trailing}

  defp count(text, char), do: length(:binary.matches(text, char))

  defp grounded?(core, grounded) do
    MapSet.member?(grounded, core) and not Regex.match?(@refused_scheme, core)
  end

  # After the whitespace pass, so no later step can pull a line break up to
  # a `<`: one before a line break goes, one before anything else gets a space.
  defp neutralise_angle(text) do
    text
    |> String.replace(~r/ *<(?=\n)/u, "")
    |> String.replace(~r/<(?! |\z)/u, "< ")
  end

  defp whitespace(text) do
    text
    |> String.replace(~r/[^\S\n]+/u, " ")
    |> String.replace(~r/ *\n */u, "\n")
    |> String.replace(~r/\n{3,}/u, "\n\n")
  end

  # --- grounded spans --------------------------------------------------------------

  # Link spans a source's title or excerpt contains, read with the same
  # canonicalisation and the same span rules the answer gets. Only an exact
  # match is granted: `https://bank.example.com` in an answer is not grounded
  # by `https://bank.example.community` in an excerpt, nor by a redirect URL
  # that carries it as a parameter.
  defp grounded_spans(sources) do
    sources
    |> Enum.flat_map(fn source -> [field(source, :title), field(source, :excerpt)] end)
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(fn text ->
      @link_span
      |> Regex.scan(text |> String.replace_invalid("") |> canonicalise())
      |> Enum.map(fn [span] -> span |> split_span() |> elem(0) end)
    end)
    # A span that would itself break an invariant is never granted: it would
    # only fail the final check and take the whole answer with it.
    |> Enum.reject(&(markup?(&1) or Regex.match?(@refused_scheme, &1)))
    |> MapSet.new()
  end

  defp field(source, key) when is_map(source),
    do: Map.get(source, key) || Map.get(source, Atom.to_string(key))

  defp field(_source, _key), do: nil

  # Grounded spans are swapped for placeholders before the structural pass,
  # which would otherwise read the underscores in `/_next/_static` as
  # emphasis. Found with the same span rules and looked up in the set, never
  # compiled into a pattern of their own, so any number of sources costs one
  # scan.
  defp protect(text, grounded) do
    if MapSet.size(grounded) == 0 do
      {text, %{}}
    else
      index = grounded |> Enum.with_index() |> Map.new()

      protected = Regex.replace(@link_span, text, &placeholder(&1, index))

      {protected, Map.new(index, fn {core, i} -> {Integer.to_string(i), core} end)}
    end
  end

  defp placeholder(span, index) do
    {core, trailing} = split_span(span)

    case Map.fetch(index, core) do
      {:ok, i} -> "\u{E000}#{i}\u{E001}" <> trailing
      :error -> span
    end
  end

  defp restore(text, saved) do
    Regex.replace(@placeholder, text, fn _match, i -> Map.get(saved, i, "") end)
  end

  # --- final check -----------------------------------------------------------------

  defp markup?(text) do
    Regex.match?(@tag_start, text) or String.contains?(text, "](") or
      Regex.match?(@definition, text)
  end

  defp valid?("", _grounded, _max), do: true

  defp valid?(text, grounded, max) do
    String.length(text) <= max and
      not markup?(text) and
      not Regex.match?(@control, text) and
      @link_span
      |> Regex.scan(text)
      |> Enum.all?(fn [span] -> span |> split_span() |> elem(0) |> grounded?(grounded) end)
  end

  # Counts only. The answer is untrusted text from a public endpoint and does
  # not belong in a metrics backend.
  defp emit(input, answer, rerun?) do
    :telemetry.execute(
      [:kiln_cms, :ask, :answer_sanitized],
      %{input_bytes: byte_size(input), output_bytes: byte_size(answer)},
      %{
        changed: answer != String.trim(input),
        rerun: rerun?,
        outcome: if(answer == "", do: :empty, else: :ok)
      }
    )
  end
end
