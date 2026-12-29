defmodule KilnCMS.Webhooks.SafeUrl do
  @moduledoc """
  Validates outbound webhook target URLs to reduce SSRF risk.

  Rejects private/link-local/metadata addresses, loopback hostnames, and
  (in production) non-HTTPS schemes. Optionally resolves hostnames and
  rejects any answer that maps to a blocked address.

  Messages are returned untranslated; `dgettext_noop/2` only puts them in the
  catalog, for the forms that show them (`translate_error/1`).
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @blocked_hostnames ~w(
    localhost
    metadata.google.internal
    metadata.goog
  )

  @doc """
  Returns `:ok` when `url` is an acceptable webhook target, or
  `{:error, message}` with a human-readable reason.
  """
  @spec validate(String.t()) :: :ok | {:error, String.t()}
  def validate(url) when is_binary(url) do
    url = String.trim(url)

    with %URI{} = uri <- parse_uri(url),
         :ok <- validate_scheme(uri.scheme),
         host when is_binary(host) and host != "" <- uri.host,
         :ok <- validate_host(host),
         :ok <- validate_resolved(host) do
      :ok
    else
      nil -> {:error, dgettext_noop("errors", "must be a valid URL with a host")}
      "" -> {:error, dgettext_noop("errors", "must be a valid URL with a host")}
      {:error, message} -> {:error, message}
    end
  end

  def validate(_), do: {:error, dgettext_noop("errors", "must be a valid URL with a host")}

  @doc """
  Whether an HTTP client would send a request for the path and query of
  `url`: `:ok`, or `{:error, message}` when they hold a character that has to
  be percent-encoded (a space, `|`, `{`, anything outside ASCII) or a `%` that
  starts no encoding.

  Mint's own rule, which it applies when a request is made: every byte is a
  valid percent-encoding or passes `URI.char_unescaped?/1`. For a URL that is
  being saved, so that what no delivery could use is refused there. Not part
  of `validate/1`: a URL saved before the rule must not start to fail there.
  """
  @spec validate_target(String.t()) :: :ok | {:error, String.t()}
  def validate_target(url) when is_binary(url) do
    %URI{path: path, query: query} = url |> String.trim() |> URI.parse()

    if sendable?(path || "") and sendable?(query || ""),
      do: :ok,
      else:
        {:error,
         dgettext_noop(
           "errors",
           "has a character in its path or query that must be percent-encoded"
         )}
  end

  @hex ~c"0123456789abcdefABCDEF"

  defp sendable?(<<?%, a, b, rest::binary>>) when a in @hex and b in @hex, do: sendable?(rest)
  defp sendable?(<<byte, rest::binary>>), do: URI.char_unescaped?(byte) and sendable?(rest)
  defp sendable?(<<>>), do: true

  @doc """
  Like `validate/1`, but also resolves the host and returns the single validated
  IP address to connect to.

  The caller must connect to *this* address (preserving the original `Host`
  header and TLS SNI) rather than letting the HTTP client re-resolve the name.
  Re-resolution opens a DNS-rebinding / TOCTOU window: an attacker controlling
  the target's DNS can answer with a public IP during validation and a
  private/metadata IP at connect time. Pinning the resolved address closes it.

  Returns `{:ok, address}` with an `:inet.ip_address()` tuple, `{:ok, nil}` when
  DNS resolution is disabled (test env — the caller then uses the original URL),
  or `{:error, message}`.
  """
  @spec resolve_pinned(String.t()) ::
          {:ok, :inet.ip_address() | nil} | {:error, String.t()}
  def resolve_pinned(url) when is_binary(url) do
    url = String.trim(url)

    with %URI{} = uri <- parse_uri(url),
         :ok <- validate_scheme(uri.scheme),
         host when is_binary(host) and host != "" <- uri.host,
         :ok <- validate_host(host) do
      pin_address(host)
    else
      nil -> {:error, dgettext_noop("errors", "must be a valid URL with a host")}
      "" -> {:error, dgettext_noop("errors", "must be a valid URL with a host")}
      {:error, message} -> {:error, message}
    end
  end

  def resolve_pinned(_), do: {:error, dgettext_noop("errors", "must be a valid URL with a host")}

  @doc """
  `resolve_pinned/1` for a bare host rather than a URL — for a connection that
  is not HTTP, such as a site's SMTP relay (`KilnCMS.Mail.SiteRelay`), where
  there is no scheme to check and the port comes from its own field.

  Same rules and the same return shape: the one validated address to connect
  to, `{:ok, nil}` when DNS resolution is disabled (test env) and the host is a
  name, or `{:error, message}`.
  """
  @spec resolve_host_pinned(String.t()) ::
          {:ok, :inet.ip_address() | nil} | {:error, String.t()}
  def resolve_host_pinned(host) when is_binary(host) do
    case String.trim(host) do
      "" ->
        {:error, "must be a host name"}

      host ->
        with :ok <- validate_host(host), do: pin_address(host)
    end
  end

  def resolve_host_pinned(_), do: {:error, "must be a host name"}

  @doc """
  Every address `host` resolves to, under this module's resolver and DNS
  timeout, without judging them: `{:ok, addresses}`, `:no_dns` when DNS
  resolution is disabled (test env), or `{:error, message}`. For a caller
  with rules of its own about which addresses it may reach (a backup
  destination's `BACKUP_S3_PRIVATE_HOSTS`, #2221), applied with
  `blocked_address?/1`.
  """
  @spec lookup(String.t()) :: {:ok, [:inet.ip_address()]} | :no_dns | {:error, String.t()}
  def lookup(host) when is_binary(host) do
    base = host |> String.trim() |> String.downcase() |> host_only()

    cond do
      ip_literal?(base) ->
        {:ok, address} = :inet.parse_address(String.to_charlist(base))
        {:ok, [address]}

      not resolve_dns?() ->
        :no_dns

      true ->
        case resolve_addresses(base) do
          {:ok, []} -> {:error, dgettext_noop("errors", "hostname could not be resolved")}
          {:ok, addresses} -> {:ok, addresses}
          {:error, :timeout} -> {:error, dgettext_noop("errors", "hostname resolution timed out")}
          {:error, _reason} -> {:error, dgettext_noop("errors", "hostname could not be resolved")}
        end
    end
  end

  # Resolve the host to the one address the caller should pin to. IP literals
  # pin to themselves; hostnames resolve once here (and every answer must be
  # safe, matching `validate/1`'s all-or-nothing check). When DNS resolution is
  # disabled (test env), return `nil` so the caller falls back to the raw URL.
  defp pin_address(host) do
    base = host |> String.downcase() |> host_only()

    cond do
      ip_literal?(base) -> pin_literal(base)
      not resolve_dns?() -> {:ok, nil}
      true -> base |> resolve_addresses() |> pin_resolved()
    end
  end

  defp pin_literal(base) do
    {:ok, address} = :inet.parse_address(String.to_charlist(base))

    if blocked_address?(address),
      do: {:error, dgettext_noop("errors", "must not target private or link-local addresses")},
      else: {:ok, address}
  end

  defp pin_resolved({:ok, []}),
    do: {:error, dgettext_noop("errors", "hostname could not be resolved")}

  defp pin_resolved({:ok, addresses}) do
    if Enum.any?(addresses, &blocked_ip?/1),
      do:
        {:error, dgettext_noop("errors", "must not resolve to a private or link-local address")},
      else: {:ok, hd(addresses)}
  end

  defp pin_resolved({:error, :timeout}),
    do: {:error, dgettext_noop("errors", "hostname resolution timed out")}

  defp pin_resolved({:error, _}),
    do: {:error, dgettext_noop("errors", "hostname could not be resolved")}

  defp parse_uri(url) do
    case URI.parse(url) do
      %URI{host: host} = uri when is_binary(host) -> uri
      _ -> nil
    end
  end

  defp validate_scheme(scheme) do
    cond do
      scheme in allowed_schemes() -> :ok
      require_https?() -> {:error, dgettext_noop("errors", "must use HTTPS")}
      true -> {:error, dgettext_noop("errors", "must use HTTP or HTTPS")}
    end
  end

  defp validate_host(host) do
    host = String.downcase(host)
    base = host_only(host)

    cond do
      base in @blocked_hostnames ->
        {:error, dgettext_noop("errors", "must not target loopback or internal hostnames")}

      String.ends_with?(base, ".local") ->
        {:error, dgettext_noop("errors", "must not target .local hostnames")}

      String.ends_with?(base, ".internal") ->
        {:error, dgettext_noop("errors", "must not target .internal hostnames")}

      ip_literal?(base) ->
        if blocked_ip?(base),
          do:
            {:error, dgettext_noop("errors", "must not target private or link-local addresses")},
          else: :ok

      true ->
        :ok
    end
  end

  defp validate_resolved(host) do
    if resolve_dns?(), do: validate_resolved_dns(host), else: :ok
  end

  defp validate_resolved_dns(host) do
    host
    |> String.downcase()
    |> host_only()
    |> resolve_addresses()
    |> check_resolved_addresses()
  end

  defp host_only(host) do
    cond do
      String.starts_with?(host, "[") ->
        host |> String.trim_leading("[") |> String.split("]") |> hd()

      String.contains?(host, ":") and length(String.split(host, ":")) > 2 ->
        host

      true ->
        host |> String.split(":") |> hd()
    end
  end

  defp check_resolved_addresses({:ok, addresses}) do
    if Enum.any?(addresses, &blocked_ip?/1),
      do:
        {:error, dgettext_noop("errors", "must not resolve to a private or link-local address")},
      else: :ok
  end

  defp check_resolved_addresses({:error, :timeout}),
    do: {:error, dgettext_noop("errors", "hostname resolution timed out")}

  defp check_resolved_addresses({:error, _}),
    do: {:error, dgettext_noop("errors", "hostname could not be resolved")}

  # Resolve in a supervised task with a hard timeout (#223): `:inet.gethostbyname`
  # blocks for the resolver's full timeout, so a slow/firewalled/NXDOMAIN target
  # would otherwise tie up the DeliveryWorker (Oban) for seconds per attempt.
  defp resolve_addresses(host) do
    charlist = String.to_charlist(host)
    resolver = resolver()
    task = Task.async(fn -> resolver.(charlist) end)

    case Task.yield(task, dns_timeout_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, {:hostent, _name, _aliases, _addrtype, _length, addresses}}} ->
        {:ok, Enum.map(addresses, &normalize_address/1)}

      {:ok, {:error, reason}} ->
        {:error, reason}

      # Task.yield timed out (and shutdown returned nil) — treat as a resolution
      # timeout so the webhook fails validation fast instead of blocking.
      _ ->
        {:error, :timeout}
    end
  end

  defp normalize_address({_, _, _, _} = tuple), do: tuple
  defp normalize_address({a, b, c, d, e, f, g, h}), do: {a, b, c, d, e, f, g, h}

  defp ip_literal?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp blocked_ip?(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> blocked_address?(address)
      _ -> false
    end
  end

  defp blocked_ip?(address), do: blocked_address?(address)

  @doc """
  Whether `address` (an `:inet.ip_address()` tuple) is one this module never
  connects to: private, loopback, link-local, multicast, reserved, or an
  IPv6 form that tunnels or maps to one of those.
  """
  @spec blocked_address?(:inet.ip_address()) :: boolean()
  # IPv4
  def blocked_address?({a, b, c, _}), do: ipv4_blocked?(a, b, c)

  # IPv6 loopback (::1) and unspecified (::) — match before the generic mapped clauses
  def blocked_address?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def blocked_address?({0, 0, 0, 0, 0, 0, 0, 0}), do: true

  # IPv4-mapped ::ffff:a.b.c.d → re-check under the IPv4 rules
  def blocked_address?({0, 0, 0, 0, 0, 0xFFFF, g7, g8}),
    do: blocked_address?(v4_from_groups(g7, g8))

  # IPv4-compatible ::a.b.c.d (deprecated) → re-check under the IPv4 rules
  def blocked_address?({0, 0, 0, 0, 0, 0, g7, g8}),
    do: blocked_address?(v4_from_groups(g7, g8))

  # IPv6 ULA fc00::/7 (first 7 bits == 1111110)
  def blocked_address?({g1, _, _, _, _, _, _, _})
      when Bitwise.band(g1, 0xFE00) == 0xFC00,
      do: true

  # IPv6 link-local fe80::/10 (first 10 bits == 1111111010)
  def blocked_address?({g1, _, _, _, _, _, _, _})
      when Bitwise.band(g1, 0xFFC0) == 0xFE80,
      do: true

  # NAT64 64:ff9b::/96 (RFC 6052): a translator forwards it to the IPv4
  # address in the last 32 bits, so that address decides. On a NAT64 network
  # `[64:ff9b::a00:5]` is `10.0.0.5`.
  def blocked_address?({0x64, 0xFF9B, 0, 0, 0, 0, g7, g8}),
    do: blocked_address?(v4_from_groups(g7, g8))

  # Local-use NAT64 64:ff9b:1::/48 (RFC 8215): never a public destination.
  def blocked_address?({0x64, 0xFF9B, 1, _, _, _, _, _}), do: true

  # 6to4 2002::/16 (RFC 3056): the next 32 bits are the IPv4 address of the
  # relay the packet is tunnelled to.
  def blocked_address?({0x2002, g2, g3, _, _, _, _, _}),
    do: blocked_address?(v4_from_groups(g2, g3))

  # Teredo 2001::/32 (tunnels to an obfuscated IPv4 address) and the
  # documentation range 2001:db8::/32: neither is a real destination.
  def blocked_address?({0x2001, g2, _, _, _, _, _, _}) when g2 in [0, 0xDB8], do: true

  # IPv6 multicast ff00::/8
  def blocked_address?({g1, _, _, _, _, _, _, _})
      when Bitwise.band(g1, 0xFF00) == 0xFF00,
      do: true

  def blocked_address?(_), do: false

  # The RFC 6890 special-purpose registry, as one clause per range rather than
  # one boolean expression: the expression form crossed credo's complexity
  # ceiling, and a table of heads reads like the registry it mirrors.
  # 0/8 · 10/8 · 127/8
  defp ipv4_blocked?(a, _b, _c) when a in [0, 10, 127], do: true
  # 224/4 multicast · 240/4 reserved, broadcast included
  defp ipv4_blocked?(a, _b, _c) when a >= 224, do: true
  # 100.64/10 shared CGN
  defp ipv4_blocked?(100, b, _c) when b in 64..127, do: true
  # 169.254/16 link-local
  defp ipv4_blocked?(169, 254, _c), do: true
  # 172.16/12 private
  defp ipv4_blocked?(172, b, _c) when b in 16..31, do: true
  # 192.168/16 private
  defp ipv4_blocked?(192, 168, _c), do: true
  # 192.0.0/24 IETF protocol assignments · 192.0.2/24 TEST-NET-1
  defp ipv4_blocked?(192, 0, c) when c in [0, 2], do: true
  # 198.18/15 benchmarking
  defp ipv4_blocked?(198, b, _c) when b in 18..19, do: true
  # 198.51.100/24 TEST-NET-2
  defp ipv4_blocked?(198, 51, 100), do: true
  # 203.0.113/24 TEST-NET-3
  defp ipv4_blocked?(203, 0, 113), do: true
  defp ipv4_blocked?(_a, _b, _c), do: false

  # Split two 16-bit IPv6 groups into the embedded IPv4 4-tuple.
  defp v4_from_groups(g7, g8) do
    {Bitwise.bsr(g7, 8), Bitwise.band(g7, 0xFF), Bitwise.bsr(g8, 8), Bitwise.band(g8, 0xFF)}
  end

  defp allowed_schemes do
    if require_https?(), do: ["https"], else: ["http", "https"]
  end

  defp require_https? do
    config() |> Keyword.get(:require_https, false)
  end

  defp resolve_dns? do
    config() |> Keyword.get(:resolve_dns, true)
  end

  # Max time to wait for hostname resolution before failing validation (#223).
  defp dns_timeout_ms do
    config() |> Keyword.get(:dns_timeout_ms, 3_000)
  end

  # The DNS lookup itself, `:inet.gethostbyname/1`-shaped. Configurable so
  # tests can stub resolution instead of depending on live DNS.
  defp resolver do
    config() |> Keyword.get(:resolver, &:inet.gethostbyname/1)
  end

  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
