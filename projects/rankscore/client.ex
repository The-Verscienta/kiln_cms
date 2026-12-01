defmodule Rankscore.Client do
  @moduledoc """
  RankScore's read-only API
  (https://help.rankscore.co/article/15-rankscore-api).

  Redirects are never followed: `Kiln.SafeFetch` drops `authorization` when a
  redirect changes host, but not `x-api-key`.
  """

  alias Rankscore.Config

  @page_size 100
  # A listing longer than this is an error, never a partial answer: a partial
  # first sync would leave old articles to be imported as new ones.
  @max_pages 40
  @max_bytes 5_000_000
  @receive_timeout 30_000

  @type summary :: %{id: Ecto.UUID.t(), title: String.t() | nil}
  @type error ::
          :unauthorized
          | :rate_limited
          | :not_found
          | :bad_response
          | :too_many_articles
          | {:http_status, integer()}
          | {:request_failed, String.t()}

  @doc "Every completed article, newest first, or an error if any page fails."
  @spec list_articles(Config.t()) :: {:ok, [summary()]} | {:error, error()}
  def list_articles(config), do: list_pages(config, 0, [])

  defp list_pages(_config, @max_pages, _pages), do: {:error, :too_many_articles}

  defp list_pages(config, page, pages) do
    query = URI.encode_query(limit: @page_size, offset: page * @page_size)

    with {:ok, batch} when is_list(batch) <- get(config, "/articles?" <> query),
         {:ok, summaries} <- summaries(batch) do
      pages = [summaries | pages]

      if length(batch) < @page_size do
        # An article published while paging moves the rest down a place, so
        # the same one can be on two pages.
        {:ok, pages |> Enum.reverse() |> Enum.concat() |> Enum.uniq_by(& &1.id)}
      else
        list_pages(config, page + 1, pages)
      end
    else
      {:ok, _not_a_list} -> {:error, :bad_response}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "One article in full."
  @spec get_article(Config.t(), Ecto.UUID.t()) :: {:ok, map()} | {:error, error()}
  def get_article(config, id) do
    case get(config, "/articles/" <> id) do
      {:ok, article} when is_map(article) -> {:ok, article}
      {:ok, _not_a_map} -> {:error, :bad_response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp summaries(batch) do
    summaries = Enum.map(batch, &summary/1)
    if :error in summaries, do: {:error, :bad_response}, else: {:ok, summaries}
  end

  # The id goes into a URL, so only a UUID (what RankScore documents) will do.
  defp summary(%{"id" => id} = article) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> %{id: id, title: if(is_binary(article["title"]), do: article["title"])}
      :error -> :error
    end
  end

  defp summary(_other), do: :error

  defp get(config, path) do
    options =
      [
        headers: [{"x-api-key", config.api_key}, {"accept", "application/json"}],
        max_bytes: @max_bytes,
        max_redirects: 0,
        receive_timeout: @receive_timeout
      ] ++ Application.get_env(:kiln_cms, :rankscore_fetch_options, [])

    case Kiln.SafeFetch.get(config.api_base <> path, options) do
      {:ok, %{status: 200, body: body}} -> decode(body)
      {:ok, %{status: 401}} -> {:error, :unauthorized}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: 429}} -> {:error, :rate_limited}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> {:error, :bad_response}
    end
  end
end
