defmodule KilnCMS.Unsplash do
  @moduledoc """
  Unsplash stock-photo search for the media library.

  Enabled by configuring an access key (the Unsplash API "Access Key"):

      config :kiln_cms, :unsplash, access_key: "..."

  — set via `UNSPLASH_ACCESS_KEY` in `config/runtime.exs`. With a key present
  the media library grows an Unsplash tab (`KilnCMSWeb.MediaLive`): search
  hits `GET /search/photos`, and importing a photo first reports the download
  to Unsplash (required by the API guidelines) and then fetches the bytes from
  the URL that report returns.

  All outbound HTTP goes through `KilnCMS.SafeFetch` — the download URL comes
  from an upstream response and must not be dialled with a bare `Req` (SSRF
  pin, redirect re-validation, byte cap). Tests stub the HTTP layer through
  `:req_options` in the same config entry
  (`req_options: [plug: {Req.Test, KilnCMS.Unsplash}]`).
  """

  alias KilnCMS.Media.Ingest
  alias KilnCMS.SafeFetch

  @api_base "https://api.unsplash.com"
  # Search-result thumbnails hotlink from here; the router adds it to the CSP
  # img-src while the integration is enabled (see `csp_img_src/0`).
  @thumb_host "https://images.unsplash.com"
  @per_page 24
  # Unsplash attribution links must carry these referral parameters.
  @utm "utm_source=kiln_cms&utm_medium=referral"
  @api_receive_timeout 30_000

  @type photo :: %{
          id: String.t(),
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          alt: String.t() | nil,
          thumb_url: String.t() | nil,
          page_url: String.t() | nil,
          download_location: String.t() | nil,
          photographer: String.t() | nil,
          photographer_url: String.t() | nil
        }

  @spec enabled?() :: boolean()
  def enabled? do
    is_binary(access_key()) and access_key() != ""
  end

  @doc "Extra CSP `img-src` origins the admin needs while the tab is enabled."
  @spec csp_img_src() :: [String.t()]
  def csp_img_src, do: if(enabled?(), do: [@thumb_host], else: [])

  @doc """
  Search Unsplash photos. Returns `{:ok, %{photos: [photo], more?: boolean}}`
  with `more?` telling whether another page exists past `page`.
  """
  @spec search(String.t(), pos_integer()) ::
          {:ok, %{photos: [photo()], more?: boolean()}} | {:error, term()}
  def search(query, page \\ 1) do
    url =
      @api_base <>
        "/search/photos?" <>
        URI.encode_query(%{query: query, page: page, per_page: @per_page})

    with {:ok, body} <- get_json(url) do
      {:ok,
       %{
         photos: body |> Map.get("results", []) |> Enum.map(&photo/1),
         more?: page < (body["total_pages"] || 0)
       }}
    end
  end

  @doc """
  Fetch a photo's bytes into a temp file the caller must delete.

  Per the Unsplash API guidelines an import must be reported via the photo's
  `download_location`; that report's response carries the actual file URL.
  """
  @spec download(photo()) :: {:ok, Path.t()} | {:error, term()}
  def download(%{download_location: location}) when is_binary(location) do
    case get_json(location) do
      {:ok, %{"url" => url}} when is_binary(url) -> fetch_to_tmp(url)
      {:ok, _other} -> {:error, :bad_download_response}
      error -> error
    end
  end

  def download(_photo), do: {:error, :bad_download_response}

  @doc "Attribution line stored as the imported item's caption."
  @spec attribution(photo()) :: String.t()
  def attribution(%{photographer: name}) when is_binary(name) and name != "",
    do: "Photo by #{name} on Unsplash"

  def attribution(_photo), do: "Photo from Unsplash"

  @doc """
  Download a photo and ingest it via `KilnCMS.Media.Ingest`, in one step.

  Shared by every caller that imports an Unsplash result into the library
  (the media library's own Unsplash tab and the content editor's image
  picker), so the download → store → cleanup sequence lives once. `opts`
  passes through to `Ingest.store_file/3` (`:actor`/`:tenant` at minimum);
  `:alt` and `:caption` are always the photo's own, so a caller cannot
  override attribution.
  """
  @spec import_photo(photo(), keyword()) :: {:ok, struct()} | {:error, term()}
  # `download/1` returns a server-generated temp path — the File.rm
  # traversal warning is a false positive.
  # sobelow_skip ["Traversal.FileModule"]
  def import_photo(photo, opts) do
    with {:ok, path} <- download(photo) do
      try do
        # No extension: `Ingest` appends the one it sniffs from the bytes.
        # No per-kind cap: this is a full-resolution original the caller
        # cannot resize, and the pre-extraction Unsplash path applied no
        # cap at all.
        opts
        |> Keyword.merge(
          max_bytes: Ingest.max_upload_size(),
          alt: photo.alt,
          caption: attribution(photo)
        )
        |> then(&Ingest.store_file(path, "unsplash-#{photo.id}", &1))
      after
        File.rm(path)
      end
    end
  end

  defp photo(p) do
    %{
      id: p["id"],
      width: p["width"],
      height: p["height"],
      alt: p["alt_description"] || p["description"],
      thumb_url: get_in(p, ["urls", "small"]),
      page_url: with_utm(get_in(p, ["links", "html"])),
      download_location: get_in(p, ["links", "download_location"]),
      photographer: get_in(p, ["user", "name"]),
      photographer_url: with_utm(get_in(p, ["user", "links", "html"]))
    }
  end

  defp with_utm(nil), do: nil
  defp with_utm(url), do: url <> if(String.contains?(url, "?"), do: "&", else: "?") <> @utm

  defp get_json(url) do
    case SafeFetch.get(url,
           headers: api_headers(),
           receive_timeout: @api_receive_timeout,
           # JSON envelopes are small; keep the default SafeFetch cap.
           req_options: req_options()
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        case Jason.decode(body) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # dest is a server-generated UUID path.
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch_to_tmp(url) do
    dest = Path.join(System.tmp_dir!(), "unsplash-#{Ecto.UUID.generate()}")

    case SafeFetch.get(url,
           max_bytes: max_download_bytes(),
           receive_timeout: @api_receive_timeout,
           # Image CDNs may 302 once; each hop is re-validated and re-pinned.
           max_redirects: 3,
           req_options: req_options()
         ) do
      {:ok, %{status: status, body: body}}
      when status in 200..299 and is_binary(body) ->
        case File.write(dest, body) do
          :ok -> {:ok, dest}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp api_headers do
    [
      {"authorization", "Client-ID " <> access_key()},
      {"accept-version", "v1"},
      {"accept", "application/json"}
    ]
  end

  defp access_key, do: config()[:access_key]

  defp req_options, do: Keyword.get(config(), :req_options, [])

  # The body is buffered in memory, and `Ingest.store_file/3` refuses an image
  # over `max_image_size/0` anyway, so that is the cap — not the 500MB video
  # ceiling `max_upload_size/0` reports. Overridable for the test that proves
  # the cap is enforced without streaming 10MB through a stub.
  defp max_download_bytes, do: Keyword.get(config(), :max_bytes, Ingest.max_image_size())

  defp config, do: Application.get_env(:kiln_cms, :unsplash, [])
end
