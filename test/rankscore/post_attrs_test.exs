defmodule Rankscore.PostAttrsTest do
  @moduledoc "How a RankScore article's fields become a post's."
  use ExUnit.Case, async: true

  alias Rankscore.PostAttrs

  @article %{"title" => " Kiln care ", "content_markdown" => "    code\n\nBody"}

  test "maps every field" do
    article =
      Map.merge(@article, %{
        "slug" => "kiln-care",
        "meta_description" => "How to look after a kiln.",
        "keywords" => ["kiln", " care ", "", nil]
      })

    assert PostAttrs.build(article) ==
             {:ok,
              %{
                title: "Kiln care",
                body_markdown: "    code\n\nBody",
                slug: "kiln-care",
                seo_description: "How to look after a kiln.",
                seo_keywords: "kiln, care"
              }}
  end

  test "keywords may be a string, and fall back to keyword" do
    assert {:ok, %{seo_keywords: "a, b"}} =
             PostAttrs.build(Map.put(@article, "keywords", "a, b"))

    assert {:ok, %{seo_keywords: "a"}} =
             PostAttrs.build(Map.merge(@article, %{"keywords" => [], "keyword" => "a"}))
  end

  test "tidies a slug, and leaves out one with nothing usable in it" do
    assert {:ok, %{slug: "cafe-a-b"}} = PostAttrs.build(Map.put(@article, "slug", "Café A_B"))

    for slug <- [nil, "", "北京", 5] do
      assert {:ok, attrs} = PostAttrs.build(Map.put(@article, "slug", slug))
      refute Map.has_key?(attrs, :slug)
    end
  end

  test "needs a title and a Markdown body" do
    for field <- ["title", "content_markdown"], value <- [nil, " ", 5] do
      assert {:error, message} = PostAttrs.build(Map.put(@article, field, value))
      assert message =~ field
    end
  end
end
