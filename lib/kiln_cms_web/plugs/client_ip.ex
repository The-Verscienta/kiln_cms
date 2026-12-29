defmodule KilnCMSWeb.Plugs.ClientIp do
  @moduledoc """
  Rewrites `conn.remote_ip` to the real client IP parsed from the request's
  forwarding headers when it arrives through a **trusted** reverse proxy, so
  IP-based rate limiting (`KilnCMSWeb.Plugs.RateLimit`) keys on the client rather
  than the proxy address.

  Trusted proxy CIDRs come from `config :kiln_cms, :trusted_proxies` (set via the
  `TRUSTED_PROXIES` env var in `config/runtime.exs`). When none are configured
  this is a no-op and `remote_ip` stays the direct peer — the correct behaviour
  for an internet-facing deployment where `X-Forwarded-For` is attacker-spoofable.

  ## With `TRUSTED_PROXIES` set: one list, one header (ADR 0123)

  An address is a proxy only when `TRUSTED_PROXIES` lists it. Private and
  loopback ranges are not proxies unless listed.

    1. The connecting peer must be listed. Otherwise no forwarding header is
       read and the peer stands.
    2. One header is read: the one `TRUSTED_PROXY_HEADER` names
       (`proxy_header_setting/1`), `X-Forwarded-For` by default. The others are
       never read for an address, whatever they hold.
    3. A list header (`x-forwarded-for`, `forwarded`) is walked from the right,
       over all its copies in the order they arrived. Listed addresses are
       skipped, and the first other entry decides. If that entry is not an
       address there is **no client**: the walk never moves further left, where
       the values are the client's own. A single-value header (`x-real-ip`,
       `x-client-ip`) must arrive once and hold one unlisted address.

  An entry may carry a port (`203.0.113.7:443`, `[2001:db8::7]:443`), and an
  IPv4-mapped IPv6 address is read as the IPv4 address it carries. At most
  `max_entries/0` entries are read.

  ## No client: the peer stands, and access is refused

  When the peer is a listed proxy and names no client (the header is missing,
  unreadable or lists only proxies), or an honoured `CLIENT_IP_HEADER` is
  missing or unreadable, `conn.remote_ip` and `resolve/2` keep the peer. That
  is right for a rate-limit bucket, where too coarse is safe. It is wrong for a
  check that admits by address, because the proxy may sit inside the admitted
  range. So `call/2` marks the conn and `access_ip/1` answers `nil`, as
  `socket_client/2` does for a socket. The admin allowlist, an API key's
  networks and an updater credential's networks read `access_ip/1`, never
  `conn.remote_ip`.

  The same holds while `TRUSTED_PROXIES` is set and a request with a forwarding
  header arrives from an address it does not list (or the list does not parse),
  and while `CLIENT_IP_HEADER` is set but refused and no list is in effect: that
  is most likely a proxy the settings are missing, so its address admits no one.
  With neither variable set the peer is the client, whatever it sends.

  ## No proxy, stated: `TRUSTED_PROXIES=none`

  An unset list says nothing: a deployment behind an undeclared proxy and one
  that clients reach directly look the same, so `untrusted_forwarding?/1` is
  true for every forwarded request and callers such as
  `KilnCMS.Security.ScannerGuard` leave it alone. `none`, as the whole value
  (stored as `["none"]`, which no list reader takes for a range), says which of
  the two it is: clients connect to Kiln directly. A forwarding header is then
  the client's own noise. The peer is the client, over HTTP and on a socket,
  `untrusted_forwarding?/1` is false, and the warning below about an unset list
  is not logged. No header is believed, as with an unset list.

  It is wrong behind any proxy, a CDN or load balancer with a public address
  included: the proxy then counts as one client. A forwarding header from a
  loopback or private peer is nearly always that mistake, and is logged once per
  node. From a public peer nothing tells the two apart.

  `CLIENT_IP_HEADER` keeps its precedence. Honoured, it decides. Refused, it
  contradicts `none`, since one says there is a proxy and the other that there
  is none, so a forwarded request has no client, as in the section above.

  ## A platform's own client-address header (#1548)

  Fly.io, Railway and DigitalOcean App Platform document no address range for
  their proxies, so `TRUSTED_PROXIES` cannot be set there without guessing
  (and on App Platform `X-Forwarded-For` carries the ingress address, not the
  client's). Each proxy does write the client address into a header of its
  own: `Fly-Client-IP`, `X-Real-IP` (Railway) and `do-connecting-ip`.

  `CLIENT_IP_HEADER` names one of those three. It trusts a request header with
  no peer check, which is safe only where every request reaches the app
  through that platform's proxy, which sets or overwrites the header. So it is
  honoured only when the environment variables that platform's runtime sets
  are present too (`header_setting/1`); anywhere else it is refused, logged
  once, and no address comes from it (see "No client" above). When honoured it takes
  precedence over `TRUSTED_PROXIES`, which is then not consulted at all: a
  request without the header, with two copies of it, or with something other
  than one address in it has no client (see above).

  ## Sockets: the endpoint's copy (#2494, ADR 0115)

  A socket's `connect_info` carries only `x-` headers, so `Fly-Client-IP` and
  `do-connecting-ip` never reach a `/live`, `/ws/collab` or `/ws/bridge`
  handshake, and `plug :socket_dispatch` runs before any plug of the app's.
  So `KilnCMSWeb.Endpoint.call/2`, ahead of the whole pipeline, calls
  `forward_platform_header/1`: it removes every client-supplied
  `x-kiln-client-ip` header on every request, then, only while
  `CLIENT_IP_HEADER` is honoured (`header_setting/1`, no second trust rule),
  copies the platform header's value into it. The socket readers (`resolve/2`,
  `socket_client/2`) fall back to that copy; `call/2` never reads it, so the
  plug on its own can't be handed an address by a client.

  A handshake that arrives without the copy (the platform header was missing)
  keys rate-limit buckets on the peer, as before, and `socket_client/2`
  answers `nil`: the socket can't vouch for the client.

  ## Sockets: the endpoint's marker (ADR 0123)

  For the same reason a socket can't see that a request carried `Forwarded:`.
  `mark_forwarding/1`, called next to the copy, strips every client-supplied
  `x-kiln-forwarded` header and adds its own: `1` when the request carried any
  header the detection below knows, `0` when it carried none, whatever the
  configuration. Only the socket readers use it, and only to decide whether an
  address may be the client's; it never names one, and no warning counts it.
  Without it the transport was reached some other way than through
  `KilnCMSWeb.Endpoint.call/2`: where a proxy is configured, that reads as "a
  forwarding header was sent", so an unlisted peer admits no one.

  The endpoint builds plug `init/1` at compile time, while the proxy list is only
  known at runtime; the list is therefore parsed on first use and cached.

  ## The unset-behind-a-proxy trap (#564)

  Leaving `TRUSTED_PROXIES` unset is right when the app is internet-facing and
  wrong when it is not, and the two are indistinguishable from config alone.
  Behind a reverse proxy with it unset, every request carries the *proxy's*
  address, so every rate-limit bucket collapses into one counter for the
  entire internet:

    * **availability** — one noisy client exhausts the bucket for everyone;
      `:auth` is 40/min and `:form` is 20/min *in total*, across all users;
    * **security** — per-IP brute-force protection on `/api/auth/sign_in` and
      `/sign-in` stops being per-IP, so the control is not doing what the threat
      model says it does.

  Nothing errors, which is what makes it a trap: the deployment that most needs
  the control is exactly the one where it silently degrades. So the first time a
  request arrives carrying a forwarding header while no proxies are trusted, this
  logs a warning naming the variable — the request itself is the only reliable
  evidence that there is a proxy in front, which a boot-time check cannot have.

  The detection covers every common forwarding header (`RemoteIp`'s default
  set), not just `X-Forwarded-For`: a proxy that sets only `X-Real-IP` or the RFC 7239
  `Forwarded:` collapses the buckets identically, so warning on one header alone
  would stay silent for exactly the deployments it exists to catch.

  Logged once per node in the steady state: a repeat every request would hand
  anyone who can set a header a log-volume amplifier, and this plug runs before
  the rate limiter. The latch is check-then-set without synchronisation, so
  requests already in flight when the first one warns may each log — bounded by
  concurrency, and not worth a lock (`:persistent_term.put/2` with an unchanged
  value is free, so the duplicates cost log lines and nothing else).

  Four more warnings, each once per node and none quoting a header's value or an
  address, cover a list or header setting that does not match the proxy:

    * a listed proxy sends no `TRUSTED_PROXY_HEADER` header but does send another;
    * a listed proxy sends that header and it names no client, usually because
      the list covers the visitors' own range;
    * that header and another one name different clients;
    * an unlisted peer sends that header (once per kind of address).

  A listed peer that sends no forwarding header at all is not reported: a load
  balancer's health check looks exactly like that.
  """
  @behaviour Plug

  require Logger

  alias KilnCMS.Security.Cidr

  @warned_key {__MODULE__, :warned_untrusted_forwarding?}
  @bad_proxies_key {__MODULE__, :warned_bad_proxies?}
  @bad_proxy_header_key {__MODULE__, :warned_bad_proxy_header?}
  @header_absent_key {__MODULE__, :warned_proxy_header_absent?}
  @header_unnamed_key {__MODULE__, :warned_proxy_header_names_nobody?}
  @header_conflict_key {__MODULE__, :warned_proxy_header_conflict?}
  @unlisted_peer_key {__MODULE__, :warned_unlisted_peer?}
  @not_direct_key {__MODULE__, :warned_not_direct?}

  # `TRUSTED_PROXIES=none` as `config/runtime/prod/web.exs` stores it: the one
  # entry of the list. Not an address, so a reader that only asks "is this
  # address listed?" answers no for every address.
  @direct "none"

  # One latch each, so a stranger's public address can't use up the line about a
  # private hop the list is missing.
  @address_kinds ["loopback", "private", "public", "special-purpose or unknown"]

  # What `call/2` learned about the client, for `access_ip/1` and
  # `untrusted_forwarding?/1`: by the time either is asked, `remote_ip` no
  # longer says which peer connected.
  @private :kiln_client_ip

  # The headers `TRUSTED_PROXY_HEADER` may name, and how each is read.
  @default_proxy_header "x-forwarded-for"
  @list_headers ["x-forwarded-for", "forwarded"]
  @single_headers ["x-real-ip", "x-client-ip"]
  @proxy_headers @list_headers ++ @single_headers

  # Entries read from the right of a list header. A real chain is a handful of
  # hops; past this the header names no client.
  @max_entries 32

  # Detection only, never what is believed: any of these says there is a proxy in
  # front. Read from `RemoteIp` rather than restated, so a `remote_ip` bump that
  # adds a header widens it.
  @forwarding_headers RemoteIp.Options.default(:headers)

  @refused_header_key {__MODULE__, :warned_refused_header?}

  # The app-owned copy of the platform's client-address header, the one name a
  # socket handshake can see (#2494). Never trusted from a client: the endpoint
  # removes every copy a request arrives with before anything reads it.
  @socket_header "x-kiln-client-ip"

  # The app-owned "this request carried a forwarding header" for a socket, `1` or
  # `0` (`mark_forwarding/1`). Never trusted from a client, like the copy above.
  @forwarded_marker "x-kiln-forwarded"

  # The one-click platforms whose proxy puts the client address in a header of
  # its own (#1548), and the environment variables that platform's runtime sets
  # in every container. `CLIENT_IP_HEADER` is honoured only when ALL of that
  # platform's markers are present, so a value copied into a deployment
  # anywhere else — where any client could send the header and pick its own
  # rate-limit bucket — does nothing but log.
  #
  # Render is absent on purpose: it documents no such header. Its
  # `True-Client-IP` comes from the Cloudflare layer in front of it, which
  # Render does not promise to keep.
  @platform_headers %{
    # Set by Fly Proxy on every request it forwards; Fly sets both variables
    # in every Machine.
    "fly-client-ip" => {"Fly.io", ["FLY_APP_NAME", "FLY_MACHINE_ID"]},
    # Railway's edge sets X-Real-IP, overwriting a client's own; Railway sets
    # both variables in every deployment.
    "x-real-ip" => {"Railway", ["RAILWAY_SERVICE_ID", "RAILWAY_ENVIRONMENT_ID"]},
    # App Platform injects no variable of its own, so the marker is the
    # app-wide `${APP_ID}` binding, which only App Platform resolves.
    # `.do/app.yaml` binds it; `header_setting/1` also requires it to be a UUID,
    # so a hand-typed placeholder does not pass.
    "do-connecting-ip" => {"DigitalOcean App Platform", ["APP_ID"]}
  }

  @impl true
  def init(_opts), do: []

  @impl true
  def call(conn, _opts) do
    found = locate(conn.req_headers, conn.remote_ip, :http)

    Plug.Conn.put_private(%{conn | remote_ip: found.address}, @private, %{
      unresolved?: is_nil(found.client),
      untrusted?: found.untrusted?
    })
  end

  @doc """
  The client address an access decision may rely on, or `nil` when the request
  cannot say who the client is ("No client" in the moduledoc). HTTP's
  counterpart of `socket_client/2`. A check that admits by address reads this,
  never `conn.remote_ip`, which is then a proxy's.

  A conn that never went through this plug answers its `remote_ip`.
  """
  @spec access_ip(Plug.Conn.t()) :: :inet.ip_address() | nil
  def access_ip(%Plug.Conn{private: %{@private => %{unresolved?: true}}}), do: nil
  def access_ip(%Plug.Conn{remote_ip: remote_ip}), do: remote_ip

  @doc """
  The client address for a connection that has no `Plug.Conn` — a socket
  handshake, whose `connect_info` carries `:peer_data` and `:x_headers` but
  nothing this plug can rewrite (#715).

  Same rule as `call/2` and deliberately so (both are `locate/3`): two copies of
  "when do we believe `X-Forwarded-For`" that drift would give the socket a
  different client identity than the HTTP request that preceded it, and the
  whole point of sharing a bucket is that they agree.

  One narrowing worth knowing: `Phoenix.LiveView`'s `:x_headers` is exactly the
  headers whose name starts with `x-`, so the RFC 7239 `Forwarded:` header
  cannot reach here. With `TRUSTED_PROXY_HEADER=forwarded`, socket buckets
  therefore key on the proxy address. That is the safe direction (a bucket too
  coarse, never one attributed to a spoofed address), and it is the transport's
  limit, not a choice made here.

  Returns `nil` only when there is no peer address and no client — which the
  endpoint's `connect_info` makes impossible for `/live`, so a `nil` means the
  transport was reconfigured and callers should treat it as one unknown client
  rather than as "no limit applies".
  """
  @spec resolve([{String.t(), String.t()}], :inet.ip_address() | nil) ::
          :inet.ip_address() | nil
  def resolve(x_headers, peer_address), do: locate(x_headers, peer_address, :socket).address

  @doc """
  The client address a socket can vouch for, or `nil` when the socket cannot
  see the client at all (#2248).

  `resolve/2` always answers, falling back to the peer: right for a rate-limit
  bucket (too coarse is safe), wrong for an access check, where the proxy's
  address is not the visitor's. This answers `nil` instead, in the cases "No
  client" in the moduledoc lists. Two are a socket's own:

    * `CLIENT_IP_HEADER` names a header a socket never receives
      (`Fly-Client-IP`, `do-connecting-ip`: `:x_headers` carries only `x-`
      headers) and the endpoint's copy of it (`forward_platform_header/1`) is
      missing, because the request carried no usable platform header;
    * `TRUSTED_PROXY_HEADER` is `forwarded`, which no socket receives, and the
      peer is a listed proxy.

  Otherwise it is `resolve/2`'s answer: the same trust rule as HTTP.
  `socket_access/2` says which kind of `nil` it is.
  """
  @spec socket_client([{String.t(), String.t()}], :inet.ip_address() | nil) ::
          :inet.ip_address() | nil
  def socket_client(x_headers, peer_address), do: locate(x_headers, peer_address, :socket).client

  @doc """
  `socket_client/2`, with the two reasons for "no client" told apart, for a
  caller that has other evidence of who is there (the admin allowlist's page
  stamp):

    * `{:ok, address}`: the client;
    * `:unseen`: the handshake holds nothing to read the client from, which says
      nothing about the visitor. Other evidence may stand in;
    * `:refused`: the handshake shows the client can't be told: a forwarding
      header from a peer nothing trusts, or a listed proxy's header that names
      nobody. The visitor can bring that about, so nothing may stand in.
  """
  @spec socket_access([{String.t(), String.t()}], :inet.ip_address() | nil) ::
          {:ok, :inet.ip_address()} | :unseen | :refused
  def socket_access(x_headers, peer_address) do
    case locate(x_headers, peer_address, :socket) do
      %{client: nil, unseen?: true} -> :unseen
      %{client: nil} -> :refused
      %{client: client} -> {:ok, client}
    end
  end

  @doc "`socket_access/2` for a LiveView's handshake: `:unseen` off a connected root mount."
  @spec socket_access_from(Phoenix.LiveView.Socket.t()) ::
          {:ok, :inet.ip_address()} | :unseen | :refused
  def socket_access_from(socket) do
    case handshake(socket) do
      {x_headers, peer} -> socket_access(x_headers, peer)
      nil -> :unseen
    end
  end

  @doc """
  The client address a LiveView's handshake can vouch for (`socket_client/2`),
  and whether it arrived with a forwarding header nothing trusts
  (`untrusted_forwarding?/1`): `{ip, untrusted?}`. Only a connected root mount
  has a handshake to read; anywhere else the answer is `{nil, false}`.
  """
  @spec from_socket(Phoenix.LiveView.Socket.t()) :: {:inet.ip_address() | nil, boolean()}
  def from_socket(socket) do
    case handshake(socket) do
      {x_headers, peer} ->
        found = locate(x_headers, peer, :socket)
        {found.client, found.untrusted?}

      nil ->
        {nil, false}
    end
  end

  defp handshake(socket) do
    if Phoenix.LiveView.connected?(socket) and is_nil(socket.parent_pid) do
      x_headers = Phoenix.LiveView.get_connect_info(socket, :x_headers) || []

      peer =
        case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
          %{address: address} -> address
          _none -> nil
        end

      {x_headers, peer}
    end
  end

  # The one rule both doors share. `address` is what buckets and logs use and
  # falls back to the peer; `client` is what an access decision may use, `nil`
  # when the client is unknown; `untrusted?` is `untrusted_forwarding?/1`;
  # `unseen?` tells a `nil` client apart for `socket_access/2`.
  defp locate(headers, peer, transport) do
    case Application.get_env(:kiln_cms, :client_ip_header) do
      {:header, name} ->
        client = from_platform_header(headers, name, transport)
        found(client, peer, platform_values(headers, name, transport) == [])

      # Refused, but set: the operator expects a proxy in front.
      {:refused, _name, reason} ->
        warn_once(@refused_header_key, :error, fn -> reason end)
        locate_by_proxies(headers, peer, transport, true)

      _unset ->
        locate_by_proxies(headers, peer, transport, false)
    end
  end

  defp locate_by_proxies(headers, peer, transport, proxy_expected?) do
    case trusted_ranges() do
      :none ->
        warn_once_if_forwarded(headers)

        if proxy_expected?,
          do: not_a_proxy(headers, peer, transport),
          else: %{direct(peer) | untrusted?: forwarding(headers, transport) == :sent}

      :direct ->
        warn_if_not_direct(headers, peer)

        # A refused `CLIENT_IP_HEADER` says there is a proxy: the two settings
        # contradict each other, so a forwarded request has no client.
        if proxy_expected?, do: not_a_proxy(headers, peer, transport), else: direct(peer)

      {:error, readable} ->
        # Nothing is trusted, but a proxy was meant to be. The entries that do
        # parse still say which peers are not the visitor.
        found = not_a_proxy(headers, peer, transport)
        if listed?(peer, readable), do: %{found | client: nil}, else: found

      {:ok, ranges} ->
        if listed?(peer, ranges),
          do: from_listed_proxy(headers, peer, ranges, transport),
          else: from_unlisted_peer(headers, peer, transport)
    end
  end

  defp from_listed_proxy(headers, peer, ranges, transport) do
    header = proxy_header()

    headers
    |> from_proxy_header(header, ranges, transport)
    |> found(peer, header != :none and not present?(headers, header))
  end

  defp from_unlisted_peer(headers, peer, transport) do
    if present?(headers, proxy_header()), do: warn_unlisted_peer(peer)
    not_a_proxy(headers, peer, transport)
  end

  defp direct(peer),
    do: %{address: peer, client: peer, untrusted?: false, unseen?: is_nil(peer)}

  defp found({:ok, client}, _peer, _unseen?), do: direct(client)

  defp found(:none, peer, unseen?),
    do: %{address: peer, client: nil, untrusted?: false, unseen?: unseen?}

  # A peer no setting vouches for, where one expects a proxy: the client itself,
  # unless it forwards for someone, or a socket can't rule that out.
  defp not_a_proxy(headers, peer, transport) do
    case forwarding(headers, transport) do
      :none -> direct(peer)
      _sent_or_unknown -> %{direct(peer) | client: nil, untrusted?: true, unseen?: false}
    end
  end

  # Did the request carry a forwarding header? HTTP sees for itself. A socket
  # sees the `x-` ones and the endpoint's marker; without the marker it is
  # `:unknown`.
  defp forwarding(headers, transport) do
    cond do
      forwarded?(headers) -> :sent
      transport == :http -> :none
      true -> marked(values(headers, @forwarded_marker))
    end
  end

  defp marked(["1"]), do: :sent
  defp marked(["0"]), do: :none
  defp marked(_missing), do: :unknown

  # `:none` for a `TRUSTED_PROXY_HEADER` that names no supported header: none is
  # believed, and the client behind a listed proxy stays unknown.
  defp proxy_header do
    case Application.get_env(:kiln_cms, :trusted_proxy_header) do
      nil ->
        @default_proxy_header

      {:header, name} ->
        name

      {:refused, _value, reason} ->
        warn_once(@bad_proxy_header_key, :error, fn -> reason end)
        :none
    end
  end

  defp from_proxy_header(_headers, :none, _ranges, _transport), do: :none

  defp from_proxy_header(headers, header, ranges, transport) do
    client = named_client(headers, header, ranges)
    warn_if_header_absent(headers, header, transport)
    warn_if_names_nobody(headers, header, client)
    warn_if_headers_disagree(headers, header, client, ranges)
    client
  end

  # The client `header` names, `{:ok, address}`, or `:none`.
  defp named_client(headers, header, ranges) when header in @single_headers do
    with [value] <- values(headers, header),
         {:ok, address} <- entry_address(value),
         false <- listed?(address, ranges) do
      {:ok, address}
    else
      _none_or_several_or_a_proxy -> :none
    end
  end

  defp named_client(headers, header, ranges) do
    headers
    |> values(header)
    |> Enum.reverse()
    |> Stream.flat_map(&entries(header, &1))
    |> Stream.take(@max_entries)
    |> Enum.reduce_while(:none, fn entry, :none -> judge_hop(entry_address(entry), ranges) end)
  end

  defp judge_hop({:ok, address}, ranges),
    do: if(listed?(address, ranges), do: {:cont, :none}, else: {:halt, {:ok, address}})

  # Everything further left is unproven: stop, never skip.
  defp judge_hop(:error, _ranges), do: {:halt, :none}

  # One header value's entries, rightmost first.
  defp entries("x-forwarded-for", value), do: value |> String.split(",") |> Enum.reverse()

  defp entries("forwarded", value),
    do: value |> split_unquoted(?,) |> Enum.reverse() |> Enum.map(&forwarded_for/1)

  # The node of one RFC 7239 element (`for=192.0.2.60;proto=http`), or `nil`
  # when the element names none or is not well formed.
  defp forwarded_for(element) do
    pairs =
      element
      |> split_unquoted(?;)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&forwarded_pair/1)

    # An escape never appears in an address, and it is what would let a quoted
    # value elsewhere in the element shift where the element seems to begin.
    with false <- String.contains?(element, "\\"),
         false <- :error in pairs,
         [node] <- for({"for", node} <- pairs, do: node) do
      node
    else
      _not_one_node -> nil
    end
  end

  defp forwarded_pair(pair) do
    with [name, value] <- String.split(pair, "=", parts: 2),
         {:ok, value} <- unquoted(value) do
      {String.downcase(name), value}
    else
      _malformed -> :error
    end
  end

  defp unquoted("\"" <> rest) do
    case String.split(rest, "\"") do
      [value, ""] -> {:ok, value}
      _unbalanced -> :error
    end
  end

  defp unquoted(value), do: if(String.contains?(value, "\""), do: :error, else: {:ok, value})

  # Splits on `separator` outside double quotes, reading from the RIGHT: the
  # rightmost element is the proxy's own, so a stray quote a client sent further
  # left cannot change where it begins.
  defp split_unquoted(value, separator) do
    {parts, current, _quoted?} =
      value
      |> :binary.bin_to_list()
      |> List.foldr({[], [], false}, fn
        ?", {parts, current, quoted?} -> {parts, [?" | current], not quoted?}
        ^separator, {parts, current, false} -> {[current | parts], [], false}
        byte, {parts, current, quoted?} -> {parts, [byte | current], quoted?}
      end)

    Enum.map([current | parts], &:binary.list_to_bin/1)
  end

  # `ip`, `ip:port`, `[v6]` or `[v6]:port`.
  defp entry_address(nil), do: :error

  defp entry_address(entry) do
    case String.trim(entry) do
      "[" <> rest -> rest |> String.split("]", parts: 2) |> bracketed_address()
      text -> text |> String.split(":") |> plain_address(text)
    end
  end

  defp bracketed_address([v6, port]) do
    if String.contains?(v6, ":") and (port == "" or port?(port)),
      do: Cidr.parse_address(v6),
      else: :error
  end

  defp bracketed_address(_unclosed), do: :error

  defp plain_address([v4, port], _text),
    do: if(port?(":" <> port), do: Cidr.parse_address(v4), else: :error)

  defp plain_address(_no_port, text), do: Cidr.parse_address(text)

  defp port?(":" <> digits),
    do: Regex.match?(~r/\A\d{1,5}\z/, digits) and String.to_integer(digits) <= 65_535

  defp port?(_not_a_port), do: false

  defp values(headers, name), do: for({^name, value} <- headers, do: value)

  defp present?(_headers, :none), do: false
  defp present?(headers, name), do: List.keymember?(headers, name, 0)

  defp listed?(peer, ranges), do: Cidr.any_contains?(ranges, peer)

  @doc """
  Is the resolved address probably a proxy's, because the request carries a
  forwarding header nothing trusts? True when neither `TRUSTED_PROXIES` nor a
  platform `CLIENT_IP_HEADER` is configured, when `TRUSTED_PROXIES` does not
  parse, and when the peer is not on it. False under `TRUSTED_PROXIES=none`,
  unless `CLIENT_IP_HEADER` is refused. A pure read, no latch — the IP block
  list screen (#2242) uses it to say its own-address check cannot be trusted.

  Takes a conn `call/2` has seen. Given only headers (or a conn it has not) it
  can't know the peer, so it answers for the configuration alone.
  """
  @spec untrusted_forwarding?(Plug.Conn.t() | [{String.t(), String.t()}]) :: boolean()
  def untrusted_forwarding?(%Plug.Conn{private: %{@private => %{untrusted?: untrusted?}}}),
    do: untrusted?

  def untrusted_forwarding?(%Plug.Conn{req_headers: headers}), do: untrusted_forwarding?(headers)

  def untrusted_forwarding?(headers),
    do: unvouched_forwarding() != nil and forwarded?(headers)

  @doc """
  Why the settings leave **every** request with a forwarding header without a
  known sender, or `nil` when they don't. Says nothing about any one request:
  the IP block list screen uses it to say that the scanner guard skips them.

    * `:proxies_unset`: `TRUSTED_PROXIES` is unset, so a proxy nobody declared
      and a client that sent the header itself look the same;
    * `:proxies_unreadable`: it does not parse;
    * `:header_refused`: `CLIENT_IP_HEADER` is set but refused, and no list is
      in effect (`TRUSTED_PROXIES=none` is not one).
  """
  @spec unvouched_forwarding() ::
          nil | :proxies_unset | :proxies_unreadable | :header_refused
  def unvouched_forwarding do
    case {Application.get_env(:kiln_cms, :client_ip_header), trusted_ranges()} do
      {{:header, _name}, _proxies} -> nil
      {_setting, {:ok, _ranges}} -> nil
      {_setting, {:error, _readable}} -> :proxies_unreadable
      {{:refused, _name, _reason}, _none_or_direct} -> :header_refused
      {_unset, :none} -> :proxies_unset
      {_unset, :direct} -> nil
    end
  end

  @doc "The most entries read from the right of a list header."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  @doc """
  What `TRUSTED_PROXY_HEADER` in `env` amounts to: `{:header, name}`, the one
  header a listed proxy is believed on (`#{@default_proxy_header}` when unset or
  blank; case-insensitive), or `{:refused, value, reason}` for any other value.
  A refused value believes no header at all, so a misspelling never falls back
  to one the proxy does not control. `config/runtime.exs` stores the answer in
  `config :kiln_cms, :trusted_proxy_header`.
  """
  @spec proxy_header_setting(%{optional(String.t()) => String.t()}) ::
          {:header, String.t()} | {:refused, String.t(), String.t()}
  def proxy_header_setting(env) do
    case env |> Map.get("TRUSTED_PROXY_HEADER", "") |> String.trim() |> String.downcase() do
      "" ->
        {:header, @default_proxy_header}

      name when name in @proxy_headers ->
        {:header, name}

      other ->
        {:refused, other,
         "TRUSTED_PROXY_HEADER=#{inspect(other)} is not a header Kiln can read a client " <>
           "address from, so no forwarding header is believed: behind the proxies in " <>
           "TRUSTED_PROXIES every visitor counts as the proxy, and the admin allowlist and " <>
           "API keys bound to networks refuse them. Supported: " <>
           "#{@proxy_headers |> Enum.sort() |> Enum.join(", ")}."}
    end
  end

  @doc false
  # Tests start from a known latch state, as with `reset_forwarding_warning/0`.
  def reset_proxy_warnings do
    keys = [
      @bad_proxies_key,
      @bad_proxy_header_key,
      @header_absent_key,
      @header_unnamed_key,
      @header_conflict_key,
      @not_direct_key
    ]

    unlisted = for kind <- @address_kinds, do: {@unlisted_peer_key, kind}
    for key <- keys ++ unlisted, do: :persistent_term.erase(key)

    :ok
  end

  # No warning on a socket for `forwarded`: the transport never hands it over,
  # which says nothing about what the proxy sends.
  defp warn_if_header_absent(_headers, "forwarded", :socket), do: :ok

  defp warn_if_header_absent(headers, header, _transport) do
    if not warned?(@header_absent_key) and not present?(headers, header) and
         forwarded?(headers) do
      warn_once(@header_absent_key, :warning, fn ->
        "A proxy in TRUSTED_PROXIES sent a forwarding header, but not #{header}, the one " <>
          "Kiln reads. Visitors who arrive this way count as the proxy: they share one " <>
          "rate-limit bucket, and the admin allowlist and API keys bound to networks refuse " <>
          "them. If the proxy writes the client's address into another header, name it in " <>
          "TRUSTED_PROXY_HEADER (#{Enum.join(Enum.sort(@proxy_headers), ", ")})."
      end)
    end
  end

  # The header is there, so the proxy forwards for someone, and still nobody is
  # named: every entry is on the list, or the deciding one can't be read.
  defp warn_if_names_nobody(headers, header, client) do
    if client == :none and present?(headers, header) do
      warn_once(@header_unnamed_key, :warning, fn ->
        "A proxy in TRUSTED_PROXIES sent #{header}, but it names no visitor: every address " <>
          "in it is on the list, or it can't be read. Such visitors share one rate-limit " <>
          "bucket, and the admin allowlist and API keys bound to networks refuse them. The " <>
          "usual cause is a range in TRUSTED_PROXIES that covers the visitors' own " <>
          "addresses, such as an office or VPN network inside 10.0.0.0/8. List the proxies' " <>
          "own addresses instead."
      end)
    end

    :ok
  end

  # Only where both name someone: a proxy that sets one header and passes the
  # other through leaves exactly this trace, and the setting may name the wrong
  # one of the two.
  defp warn_if_headers_disagree(_headers, _header, :none, _ranges), do: :ok

  defp warn_if_headers_disagree(headers, header, client, ranges) do
    # The latch first: reading the other headers is only worth it until then.
    other =
      if not warned?(@header_conflict_key), do: other_client(headers, header, client, ranges)

    if other do
      warn_once(@header_conflict_key, :warning, fn ->
        "A request through a proxy in TRUSTED_PROXIES named one client in #{header} and " <>
          "another in #{other}. Kiln used #{header}. Check that your proxy sets #{header} " <>
          "itself: if it sets only #{other} and passes #{header} through from the client, " <>
          "set TRUSTED_PROXY_HEADER=#{other}, or any client can choose its own address. If " <>
          "it does set #{header} itself and only passes #{other} on, a visitor who sent " <>
          "#{other} causes this too, and nothing needs changing."
      end)
    end
  end

  defp other_client(headers, header, client, ranges) do
    Enum.find(@proxy_headers -- [header], fn other ->
      named_client(headers, other, ranges) not in [:none, client]
    end)
  end

  defp warn_unlisted_peer(peer) do
    kind = address_kind(peer)

    warn_once({@unlisted_peer_key, kind}, :warning, fn ->
      "A request with the forwarding header Kiln reads arrived from a #{kind} " <>
        "address that TRUSTED_PROXIES does not list, so the header was ignored. If that is " <>
        "your proxy (or a container network in front of Kiln), add its range to " <>
        "TRUSTED_PROXIES: until then its visitors share one rate-limit bucket, and the admin " <>
        "allowlist and API keys bound to networks refuse them. Private ranges must be listed " <>
        "too. If it is not your proxy, something reaches Kiln without going through it."
    end)
  end

  # `TRUSTED_PROXIES=none`, and yet a forwarding header from an address no
  # visitor on the internet has. The latch first: this runs on every request.
  defp warn_if_not_direct(headers, peer) do
    if not warned?(@not_direct_key) and forwarded?(headers) and
         address_kind(peer) in ["loopback", "private"] do
      warn_once(@not_direct_key, :warning, fn ->
        "TRUSTED_PROXIES is none, which says that clients connect to Kiln directly, but a " <>
          "request with a forwarding header arrived from a loopback or private address. That " <>
          "is almost certainly a proxy. If there is one, none is wrong: all its visitors " <>
          "count as one client, so they share one rate-limit bucket, and an admin allowlist " <>
          "or API key network that holds the proxy's address admits them all. List the " <>
          "addresses of every proxy, load balancer and CDN in TRUSTED_PROXIES instead."
      end)
    end

    :ok
  end

  defp address_kind(peer) do
    cond do
      Cidr.loopback?(peer) -> "loopback"
      Cidr.shared_space?(peer) -> "private"
      Cidr.public_unicast?(peer) -> "public"
      true -> "special-purpose or unknown"
    end
  end

  # Latched per node: this runs before the rate limiter, so a line per request
  # would hand any client a log-volume amplifier.
  defp warn_once(key, level, message) do
    if not warned?(key) do
      :persistent_term.put(key, true)
      Logger.log(level, fn -> message.() <> " Logged once per node." end)
    end

    :ok
  end

  defp warned?(key), do: :persistent_term.get(key, false)

  @doc false
  # Exposed so tests can start from a known latch state — otherwise the first
  # forwarded request in a run silences every later one.
  def reset_forwarding_warning do
    :persistent_term.erase(@warned_key)
    :ok
  end

  # The latch is checked before the headers so that, once warned, the steady
  # state is a single `persistent_term` read rather than a header scan.
  #
  # Takes the header list rather than a conn so the socket path shares it: a
  # deployment whose only traffic is WebSocket upgrades collapses its buckets
  # exactly the same way, and a detection that only ran for `Plug.Conn` would
  # stay silent for it — which is the shape of trap this exists to catch.
  defp warn_once_if_forwarded(headers) do
    if :persistent_term.get(@warned_key, false) do
      :ok
    else
      if forwarded?(headers), do: warn_untrusted_forwarding(), else: :ok
    end
  end

  defp forwarded?(headers),
    do: Enum.any?(headers, fn {name, _value} -> name in @forwarding_headers end)

  defp warn_untrusted_forwarding do
    :persistent_term.put(@warned_key, true)

    # The header value is deliberately NOT logged: it is attacker-controlled,
    # and its contents add nothing — that it arrived at all is the whole signal.
    Logger.warning("""
    A request arrived carrying a forwarding header (one of \
    #{Enum.join(@forwarding_headers, ", ")}) but TRUSTED_PROXIES is unset, so it \
    was ignored and rate limiting is keying on whatever address connected — the \
    proxy's, if there is one in front. Every rate-limit bucket is then shared by \
    all traffic, and the per-IP brute-force protection on /sign-in and \
    /api/auth/sign_in is not per-IP. If this app sits behind a reverse proxy, set \
    TRUSTED_PROXIES to that proxy's own address or network, e.g. \
    TRUSTED_PROXIES=192.0.2.10,172.18.0.0/16. On Fly.io, Railway or \
    DigitalOcean App Platform, set CLIENT_IP_HEADER instead (see \
    docs/deploy-platforms.md). If clients connect to it directly, with no proxy, \
    load balancer or CDN in front, ignoring the header is correct: set \
    TRUSTED_PROXIES=none to say so. Logged once per node.\
    """)

    :ok
  end

  defp proxies, do: Application.get_env(:kiln_cms, :trusted_proxies, [])

  @doc """
  What `CLIENT_IP_HEADER` resolves to, given the process environment (#1548).
  Called by `config/runtime/prod/web.exs`; the result is
  `config :kiln_cms, :client_ip_header`.

    * `nil` — unset or blank. The header path is off.
    * `{:header, name}` — honour `name`: it is a platform header, and every
      marker variable that platform sets is present.
    * `{:refused, name, reason}` — set, but not honoured. The plug logs
      `reason` once, on the first request, and reads no such header. With no
      `TRUSTED_PROXIES` either, a forwarded request then has no client.

  Refusing rather than raising is deliberate: the safe fallback (the peer, or
  `TRUSTED_PROXIES`) is a working deployment with coarser rate limits, and a
  boot failure over a rate-limit setting would take the site down instead.
  """
  @spec header_setting(%{optional(String.t()) => String.t()}) ::
          nil | {:header, String.t()} | {:refused, String.t(), String.t()}
  def header_setting(env) do
    case env |> Map.get("CLIENT_IP_HEADER", "") |> String.trim() |> String.downcase() do
      "" -> nil
      name -> header_setting(name, Map.fetch(@platform_headers, name), env)
    end
  end

  defp header_setting(name, :error, _env) do
    supported = @platform_headers |> Map.keys() |> Enum.sort() |> Enum.join(", ")

    {:refused, name,
     "CLIENT_IP_HEADER=#{name} is not a header Kiln knows a platform proxy to set. " <>
       "Supported: #{supported}. Behind any other proxy, use TRUSTED_PROXIES."}
  end

  defp header_setting(name, {:ok, {platform, markers}}, env) do
    case Enum.reject(markers, &marker_present?(&1, env)) do
      [] ->
        {:header, name}

      missing ->
        {:refused, name,
         "CLIENT_IP_HEADER=#{name} is #{platform}'s client-address header, but " <>
           "#{Enum.join(missing, " and ")} #{if match?([_], missing), do: "is", else: "are"} " <>
           "not set, so this does not look like " <>
           "#{platform}. Anywhere else a client can send that header itself and " <>
           "choose its own rate-limit bucket, so it is being ignored."}
    end
  end

  defp marker_present?("APP_ID" = var, env) do
    case Ecto.UUID.cast(Map.get(env, var, "")) do
      {:ok, _} -> true
      :error -> false
    end
  end

  defp marker_present?(var, env), do: String.trim(Map.get(env, var, "")) != ""

  @doc """
  Runs from `KilnCMSWeb.Endpoint.call/2`, ahead of every plug and of socket
  dispatch (#2494, ADR 0115). Removes every `#{@socket_header}` header the
  request arrived with, whatever the configuration, so a client can never
  supply it. Then, only while `CLIENT_IP_HEADER` is honoured
  (`{:header, name}` from `header_setting/1`) and the request carries `name`
  exactly once, adds `#{@socket_header}` holding that header's value: the one copy of the
  platform's client address a socket handshake's `:x_headers` can see. The
  value is checked where it is read, by the same rule as over HTTP.
  """
  @spec forward_platform_header(Plug.Conn.t()) :: Plug.Conn.t()
  def forward_platform_header(%Plug.Conn{req_headers: headers} = conn) do
    # Every copy, not `Plug.Conn.delete_req_header/2`: that drops only the first.
    headers = Enum.reject(headers, fn {name, _value} -> name == @socket_header end)

    headers =
      with {:header, name} <- Application.get_env(:kiln_cms, :client_ip_header),
           [value] <- values(headers, name) do
        headers ++ [{@socket_header, value}]
      else
        _ -> headers
      end

    %{conn | req_headers: headers}
  end

  @doc """
  Runs next to `forward_platform_header/1`, ahead of every plug and of socket
  dispatch (ADR 0123). Removes every `#{@forwarded_marker}` header the request
  arrived with, then adds one: `1` when the request carries any forwarding
  header, `0` when it carries none, whatever the configuration. It is how a
  socket handshake, which receives only `x-` headers, learns of the others.
  """
  @spec mark_forwarding(Plug.Conn.t()) :: Plug.Conn.t()
  def mark_forwarding(%Plug.Conn{req_headers: headers} = conn) do
    headers = Enum.reject(headers, fn {name, _value} -> name == @forwarded_marker end)
    marker = if forwarded?(headers), do: "1", else: "0"
    %{conn | req_headers: headers ++ [{@forwarded_marker, marker}]}
  end

  @doc "The app-owned header a socket reads the platform's client address from."
  @spec socket_header() :: String.t()
  def socket_header, do: @socket_header

  # The client address from the platform's own header, `{:ok, address}`, or
  # `:none`: a request without the header (a health probe, or one over the
  # platform's private network that bypassed its proxy), with two copies, or
  # with a value that is not exactly one address. The proxy writes one address
  # once, so anything else did not come from it.
  #
  # HTTP reads the platform header only. A socket reads it (Railway's
  # `X-Real-IP` reaches a handshake itself), else the endpoint's copy.
  defp from_platform_header(headers, name, transport) do
    with [value] <- platform_values(headers, name, transport),
         {:ok, address} <- value |> String.trim() |> Cidr.parse_address() do
      {:ok, address}
    else
      _missing_or_malformed -> :none
    end
  end

  defp platform_values(headers, name, :http), do: values(headers, name)

  defp platform_values(headers, name, :socket) do
    with [] <- values(headers, name), do: values(headers, @socket_header)
  end

  @doc false
  # Tests start from a known latch state, as with `reset_forwarding_warning/0`.
  def reset_refused_header_warning do
    :persistent_term.erase(@refused_header_key)
    :ok
  end

  # `TRUSTED_PROXIES`, parsed: `:none` when unset, `:direct` for the value
  # `none`, `{:ok, ranges}`, or `{:error, readable}` when any entry is not a range. An entry that does not
  # parse means "trust nothing", the same posture as leaving the variable unset
  # and the safe direction to fail in: a spoofable header is never honoured.
  # Never a raise: this plug sits in the endpoint ahead of the router, so one
  # would 500 every request, `/up` included.
  #
  # Cached per list, so changing the list at runtime parses the new one. Nothing
  # here depends on which header is read, so that is not part of the key.
  defp trusted_ranges do
    case proxies() do
      [] -> :none
      [@direct] -> :direct
      list -> parsed_ranges(list)
    end
  end

  defp parsed_ranges(list) do
    key = {__MODULE__, :ranges, list}

    parsed =
      with nil <- :persistent_term.get(key, nil) do
        parsed = parse_ranges(list)
        :persistent_term.put(key, parsed)
        parsed
      end

    if match?({:error, _}, parsed), do: log_bad_proxies_once(list)
    parsed
  end

  defp parse_ranges(list) do
    parsed = Enum.map(list, &Cidr.parse(to_string(&1)))
    readable = for {:ok, range} <- parsed, do: range
    if length(readable) == length(list), do: {:ok, readable}, else: {:error, readable}
  end

  defp log_bad_proxies_once(list) do
    warn_once(@bad_proxies_key, :error, fn ->
      "TRUSTED_PROXIES could not be parsed, so no proxy is being trusted and rate limiting " <>
        "is keying on whatever address connects. The admin allowlist and API keys bound to " <>
        "networks refuse a request with a forwarding header until it is fixed. Entries must " <>
        "be CIDRs or plain IPs, e.g. TRUSTED_PROXIES=192.0.2.10,172.18.0.0/16. " <>
        "#{none_in_list(list)}Got: #{inspect(list)}."
    end)
  end

  # `none` next to anything else contradicts itself: there is no proxy, and
  # here is one.
  defp none_in_list(list) do
    none? =
      list
      |> Enum.flat_map(&String.split(to_string(&1), ","))
      |> Enum.any?(&(String.downcase(String.trim(&1)) == @direct))

    if none?,
      do:
        "The value none means that there is no proxy, so it can't be combined with anything " <>
          "else: use TRUSTED_PROXIES=none on its own, or list only the proxies. ",
      else: ""
  end
end
