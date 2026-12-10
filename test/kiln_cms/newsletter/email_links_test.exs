defmodule KilnCMS.Newsletter.EmailLinksTest do
  @moduledoc "Root-relative URLs in a newsletter's HTML become absolute (#3290)."
  use ExUnit.Case, async: true

  alias KilnCMS.Blocks
  alias KilnCMS.Newsletter.EmailLinks

  @base "https://news.example.com"

  defp absolute(html), do: EmailLinks.absolutize_on(html, @base)

  test "the media blocks' routes are made absolute" do
    html =
      [
        %Blocks.Video{
          media_id: "v1",
          poster_media_id: "p1",
          captions_media_id: "c1"
        },
        %Blocks.Audio{media_id: "a1"},
        %Blocks.File{media_id: "f1", filename: "prices.pdf"}
      ]
      |> Blocks.Outline.render_web()
      |> IO.iodata_to_binary()
      |> absolute()

    assert html =~ ~s(<video src="#{@base}/media/v1/stream")
    assert html =~ ~s(poster="#{@base}/media/p1/stream")
    assert html =~ ~s(<track kind="captions" src="#{@base}/media/c1/stream")
    assert html =~ ~s(<audio src="#{@base}/media/a1/stream")
    assert html =~ ~s(href="#{@base}/media/f1/download")
    refute html =~ ~s(="/media)
  end

  test "absolute, protocol-relative, anchor and mailto URLs are left alone" do
    for html <- [
          ~s(<a href="https://elsewhere.test/x">x</a>),
          ~s(<img src="//cdn.test/a.jpg"/>),
          ~s(<a href="#top">top</a>),
          ~s(<a href="mailto:hi@example.com">mail</a>),
          ~s(<p>src="/not-an-attribute"</p>)
        ] do
      assert absolute(html) == html
    end
  end

  test "a site path in a link is absolute, query and escaping kept" do
    assert absolute(~s(<a href="/search?q=a&amp;b=c">s</a>)) ==
             ~s(<a href="#{@base}/search?q=a&amp;b=c">s</a>)
  end
end
