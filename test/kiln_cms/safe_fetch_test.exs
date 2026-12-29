defmodule KilnCMS.SafeFetchTest do
  @moduledoc """
  `KilnCMS.SafeFetch`: the redirect following added for the link checker (#474),
  and the address pinning and byte cap the module exists for (#753).

  Following a redirect means dialling an address the caller never chose, so
  every hop has to go back through `SafeUrl` — the moment it does not, an open
  redirect on a trusted host is a path to the metadata service.

  The pinning is asserted as a **value** (`connect_target/3`, `host_header/2`)
  rather than through a request, because a `Req.Test` round trip cannot see any
  of it: the plug adapter never opens a socket, so a request-level test passes
  identically with `verify: :verify_none`, no SNI and no cacerts. Those options
  all fail *open* when wrong, which is why they went untested long enough to
  hide the IPv6 double-bracketing that made every IPv6 endpoint unreachable.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.SafeFetch
  alias KilnCMS.Test.PinnedFetch

  @url "https://example.test/start"

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  defp opts(extra \\ []), do: Keyword.merge([req_options: [plug: {Req.Test, __MODULE__}]], extra)

  defp redirect_to(conn, status, location) do
    conn
    |> Plug.Conn.put_resp_header("location", location)
    |> Plug.Conn.send_resp(status, "")
  end

  describe "by default nothing is followed" do
    test "a 301 comes back as a 301" do
      stub(fn conn -> redirect_to(conn, 301, "/moved") end)

      assert {:ok, %{status: 301}} = SafeFetch.get(@url, opts())
    end
  end

  describe "with :max_redirects" do
    test "the chain is followed to its destination" do
      stub(fn conn ->
        case conn.request_path do
          "/start" -> redirect_to(conn, 302, "/second")
          "/second" -> redirect_to(conn, 302, "/third")
          "/third" -> Plug.Conn.send_resp(conn, 200, "arrived")
        end
      end)

      assert {:ok, %{status: 200, body: "arrived"}} =
               SafeFetch.get(@url, opts(max_redirects: 5))
    end

    test "a relative Location is merged against the URL that sent it" do
      stub(fn conn ->
        case conn.request_path do
          "/start" -> redirect_to(conn, 301, "elsewhere")
          "/elsewhere" -> Plug.Conn.send_resp(conn, 200, "ok")
        end
      end)

      assert {:ok, %{status: 200}} = SafeFetch.get(@url, opts(max_redirects: 2))
    end

    test "running out of hops returns the 3xx, not an error" do
      # The distinction a link checker needs: "the chain is too long" is a fact
      # about the link, while an error is a fact about us refusing to dial.
      stub(fn conn -> redirect_to(conn, 302, "/#{System.unique_integer([:positive])}") end)

      assert {:ok, %{status: 302}} = SafeFetch.get(@url, opts(max_redirects: 2))
    end

    test "every hop is re-validated, so a redirect into a private address is refused" do
      # The whole reason redirects are followed by hand. Handing the chain to the
      # HTTP client would resolve this hop inside the client, past every check.
      stub(fn conn ->
        case conn.request_path do
          "/start" -> redirect_to(conn, 302, "http://127.0.0.1/metadata")
          _other -> Plug.Conn.send_resp(conn, 200, "should never be reached")
        end
      end)

      assert {:error, message} = SafeFetch.get(@url, opts(max_redirects: 3))
      assert message =~ "blocked redirect from https://example.test: "
      assert message =~ "private or link-local"
    end

    test "a POST redirected with 303 becomes a GET and loses its body" do
      test_pid = self()

      stub(fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:hit, conn.method, conn.request_path, body})

        case conn.request_path do
          "/start" -> redirect_to(conn, 303, "/after")
          "/after" -> Plug.Conn.send_resp(conn, 200, "")
        end
      end)

      assert {:ok, %{status: 200}} = SafeFetch.post(@url, "payload", opts(max_redirects: 2))

      assert_received {:hit, "POST", "/start", "payload"}
      # Replaying a body against a target the caller never chose is how a
      # redirect becomes a request forgery.
      assert_received {:hit, "GET", "/after", ""}
    end

    test "a HEAD stays a HEAD across a 303" do
      test_pid = self()

      stub(fn conn ->
        send(test_pid, {:hit, conn.method})

        case conn.request_path do
          "/start" -> redirect_to(conn, 303, "/after")
          "/after" -> Plug.Conn.send_resp(conn, 200, "")
        end
      end)

      assert {:ok, %{status: 200}} = SafeFetch.head(@url, opts(max_redirects: 2))

      assert_received {:hit, "HEAD"}
      assert_received {:hit, "HEAD"}
    end

    test "credentials are dropped when the host changes, and kept when it does not" do
      test_pid = self()

      stub(fn conn ->
        send(test_pid, {:auth, conn.host, Plug.Conn.get_req_header(conn, "authorization")})

        case conn.request_path do
          "/start" -> redirect_to(conn, 302, "/same-host")
          "/same-host" -> redirect_to(conn, 302, "https://elsewhere.test/end")
          "/end" -> Plug.Conn.send_resp(conn, 200, "")
        end
      end)

      assert {:ok, %{status: 200}} =
               SafeFetch.get(
                 @url,
                 opts(max_redirects: 3, headers: [{"authorization", "Bearer s"}])
               )

      assert_received {:auth, "example.test", ["Bearer s"]}
      assert_received {:auth, "example.test", ["Bearer s"]}
      # Whoever controls a `Location` must not be handed the caller's secret.
      assert_received {:auth, "elsewhere.test", []}
    end
  end

  describe ":truncate_body" do
    test "turns an over-length body into a truncated response instead of an error" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, String.duplicate("x", 5_000)) end)

      assert {:error, message} = SafeFetch.get(@url, opts(max_bytes: 1_000))
      assert message =~ "exceeded 1000 bytes"

      assert {:ok, %{status: 200, body: body}} =
               SafeFetch.get(@url, opts(max_bytes: 1_000, truncate_body: true))

      assert byte_size(body) == 1_000
    end
  end

  # #753's acceptance list. These are the properties the module exists for, as
  # opposed to the redirect behaviour above, which is what it grew later.
  describe "the address check" do
    # Compared whole, not with `=~ "blocked URL:"`. All five refusals name the
    # same reason, and a substring assertion would stay green if one of them
    # started failing as *unparseable* instead of as link-local — which is a
    # different control, and one of them not running is the thing worth
    # catching. No stub is registered for this module in these two tests, so an
    # escaped request raises `Req.Test`'s "cannot find mock/stub" rather than
    # reaching a socket — the plug is always injected by `opts/1`, so "it would
    # open a real connection" would not have been true.
    test "a private or link-local address is refused before anything is dialled" do
      for url <- [
            "http://127.0.0.1/x",
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]/x",
            "http://10.0.0.1/x",
            "http://192.168.1.1/x"
          ] do
        assert SafeFetch.get(url, opts()) ==
                 {:error, "blocked URL: must not target private or link-local addresses"},
               "#{url} was not refused as a private address"
      end
    end

    test "a URL with no host is refused rather than crashing" do
      no_host = {:error, "blocked URL: must be a valid URL with a host"}

      assert SafeFetch.get("not a url", opts()) == no_host
      assert SafeFetch.get(nil, opts()) == no_host
      assert SafeFetch.get("mailto:a@b.test", opts()) == no_host
    end

    # `host_header/2` is public since #753 so the pinning can be asserted, and a
    # public function should not raise on a shape `dispatch/4` merely happens
    # never to hand it.
    test "host_header tolerates a URL it could never actually have pinned" do
      assert SafeFetch.host_header("not a url", {127, 0, 0, 1}) == []
      assert SafeFetch.host_header("mailto:a@b.test", {127, 0, 0, 1}) == []
      assert SafeFetch.host_header(nil, {127, 0, 0, 1}) == []
    end
  end

  # `connect_target/3` and `host_header/2` are asserted as values, not through a
  # request: every one of these options fails *open* when wrong (SNI aimed at an
  # IP still connects, it just stops verifying the hostname), and `Req.Test`'s
  # plug adapter never opens a socket, so a round-trip test would pass on all of
  # them being absent.
  describe "the pinned connection keeps TLS pointed at the real hostname" do
    @pinned {93, 184, 216, 34}

    test "https carries SNI and hostname verification for the ORIGINAL host" do
      options = SafeFetch.connect_target("https://acme.test/webhooks", @pinned, 5_000)

      # Dialled by literal address — that is the whole point of the pin.
      assert options[:url] == "https://93.184.216.34/webhooks"

      transport = options[:connect_options][:transport_opts]

      assert transport[:verify] == :verify_peer
      assert is_list(transport[:cacerts]) and transport[:cacerts] != []
      # A charlist of the NAME. `~c"93.184.216.34"` here would still connect.
      assert transport[:server_name_indication] == ~c"acme.test"
      assert is_function(transport[:customize_hostname_check][:match_fun], 2)
    end

    # Regression: the host was bracketed by hand *and* by `URI.to_string/1`,
    # yielding `https://[[2606:2800::1]]/x`. Unparseable, so a webhook to any
    # endpoint whose DNS answer is IPv6 could never be delivered — and no test
    # touched the pinning path, so it had never been seen.
    test "an IPv6 pin is bracketed exactly once" do
      options =
        SafeFetch.connect_target("https://acme.test/x", {0x2606, 0x2800, 0, 0, 0, 0, 0, 1}, 5_000)

      assert options[:url] == "https://[2606:2800::1]/x"
      # And it round-trips: an unparseable URL is what the bug produced.
      assert %URI{host: "2606:2800::1", scheme: "https", path: "/x"} = URI.parse(options[:url])

      assert options[:connect_options][:transport_opts][:server_name_indication] == ~c"acme.test"
    end

    test "an IPv6 literal URL keeps its brackets in the Host header" do
      pinned = {0x2606, 0x2800, 0, 0, 0, 0, 0, 1}

      assert SafeFetch.host_header("https://[2606:2800::1]/x", pinned) ==
               [{"host", "[2606:2800::1]"}]

      # Without the brackets `2606:2800::1:8443` is neither a host nor a
      # host:port — RFC 3986 needs them before the `:port` can mean anything.
      assert SafeFetch.host_header("https://[2606:2800::1]:8443/x", pinned) ==
               [{"host", "[2606:2800::1]:8443"}]
    end

    test "http pins the address and adds no TLS options" do
      options = SafeFetch.connect_target("http://acme.test/x", @pinned, 5_000)

      assert options[:url] == "http://93.184.216.34/x"
      refute Keyword.has_key?(options[:connect_options], :transport_opts)
    end

    test "not pinning leaves the URL alone" do
      options = SafeFetch.connect_target("https://acme.test/x", nil, 5_000)

      assert options[:url] == "https://acme.test/x"
      refute Keyword.has_key?(options[:connect_options], :transport_opts)
    end

    test "the original Host is restored, including a non-default port" do
      assert SafeFetch.host_header("https://acme.test/x", @pinned) == [{"host", "acme.test"}]
      assert SafeFetch.host_header("http://acme.test/x", @pinned) == [{"host", "acme.test"}]

      assert SafeFetch.host_header("https://acme.test:8443/x", @pinned) ==
               [{"host", "acme.test:8443"}]

      assert SafeFetch.host_header("http://acme.test:8080/x", @pinned) ==
               [{"host", "acme.test:8080"}]

      # Default ports are elided rather than spelled out — `acme.test:443` is a
      # different `Host` to a vhost that matches on the literal string.
      assert SafeFetch.host_header("https://acme.test:443/x", @pinned) == [{"host", "acme.test"}]
      assert SafeFetch.host_header("http://acme.test:80/x", @pinned) == [{"host", "acme.test"}]

      # Nothing to restore when the URL was never rewritten.
      assert SafeFetch.host_header("https://acme.test/x", nil) == []
    end
  end

  # Req starts one Finch per distinct set of connect options and never stops
  # it. The pinned TLS options carry the hostname, so each host fetched used to
  # leave a supervisor tree and its atoms behind for the life of the node.
  describe "a pinned TLS request leaves no connection pool behind" do
    defp pool_slots, do: Enum.map(1..32, &Module.concat(SafeFetch, "Pool#{&1}"))

    defp req_pools, do: DynamicSupervisor.count_children(Req.FinchSupervisor).active

    test "three hostnames, no new Req pool and every slot free again" do
      before = req_pools()

      for host <- ~w(a.pool.test b.pool.test c.pool.test) do
        # Port 1 on loopback: refused at once. The pool is started either way.
        options =
          [method: :get, retry: false, redirect: false] ++
            SafeFetch.connect_target("https://#{host}:1/x", {127, 0, 0, 1}, 500)

        assert {:error, _refused} = SafeFetch.request_on_private_pool(options)
      end

      assert req_pools() == before
      assert Enum.all?(pool_slots(), &(Process.whereis(&1) == nil))
    end

    test "a caller killed mid-request frees its slot" do
      test = self()

      {pid, ref} =
        spawn_monitor(fn ->
          # A non-routable address: the connect hangs until its timeout.
          options =
            [method: :get, retry: false, redirect: false] ++
              SafeFetch.connect_target("https://slow.pool.test/x", {10, 255, 255, 1}, 30_000)

          send(test, :started)
          SafeFetch.request_on_private_pool(options)
        end)

      assert_receive :started
      Process.sleep(100)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      Process.sleep(200)

      assert Enum.all?(pool_slots(), &(Process.whereis(&1) == nil))
    end
  end

  # The pinned path itself, on slots of the test's own: the node's are never
  # taken, and `PinnedFetch` answers in place of a connection.
  describe "the wait for an outbound slot" do
    @refused {:error, "request failed: :too_many_outbound_requests"}

    setup do
      PinnedFetch.enable!(["example.test"], fn _request ->
        Req.Response.new(status: 200, body: "answered")
      end)
    end

    defp now, do: System.monotonic_time(:millisecond)

    defp pinned(pool, extra \\ []) do
      test = self()
      on_event = fn event -> send(test, {:slot, event}) end

      SafeFetch.get(
        @url,
        [
          req_options: PinnedFetch.req_options(),
          pool: Keyword.put_new(pool, :on_event, on_event)
        ] ++ extra
      )
    end

    # What was reported so far, in order.
    defp events do
      {:messages, messages} = Process.info(self(), :messages)
      for {:slot, event} <- messages, do: event
    end

    # No slot for `passes` passes, then `slot`.
    defp free_after(passes, slot) do
      count = :counters.new(1, [:atomics])

      fn ->
        :counters.add(count, 1, 1)
        if :counters.get(count, 1) > passes, do: [slot], else: []
      end
    end

    test "a host the stub was not given is unknown, and reported" do
      slot = PinnedFetch.slot()

      assert {:error, "blocked URL: " <> _reason} =
               SafeFetch.get("https://other.test/",
                 req_options: PinnedFetch.req_options(),
                 pool: [slots: fn -> [slot] end]
               )

      assert_received {:unexpected_host, "other.test"}
      refute_received {:pinned_request, _slot}
    end

    test "no free slot by `wait_until` is refused, and says it waited" do
      assert pinned(slots: fn -> [] end, wait_until: now() - 1) == @refused

      assert Enum.filter(events(), &is_atom/1) == [:resolving, :waiting]
      refute_received {:pinned_request, _slot}
    end

    test "a `wait_until` that has passed still tries every slot once" do
      slot = PinnedFetch.slot()

      assert {:ok, %{body: "answered"}} = pinned(slots: fn -> [slot] end, wait_until: now() - 1)
      assert_received {:pinned_request, ^slot}
      refute_received {:slot, :waiting}
      refute_received {:slot, :acquired}
    end

    test "a request that waits reports it once, and that it then got a slot" do
      slot = PinnedFetch.slot()

      assert {:ok, %{body: "answered"}} =
               pinned(slots: free_after(3, slot), wait_until: now() + 20_000)

      assert_received {:pinned_request, ^slot}

      assert [:resolving, {:resolved, _ms}, :waiting, :acquired] = events()
    end

    test "without `wait_until` a request still waits for a slot" do
      slot = PinnedFetch.slot()

      assert {:ok, %{body: "answered"}} = pinned(slots: free_after(1, slot))
      assert_received {:pinned_request, ^slot}
    end

    test "a redirect keeps the first request's `wait_until`" do
      wait_until = now() + 200
      passes = :counters.new(1, [:atomics])
      slot = PinnedFetch.slot()

      # The first hop gets a slot at once, and answers after the limit.
      PinnedFetch.enable!(["example.test"], fn _request ->
        Process.sleep(max(wait_until - now() + 1, 0))
        Req.Response.new(status: 302, headers: [{"location", "/next"}], body: "")
      end)

      slots = fn ->
        :counters.add(passes, 1, 1)
        if :counters.get(passes, 1) == 1, do: [slot], else: []
      end

      assert pinned([slots: slots, wait_until: wait_until], max_redirects: 1) == @refused
      assert_received {:pinned_request, ^slot}
      refute_received {:pinned_request, _slot}
      assert :counters.get(passes, 1) == 2
    end

    test "a slot held by another pool is taken until that pool stops, and freed after use" do
      slot = PinnedFetch.slot()
      start_supervised!({Finch, name: slot}, id: :holder)

      assert pinned(slots: fn -> [slot] end, wait_until: now() - 1) == @refused
      refute_received {:pinned_request, _slot}

      stop_supervised!(:holder)

      assert {:ok, %{body: "answered"}} = pinned(slots: fn -> [slot] end, wait_until: now() - 1)
      assert Process.whereis(slot) == nil
    end

    test "a slot is freed when `on_event` raises" do
      slot = PinnedFetch.slot()

      on_event = fn
        :waiting -> :ok
        :acquired -> raise "on_event failed"
        _lookup -> :ok
      end

      assert_raise RuntimeError, "on_event failed", fn ->
        pinned(slots: free_after(1, slot), wait_until: now() + 20_000, on_event: on_event)
      end

      refute_received {:pinned_request, _slot}
      assert Process.whereis(slot) == nil
    end
  end

  # On slots of the test's own, as above. What each lookup gives is the test's.
  describe "what is reported about lookups" do
    @private {10, 0, 0, 1}

    defp lookups(url, answer, opts \\ []) do
      {stub, opts} = Keyword.split(opts, [:resolve, :dns_timeout_ms])
      PinnedFetch.enable!(["example.test", "next.test"], answer, stub)
      slot = PinnedFetch.slot()
      test = self()

      pool = [slots: fn -> [slot] end, on_event: &send(test, {:slot, &1})]
      SafeFetch.get(url, [req_options: PinnedFetch.req_options(), pool: pool] ++ opts)
    end

    defp ok(_request), do: Req.Response.new(status: 200, body: "answered")

    defp to_next(_request) do
      Req.Response.new(status: 302, headers: [{"location", "https://next.test/"}], body: "")
    end

    test "one that gives an address: before it, and how long it took after it" do
      slow = fn host ->
        Process.sleep(50)
        PinnedFetch.found(host)
      end

      assert {:ok, %{status: 200}} = lookups(@url, &ok/1, resolve: slow)
      assert [:resolving, {:resolved, ms}] = events()
      assert ms >= 50
    end

    for {what, resolve, error} <- [
          {"fails", quote(do: fn _host -> {:error, :nxdomain} end),
           "hostname could not be resolved"},
          {"gives no address", quote(do: &PinnedFetch.found(&1, [])),
           "hostname could not be resolved"},
          {"says it timed out", quote(do: fn _host -> {:error, :timeout} end),
           "hostname resolution timed out"},
          {"gives a refused address", quote(do: &PinnedFetch.found(&1, [@private])),
           "must not resolve to a private or link-local address"},
          {"gives a refused address after another",
           quote(do: &PinnedFetch.found(&1, [{93, 184, 216, 34}, @private])),
           "must not resolve to a private or link-local address"}
        ] do
      test "one that #{what}: nothing after it, and the same error as ever" do
        error = {:error, "blocked URL: " <> unquote(error)}

        assert lookups(@url, &ok/1, resolve: unquote(resolve)) == error
        assert events() == [:resolving]
        refute_received {:pinned_request, _slot}

        # Nor does the error depend on `:pool`.
        assert SafeFetch.get(@url, req_options: PinnedFetch.req_options()) == error
        assert events() == [:resolving]
      end
    end

    test "one that runs out of time: nothing after it, and the same error as ever" do
      slow = fn host ->
        Process.sleep(5_000)
        PinnedFetch.found(host)
      end

      assert lookups(@url, &ok/1, resolve: slow, dns_timeout_ms: 50) ==
               {:error, "blocked URL: hostname resolution timed out"}

      assert events() == [:resolving]
    end

    test "a URL that is refused: nothing after it" do
      assert {:error, "blocked URL: " <> _} = lookups("https://host.internal/", &ok/1)
      assert events() == [:resolving]
      refute_received {:lookup, _host}
    end

    test "each redirect that is followed, whichever way its lookup goes" do
      answer = fn request ->
        if count_request() == 1, do: to_next(request), else: ok(request)
      end

      assert {:ok, %{status: 200}} = lookups(@url, answer, max_redirects: 1)
      assert [:resolving, {:resolved, _}, :resolving, {:resolved, _}] = events()
      assert_received {:lookup, "next.test"}
      flush()

      resolve = fn host ->
        if host == ~c"next.test", do: {:error, :nxdomain}, else: PinnedFetch.found(host)
      end

      assert {:error, "blocked redirect from " <> _} =
               lookups(@url, &to_next/1, resolve: resolve, max_redirects: 1)

      assert [:resolving, {:resolved, _}, :resolving] = events()
    end

    # A request runs in the process that asked for it.
    defp count_request do
      count = Process.get(:requests, 0) + 1
      Process.put(:requests, count)
      count
    end

    defp flush do
      receive do
        _message -> flush()
      after
        0 -> :ok
      end
    end

    # The test environment, where a stubbed host has no address.
    test "with lookups turned off" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, "") end)
      test = self()

      assert {:ok, %{status: 200}} =
               SafeFetch.get(@url, opts(pool: [on_event: &send(test, {:slot, &1})]))

      assert [:resolving, {:resolved, _ms}] = events()
    end
  end

  # The error is the test's, in place of a connection's.
  describe "what is reported about a request with no socket" do
    defp failing(error, opts \\ []), do: lookups(@url, fn _request -> error end, opts)

    defp request_failed(error), do: {:error, "request failed: #{inspect(error)}"}

    # As `gen_tcp` gives each, and as its `socket` backend can.
    for local <- [:emfile, :enfile, :system_limit, :enobufs, :enomem, :eaddrnotavail],
        reason <- [local, {:shutdown, local}] do
      test "#{inspect(reason)}: reported, and the same error as ever" do
        error = %Req.TransportError{reason: unquote(reason)}

        assert failing(error) == request_failed(error)
        assert [:resolving, {:resolved, _ms}, :no_socket] = events()

        # Nor does the error depend on `:pool`.
        assert SafeFetch.get(@url, req_options: PinnedFetch.req_options()) ==
                 request_failed(error)

        assert [:resolving, {:resolved, _ms}, :no_socket] = events()
      end
    end

    test "any other error: not reported, and the same error as ever" do
      reasons = [
        :econnrefused,
        :closed,
        :econnreset,
        :timeout,
        :etimedout,
        :enetunreach,
        :ehostunreach,
        :eacces,
        :eperm,
        {:tls_alert, {:handshake_failure, ~c"emfile"}},
        {:shutdown, :econnrefused},
        {:shutdown, :closed},
        {:shutdown, {:shutdown, :emfile}},
        {:error, :emfile}
      ]

      same =
        for error <-
              Enum.map(reasons, &%Req.TransportError{reason: &1}) ++
                [%Req.HTTPError{protocol: :http1, reason: :emfile}],
            do: {error, error}

      # What `KilnCMS.FetchError` keeps of a reason that isn't on its list.
      stripped = [
        {%Req.TransportError{reason: {:shutdown, "emfile"}},
         %Req.TransportError{reason: :shutdown}},
        {%Req.TransportError{reason: "emfile"}, %Req.TransportError{reason: :unnamed_error}},
        {%RuntimeError{message: "%Req.TransportError{reason: :emfile}"}, RuntimeError}
      ]

      for {error, told} <- same ++ stripped do
        assert failing(error) == request_failed(told)
        assert [:resolving, {:resolved, _ms}] = events()
        flush()
      end
    end

    test "by the process making the request, before it has the error" do
      test = self()
      slot = PinnedFetch.slot()

      PinnedFetch.enable!(["example.test"], fn _request ->
        %Req.TransportError{reason: :emfile}
      end)

      on_event = fn event ->
        # Anything left to run after the request would come after this.
        Process.sleep(50)
        send(test, {:slot, {event, self()}})
      end

      assert {:error, "request failed: " <> _} =
               SafeFetch.get(@url,
                 req_options: PinnedFetch.req_options(),
                 pool: [slots: fn -> [slot] end, on_event: on_event]
               )

      assert {:no_socket, ^test} = List.last(events())
    end

    test "once, while its pool is still running" do
      error = %Req.TransportError{reason: :emfile}
      slot = PinnedFetch.slot()
      test = self()
      PinnedFetch.enable!(["example.test"], fn _request -> error end)

      on_event = fn event -> send(test, {:slot, {event, running?(slot)}}) end

      assert SafeFetch.get(@url,
               req_options: PinnedFetch.req_options(),
               pool: [slots: fn -> [slot] end, on_event: on_event]
             ) == request_failed(error)

      assert [
               {:resolving, false},
               {{:resolved, _ms}, false},
               {:no_socket, true}
             ] = events()

      refute running?(slot)
    end

    # The pool's own supervisor, and the process that holds its name.
    defp running?(slot) do
      pid = Process.whereis(slot)
      supervisor = Process.whereis(Module.concat(slot, "Supervisor"))

      is_pid(pid) and Process.alive?(pid) and is_pid(supervisor) and Process.alive?(supervisor)
    end

    # No private pool: one that a stub answers, and one that isn't pinned HTTPS.
    test "once, on a request without a pool of its own" do
      test = self()
      pool = [slots: fn -> flunk("asked for a slot") end, on_event: &send(test, {:slot, &1})]

      stub(fn conn -> Req.Test.transport_error(conn, :emfile) end)

      assert SafeFetch.get(@url, opts(pool: pool)) ==
               request_failed(%Req.TransportError{reason: :emfile})

      assert [:resolving, {:resolved, _ms}, :no_socket] = events()
      flush()

      error = %Req.TransportError{reason: :enfile}
      PinnedFetch.enable!(["example.test"], fn _request -> error end)

      assert SafeFetch.get("http://example.test/",
               req_options: PinnedFetch.req_options(),
               pool: pool
             ) == request_failed(error)

      assert_received {:pinned_request, nil}
      assert [:resolving, {:resolved, _ms}, :no_socket] = events()
    end

    test "after a wait for a slot, and after a redirect" do
      error = %Req.TransportError{reason: :emfile}
      slot = PinnedFetch.slot()
      PinnedFetch.enable!(["example.test"], fn _request -> error end)

      assert pinned(slots: free_after(1, slot), wait_until: now() + 20_000) ==
               request_failed(error)

      assert [:resolving, {:resolved, _}, :waiting, :acquired, :no_socket] = events()
      flush()

      answer = fn request -> if count_request() == 1, do: to_next(request), else: error end
      assert lookups(@url, answer, max_redirects: 1) == request_failed(error)
      assert [:resolving, {:resolved, _}, :resolving, {:resolved, _}, :no_socket] = events()
    end
  end

  describe "the byte cap" do
    test "an over-length body is an error, and the default cap applies unasked" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, String.duplicate("x", 300 * 1024)) end)

      assert {:error, message} = SafeFetch.get(@url, opts())
      assert message =~ "exceeded #{256 * 1024} bytes"
    end

    test "a body at exactly the cap is not an error" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, String.duplicate("x", 1_000)) end)

      assert {:ok, %{body: body}} = SafeFetch.get(@url, opts(max_bytes: 1_000))
      assert byte_size(body) == 1_000
    end

    # The cap has to hold while the bytes are still arriving. A `content-length`
    # is written by the far end, so trusting it is trusting the attacker.
    test "a lying content-length does not raise the cap" do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-length", "10")
        |> Plug.Conn.send_resp(200, String.duplicate("x", 5_000))
      end)

      assert {:error, message} = SafeFetch.get(@url, opts(max_bytes: 1_000))
      assert message =~ "exceeded 1000 bytes"
    end
  end

  describe "the caller always gets bytes" do
    # `decode_body: false`. Req otherwise decodes by content-type, so `body`
    # would be a map on a JSON response and a binary on everything else — two
    # shapes for the caller to handle, and decoding happening *before* the size
    # cap rather than after it.
    test "a JSON response comes back as an undecoded binary" do
      stub(fn conn -> Req.Test.json(conn, %{ok: true, n: 1}) end)

      assert {:ok, %{body: body}} = SafeFetch.get(@url, opts())
      assert is_binary(body)
      assert body == ~s({"ok":true,"n":1}) or body == ~s({"n":1,"ok":true})
    end

    test "an empty body is an empty binary, not nil" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 204, "") end)

      assert {:ok, %{status: 204, body: ""}} = SafeFetch.get(@url, opts())
    end
  end
end
