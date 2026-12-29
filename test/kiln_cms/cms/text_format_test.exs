defmodule KilnCMS.CMS.TextFormatTest do
  @moduledoc "What a formatted text field stores for the text it is given (#3944)."
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.TextFormat

  doctest TextFormat

  @tags ~w(p br hr strong b em i s strike u code pre span h1 h2 h3 h4 h5 h6 ul ol li
           blockquote div table thead tbody tr th td a)

  # Written apart from the code under test: a tag any parser reads the same way.
  @plain_tag ~r{</?(?:#{Enum.join(@tags, "|")})(?:\s+(?:href|class|scope|colspan|rowspan)=(?:"[^"<>]*"|'[^'<>]*'|[A-Za-z0-9_-]+))*\s*/?>}i

  defp assert_safe(text) do
    stored = TextFormat.sanitize(text)
    rest = String.replace(stored, @plain_tag, "")
    refute rest =~ "<", "#{inspect(text)} is stored as #{inspect(stored)}"
    refute stored =~ ~r/<[^>]*href=["']?\s*(javascript|data|vbscript):/i, inspect(stored)
    assert TextFormat.sanitize(stored) == stored, "not stable: #{inspect(text)}"
    stored
  end

  @malformed [
    "a</><img src=x onerror=alert(1)>",
    "<p/onclick=alert(1)>x</p>",
    "<a/href=javascript:alert(1)>x</a>",
    "<br/onclick=alert(1)>",
    ~S|<!doctype x "><img src=x onerror=alert(1)>">|,
    "<!-- a --><img src=x onerror=alert(1)>",
    "<!--><img src=x onerror=alert(1)>-->",
    "<![CDATA[><img src=x onerror=alert(1)>]]>",
    "<?x ><img src=x onerror=alert(1)>?>",
    "</p onclick=alert(1)>",
    "</ p><img src=x onerror=alert(1)>",
    "<<img src=x onerror=alert(1)>",
    ~S|<a href="/x"onclick=alert(1)>x</a>|,
    ~S|<a href="/x" href="javascript:alert(1)">x</a>|,
    ~S|<a href="java&#115;cript:alert(1)">x</a>|,
    ~S|<a href="java&Tab;script&colon;alert(1)">x</a>|,
    "<a href=\"java\nscript:alert(1)\">x</a>",
    "<p\fonclick=alert(1)>x</p>",
    "<p\0>x</p>",
    "<p title=`><img src=x onerror=alert(1)>`>x</p>",
    "<svg><script>alert(1)</script></svg>",
    "<style><img src=x onerror=alert(1)></style>",
    "<p>x</p",
    "<img src=x onerror=alert(1)"
  ]

  test "malformed markup is stored as the sanitizer writes it" do
    for text <- @malformed do
      refute TextFormat.strict?(text), inspect(text)
      stored = assert_safe(text)
      refute stored =~ ~r/<[^>]*\son\w+\s*=/i
    end
  end

  test "so is whatever its pieces make up" do
    pieces =
      ["<", ">", "/", "</", "/>", "</>", "<!", "<!--", "-->", "<!doctype ", "<?", "?>", "]]>"] ++
        ["\"", "'", "`", "=", " ", "\n", "\t", "\f", "\0", "&", "&#60;", "&lt;", "&Tab;", ";"] ++
        ["<p", "<p>", "</p>", "<a href=", "<a ", "</a>", "<br", "<td colspan=2>", "<img src=x"] ++
        ["onerror=alert(1)", "onclick=", "javascript:", "\"/x\"", "class=highlight"] ++
        ["<script>", "</script>", "<svg", "<style>", "x", "é", "[1]", "{"]

    :rand.seed(:exsss, {3, 9, 44})

    for _ <- 1..4000 do
      assert_safe(Enum.map_join(1..:rand.uniform(10), fn _ -> Enum.random(pieces) end))
    end
  end

  test "well-formed markup of the allow-list is kept byte for byte" do
    for text <- [
          "<p>One &mdash; <a href='/two'>two</a></p>",
          ~s(<p>One</p>\n<p>Two &nbsp; &copy; 2026<br>three<br/>four<br /></p><hr>),
          "<P>Upper <STRONG>case</STRONG></P>",
          "<ul><li>one<li>two</ul><p>open",
          ~s(<table><thead><tr><th scope="col">A</th></tr></thead><tbody><tr><td colspan=2 rowspan='3'>b</td></tr></tbody></table>),
          ~s(<a href="https://example.com/?a=1&amp;b=2&c=3#d">x</a>),
          ~s(<pre class="highlight"><code class="language-elixir">a &lt; b</code></pre>),
          "<p >x</p >"
        ] do
      assert TextFormat.sanitize(text) == text
    end
  end

  test "the sanitizer keeps the characters a reference names" do
    assert TextFormat.sanitize("<p onclick=x>&copy; &nbsp;&eacute;&#233;&#xE9; &mdash;</p>") ==
             "<p>© \u00A0ééé —</p>"

    refute TextFormat.sanitize("<i onclick=x>a</i> &lt;img src=x&gt; &#60;img&#62;") =~ "<img"
  end

  test "markup the sanitizer keeps stays markup, whatever its attributes" do
    for {text, stored} <- [
          {~s(<p>One <b>two</b> <a href="https://example.com/a\n  b">x</a></p>),
           ~s(<p>One <b>two</b> <a href="https://example.com/a  b">x</a></p>)},
          {~s(<a href="#a\tb">x</a>), ~s(<a href="#ab">x</a>)},
          {~s(<a href="mailto:a@example.com?subject=a\r\nb">x</a>),
           ~s(<a href="mailto:a@example.com?subject=ab">x</a>)},
          {~s(<a href="/x" href="/y">x</a>), ~s(<a href="/x">x</a>)},
          {"<table><tr><td colspan=2 colspan=3>x</td></tr></table>",
           ~s(<table><tr><td colspan="2">x</td></tr></table>)},
          {~s(<a href="https://example.com/?a=1&copy=2" title="t">x</a>),
           ~s(<a href="https://example.com/?a=1&amp;copy=2">x</a>)}
        ] do
      assert TextFormat.sanitize(text) == stored
      assert_safe(text)
    end
  end

  test "text that only holds a less-than sign loses nothing" do
    for text <- ["a < b and c", "5 <6", "x <- y"] do
      stored = assert_safe(text)
      assert KilnCMS.PlainText.decode_entities(stored) == text
    end
  end

  test "JSON data keeps its value and holds no markup" do
    json = ~S([{"note":"<b>bold</b> & more","path":"C:\\<x>"}])
    stored = TextFormat.sanitize(json)

    refute stored =~ "<"
    assert Jason.decode!(stored) == Jason.decode!(json)
    assert TextFormat.sanitize(stored) == stored
    assert TextFormat.readable(stored) == json

    definition = %{name: "x", field_type: :text, format: :rich, deliver_plain: true}
    plain = &KilnCMS.CMS.PlainFields.project(%{"x" => &1}, [definition])["x"]
    assert plain.(stored) == plain.(json)
    assert plain.(stored) =~ "bold"

    # A backslash that is itself escaped starts no escape.
    literal = ~S(["\\u003cb"])
    assert TextFormat.readable(literal) == literal
    assert TextFormat.readable("<p>\\u003c</p>") == "<p>\\u003c</p>"
  end
end
