defmodule KilnCMS.SafeFetch do
  @moduledoc """
  Outbound HTTP to a URL the *content* chose, rather than the operator (#489).

  `KilnCMS.Webhooks.SafeUrl` decides whether an address may be dialled at all.
  This is the other half: actually dialling it without giving back what that
  check just won.

  Derived from `KilnCMS.Webhooks.DeliveryWorker`, which had the only correct
  implementation, when the oEmbed resolver (#489) needed a second one. The
  pinning dance below is about fifteen lines of TLS options that are wrong in a
  way nothing tests for if you retype them — SNI pointed at an IP still
  *connects*, it just stops verifying the hostname.

  `DeliveryWorker` was moved onto this in #753, so there is now one copy. That
  is the claim this moduledoc is here to keep true: **anything in this repo that
  fetches a URL the content chose goes through this module.** A new caller that
  reaches for `Req` directly, or copies the `connect_options` below, is the bug.

  ## Why the address is pinned

  Validating a hostname and then handing that hostname to an HTTP client
  re-resolves it at connect time, which is a DNS-rebinding / TOCTOU hole: an
  attacker controlling the name answers with a public address during validation
  and `169.254.169.254` a millisecond later. So the address is resolved once,
  checked, and *connected to as a literal* — with SNI and certificate hostname
  verification pointed back at the real name so TLS still validates against it,
  and the original `Host` header restored for the receiving vhost.

  `redirect: false` is load-bearing for the same reason: a followed redirect is
  a fresh resolution the pin never sees.

  ## Which is why `:max_redirects` follows them here, by hand

  Some callers have to follow one — a link checker (#474) that reported every
  `http://` URL as a 301 would report the whole web as moved. `redirect: false`
  still stands: each hop is a **fresh `request/3`**, so the `Location` is
  re-validated and re-pinned exactly like the URL the caller passed. Handing the
  chain to Req instead would resolve hops 2..n inside the client, past every
  check this module exists to make, and one open redirect on a trusted host
  would be a straight path back to the metadata service.

  Default `0` — nothing follows a redirect unless it asks to. A response that is
  *still* a 3xx when the hops run out comes back as that 3xx rather than an
  error, so a caller can tell "redirect chain too long" from "refused to dial".

  ## Why there is a byte cap

  The response is attacker-influenced in both content *and length*. Without a
  cap, one URL pointing at an endless stream is an out-of-memory kill for
  whatever process is fetching — a LiveView, an Oban worker with a bounded
  queue. `:max_bytes` is enforced by streaming and aborting, not by trusting
  `content-length`, which the far end writes.

  ## An error never quotes the request

  The `{:error, reason}` text is stored, logged and shown by callers, and a
  URL or a header value may be a credential (ADR 0028). So a client's error
  goes through `KilnCMS.FetchError`, which keeps a transport error's text
  and drops what any other error holds, and a refused redirect names the page
  it came from by its origin only.
  """

  @behaviour Kiln.SafeFetch

  alias KilnCMS.FetchError
  alias KilnCMS.SafeFetch.PinnedTCP
  alias KilnCMS.Webhooks.SafeUrl

  @default_max_bytes 256 * 1024
  @default_connect_timeout 5_000
  @default_receive_timeout 10_000

  # A hard ceiling on `:max_redirects` regardless of what a caller asks for.
  # Every hop is a full validate-resolve-connect, so the option is also a
  # multiplier on how long one call can occupy a worker.
  @max_redirect_hops 10

  @redirect_statuses [301, 302, 303, 307, 308]

  @type option ::
          {:max_bytes, pos_integer()}
          | {:connect_timeout, pos_integer()}
          | {:receive_timeout, pos_integer()}
          | {:headers, [{String.t(), String.t()}]}
          | {:body, iodata()}
          | {:max_redirects, non_neg_integer()}
          | {:truncate_body, boolean()}
          | {:plug, term()}
          | {:req_options, keyword()}
          | {:pool, [pool_option()]}
          | {:tls_link, KilnCMS.Crypto.TLS.link()}

  @typedoc """
  How a pinned HTTPS request waits for an outbound slot, and what it reports,
  for a core caller with a deadline of its own. Such a request connects to a
  pinned IPv4 address with no further lookup. The options:

    * `:wait_until` — the `System.monotonic_time(:millisecond)` to stop
      waiting at (default: 5s after the slot is asked for). Absolute, so it
      holds across redirects. Every slot is still tried once when it has
      already passed.
    * `:on_event` — called with each `t:pool_event/0`, in the process making
      the request.
    * `:slots` — returns the names to try, read on every pass (default: the
      node's own). A test seam.
  """
  @type pool_option ::
          {:wait_until, integer()}
          | {:on_event, (pool_event() -> term())}
          | {:slots, (-> [atom()])}

  @typedoc """
  What a request with `:pool` reports as it goes:

    * `:resolving` — before the host of a URL is looked up, so once for the
      request and once more for each redirect followed.
    * `{:resolved, ms}` — the lookup took this long, and gave an address that
      may be connected to. Nothing follows `:resolving` otherwise: not when
      the lookup failed or ran out of time, and not when the URL or an address
      it gave is refused. With lookups turned off (`resolve_dns: false`, the
      test environment) there is nothing to look up, and it still follows.
    * `:waiting` — every outbound slot is taken. Once for each URL requested.
    * `:acquired` — a request that was waiting got a slot. One that gets a
      slot at once reports neither.
    * `:no_socket` — the request failed because this node's operating system
      or VM had no descriptor, port, address or memory left for it. Read from
      the error's own reason, and reported once, before the request's
      connection pool is stopped and the error is returned. Not any failure
      the other end can cause, nor, for an IPv4 address, a network that can't
      be reached. For an IPv6 address, an operating system can answer that this
      node has no address to connect from (`:eaddrnotavail`) when it has no
      usable IPv6 network, so that is reported as this too.
  """
  @type pool_event ::
          :resolving | {:resolved, non_neg_integer()} | :waiting | :acquired | :no_socket

  @type response :: %{status: integer(), headers: map(), body: binary()}

  @doc """
  `GET` `url`, refusing anything `SafeUrl` will not vouch for.

  `{:ok, %{status: integer(), headers: map(), body: binary()}}`, or
  `{:error, reason}` — a blocked address, a transport failure, or a body over
  `:max_bytes`.

  Options: `:max_bytes` (default 256KB), `:connect_timeout` (5s),
  `:receive_timeout` (10s), `:headers`, `:max_redirects` (default 0 — see the
  moduledoc), `:truncate_body` (default false — when true an over-length body
  is cut at the cap and returned as an ordinary response instead of an error,
  for callers that only want the status), `:plug` (a `Req.Test` stub to answer
  the request instead of the network), and `:req_options` (merged last, so a
  test env can point the request at a `Req.Test` stub). A core caller may also
  pass `:pool` (`t:pool_option/0`) and `:tls_link`, the
  `t:KilnCMS.Crypto.TLS.link/0` its connection serves (`:third_party` by
  default; webhook deliveries pass `:webhooks`).

  Plugins call this through `Kiln.SafeFetch` (#2047), the covered facade in
  `kiln_plugin`, which passes every option above except `:pool`, `:tls_link`
  and `:req_options`: merged last, the second could replace the pinned `url:` and
  `connect_options:`.
  """
  @spec get(String.t(), [option()]) :: {:ok, response()} | {:error, String.t()}
  def get(url, opts \\ []), do: request(:get, url, opts)

  @doc """
  `HEAD` `url`, under the same pinning, redirect and byte-cap rules as `get/2`.

  For asking whether a URL is *there* without paying for what is at it. Note
  that plenty of servers answer HEAD with 405 or lie about it — a caller that
  cares (`KilnCMS.Links.External`) retries with `get/2` rather than believing
  the refusal.

  The byte cap still applies: a server is free to send a body on a HEAD
  response, and "we did not ask for one" is not a bound.
  """
  @spec head(String.t(), [option()]) :: {:ok, response()} | {:error, String.t()}
  def head(url, opts \\ []), do: request(:head, url, opts)

  @doc """
  `POST` `body` to `url`, under the same pinning, redirect and byte-cap rules as
  `get/2`.

  The cap is **not** relaxed for a caller that ignores the response body: with
  no `into:` Req buffers the whole thing regardless of whether anyone reads it,
  so "we only look at the status" is not a reason to skip the bound — it is a
  reason nobody would notice the memory.
  """
  @spec post(String.t(), iodata(), [option()]) :: {:ok, response()} | {:error, String.t()}
  def post(url, body, opts \\ []), do: request(:post, url, Keyword.put(opts, :body, body))

  @doc """
  Any `method` to `url`, under the same pinning, redirect and byte-cap rules as
  `get/2` — for a caller whose far end speaks more than GET and POST, such as a
  site's own Meilisearch instance (`KilnCMS.Search.Meilisearch.ReqClient`),
  which is written to with `PUT`, `PATCH` and `DELETE`. Pass a body as `:body`.

  The `Kiln.SafeFetch` callback: a plugin's call arrives here.
  """
  @impl Kiln.SafeFetch
  @spec request(:get | :head | :post | :put | :patch | :delete, String.t(), [option()]) ::
          {:ok, response()} | {:error, String.t()}
  def request(method, url, opts) when is_binary(url) do
    # As `SafeUrl` reads it: the URL requested is the URL checked. Untrimmed,
    # the client raises on it, quoting it whole.
    url = String.trim(url)
    hops = opts |> Keyword.get(:max_redirects, 0) |> clamp_hops()
    follow(method, url, opts, hops, [])
  end

  def request(_method, _url, _opts), do: {:error, "blocked URL: must be a valid URL with a host"}

  defp clamp_hops(hops) when is_integer(hops) and hops > 0, do: min(hops, @max_redirect_hops)
  defp clamp_hops(_hops), do: 0

  # One hop. `visited` is a plain list because it is bounded by
  # `@max_redirect_hops` — a set would buy nothing and costs an opaque type.
  defp follow(method, url, opts, hops_left, visited) do
    case resolve_pinned(url, Keyword.fetch(opts, :pool)) do
      {:ok, pinned_ip} ->
        method
        |> dispatch(url, pinned_ip, opts)
        |> maybe_follow(method, url, opts, hops_left, visited)

      {:error, reason} ->
        {:error, blocked_message(reason, visited)}
    end
  end

  # Timed and reported only for a request with `:pool`. Only an address that
  # may be connected to is reported: whatever else came back, there is still
  # nothing to send the request to.
  defp resolve_pinned(url, :error), do: SafeUrl.resolve_pinned(url)

  defp resolve_pinned(url, {:ok, pool_options}) do
    pool_event(pool_options, :resolving)
    started = System.monotonic_time(:millisecond)

    with {:ok, _pinned_ip} = resolved <- SafeUrl.resolve_pinned(url) do
      pool_event(pool_options, {:resolved, System.monotonic_time(:millisecond) - started})
      resolved
    end
  end

  # A refusal on hop 2+ says where it came from, because the URL the caller
  # passed was fine and "blocked URL: must not target private addresses" about
  # a link that plainly is not private reads as a bug in the checker. The
  # origin only: the rest of either URL may be a credential.
  defp blocked_message(reason, []), do: "blocked URL: #{reason}"

  defp blocked_message(reason, [previous | _rest]),
    do: "blocked redirect from #{origin(previous)}: #{reason}"

  # `previous` was connected to, so it has a scheme and a host.
  defp origin(url) do
    uri = URI.parse(url)
    URI.to_string(%URI{scheme: uri.scheme, host: uri.host, port: uri.port})
  end

  defp maybe_follow({:ok, %{status: status} = response}, method, url, opts, hops_left, visited)
       when status in @redirect_statuses and hops_left > 0 do
    case next_url(response, url, [url | visited]) do
      nil ->
        {:ok, response}

      next ->
        {next_method, next_opts} = redirect_request(method, status, opts)
        next_opts = strip_credentials_across_hosts(next_opts, url, next)
        follow(next_method, next, next_opts, hops_left - 1, [url | visited])
    end
  end

  defp maybe_follow(result, _method, _url, _opts, _hops_left, _visited), do: result

  # A `Location` may be relative, so it is merged against the URL that produced
  # it. An already-seen URL ends the chase and the 3xx is returned as the
  # answer: a redirect loop is a fact about the link, not a transport failure.
  defp next_url(response, url, visited) do
    with [location | _rest] <- Map.get(response.headers, "location", []),
         merged when is_binary(merged) <- merge_location(url, location),
         false <- merged in visited do
      merged
    else
      _other -> nil
    end
  end

  defp merge_location(url, location) do
    location = String.trim(to_string(location))

    if location == "" do
      nil
    else
      case URI.merge(URI.parse(url), location) do
        %URI{host: host} = merged when is_binary(host) -> URI.to_string(merged)
        _other -> nil
      end
    end
  end

  # RFC 9110: 303 (and, in practice, 301/302) turn a POST into a GET, and the
  # body goes with it — replaying it against a target the author did not choose
  # is how a redirect becomes a request forgery. HEAD survives every hop,
  # including 303, which is exactly what a link check wants.
  defp redirect_request(:head, _status, opts), do: {:head, opts}

  defp redirect_request(method, status, opts) when method != :get and status in [301, 302, 303],
    do: {:get, Keyword.delete(opts, :body)}

  defp redirect_request(method, _status, opts), do: {method, opts}

  # Headers the caller set for *its* target, dropped when the target changes.
  # Nothing following redirects today sends either, but the cost of being wrong
  # about that later is handing a webhook signing header or a session cookie to
  # whoever controls a `Location` — and the caller that adds the header is not
  # the one that reads this module.
  @credential_headers ~w(authorization cookie proxy-authorization)

  defp strip_credentials_across_hosts(opts, from_url, to_url) do
    if URI.parse(from_url).host == URI.parse(to_url).host,
      do: opts,
      else: Keyword.update(opts, :headers, [], fn headers -> drop_credentials(headers) end)
  end

  defp drop_credentials(headers) do
    Enum.reject(headers, fn {name, _value} ->
      String.downcase(to_string(name)) in @credential_headers
    end)
  end

  # Every hop: under KILN_CRYPTO_PROFILE=pq_required a strict link sends
  # nothing in the clear, a redirect to http:// included.
  defp dispatch(method, url, pinned_ip, opts) do
    case KilnCMS.Crypto.TLS.plaintext_refusal(Keyword.get(opts, :tls_link, :third_party), url) do
      nil -> send_pinned(method, url, pinned_ip, opts)
      refusal -> {:error, refusal}
    end
  end

  defp send_pinned(method, url, pinned_ip, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

    options =
      [
        method: method,
        headers: Keyword.get(opts, :headers, []) ++ host_header(url, pinned_ip),
        retry: false,
        # See the moduledoc: a redirect is a re-resolution the pin never sees.
        redirect: false,
        # Bytes out, always. Req decodes JSON by content-type otherwise, which
        # makes `body` a map on some responses and a binary on others — and the
        # caller then has two shapes to handle for no gain, since decoding is
        # exactly the step that should happen *after* the size cap, under the
        # caller's own error handling.
        decode_body: false,
        receive_timeout: Keyword.get(opts, :receive_timeout, @default_receive_timeout)
      ] ++
        body_option(opts) ++
        plug_option(opts) ++
        collector_option(max_bytes, Keyword.get(opts, :truncate_body, false)) ++
        pinned_target(url, pinned_ip, opts) ++
        Keyword.get(opts, :req_options, [])

    link = Keyword.get(opts, :tls_link, :third_party)
    options = KilnCMS.Crypto.TLS.req_finalize(link, url, options)

    case request(options, Keyword.get(opts, :pool, [])) do
      {:ok, %{status: status, headers: headers, body: body}} when is_binary(body) ->
        {:ok, %{status: status, headers: headers, body: body}}

      # The collector aborts by returning `{:halt, …}`; Req surfaces whatever the
      # accumulator held, so an over-length body arrives as the marker below.
      {:ok, %{body: {:too_large, limit}}} ->
        {:error, "response exceeded #{limit} bytes"}

      # `decode_body: false` means a binary in every ordinary case; iodata is
      # still possible from an adapter, and anything else is returned as an
      # error rather than coerced, because silently stringifying a surprise is
      # how a shape mismatch becomes a confusing bug two modules away.
      {:ok, %{status: status, headers: headers, body: body}} when is_list(body) ->
        {:ok, %{status: status, headers: headers, body: IO.iodata_to_binary(body)}}

      {:ok, _response} ->
        {:error, "unexpected response body"}

      {:error, reason} ->
        {:error,
         "request failed: #{FetchError.describe(reason)}" <>
           KilnCMS.Crypto.TLS.refusal_hint(link, reason)}
    end
  end

  # Sends it and, once, reports a failure for want of a socket. At once, so
  # before a private pool is stopped: that can take a while on a busy node, and
  # a caller with a deadline can be stopped meanwhile.
  defp send_request(options, pool_options) do
    result = Req.request(Req.new(options))

    with {:error, reason} <- result do
      if no_socket?(reason), do: pool_event(pool_options, :no_socket)
    end

    result
  end

  # What this node's own operating system (or, for `:system_limit`, its VM)
  # answers when it has no descriptor, port, address or memory left. An error
  # in opening a connection reaches here in this one struct, with the reason as
  # `gen_tcp` gave it: Mint, Finch and Req each put it in their own, unchanged.
  # OTP's `socket` backend gives `{:shutdown, reason}` when it can't open a
  # socket (`gen_tcp_socket`, checked in OTP's source).
  @no_socket [:emfile, :enfile, :system_limit, :enobufs, :enomem, :eaddrnotavail]

  defp no_socket?(%Req.TransportError{reason: {:shutdown, reason}}), do: reason in @no_socket
  defp no_socket?(%Req.TransportError{reason: reason}), do: reason in @no_socket
  defp no_socket?(_error), do: false

  # A pinned HTTPS request carries the target's hostname in its TLS options
  # (`connect_target/3`), and Req starts one Finch per distinct set of connect
  # options, named after their hash, and never stops it. Left to Req, every
  # hostname ever fetched cost a supervisor tree and several atoms for the life
  # of the node — and the hostname is the caller's, or an anonymous federation
  # peer's, to choose. So such a request runs on a Finch of its own, started
  # under one of a fixed set of names and stopped when the request ends.
  @pool_slots Enum.map(1..32, &Module.concat(__MODULE__, "Pool#{&1}"))
  @slot_wait_ms 5_000

  @doc """
  How many pinned HTTPS requests this node runs at once: one per private
  pool slot. `KilnCMS.Media.FetchSupervisor` is sized to it.
  """
  @spec pool_slot_count() :: pos_integer()
  def pool_slot_count, do: length(@pool_slots)

  defp request(options, pool_options) do
    pinned_tls? =
      options |> Keyword.get(:connect_options, []) |> Keyword.has_key?(:transport_opts)

    if pinned_tls? and not Keyword.has_key?(options, :plug),
      do: request_on_private_pool(options, pool_options),
      else: send_request(options, pool_options)
  end

  @doc false
  # Public for the test, which cannot reach a pinned TLS request any other way.
  @spec request_on_private_pool(keyword(), [pool_option()]) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def request_on_private_pool(options, pool_options \\ []) do
    {connect_options, options} = Keyword.pop(options, :connect_options, [])
    pool = Req.Finch.pool_options(connect_options: connect_options)
    # Watching before the pool exists, so there is no moment when the pool is
    # running, unlinked and unwatched (see `start_pool/4`).
    watcher = watch()

    try do
      case start_pool(pool, watcher, slot_wait(pool_options), false) do
        {:ok, name, pid, waited?} ->
          try do
            if waited?, do: pool_event(pool_options, :acquired)
            options |> Keyword.put(:finch, name: name) |> send_request(pool_options)
          after
            stop_pool(pid)
          end

        :busy ->
          {:error, :too_many_outbound_requests}
      end
    after
      send(watcher, :done)
    end
  end

  # When to stop waiting (`t:pool_option/0`), fixed once per request.
  defp slot_wait(pool_options) do
    Keyword.put_new_lazy(pool_options, :wait_until, fn ->
      System.monotonic_time(:millisecond) + @slot_wait_ms
    end)
  end

  defp pool_event(pool_options, event) do
    case Keyword.fetch(pool_options, :on_event) do
      {:ok, on_event} -> on_event.(event)
      :error -> :ok
    end
  end

  defp slot_names(pool_options) do
    case Keyword.fetch(pool_options, :slots) do
      {:ok, slots} -> slots.()
      :error -> @pool_slots
    end
  end

  # The name is the lock: a slot whose Finch is running is taken. Unlinked so
  # a caller that traps exits never sees the pool's `:EXIT`, but only once the
  # watcher has the pid: until then the link stops the pool if the caller dies
  # (a supervisor exits with its parent), and from then on the watcher does.
  # Signals between two processes arrive in order, so the watcher always has
  # the `{:pool, pid}` before the caller's `:DOWN`.
  defp start_pool(pool, watcher, pool_options, waited?) do
    started =
      Enum.find_value(Enum.shuffle(slot_names(pool_options)), fn name ->
        case Finch.start_link(name: name, pools: %{default: pool}) do
          {:ok, pid} ->
            send(watcher, {:pool, pid})
            Process.unlink(pid)
            {:ok, name, pid, waited?}

          {:error, _taken} ->
            nil
        end
      end)

    if started == nil and not waited?, do: pool_event(pool_options, :waiting)

    cond do
      started ->
        started

      System.monotonic_time(:millisecond) >= Keyword.fetch!(pool_options, :wait_until) ->
        :busy

      true ->
        Process.sleep(25)
        start_pool(pool, watcher, pool_options, true)
    end
  end

  # `after` does not run for a caller that is killed (a timed-out task), and
  # the pool is not linked to it. This stops the pool in that case, so a slot
  # cannot stay taken by a request nobody is waiting for. It is started before
  # the pool and told the pool's pid before the caller unlinks from it.
  defp watch do
    caller = self()

    spawn(fn ->
      ref = Process.monitor(caller)
      watch_loop(ref, nil)
    end)
  end

  defp watch_loop(ref, pool) do
    receive do
      {:pool, pid} ->
        watch_loop(ref, pid)

      :done ->
        :ok

      {:DOWN, ^ref, :process, _pid, _reason} ->
        pool |> late_pool() |> stop_watched_pool()
    end
  end

  # A caller already dead when the watcher monitored it gives a `:noproc`
  # `:DOWN` the runtime raises, not the caller, so the caller's last
  # `{:pool, pid}` is checked for rather than assumed to have come first.
  defp late_pool(nil) do
    receive do
      {:pool, pid} -> pid
    after
      0 -> nil
    end
  end

  defp late_pool(pid), do: pid

  defp stop_watched_pool(nil), do: :ok
  defp stop_watched_pool(pid), do: stop_pool(pid)

  defp stop_pool(pid) do
    Supervisor.stop(pid, :normal, 5_000)
  catch
    :exit, _reason -> :ok
  end

  # `Kiln.SafeFetch`'s test seam. A stub answers the request itself, so no
  # address is dialled and the pin has nothing to protect.
  defp plug_option(opts) do
    case Keyword.fetch(opts, :plug) do
      {:ok, plug} -> [plug: plug]
      :error -> []
    end
  end

  defp body_option(opts) do
    case Keyword.fetch(opts, :body) do
      {:ok, body} -> [body: body]
      :error -> []
    end
  end

  defp collector_option(max_bytes, truncate?), do: [into: collector(max_bytes, truncate?)]

  # Streams the body, aborting the moment it passes `max_bytes` rather than
  # buffering first and checking after — the check has to happen while the bytes
  # are still arriving or it has already cost the memory it exists to bound.
  #
  # `truncate?` decides what an abort *means*. By default it is an error: a
  # caller that asked for a document and got the first 256KB of one has nothing
  # it can parse. A caller that only wants the status line (a link checker) sets
  # `truncate_body: true` and gets an ordinary response holding the prefix —
  # without it, "this page is large" would be indistinguishable from "this page
  # is gone", and every long article on the web would read as a broken link.
  defp collector(max_bytes, truncate?) do
    fn {:data, data}, {req, resp} ->
      acc = resp.body || ""

      case acc do
        {:too_large, _limit} = marker ->
          {:halt, {req, %{resp | body: marker}}}

        acc when byte_size(acc) + byte_size(data) > max_bytes and truncate? ->
          {:halt, {req, %{resp | body: binary_part(acc <> data, 0, max_bytes)}}}

        acc when byte_size(acc) + byte_size(data) > max_bytes ->
          {:halt, {req, %{resp | body: {:too_large, max_bytes}}}}

        acc ->
          {:cont, {req, %{resp | body: acc <> data}}}
      end
    end
  end

  # The `url:` + `connect_options:` pinning the connection to the address
  # `SafeUrl` validated: the URL host becomes the literal address, and (for
  # HTTPS) SNI and certificate hostname verification are pointed back at the
  # real hostname so TLS still validates against the name rather than the IP.
  #
  # Public (and `@doc false`) **so it can be asserted directly**. This is the
  # fifteen lines the moduledoc warns about: every one of them fails *open* when
  # mistyped — SNI aimed at an IP still connects, it just stops verifying the
  # hostname, and `verify: :verify_none` is a working request too. A test that
  # goes through `Req.Test` cannot see any of it, because the plug adapter never
  # opens a socket. So the options are checked as a value.
  #
  # `nil` for `pinned_ip` is the not-pinning case (no address could be resolved,
  # or DNS resolution is off in the test env) and falls back to the URL as given.
  @doc false
  #
  # The TLS options come from `KilnCMS.Crypto.TLS` for `link`, which adds
  # nothing in the default profile.
  @spec connect_target(
          String.t(),
          :inet.ip_address() | nil,
          pos_integer(),
          KilnCMS.Crypto.TLS.link()
        ) ::
          keyword()
  def connect_target(url, pinned_ip, timeout \\ @default_connect_timeout, link \\ :third_party)

  def connect_target(url, nil, timeout, link),
    do: [
      url: url,
      connect_options: [timeout: timeout] ++ KilnCMS.Crypto.TLS.req_transport(link, url)
    ]

  def connect_target(url, pinned_ip, timeout, link) do
    uri = URI.parse(url)

    # NOT bracketed here for IPv6. `URI.to_string/1` brackets a host containing
    # `:` itself, so doing it here produced `https://[[2606:2800::1]]/x` — an
    # unparseable URL, and therefore a webhook to any IPv6-resolving endpoint
    # that could never be delivered. Inherited from the `DeliveryWorker` copy
    # this module was extracted from, and invisible until #753 asked for the
    # test. The round-trip is pinned in `KilnCMS.SafeFetchTest`.
    url_host = pinned_ip |> :inet.ntoa() |> to_string()

    connect_options =
      if uri.scheme == "https" do
        [
          timeout: timeout,
          transport_opts:
            KilnCMS.Crypto.TLS.client_opts(link,
              verify: :verify_peer,
              cacerts: :public_key.cacerts_get(),
              server_name_indication: String.to_charlist(uri.host),
              customize_hostname_check: [
                match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
              ]
            )
        ]
      else
        [timeout: timeout]
      end

    [url: URI.to_string(%{uri | host: url_host}), connect_options: connect_options]
  end

  defp pinned_target(url, pinned_ip, opts) do
    target =
      connect_target(
        url,
        pinned_ip,
        Keyword.get(opts, :connect_timeout, @default_connect_timeout),
        Keyword.get(opts, :tls_link, :third_party)
      )

    if Keyword.has_key?(opts, :pool), do: connect_by_address(target, pinned_ip), else: target
  end

  # `connect_target/3`'s options for a request with `:pool`, whose deadline is
  # its own: an HTTPS connection pinned to an IPv4 address then goes straight
  # to it. As a string, which is all an HTTP client takes, that address would
  # be looked up again (`KilnCMS.SafeFetch.PinnedTCP`). Nothing about TLS
  # changes.
  #
  # Not over HTTP, where `:transport_opts` would move the request to a private
  # pool (`request/2`), and only on `gen_tcp`'s default backend: the other one
  # (`kernel`'s `inet_backend`) crashes on any `:tcp_module` but OTP's own. OTP
  # reads that setting once, at boot, so this asks for the backend `gen_tcp`
  # uses, not for the setting. `:inet.inet_backend/0` is exported but not
  # documented; it was checked in OTP's source.
  #
  # Public for the test, as `connect_target/3` is.
  @doc false
  @spec connect_by_address(keyword(), :inet.ip_address() | nil, atom()) :: keyword()
  def connect_by_address(target, pinned_ip, backend \\ :inet.inet_backend())

  def connect_by_address(target, {_, _, _, _}, :inet) do
    if Keyword.has_key?(target[:connect_options], :transport_opts),
      do: put_in(target, [:connect_options, :transport_opts, :tcp_module], PinnedTCP),
      else: target
  end

  def connect_by_address(target, _pinned_ip, _backend), do: target

  # The `Host` header to restore when the URL host has been replaced by a pinned
  # literal. Empty when not pinning — Req derives `Host` from the URL then.
  #
  # Public for the same reason as `connect_target/3`: a wrong `Host` reaches a
  # vhost that serves somebody else's site, and nothing about the request looks
  # broken.
  @doc false
  @spec host_header(String.t(), :inet.ip_address() | nil) :: [{String.t(), String.t()}]
  def host_header(_url, nil), do: []

  # A URL with no host cannot be pinned, so `dispatch/4` never reaches this with
  # one — `SafeUrl` refused it first. Stated as a clause rather than left to
  # raise inside `String.contains?/2`, because the function is public now and a
  # direct caller deserves `[]` (send no override) over a FunctionClauseError.
  def host_header(url, _pinned_ip) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} = uri when is_binary(host) and host != "" -> [host_tuple(uri, host)]
      _no_host -> []
    end
  end

  def host_header(_url, _pinned_ip), do: []

  defp host_tuple(uri, host) do
    default_port = if uri.scheme == "https", do: 443, else: 80

    # `URI.parse/1` strips the brackets off an IPv6 literal, and a bare
    # `2606:2800::1:8443` is not a host and a port — it is ambiguous, and RFC
    # 3986 requires the brackets back before the `:port` can mean anything.
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    {"host", if(uri.port in [nil, default_port], do: host, else: "#{host}:#{uri.port}")}
  end
end
