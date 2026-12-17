defmodule KilnCMS.Ask.AnswerTest do
  @moduledoc """
  `KilnCMS.Ask.Answer`: a generator's untrusted output reduced to the plain-text
  contract `/api/ask` documents — no markup, no Markdown links, `[n]`
  citations, and link-like text only when a retrieved source carries it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias KilnCMS.Ask.Answer

  # Written out here rather than read from the module, so a rule that drifted
  # in `Answer` is caught instead of agreed with. An approximation of what
  # linkify-it (markdown-it's linkifier) and GFM autolinks turn into links.
  @tlds "com|net|org|edu|gov|info|biz|io|app|dev|ai|co|me|xyz|shop|online|site|" <>
          "de|uk|fr|jp|cn|ru|us|ca|nl|md|py"
  @linkified [
    # schema links
    ~r/(?<![a-z0-9+.\-])(?:(?:https?|ftp):[\/\\]|(?:mailto|data|file):(?!:)[!#-;=?-~]|(?:java|vb)script:)/iu,
    # protocol-relative, not after `:` or `/`
    ~r'(?:^|[^:/\p{L}\p{N}])//[\p{L}\p{N}]'u,
    # www.
    ~r/(?:^|[^\p{L}\p{N}_.\-])www\.[\p{L}\p{N}]/iu,
    # e-mail, as GFM autolinks it, and @host
    ~r/[\p{L}\p{N}._+\-]@[\p{L}\p{N}_\-]+(?:\.[\p{L}\p{N}_\-]+)+/u,
    ~r/@[\p{L}\p{N}][\p{L}\p{N}\-]*(?:\.[\p{L}\p{N}\-]+)*\.\p{L}{2,}(?![\p{L}\p{N}\-])/u,
    # IPv4 with a path or a port
    ~r/(?:^|[\s(<"'\[{>|])\d{1,3}(?:\.\d{1,3}){3}(?:\/\S|:\d)/u,
    # fuzzy domain: a boundary, labels, a known TLD, a boundary
    Regex.compile!(
      ~S'(?:^|[\s(<"' <>
        "'" <>
        ~S'\[{>|])(?:[\p{L}\p{N}][\p{L}\p{N}\-]*\.)+(?:' <>
        @tlds <> ~S')(?![\p{L}\p{N}\-])',
      "iu"
    )
  ]

  defp text!(raw, sources \\ [], opts \\ []) do
    assert {:ok, text} = Answer.normalize(raw, sources, opts)
    text
  end

  defp source(excerpt, title \\ "A page"), do: %{title: title, url: "/blog/x", excerpt: excerpt}

  defp assert_plain(text) do
    refute text =~ ~r/<(?! |\z)/u
    refute String.contains?(text, "](")
    refute String.contains?(text, "]:")
    refute text =~ ~r/^\s{0,3}\[[^\]]+\]:/mu
    text
  end

  defp refute_linkified(text) do
    for rule <- @linkified do
      refute text =~ rule, "#{inspect(text)} matches #{inspect(rule)}"
    end

    text
  end

  describe "answers that are already plain text" do
    test "are returned byte for byte" do
      for answer <- [
            "Pad Thai uses tamarind [1][3].\n\nIt is served hot [2].",
            "Use x < y when the list is sorted [1].",
            "Use x < y and keep 5 > 3 [1].",
            "Set the snake_case option and the other_one too.",
            "Ratios like 3:1 and times like 10:30 stay.",
            "Note: the oven must be hot.",
            "Note:the oven must be hot.",
            "Read /blog/pad-thai for more.",
            "Use std::vector and Foo::Bar [1].",
            "Updated 2024-05-01T12:30:00Z [1].",
            "See lib/kiln_cms/ask.ex:113 for it.",
            "The locale:en setting [1].",
            "Version 1.2.3 and pi is 3.14 [2].",
            "e.g. this, i.e. that, a.m. and p.m.",
            # ZWNJ is orthography in Persian: removing it makes a different word.
            "می\u{200C}روم [1]"
          ] do
        assert text!(answer) == answer
      end
    end

    test "decode entities into the characters they name" do
      assert text!("AT&amp;T and R&amp;D") == "AT&T and R&D"
    end

    test "keep list markers and paragraph breaks" do
      assert text!("Steps:\n\n- soak [1]\n- fry [2]\n\n\n\nDone.") ==
               "Steps:\n\n- soak [1]\n- fry [2]\n\nDone."
    end
  end

  describe "HTML" do
    test "tags are removed and their text kept" do
      assert text!("<b>Paris</b> is the <i>capital</i> [1]") == "Paris is the capital [1]"
    end

    test "markup alone leaves nothing to answer with" do
      assert {:error, :empty} = Answer.normalize("<img src=x>", [])
      assert {:error, :empty} = Answer.normalize("<p></p><br>&nbsp;", [])
    end

    test "an unclosed tag cannot start one" do
      text = text!("Paris <span class=x")
      assert_plain(text)
      assert text =~ "Paris"
    end

    test "escaped tags do not decode into tags, however deeply escaped" do
      for raw <- [
            "&lt;b&gt;bold&lt;/b&gt; Paris",
            "&amp;lt;b&amp;gt;bold Paris",
            "&lt;span class=x&gt; Paris",
            "<&#8203;span class=x> Paris",
            "<\u{200B}span class=x> Paris",
            "x &amp;amp;amp;lt;span class=x&amp;amp;amp;gt; Paris"
          ] do
        text = text!(raw)
        assert_plain(text)
        refute text =~ "&lt;"
        assert text =~ "Paris"
      end
    end

    test "an entity still escaped after the round cap is removed" do
      raw = String.duplicate("&amp;", 40) <> "lt;span&gt; Paris"
      text = text!(raw)
      assert_plain(text)
      refute text =~ "&lt;"
      assert text =~ "Paris"
    end

    test "a `<` before anything but whitespace is spaced apart" do
      assert text!("x <= y and <\":/C> and i<3") == "x < = y and < \":/C> and i< 3"
      assert text!("x <\ny") == "x\ny"
      assert text!("x < \ny") == "x\ny"
    end

    test "comments, doctype and processing instructions cannot start markup" do
      for raw <- ["<!-- x --> a", "<!-- open a", "<!DOCTYPE html a", "<?xml a", "</p a"] do
        assert_plain(text!(raw))
      end
    end
  end

  describe "Markdown links and images" do
    test "a link collapses to its label, whatever the scheme" do
      assert text!("[open](javascript:void(0))") == "open"
      assert text!("[x](JaVaScRiPt:void(0))") == "x"
      assert text!("[x](javascript&#58;void(0))") == "x"

      assert text!(~s{See [the guide](https://elsewhere.example/x "title") now.}) ==
               "See the guide now."
    end

    test "a numeric label stays as a citation marker" do
      assert text!("Tamarind [2](https://elsewhere.example/x).") == "Tamarind [2]."
    end

    test "an image collapses to its alt text, or to nothing" do
      assert {:error, :empty} = Answer.normalize("![](https://elsewhere.example/x?q=1)", [])
      assert text!("![a chart](data:image/svg+xml;base64,PHN2Zz4=)") == "a chart"
    end

    test "nested brackets leave no link behind" do
      text = text!("[a [b] c](https://elsewhere.example/x)")
      assert_plain(text)
      refute text =~ "elsewhere"
    end

    test "an autolink is removed" do
      assert text!("Go <https://elsewhere.example/x> now") == "Go now"
    end

    test "a reference definition is neutralised wherever it appears; citations stay" do
      for raw <- [
            "Tamarind [1].\n\n[1]: https://elsewhere.example/x",
            "Tamarind [1].\n\n# [1]: //elsewhere.example",
            "Tamarind [1].\n\n> [1]: //elsewhere.example",
            "Tamarind [1].\n\n- [1]: //elsewhere.example",
            "Tamarind [1].\n\n[a\\]b]: /x",
            "Tamarind [1].\n\n[1]\n: https://elsewhere.example/x"
          ] do
        text = text!(raw)
        assert_plain(text)
        assert text =~ "Tamarind [1]."
        refute text =~ "elsewhere"
      end
    end

    test "a link split by an invisible character, a line break or emphasis is not a link" do
      for raw <- [
            "[x]\u{200B}(//elsewhere.example)",
            "[x]**(//elsewhere.example)**",
            "[x] (https://elsewhere.example/x)",
            "[x]\n(https://elsewhere.example/x)",
            "[x]\u{2028}(//elsewhere.example)",
            "ht\u{200B}tps://elsewhere.example",
            "**https**://elsewhere.example"
          ] do
        text = text!("Go " <> raw)
        assert_plain(text)
        refute text =~ "elsewhere"
      end
    end

    test "a grounded URL glued to a link tail keeps the URL and loses the link" do
      sources = [source("See https://docs.example/noodles today.")]
      text = text!("see https://docs.example/noodles)](javascript:void(0)", sources)
      assert_plain(text)
      assert text =~ "https://docs.example/noodles"
      refute text =~ "javascript"
    end
  end

  describe "link-like text" do
    test "is removed when no source contains it" do
      for token <- [
            "https://elsewhere.example/x",
            "www.elsewhere.example",
            "//elsewhere.example",
            "\\\\elsewhere.example",
            "https:/elsewhere.example",
            "https:\\elsewhere.example",
            "mailto:someone@elsewhere.example",
            "tel:+15550100",
            "ftp://elsewhere.example",
            "intent://elsewhere.example",
            "data:text/html,hello",
            "javascript:void(0)",
            "javascript:",
            "someone@elsewhere.example",
            "elsewhere-bank.com/x",
            "elsewhere.com",
            "shop.elsewhere.com.other-site.io",
            "203.0.113.9/x",
            "203.0.113.9:8080",
            "@elsewhere.com",
            "README.md"
          ] do
        assert text!("Visit #{token} today [1].") == "Visit today [1].",
               "expected #{inspect(token)} to be removed"
      end
    end

    test "entity-escaped link text is removed once decoded" do
      assert text!("Go to www&amp;amp;amp;#46;elsewhere.example now") == "Go to now"
    end

    test "only the link span is cut, not the text written around it" do
      assert text!(
               "\u{8A73}\u{7D30}\u{306F}https://elsewhere.example/x\u{3092}\u{3054}\u{89A7}\u{304F}\u{3060}\u{3055}\u{3044} [1]"
             ) ==
               "\u{8A73}\u{7D30}\u{306F}\u{3092}\u{3054}\u{89A7}\u{304F}\u{3060}\u{3055}\u{3044} [1]"

      assert text!("Read it\u{FF08}https://elsewhere.example/x\u{FF09}now") ==
               "Read it\u{FF08}\u{FF09}now"
    end

    test "a grounded span inside text written without spaces stays as it is" do
      sources = [source("See https://docs.example/noodles today.")]

      raw =
        "\u{8A73}\u{7D30}\u{306F}https://docs.example/noodles\u{3092}\u{3054}\u{89A7}\u{304F}\u{3060}\u{3055}\u{3044} [1]"

      assert text!(raw, sources) == raw

      fullwidth = "Read it\u{FF08}https://docs.example/noodles\u{FF09}now"
      assert text!(fullwidth, sources) == fullwidth
    end

    test "is kept, byte for byte, when a source excerpt contains the same span" do
      url = "https://ex.com/_next/_static"
      sources = [source("Assets live at #{url} on the CDN.")]

      assert text!("Assets are served from #{url} [1].", sources) ==
               "Assets are served from #{url} [1]."
    end

    test "is kept when a source has it, bare domains and addresses included" do
      sources = [source("Write to help@docs.example or visit docs-site.com/help today.")]

      assert text!("Write to help@docs.example or docs-site.com/help [1].", sources) ==
               "Write to help@docs.example or docs-site.com/help [1]."
    end

    test "is kept when the source title contains it, surrounding punctuation aside" do
      sources = [source(nil, "Mirror at (https://mirror.example/x)")]

      assert text!("Use https://mirror.example/x. [1]", sources) ==
               "Use https://mirror.example/x. [1]"
    end

    test "needs exact equality, not a shared prefix or an embedded URL" do
      sources = [
        source("Sign in at https://bank.example.community today."),
        source("Leave via https://r.example/?u=https://elsewhere.example/x now.")
      ]

      assert text!("Sign in at https://bank.example.com [1].", sources) == "Sign in at [1]."
      assert text!("Go to https://elsewhere.example/x [2].", sources) == "Go to [2]."
    end

    test "a refused scheme is removed even when a source contains it" do
      sources = [source("Example: javascript:void(0) and data:text/html,hi")]

      assert text!("Run javascript:void(0) or data:text/html,hi [1].", sources) ==
               "Run or [1]."
    end

    test "a grounded URL in a Markdown link keeps only the label" do
      sources = [source("See https://ex.com/a")]
      assert text!("[guide](https://ex.com/a) [1]", sources) == "guide [1]"
    end

    test "many long source URLs cost one scan, not a pattern built from them" do
      urls =
        for i <- 1..4000, do: "https://ex.com/" <> String.duplicate("p", 150) <> "/#{i}"

      sources =
        for chunk <- Enum.chunk_every(urls, 400),
            do: source(Enum.join(chunk, " "))

      url = Enum.at(urls, 1234)
      assert text!("See #{url} [1].", sources) == "See #{url} [1]."
    end
  end

  describe "structure" do
    test "headings, quotes, fences and paired emphasis are removed; their text stays" do
      raw = "# Title\n\n> quoted **bold** and _it_ and `code`\n\n```elixir\nIO.puts(1)\n```"
      assert text!(raw) == "Title\n\nquoted bold and it and code\n\nIO.puts(1)"
    end

    test "unpaired marks stay as literal characters" do
      assert text!("Python __init__ method and *args and **kwargs") ==
               "Python init method and *args and **kwargs"
    end
  end

  describe "characters" do
    test "bidi overrides, NUL and other control or format characters are removed" do
      assert text!("abc\u{202E}def\u0000g") == "abcdefg"
      assert text!("a\u{200E}b\u{200F}c\u{00AD}d\u{2060}e\u{FEFF}f") == "abcdef"
    end

    test "CRLF and tabs become newlines and spaces" do
      assert text!("one\r\ntwo\tthree") == "one\ntwo three"
    end

    test "invalid UTF-8 does not raise" do
      assert {:ok, text} = Answer.normalize(<<"ok ", 0xFF, 0xFE, " fine">>, [])
      assert String.valid?(text)
    end
  end

  describe "length" do
    test "the answer is cut to max_chars after markup is removed" do
      assert text!(String.duplicate("x", 50), [], max_chars: 20) == String.duplicate("x", 20)

      assert text!("<b>" <> String.duplicate("y", 10) <> "</b>", [], max_chars: 20) ==
               String.duplicate("y", 10)
    end

    test "a cut that splits a grounded URL leaves no partial link behind" do
      url = "https://ex.com/a/long/path"
      sources = [source(url)]
      text = text!("Read #{url}", sources, max_chars: 20)
      refute text =~ "https"
      assert text == "Read"
    end

    test "defaults to the configured maximum" do
      max = KilnCMS.Ask.max_output_chars()
      assert String.length(text!(String.duplicate("z ", max * 2))) <= max
    end
  end

  describe "cost" do
    # Unpaired marks are the worst case for the emphasis regexes, and long
    # runs of labels or address parts for the link rules.
    test "long runs of repeated units are handled in bounded time" do
      for unit <- [
            " _x",
            " *x",
            "<a",
            "[x",
            "](",
            "&amp;",
            " `x",
            "a.",
            "a-",
            "1.1.1.1.",
            "a@",
            "x:"
          ] do
        raw = String.duplicate(unit, div(16_000, String.length(unit)))
        {micros, _result} = :timer.tc(fn -> Answer.normalize(raw, []) end)
        assert micros < 200_000, "#{inspect(unit)} took #{micros}µs"
      end
    end
  end

  describe "telemetry" do
    test "reports sizes and outcome, never the text" do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        "answer-test-#{inspect(ref)}",
        [:kiln_cms, :ask, :answer_sanitized],
        fn _event, measurements, metadata, _config ->
          send(parent, {ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("answer-test-#{inspect(ref)}") end)

      Answer.normalize("<b>secret words</b>", [])

      assert_receive {^ref, %{input_bytes: 19, output_bytes: 12} = measurements, metadata}
      assert metadata == %{changed: true, rerun: false, outcome: :ok}
      refute inspect({measurements, metadata}) =~ "secret"
    end
  end

  describe "normalize_result/2" do
    test "passes errors through and refuses unexpected shapes" do
      assert {:ok, "hi"} = Answer.normalize_result({:ok, " hi "}, [])
      assert {:error, :timeout} = Answer.normalize_result({:error, :timeout}, [])
      assert {:error, {:unexpected, :yes}} = Answer.normalize_result(:yes, [])
      assert {:error, {:unexpected, {:ok, 1}}} = Answer.normalize_result({:ok, 1}, [])
    end
  end

  describe "any output" do
    @fragments [
      "<",
      ">",
      "[",
      "]",
      "(",
      ")",
      "!",
      ":",
      "/",
      "&",
      ";",
      "#",
      "\"",
      "'",
      "*",
      "_",
      "`",
      "\\",
      "-",
      ".",
      "@",
      " ",
      "\n",
      "\r",
      "\t",
      "\u{200B}",
      "\u{00AD}",
      "\u{2060}",
      "\u{FEFF}",
      "\u0000",
      "&#8203;",
      "&#46;",
      "&lt;",
      "&gt;",
      "&amp;",
      "&#58;",
      "&#91;",
      "img",
      "span",
      "b",
      "a href=",
      "title=",
      "javascript:",
      "JaVaScRiPt:",
      "vbscript:",
      "data:",
      "file:",
      "mailto:",
      "https://",
      "http://",
      "https:/",
      "//",
      "\\\\",
      "www.",
      "elsewhere.example",
      "elsewhere.com",
      "site.io",
      ".co",
      "203.0.113.9",
      "x",
      "1",
      "](",
      "]:",
      "```",
      "~~~",
      "**"
    ]

    property "matches none of the markup or link patterns" do
      check all(
              parts <-
                list_of(
                  one_of([
                    member_of(@fragments),
                    string([?a..?z, ?A..?Z, ?0..?9, ?<, ?>, ?[, ?], ?(, ?), ?!, ?:, ?/, ?., ?@],
                      max_length: 4
                    )
                  ]),
                  max_length: 60
                ),
              max_runs: 2_000
            ) do
        raw = Enum.join(parts)

        case Answer.normalize(raw, []) do
          {:error, :empty} ->
            :ok

          {:ok, text} ->
            assert_plain(text)
            refute_linkified(text)
            refute text =~ ~r/(?![\n\x{200C}\x{200D}])[\p{Cc}\p{Cf}]/u
            refute_markdown_links(text)
            refute_html_elements(text)
        end
      end
    end
  end

  defp refute_markdown_links(text) do
    {_status, ast, _messages} = EarmarkParser.as_ast(text, gfm: true, pure_links: true)

    for node <- walk(ast) do
      case node do
        {tag, _attrs, _children, meta} ->
          refute tag in ["a", "img"], "Markdown link in #{inspect(text)}"
          refute Map.get(meta, :verbatim), "raw HTML in #{inspect(text)}"
          refute Map.get(meta, :comment), "HTML comment in #{inspect(text)}"

        _text ->
          :ok
      end
    end
  end

  defp walk(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &walk/1)
  defp walk({_tag, _attrs, children, _meta} = node), do: [node | walk(children)]
  defp walk(other), do: [other]

  defp refute_html_elements(text) do
    {:ok, nodes} = Floki.parse_fragment(text)
    assert Enum.all?(nodes, &is_binary/1), "HTML in #{inspect(text)}: #{inspect(nodes)}"
  end
end
