defmodule KilnCMS.Storage.S3.ReqClient do
  @moduledoc """
  `ExAws.Request.HttpClient` implementation backed by `Req`.

  Keeps the project on a single HTTP client (Req is already used for outbound
  webhooks) instead of pulling in hackney.

  Calls are bounded by connect/receive timeouts (#222) so a slow or stalled S3
  request can't hang an Oban variant worker, a LiveView upload, or a media load
  indefinitely. Both are configurable, and extra Req options can be injected:

      config :kiln_cms, KilnCMS.Storage.S3,
        connect_timeout_ms: 5_000,
        receive_timeout_ms: 30_000,
        req_options: [...]

  `req_options` is applied last (the test env uses it to route requests through a
  `Req.Test` stub), so it can override the defaults if needed.

  ## A site's own store (#1559)

  A request built from a site's profile (`KilnCMS.Storage.SiteProfiles`) says
  so in its `http_opts` (`site_storage: true`), with the address its endpoint
  was resolved to (`pinned_address:`). Such a request connects to that
  address, not to whatever the name resolves to by now, with SNI and
  certificate verification pointed back at the name — `KilnCMS.SafeFetch`'s
  pinning, reused rather than restated. The signed `host` header ExAws already
  put on the request is what the store sees, so the signature still matches.
  And it follows no redirect: a redirect is a fresh resolution the pin never
  sees, and a store has no reason to send one.

  ## A backup destination's store (#2221)

  `KilnCMS.Backups.Destination.S3` asks for the same pinning with
  `pinned: true` (and `pinned_address:`), and may pass its own
  `receive_timeout:` and `req_options:`. Those `req_options` apply after this
  module's config, so the test env can route a backup store's requests to a
  `Req.Test` stub of their own.
  """
  @behaviour ExAws.Request.HttpClient

  @default_connect_timeout_ms 5_000
  @default_receive_timeout_ms 30_000

  @impl true
  def request(method, url, body, headers, http_opts) do
    case KilnCMS.Crypto.TLS.plaintext_refusal(tls_link(http_opts), url) do
      nil -> send_request(method, url, body, headers, http_opts)
      refusal -> {:error, %{reason: {:refused, refusal}}}
    end
  end

  defp send_request(method, url, body, headers, http_opts) do
    case Req.request(Req.new(build_options(method, url, body, headers, http_opts))) do
      {:ok, response} ->
        {:ok,
         %{
           status_code: response.status,
           headers: Req.get_headers_list(response),
           body: response.body
         }}

      # ExAws logs the reason and hands it on, and the client quotes a header
      # it won't send, such as a session token.
      {:error, reason} ->
        {:error, %{reason: KilnCMS.FetchError.strip(reason)}}
    end
  end

  # Build the Req options, including bounded connect/receive timeouts (#222).
  # Public for testing that the timeouts are always present.
  @doc false
  def build_options(method, url, body, headers, http_opts) do
    config = Application.get_env(:kiln_cms, KilnCMS.Storage.S3, [])
    connect_timeout = Keyword.get(config, :connect_timeout_ms, @default_connect_timeout_ms)

    link = tls_link(http_opts)

    [method: method, url: url, body: body, headers: headers, decode_body: false, retry: false]
    |> Keyword.merge(
      connect_options: [timeout: connect_timeout] ++ KilnCMS.Crypto.TLS.req_transport(link, url),
      receive_timeout: Keyword.get(config, :receive_timeout_ms, @default_receive_timeout_ms)
    )
    |> Keyword.merge(site_options(url, http_opts, connect_timeout, link))
    |> Keyword.merge(Keyword.get(config, :req_options, []))
    |> Keyword.merge(caller_options(http_opts))
    |> then(&KilnCMS.Crypto.TLS.req_finalize(link, url, &1))
  end

  # A backup destination's own bound and Req options, over the config's.
  defp caller_options(http_opts) when is_list(http_opts) do
    http_opts
    |> Keyword.take([:receive_timeout])
    |> Keyword.merge(Keyword.get(http_opts, :req_options, []))
  end

  defp caller_options(_http_opts), do: []

  # See "A site's own store" above. `pinned_address: nil` is the not-pinning
  # case (`allow_private_hosts`, or DNS resolution off in the test env): the URL
  # as given, still without redirects.
  defp site_options(url, http_opts, connect_timeout, link) when is_list(http_opts) do
    if Keyword.get(http_opts, :site_storage) == true or Keyword.get(http_opts, :pinned) == true do
      url
      |> KilnCMS.SafeFetch.connect_target(
        Keyword.get(http_opts, :pinned_address),
        connect_timeout,
        link
      )
      |> Keyword.put(:redirect, false)
    else
      []
    end
  end

  defp site_options(_url, _http_opts, _connect_timeout, _link), do: []

  # The `KilnCMS.Crypto.TLS` link: what the caller names (a backup
  # destination passes `:backups`), else a site's own store or the operator's.
  # An unknown name raises there rather than falling back to `:storage`.
  defp tls_link(http_opts) when is_list(http_opts) do
    cond do
      Keyword.has_key?(http_opts, :tls_link) -> Keyword.fetch!(http_opts, :tls_link)
      Keyword.get(http_opts, :site_storage) == true -> :storage_site
      true -> :storage
    end
  end

  defp tls_link(_http_opts), do: :storage
end
