defmodule Rankscore.PostAttrs do
  @moduledoc """
  Turns a RankScore article into the input for `KilnCMS.CMS.create_post/2`.

  The body goes in as `body_markdown`, so `KilnCMS.Markdown` converts and
  sanitizes it like any other Markdown.
  """

  @doc "The post's input, or why the article can't become one."
  @spec build(map()) :: {:ok, map()} | {:error, String.t()}
  def build(article) do
    with {:ok, title} <- required(article, "title"),
         {:ok, body} <- required(article, "content_markdown") do
      {:ok,
       %{title: String.trim(title), body_markdown: body}
       |> put(:slug, slug(article["slug"]))
       |> put(:seo_description, text(article["meta_description"]))
       |> put(:seo_keywords, keywords(article["keywords"]) || text(article["keyword"]))}
    end
  end

  defp required(article, field) do
    case text(article[field]) do
      nil -> {:error, "RankScore sent no #{field}"}
      # As sent: leading spaces mean something in Markdown.
      _present -> {:ok, article[field]}
    end
  end

  # Left out when there is nothing usable, so Kiln derives it from the title.
  # `slugify/1` drops underscores, which would run words together.
  defp slug(value) when is_binary(value) do
    case value |> String.replace("_", "-") |> KilnCMS.Slug.slugify() do
      "" -> nil
      slug -> slug
    end
  end

  defp slug(_other), do: nil

  # RankScore doesn't document the format, so a list and a string both work.
  defp keywords(values) when is_list(values) do
    values |> Enum.map(&text/1) |> Enum.reject(&is_nil/1) |> Enum.join(", ") |> text()
  end

  defp keywords(value), do: text(value)

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text(_other), do: nil

  defp put(attrs, _key, nil), do: attrs
  defp put(attrs, key, value), do: Map.put(attrs, key, value)
end
