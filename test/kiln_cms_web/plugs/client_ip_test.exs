defmodule KilnCMSWeb.Plugs.ClientIpTest do
  @moduledoc """
  `KilnCMSWeb.Plugs.ClientIp` — proxy-aware `remote_ip`, and the warning that
  makes the unset-behind-a-proxy trap visible (#564).

  Rate limiting keys on `remote_ip`. Behind a reverse proxy with
  `TRUSTED_PROXIES` unset, every request carries the proxy's address and every
  bucket collapses to one counter for the whole internet — an availability
  problem and a security one, with nothing to show for it. The plug cannot fix
  that (trusting `X-Forwarded-For` unconditionally is strictly worse), so it says
  so instead.

  With `TRUSTED_PROXIES` set, the rule is ADR 0123's: only listed addresses are
  proxies, one header is read, and a client that can't be named is unknown.

  `async: false`: `:trusted_proxies`, `:trusted_proxy_header`,
  `:client_ip_header` and the warning latches are global.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn

  alias KilnCMSWeb.Plugs.ClientIp

  @moduletag :capture_log

  # What the test config says, restored after each test rather than a captured
  # value (memory of #1614: a captured `nil` faithfully re-applies a leak).
  @configured_header Application.compile_env(:kiln_cms, :client_ip_header)

  setup do
    previous = Application.get_env(:kiln_cms, :trusted_proxies)
    ClientIp.reset_forwarding_warning()
    ClientIp.reset_refused_header_warning()
    ClientIp.reset_proxy_warnings()
    Application.delete_env(:kiln_cms, :trusted_proxy_header)

    on_exit(fn ->
      ClientIp.reset_forwarding_warning()
      ClientIp.reset_refused_header_warning()
      ClientIp.reset_proxy_warnings()
      Application.delete_env(:kiln_cms, :trusted_proxy_header)

      case @configured_header do
        nil -> Application.delete_env(:kiln_cms, :client_ip_header)
        configured -> Application.put_env(:kiln_cms, :client_ip_header, configured)
      end

      case previous do
        nil -> Application.delete_env(:kiln_cms, :trusted_proxies)
        prev -> Application.put_env(:kiln_cms, :trusted_proxies, prev)
      end
    end)

    :ok
  end

  # The parsed list is cached per list, so switching lists parses the new one
  # rather than serving a previous test's.
  defp trust(proxies), do: Application.put_env(:kiln_cms, :trusted_proxies, proxies)

  defp forwarded(client_ip) do
    :get
    |> conn("/")
    |> Map.put(:remote_ip, {10, 0, 0, 1})
    |> put_req_header("x-forwarded-for", client_ip)
  end

  describe "with no trusted proxies (the default)" do
    setup do
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      :ok
    end

    test "leaves remote_ip as the direct peer, ignoring X-Forwarded-For" do
      # Captured only to keep the warning out of the suite's output; the
      # behaviour under test is the untouched remote_ip.
      {conn, _log} = with_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end)

      assert conn.remote_ip == {10, 0, 0, 1}
    end

    test "warns, naming the variable and what it costs" do
      log = capture_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end)

      assert log =~ "TRUSTED_PROXIES"
      assert log =~ "rate limiting"
    end

    # The plug runs before the rate limiter, so a line per request would let
    # anyone who can set a header amplify log volume.
    test "warns only once per node, however many forwarded requests arrive" do
      log =
        capture_log(fn ->
          for i <- 1..25, do: ClientIp.call(forwarded("203.0.113.#{rem(i, 250)}"), [])
        end)

      assert log |> String.split("TRUSTED_PROXIES is unset") |> length() == 2
    end

    # Paired with the warning tests: silence here is only meaningful because the
    # same setup DOES warn once a forwarding header is present.
    test "stays silent when no request is forwarded, then warns when one is" do
      assert capture_log(fn -> ClientIp.call(conn(:get, "/"), []) end) == ""

      assert capture_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end) =~
               "TRUSTED_PROXIES"
    end

    # The header is attacker-controlled and adds nothing: that it arrived at all
    # is the signal, so its contents must not reach the log.
    test "does not echo the header value into the log" do
      log = capture_log(fn -> ClientIp.call(forwarded("203.0.113.9, 198.51.100.4"), []) end)

      assert log =~ "TRUSTED_PROXIES"
      refute log =~ "203.0.113.9"
    end
  end

  # `TRUSTED_PROXIES=none`: clients connect directly, so a forwarding header is
  # the client's own.
  describe "with TRUSTED_PROXIES=none" do
    @visitor {198, 51, 100, 20}

    setup do
      Application.delete_env(:kiln_cms, :client_ip_header)
      trust(["none"])
      :ok
    end

    defp arrived(peer, headers), do: %{conn(:get, "/") | remote_ip: peer, req_headers: headers}

    defp sent_headers,
      do: for(name <- RemoteIp.Options.default(:headers), do: {name, "203.0.113.9"})

    test "the peer is the client over HTTP, whatever it sends, and nothing is logged" do
      log =
        capture_log(fn ->
          for header <- sent_headers() do
            conn = ClientIp.call(arrived(@visitor, [header]), [])

            assert conn.remote_ip == @visitor
            assert ClientIp.access_ip(conn) == @visitor
            refute ClientIp.untrusted_forwarding?(conn)
            refute ClientIp.untrusted_forwarding?([header])
          end
        end)

      assert log == ""
    end

    test "the peer is the client on a socket, whatever the header or the endpoint's marker says" do
      for x_headers <- [
            [],
            [{"x-kiln-forwarded", "0"}],
            [{"x-kiln-forwarded", "1"}],
            [{"x-forwarded-for", "203.0.113.9"}, {"x-kiln-forwarded", "1"}]
          ] do
        assert ClientIp.resolve(x_headers, @visitor) == @visitor
        assert ClientIp.socket_client(x_headers, @visitor) == @visitor
        assert ClientIp.socket_access(x_headers, @visitor) == {:ok, @visitor}
      end
    end

    test "an honoured platform header still decides" do
      Application.put_env(:kiln_cms, :client_ip_header, {:header, "fly-client-ip"})

      named = ClientIp.call(arrived(@visitor, [{"fly-client-ip", "203.0.113.9"}]), [])
      assert ClientIp.access_ip(named) == {203, 0, 113, 9}

      unnamed = ClientIp.call(arrived(@visitor, sent_headers()), [])
      assert ClientIp.access_ip(unnamed) == nil
    end

    # One setting says there is a proxy and the other that there is none.
    test "a refused platform header leaves a forwarded request without a client" do
      Application.put_env(:kiln_cms, :client_ip_header, {:refused, "fly-client-ip", "not Fly"})

      {forwarded, _log} =
        with_log(fn -> ClientIp.call(arrived(@visitor, sent_headers()), []) end)

      assert forwarded.remote_ip == @visitor
      assert ClientIp.access_ip(forwarded) == nil
      assert ClientIp.untrusted_forwarding?(forwarded)
      assert ClientIp.untrusted_forwarding?(sent_headers())
      assert ClientIp.socket_access([{"x-kiln-forwarded", "1"}], @visitor) == :refused

      assert ClientIp.access_ip(ClientIp.call(arrived(@visitor, []), [])) == @visitor
      assert ClientIp.socket_access([{"x-kiln-forwarded", "0"}], @visitor) == {:ok, @visitor}
    end

    test "a forwarding header from a loopback or private peer is logged once, without its value" do
      for peer <- [
            {127, 0, 0, 1},
            {10, 9, 9, 9},
            {100, 64, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0xAC12, 0x0001},
            {0xFD00, 0, 0, 0, 0, 0, 0, 1}
          ] do
        ClientIp.reset_proxy_warnings()

        log =
          capture_log(fn ->
            # Neither says anything about a proxy.
            ClientIp.call(arrived(peer, []), [])
            ClientIp.call(arrived(@visitor, sent_headers()), [])

            for _ <- 1..5, do: ClientIp.call(arrived(peer, sent_headers()), [])
            ClientIp.resolve([{"x-forwarded-for", "203.0.113.9"}], peer)
          end)

        assert log |> String.split("TRUSTED_PROXIES is none") |> length() == 2, inspect(peer)
        refute log =~ "TRUSTED_PROXIES is unset"
        refute log =~ "203.0.113.9"
        refute log =~ to_string(:inet.ntoa(peer))
      end
    end

    test "none beside an address trusts nothing, and the one error says why" do
      trust(["none", "10.0.0.0/8"])

      {conn, log} =
        with_log(fn ->
          ClientIp.call(forwarded("203.0.113.9"), [])
          ClientIp.call(forwarded("203.0.113.9"), [])
        end)

      assert conn.remote_ip == {10, 0, 0, 1}
      assert ClientIp.access_ip(conn) == nil
      assert ClientIp.untrusted_forwarding?(conn)
      assert log |> String.split("TRUSTED_PROXIES could not be parsed") |> length() == 2
      assert log =~ "can't be combined with anything else"
    end
  end

  describe "unvouched_forwarding/0" do
    test "names the setting that leaves every forwarded request without a sender" do
      refused = {:refused, "fly-client-ip", "not Fly"}
      honoured = {:header, "fly-client-ip"}

      for {header, proxies, expected} <- [
            {nil, [], :proxies_unset},
            {nil, ["none"], nil},
            {nil, ["10.0.0.0/8"], nil},
            {nil, ["none", "10.0.0.0/8"], :proxies_unreadable},
            {honoured, [], nil},
            {honoured, ["10.0.0.0/33"], nil},
            {refused, [], :header_refused},
            {refused, ["none"], :header_refused},
            {refused, ["10.0.0.0/8"], nil},
            {refused, ["10.0.0.0/33"], :proxies_unreadable}
          ] do
        Application.put_env(:kiln_cms, :client_ip_header, header)
        trust(proxies)

        assert ClientIp.unvouched_forwarding() == expected, inspect({header, proxies})

        assert ClientIp.untrusted_forwarding?([{"x-forwarded-for", "x"}]) == (expected != nil)
        refute ClientIp.untrusted_forwarding?([])
      end
    end
  end

  describe "with a malformed proxy list" do
    setup do
      # Was " 172.16.0.0/12": a stray space is now read as meant, since
      # `KilnCMS.Security.Cidr` trims where the library's parser raised.
      trust(["10.0.0.0/8", "172.16.0.0/33"])
      :ok
    end

    # This plug sits in the endpoint ahead of the router, so a raise here would
    # 500 every request including `/up`.
    test "degrades to trusting nothing instead of raising" do
      {conn, log} =
        with_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end)

      assert conn.remote_ip == {10, 0, 0, 1}
      assert log =~ "TRUSTED_PROXIES could not be parsed"
    end

    test "keeps serving on every subsequent request" do
      for _ <- 1..5 do
        conn = with_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end) |> elem(0)
        assert conn.remote_ip == {10, 0, 0, 1}
      end
    end

    test "admits nobody by address where a proxy is in front" do
      capture_log(fn ->
        # Forwarded, from any peer: the list was meant to name a proxy.
        assert ClientIp.access_ip(ClientIp.call(forwarded("203.0.113.9"), [])) == nil

        stranger = %{forwarded("203.0.113.9") | remote_ip: {198, 51, 100, 1}}
        assert ClientIp.access_ip(ClientIp.call(stranger, [])) == nil
        assert ClientIp.untrusted_forwarding?(ClientIp.call(stranger, []))

        # Not forwarded: a peer in an entry that does parse is still a proxy.
        direct = %{conn(:get, "/") | remote_ip: {10, 0, 0, 1}}
        assert ClientIp.access_ip(ClientIp.call(direct, [])) == nil

        direct = %{conn(:get, "/") | remote_ip: {198, 51, 100, 1}}
        assert ClientIp.access_ip(ClientIp.call(direct, [])) == {198, 51, 100, 1}
      end)
    end
  end

  describe "with trusted proxies configured" do
    setup do
      trust(["10.0.0.0/8"])
      :ok
    end

    test "rewrites remote_ip to the forwarded client" do
      conn = ClientIp.call(forwarded("203.0.113.9"), [])

      assert conn.remote_ip == {203, 0, 113, 9}
    end

    test "does not warn — the header is being honoured" do
      {conn, log} = with_log(fn -> ClientIp.call(forwarded("203.0.113.9"), []) end)

      # The rewrite is what makes the silence meaningful: the plug ran and
      # honoured the header, rather than being silent because nothing happened.
      assert conn.remote_ip == {203, 0, 113, 9}
      refute log =~ "TRUSTED_PROXIES"
    end
  end

  describe "the forwarding-header set" do
    # Detection stays wide while only one header is ever believed: any of these
    # says there is a proxy in front. Asserted against the library's list rather
    # than a second literal, so a `remote_ip` bump that adds a header widens it.
    test "detects every common forwarding header" do
      for header <- RemoteIp.Options.default(:headers) do
        ClientIp.reset_forwarding_warning()
        Application.put_env(:kiln_cms, :trusted_proxies, [])

        log =
          capture_log(fn ->
            :get |> conn("/") |> put_req_header(header, "203.0.113.9") |> ClientIp.call([])
          end)

        assert log =~ "TRUSTED_PROXIES", "expected #{header} to be detected"
      end
    end
  end

  # `resolve/2` is the socket half of the same rule (#715, #934). `call/2` is a
  # plug and cannot run on a `/live` handshake, so the endpoint hands the
  # transport's `:x_headers` and `:peer_data` here instead — and the whole point
  # of the socket sharing a bucket with the HTTP request that preceded it is
  # that the two answer identically.
  #
  # Nothing pinned it until now. Deleting the `proxies() == []` guard makes
  # `resolve/2` always believe `X-Forwarded-For`, so every socket sign-in bucket
  # keys on an attacker-supplied header — rotate the header, rotate the bucket,
  # unlimited `/sign-in` brute force — and the suite stayed fully green.
  describe "resolve/2 (the socket half)" do
    @proxy {10, 0, 0, 1}
    @client {203, 0, 113, 7}
    @x_headers [{"x-forwarded-for", "203.0.113.7"}]

    test "with no trusted proxies the header is ignored and the peer stands" do
      # The default, and the one that protects production. Captured only to keep
      # the forwarding warning out of the suite's output, as every sibling does.
      {answer, _log} = with_log(fn -> ClientIp.resolve(@x_headers, @proxy) end)

      assert answer == @proxy
    end

    test "with the peer inside a trusted proxy the forwarded client is used" do
      trust(["10.0.0.0/8"])

      assert ClientIp.resolve(@x_headers, @proxy) == @client
    end

    # Until ADR 0123 any non-empty list honoured the header whatever the peer's
    # address, so whoever reached the app directly chose its own.
    test "a peer the list does not name is not believed" do
      trust(["192.168.0.0/16"])

      capture_log(fn ->
        assert ClientIp.resolve(@x_headers, @proxy) == @proxy
        assert ClientIp.socket_client(@x_headers, @proxy) == nil
      end)
    end

    # Two hops: the configured ranges are all that separate the client from the
    # load balancer that forwarded it.
    test "the configured CIDRs decide which hop is the client" do
      chain = [{"x-forwarded-for", "203.0.113.7, 198.51.100.4"}]

      trust(["10.0.0.0/8", "198.51.100.0/24"])
      assert ClientIp.resolve(chain, @proxy) == @client

      # The load balancer left out of the list is taken for the client.
      trust(["10.0.0.0/8"])
      assert ClientIp.resolve(chain, @proxy) == {198, 51, 100, 4}
    end

    # A malformed CIDR degrades to "trust nothing", the same direction `call/2`
    # fails — a spoofable header is never honoured on the way down.
    test "a malformed proxy list falls back to the peer" do
      trust(["not-a-cidr"])

      assert ClientIp.resolve(@x_headers, @proxy) == @proxy
    end

    test "no header and no peer is nil, not a guess" do
      trust(["10.0.0.0/8"])

      assert ClientIp.resolve([], nil) == nil
    end

    # The docstring promises RFC 7239 `Forwarded:` cannot reach here, because
    # LiveView's `:x_headers` is exactly the `x-`-prefixed headers. That is an
    # upstream property, so the guarantee lives in the transport, and this is
    # what pins it.
    test "the transport hands over only x- headers, so Forwarded cannot arrive" do
      x_headers =
        :get
        |> conn("/")
        |> put_req_header("forwarded", "for=203.0.113.7")
        |> put_req_header("x-forwarded-for", "203.0.113.7")
        |> Phoenix.Socket.Transport.connect_info(KilnCMSWeb.Endpoint, [:x_headers], [])
        |> Map.fetch!(:x_headers)

      assert Enum.all?(x_headers, fn {name, _value} -> String.starts_with?(name, "x-") end)
      refute Enum.any?(x_headers, fn {name, _value} -> name == "forwarded" end)
    end

    # The invariant the docstring states out loud: two copies of "when do we
    # believe X-Forwarded-For" that drift would give the socket a different
    # client identity than the HTTP request that preceded it. Asserted as
    # equality between the two doors, so a change to either alone goes red.
    test "agrees with call/2 on the same request, trusted and not" do
      for proxies <- [[], ["10.0.0.0/8"], ["192.168.0.0/16"], ["not-a-cidr"]] do
        trust(proxies)
        ClientIp.reset_forwarding_warning()

        {plug_answer, _log} =
          with_log(fn ->
            "203.0.113.7" |> forwarded() |> ClientIp.call([]) |> Map.fetch!(:remote_ip)
          end)

        {socket_answer, _log} = with_log(fn -> ClientIp.resolve(@x_headers, @proxy) end)

        assert socket_answer == plug_answer,
               "socket and plug disagreed with trusted_proxies=#{inspect(proxies)}"
      end
    end
  end

  # #1548. A platform header is a request header trusted with no peer check, so
  # the cases that matter most are the ones where it must NOT be believed.
  describe "CLIENT_IP_HEADER (a platform's own client-address header)" do
    @fly %{"FLY_APP_NAME" => "kiln", "FLY_MACHINE_ID" => "148e123a"}
    @railway %{"RAILWAY_SERVICE_ID" => "svc", "RAILWAY_ENVIRONMENT_ID" => "env"}
    @do_app %{"APP_ID" => "8a3f9c2e-1b4d-4e5f-9a6b-7c8d9e0f1a2b"}

    defp with_header(header, value) do
      :get
      |> conn("/")
      |> Map.put(:remote_ip, {10, 0, 0, 1})
      |> put_req_header(header, value)
    end

    defp configure(env) do
      Application.put_env(:kiln_cms, :client_ip_header, ClientIp.header_setting(env))
    end

    test "unset (the default): the header is ignored and the peer stands" do
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      assert ClientIp.header_setting(%{}) == nil
      assert ClientIp.header_setting(Map.put(@fly, "CLIENT_IP_HEADER", "  ")) == nil

      configure(@fly)

      # `X-Real-IP` is also a forwarding header, so it trips the #564 warning.
      capture_log(fn ->
        for header <- ["fly-client-ip", "x-real-ip", "do-connecting-ip"] do
          conn = ClientIp.call(with_header(header, "203.0.113.9"), [])
          assert conn.remote_ip == {10, 0, 0, 1}, "#{header} believed without CLIENT_IP_HEADER"
        end
      end)
    end

    test "on the platform it names, the header is the client address" do
      for {header, markers} <- [
            {"fly-client-ip", @fly},
            {"x-real-ip", @railway},
            {"do-connecting-ip", @do_app}
          ] do
        # Case-insensitive, as HTTP header names are; Plug lowercases them.
        configure(Map.put(markers, "CLIENT_IP_HEADER", String.upcase(header)))

        assert ClientIp.header_setting(Map.put(markers, "CLIENT_IP_HEADER", header)) ==
                 {:header, header}

        assert ClientIp.call(with_header(header, "203.0.113.9"), []).remote_ip ==
                 {203, 0, 113, 9}

        assert ClientIp.call(with_header(header, " 2001:db8::7 "), []).remote_ip ==
                 {8193, 3512, 0, 0, 0, 0, 0, 7}
      end
    end

    test "it takes precedence over TRUSTED_PROXIES, and only that one header is believed" do
      trust(["10.0.0.0/8"])
      configure(Map.put(@fly, "CLIENT_IP_HEADER", "fly-client-ip"))

      conn =
        "198.51.100.4"
        |> forwarded()
        |> put_req_header("fly-client-ip", "203.0.113.9")
        |> put_req_header("x-real-ip", "192.0.2.1")
        |> ClientIp.call([])

      assert conn.remote_ip == {203, 0, 113, 9}
    end

    # Until ADR 0123 such a request fell through to TRUSTED_PROXIES. The platform's
    # proxy always writes its header, so a request without it did not come
    # through that proxy, and nothing else on it is believed.
    test "a request without the header keeps the peer, never the proxy path" do
      configure(Map.put(@fly, "CLIENT_IP_HEADER", "fly-client-ip"))

      for proxies <- [["10.0.0.0/8"], []] do
        trust(proxies)
        conn = ClientIp.call(forwarded("198.51.100.4"), [])

        assert conn.remote_ip == {10, 0, 0, 1}
        assert ClientIp.access_ip(conn) == nil
        assert ClientIp.resolve(@x_headers, {10, 0, 0, 1}) == {10, 0, 0, 1}
        assert ClientIp.socket_client(@x_headers, {10, 0, 0, 1}) == nil
      end
    end

    test "Railway's missing or malformed header leaves a socket without a client" do
      configure(Map.put(@railway, "CLIENT_IP_HEADER", "x-real-ip"))
      trust(["10.0.0.0/8"])

      for headers <- [
            @x_headers,
            [{"x-real-ip", "nobody"} | @x_headers],
            [{"x-real-ip", "203.0.113.9"}, {"x-real-ip", "203.0.113.10"}]
          ] do
        assert ClientIp.socket_client(headers, {10, 0, 0, 1}) == nil
        assert ClientIp.resolve(headers, {10, 0, 0, 1}) == {10, 0, 0, 1}
        conn = ClientIp.call(from_proxy(headers), [])
        assert {conn.remote_ip, ClientIp.access_ip(conn)} == {{10, 0, 0, 1}, nil}
      end
    end

    test "anything but exactly one address is not the proxy's and is ignored" do
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      configure(Map.put(@railway, "CLIENT_IP_HEADER", "x-real-ip"))

      capture_log(fn ->
        for value <- [
              "203.0.113.9, 198.51.100.4",
              "unknown",
              "",
              "203.0.113.9:443",
              "[2001:db8::7]"
            ] do
          assert ClientIp.call(with_header("x-real-ip", value), []).remote_ip == {10, 0, 0, 1},
                 "believed #{inspect(value)}"
        end
      end)
    end

    # The spoofing case: the variable copied onto a host where clients reach the
    # app directly. Any client could then send the header and pick its bucket.
    test "without the platform's markers it is refused, logged once, and ignored" do
      Application.put_env(:kiln_cms, :trusted_proxies, [])

      for {header, markers} <- [
            {"fly-client-ip", @fly},
            {"x-real-ip", @railway},
            {"do-connecting-ip", @do_app}
          ],
          missing <- Map.keys(markers) do
        env = markers |> Map.delete(missing) |> Map.put("CLIENT_IP_HEADER", header)
        assert {:refused, ^header, reason} = ClientIp.header_setting(env)
        assert reason =~ missing
      end

      # Another platform's markers are not this one's.
      assert {:refused, "fly-client-ip", _} =
               ClientIp.header_setting(Map.put(@railway, "CLIENT_IP_HEADER", "fly-client-ip"))

      # A placeholder is not an App Platform app id.
      assert {:refused, "do-connecting-ip", _} =
               ClientIp.header_setting(%{
                 "CLIENT_IP_HEADER" => "do-connecting-ip",
                 "APP_ID" => "${APP_ID}"
               })

      configure(%{"CLIENT_IP_HEADER" => "fly-client-ip"})
      ClientIp.reset_refused_header_warning()

      {conn, log} =
        with_log(fn -> ClientIp.call(with_header("fly-client-ip", "203.0.113.9"), []) end)

      assert conn.remote_ip == {10, 0, 0, 1}
      assert log =~ "CLIENT_IP_HEADER=fly-client-ip"
      assert log =~ "FLY_APP_NAME and FLY_MACHINE_ID are not set"
      refute log =~ "203.0.113.9"

      assert capture_log(fn ->
               ClientIp.call(with_header("fly-client-ip", "203.0.113.9"), [])
             end) == ""
    end

    test "a header no platform is known to set is refused" do
      for header <- ["x-forwarded-for", "true-client-ip", "cf-connecting-ip", "forwarded"] do
        env = Map.merge(@fly, Map.merge(@railway, @do_app))

        assert {:refused, ^header, reason} =
                 ClientIp.header_setting(Map.put(env, "CLIENT_IP_HEADER", header))

        assert reason =~ "Supported: do-connecting-ip, fly-client-ip, x-real-ip"
      end
    end

    test "the socket path agrees with the plug" do
      configure(Map.put(@railway, "CLIENT_IP_HEADER", "x-real-ip"))
      x_headers = [{"x-real-ip", "203.0.113.9"}, {"x-forwarded-for", "192.0.2.1"}]

      assert ClientIp.resolve(x_headers, {10, 0, 0, 1}) == {203, 0, 113, 9}

      assert ClientIp.call(with_header("x-real-ip", "203.0.113.9"), []).remote_ip ==
               {203, 0, 113, 9}

      # Unconfigured, the socket ignores it exactly as the plug does.
      Application.delete_env(:kiln_cms, :client_ip_header)
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      {answer, _log} = with_log(fn -> ClientIp.resolve(x_headers, {10, 0, 0, 1}) end)
      assert answer == {10, 0, 0, 1}
    end
  end

  # ADR 0123: with TRUSTED_PROXIES set, one header is read, only listed
  # addresses are proxies, and an entry that can't be read names nobody.
  describe "one header from a listed proxy" do
    @headers ["x-forwarded-for", "x-real-ip", "x-client-ip", "forwarded"]

    setup do
      trust(["10.0.0.0/8", "fd00::/8"])
      :ok
    end

    defp read_header(name) do
      Application.put_env(
        :kiln_cms,
        :trusted_proxy_header,
        ClientIp.proxy_header_setting(%{"TRUSTED_PROXY_HEADER" => name})
      )
    end

    # A conn holding exactly `headers`, in order, duplicates kept.
    defp from_proxy(headers, peer \\ {10, 0, 0, 1}),
      do: %{conn(:get, "/") | remote_ip: peer, req_headers: headers}

    defp header(name, address)
    defp header("forwarded", address), do: {"forwarded", "for=" <> address}
    defp header(name, address), do: {name, address}

    # What both doors say about one request: `{address, client}`.
    defp http(headers, peer \\ {10, 0, 0, 1}) do
      conn = ClientIp.call(from_proxy(headers, peer), [])
      {conn.remote_ip, ClientIp.access_ip(conn)}
    end

    # The socket's half, through what `Endpoint.call/2` adds first.
    defp socket(headers, peer \\ {10, 0, 0, 1}) do
      x_headers = handshake(headers, peer)
      {ClientIp.resolve(x_headers, peer), ClientIp.socket_client(x_headers, peer)}
    end

    defp handshake(headers, peer) do
      headers
      |> from_proxy(peer)
      |> ClientIp.mark_forwarding()
      |> Map.fetch!(:req_headers)
      |> Enum.filter(fn {name, _value} -> String.starts_with?(name, "x-") end)
    end

    @client {203, 0, 113, 9}
    @unknown {{10, 0, 0, 1}, nil}

    test "every pair of headers, in both orders: only the chosen one is read" do
      for chosen <- @headers, other <- @headers -- [chosen], order <- [:first, :last] do
        read_header(chosen)
        pair = [header(chosen, "203.0.113.9"), header(other, "198.51.100.66")]
        headers = if order == :first, do: pair, else: Enum.reverse(pair)
        label = "#{chosen} with #{other}, #{chosen} #{order}"

        capture_log(fn ->
          assert http(headers) == {@client, @client}, label

          if chosen == "forwarded",
            do: assert(socket(headers) == @unknown, label),
            else: assert(socket(headers) == http(headers), label)

          # Without the chosen header, the other one still names nobody.
          assert http([header(other, "198.51.100.66")]) == @unknown, label
          assert socket([header(other, "198.51.100.66")]) == @unknown, label
        end)
      end
    end

    test "all four at once, in every order" do
      for chosen <- @headers do
        read_header(chosen)

        headers =
          for name <- @headers,
              do: header(name, if(name == chosen, do: "203.0.113.9", else: "198.51.100.66"))

        capture_log(fn ->
          for order <- permutations(headers), do: assert(http(order) == {@client, @client})
        end)
      end
    end

    defp permutations([]), do: [[]]
    defp permutations(list), do: for(x <- list, rest <- permutations(list -- [x]), do: [x | rest])

    test "copies of a list header are one list, in the order they arrived" do
      for {values, expected} <- [
            {["198.51.100.66", "203.0.113.9"], {@client, @client}},
            {["203.0.113.9", "10.0.0.7"], {@client, @client}},
            {["198.51.100.66, 203.0.113.9", "10.0.0.7, 10.0.0.8"], {@client, @client}},
            {["203.0.113.9", "unknown"], @unknown},
            {["203.0.113.9", ""], @unknown}
          ] do
        read_header("x-forwarded-for")
        headers = Enum.map(values, &{"x-forwarded-for", &1})
        assert http(headers) == expected, inspect(values)
        assert socket(headers) == expected, inspect(values)

        read_header("forwarded")

        values =
          Enum.map(values, fn value ->
            value |> String.split(", ") |> Enum.map_join(", ", &("for=" <> &1))
          end)

        assert http(Enum.map(values, &{"forwarded", &1})) == expected, inspect(values)
      end
    end

    test "a single-value header needs one copy holding one address that is not a proxy" do
      for name <- ["x-real-ip", "x-client-ip"] do
        read_header(name)
        assert http([{name, " 203.0.113.9 "}]) == {@client, @client}

        for headers <- [
              [{name, "203.0.113.9"}, {name, "203.0.113.9"}],
              [{name, "198.51.100.66, 203.0.113.9"}],
              [{name, "10.0.0.7"}],
              [{name, "unknown"}],
              [{name, ""}]
            ] do
          assert http(headers) == @unknown, inspect(headers)
          assert socket(headers) == @unknown, inspect(headers)
        end
      end
    end

    test "a private hop counts as a proxy only when it is listed" do
      chain = [{"x-forwarded-for", "203.0.113.9, 192.168.1.4"}]
      assert http(chain) == {{192, 168, 1, 4}, {192, 168, 1, 4}}
      assert socket(chain) == http(chain)

      loopback = [{"x-forwarded-for", "203.0.113.9, 127.0.0.1"}]
      assert http(loopback) == {{127, 0, 0, 1}, {127, 0, 0, 1}}

      trust(["10.0.0.0/8", "192.168.1.0/24"])
      assert http(chain) == {@client, @client}
      assert socket(chain) == {@client, @client}
    end

    test "entries may carry a port, and a mapped address is the IPv4 address it carries" do
      v6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 7}

      for {entry, address} <- [
            {"203.0.113.9:51234", @client},
            {"203.0.113.9:0", @client},
            {"2001:db8::7", v6},
            {"[2001:db8::7]", v6},
            {"[2001:db8::7]:443", v6},
            {"::ffff:203.0.113.9", @client},
            {"[::ffff:203.0.113.9]:443", @client}
          ] do
        read_header("x-forwarded-for")
        headers = [{"x-forwarded-for", "198.51.100.66, #{entry}, 10.0.0.7:8080, [fd00::1]:80"}]
        assert http(headers) == {address, address}, entry
        assert socket(headers) == {address, address}, entry

        read_header("x-real-ip")
        assert http([{"x-real-ip", entry}]) == {address, address}, entry

        read_header("forwarded")
        headers = [{"forwarded", ~s(for=198.51.100.66, For="#{entry}";proto=https)}]
        assert http(headers) == {address, address}, entry
      end
    end

    test "an entry that is not an address names nobody, and nothing further left is read" do
      for entry <- [
            "unknown",
            "_hidden",
            "",
            "203.0.113",
            "203.0.113.9.1",
            "203.0.113.256",
            "0203.0.113.9",
            "203.0.113.9/32",
            "203.0.113.9:",
            "203.0.113.9:99999",
            "203.0.113.9:http",
            "[203.0.113.9]",
            "[2001:db8::7",
            "[2001:db8::7]443",
            "fe80::1%eth0",
            "client.example.com",
            <<0xFF, 0xFE>>
          ] do
        read_header("x-forwarded-for")

        for tail <- ["", ", 10.0.0.7"] do
          headers = [{"x-forwarded-for", "198.51.100.66, " <> entry <> tail}]
          assert http(headers) == @unknown, inspect(entry)
          assert socket(headers) == @unknown, inspect(entry)
        end

        read_header("x-real-ip")
        assert http([{"x-real-ip", entry}]) == @unknown, inspect(entry)
      end
    end

    test "a chain of proxies only, or no header at all, names nobody" do
      for headers <- [[{"x-forwarded-for", "10.0.0.7, 10.0.0.8"}], []] do
        assert http(headers) == @unknown
        assert socket(headers) == @unknown
      end
    end

    test "at most #{ClientIp.max_entries()} entries are read" do
      hops = &List.duplicate("10.0.0.7", &1)
      chain = &[{"x-forwarded-for", Enum.join(["203.0.113.9" | hops.(&1)], ", ")}]

      assert http(chain.(ClientIp.max_entries() - 1)) == {@client, @client}
      assert http(chain.(ClientIp.max_entries())) == @unknown
    end

    test "Forwarded: the rightmost element is read as its proxy wrote it" do
      read_header("forwarded")

      for {value, expected} <- [
            {~s(for=198.51.100.66;proto=http;by=10.0.0.1, FOR=203.0.113.9), {@client, @client}},
            {~s(for=203.0.113.9;host="a,b;c";), {@client, @client}},
            # A quote left open further left changes nothing to its right.
            {~s(for="198.51.100.66, for=203.0.113.9), {@client, @client}},
            {~s(by=203.0.113.9), @unknown},
            {~s(for=203.0.113.9;for=198.51.100.66), @unknown},
            {~s(for="203.0.113.9), @unknown},
            {~s(for=203.0.113.9;proto), @unknown},
            {~s(for=203.0.113.9;host="a\\", for=198.51.100.66;x=\\"b"), @unknown},
            {"", @unknown}
          ] do
        assert http([{"forwarded", value}]) == expected, value
      end
    end

    test "with `forwarded` chosen a socket never learns whom a listed proxy names" do
      read_header("forwarded")
      sent = [{"forwarded", "for=203.0.113.9"}]

      assert http(sent) == {@client, @client}
      assert socket(sent) == @unknown
      assert ClientIp.socket_access(handshake(sent, {10, 0, 0, 1}), {10, 0, 0, 1}) == :unseen
    end

    # `Forwarded:` reaches a socket only as the endpoint's marker.
    test "an unlisted peer: the header is not read, and the address admits nobody" do
      for peer <- [{198, 51, 100, 1}, {192, 168, 1, 4}, {127, 0, 0, 1}],
          chosen <- @headers,
          sent <- @headers do
        read_header(chosen)
        headers = [header(sent, "203.0.113.9")]

        capture_log(fn ->
          assert http(headers, peer) == {peer, nil}
          assert socket(headers, peer) == {peer, nil}
          assert ClientIp.socket_access(handshake(headers, peer), peer) == :refused
        end)

        assert ClientIp.untrusted_forwarding?(
                 capture_conn(fn -> ClientIp.call(from_proxy(headers, peer), []) end)
               )

        # With no forwarding header it is simply the client.
        assert http([], peer) == {peer, peer}
        assert socket([], peer) == {peer, peer}
      end
    end

    test "a socket without the endpoint's marker admits an unlisted peer nowhere a proxy is configured" do
      peer = {198, 51, 100, 1}

      for proxies <- [["10.0.0.0/8"], ["10.0.0.0/8", "bad"], [","]],
          x_headers <- [[], [{"x-kiln-forwarded", "maybe"}]] do
        trust(proxies)

        capture_log(fn ->
          assert ClientIp.socket_access(x_headers, peer) == :refused
          assert ClientIp.resolve(x_headers, peer) == peer
        end)
      end

      # A listed proxy that names a client needs no marker.
      trust(["10.0.0.0/8"])
      named = [{"x-forwarded-for", "203.0.113.9"}]
      assert ClientIp.socket_access(named, {10, 0, 0, 1}) == {:ok, @client}

      # With nothing configured the peer is the client, as before.
      trust([])
      assert ClientIp.socket_access([], peer) == {:ok, peer}
    end

    test "a listed proxy's header that names nobody is refused, a missing one is unseen" do
      capture_log(fn ->
        for value <- ["10.0.0.7", "unknown", ""] do
          x_headers = handshake([{"x-forwarded-for", value}], {10, 0, 0, 1})
          assert ClientIp.socket_access(x_headers, {10, 0, 0, 1}) == :refused, value
        end

        assert ClientIp.socket_access(handshake([], {10, 0, 0, 1}), {10, 0, 0, 1}) == :unseen
      end)
    end

    test "a refused CLIENT_IP_HEADER with no list: a forwarded request has no client" do
      Application.put_env(:kiln_cms, :client_ip_header, {:refused, "fly-client-ip", "not Fly"})
      trust([])

      capture_log(fn ->
        for name <- @headers do
          assert http([header(name, "203.0.113.9")]) == @unknown, name
          assert socket([header(name, "203.0.113.9")]) == @unknown, name
        end

        assert http([]) == {{10, 0, 0, 1}, {10, 0, 0, 1}}
        assert socket([]) == {{10, 0, 0, 1}, {10, 0, 0, 1}}

        # Neither setting: the peer stands, whatever it sends.
        Application.delete_env(:kiln_cms, :client_ip_header)

        for name <- @headers do
          assert http([header(name, "203.0.113.9")]) == {{10, 0, 0, 1}, {10, 0, 0, 1}}
          assert socket([header(name, "203.0.113.9")]) == {{10, 0, 0, 1}, {10, 0, 0, 1}}
        end
      end)
    end

    defp capture_conn(fun), do: fun |> with_log() |> elem(0)

    test "a listed IPv4 proxy that connects as an IPv4-mapped address is that proxy" do
      peer = {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001}
      headers = [{"x-forwarded-for", "203.0.113.9"}]
      assert http(headers, peer) == {@client, @client}
      assert socket(headers, peer) == {@client, @client}
    end

    test "a conn this plug never saw answers its own remote_ip" do
      conn = from_proxy([{"x-forwarded-for", "203.0.113.9"}])
      assert ClientIp.access_ip(conn) == {10, 0, 0, 1}
      refute ClientIp.untrusted_forwarding?(conn)
    end

    test "HTTP and sockets agree on every x- header, value and peer" do
      values = ["203.0.113.9", "10.0.0.7", "unknown", "", "198.51.100.66, 203.0.113.9:1"]

      capture_log(fn ->
        for chosen <- ["x-forwarded-for", "x-real-ip", "x-client-ip", "nonsense"],
            sent <- ["x-forwarded-for", "x-real-ip", "x-client-ip"],
            value <- values,
            peer <- [{10, 0, 0, 1}, {198, 51, 100, 1}],
            proxies <- [[], ["10.0.0.0/8"], ["10.0.0.0/8", "bad"]] do
          trust(proxies)
          read_header(chosen)

          assert socket([{sent, value}], peer) == http([{sent, value}], peer),
                 inspect({chosen, sent, value, peer, proxies})
        end
      end)
    end
  end

  describe "TRUSTED_PROXY_HEADER" do
    test "unset or blank is X-Forwarded-For; a known name is taken in any case, trimmed" do
      for env <- [%{}, %{"TRUSTED_PROXY_HEADER" => ""}, %{"TRUSTED_PROXY_HEADER" => "  "}],
          do: assert(ClientIp.proxy_header_setting(env) == {:header, "x-forwarded-for"})

      for name <- @headers, spelling <- [name, String.upcase(name), " #{name}\n"] do
        assert ClientIp.proxy_header_setting(%{"TRUSTED_PROXY_HEADER" => spelling}) ==
                 {:header, name}
      end
    end

    test "any other value believes no header, and says so once" do
      trust(["10.0.0.0/8"])

      for value <- ["cf-connecting-ip", "x-forwarded-for,x-real-ip", "true", "x_real_ip"] do
        assert {:refused, ^value, reason} =
                 ClientIp.proxy_header_setting(%{"TRUSTED_PROXY_HEADER" => value})

        assert reason =~ "Supported: forwarded, x-client-ip, x-forwarded-for, x-real-ip."
        read_header(value)
        ClientIp.reset_proxy_warnings()

        log =
          capture_log(fn ->
            for name <- [value | @headers], _again <- 1..2 do
              assert http([header(name, "203.0.113.9")]) == @unknown
              assert socket([header(name, "203.0.113.9")]) == @unknown
            end
          end)

        assert length(String.split(log, "TRUSTED_PROXY_HEADER=")) == 2
        refute log =~ "203.0.113.9"
      end
    end

    test "the setting is read with the list, so changing either takes effect" do
      headers = [{"x-forwarded-for", "203.0.113.9"}, {"x-real-ip", "198.51.100.66"}]

      capture_log(fn ->
        for proxies <- [["10.0.0.0/8"], ["10.0.0.1"]],
            {name, client} <- [
              {"x-forwarded-for", @client},
              {"x-real-ip", {198, 51, 100, 66}},
              {"x-forwarded-for", @client}
            ] do
          trust(proxies)
          read_header(name)
          assert http(headers) == {client, client}
        end
      end)
    end
  end

  describe "the settings-mismatch warnings" do
    setup do
      trust(["10.0.0.0/8"])
      :ok
    end

    defp logged(fun), do: capture_log(fn -> for _ <- 1..3, do: fun.() end)
    defp times(log, text), do: length(String.split(log, text)) - 1

    test "the chosen header is absent while another one arrives" do
      log = logged(fn -> http([{"x-real-ip", "203.0.113.9"}]) end)

      assert times(log, "but not x-forwarded-for") == 1
      assert log =~ "TRUSTED_PROXY_HEADER"
      refute log =~ "203.0.113.9"

      # A plain health probe is not a mismatch.
      ClientIp.reset_proxy_warnings()
      assert logged(fn -> http([]) end) == ""
    end

    test "a socket does not report `Forwarded` as absent: it never receives it" do
      read_header("forwarded")
      assert logged(fn -> socket([{"x-forwarded-for", "203.0.113.9"}]) end) == ""
    end

    test "the chosen header and another one name different clients" do
      headers = [{"x-forwarded-for", "203.0.113.9"}, {"x-real-ip", "198.51.100.66"}]
      log = logged(fn -> http(headers) end)

      assert times(log, "named one client in x-forwarded-for and another in x-real-ip") == 1
      assert log =~ "TRUSTED_PROXY_HEADER=x-real-ip"
      assert log =~ "a visitor who sent x-real-ip causes this too"
      refute log =~ "203.0.113.9"
      refute log =~ "198.51.100.66"

      ClientIp.reset_proxy_warnings()
      agreeing = [{"x-forwarded-for", "203.0.113.9"}, {"x-real-ip", "203.0.113.9"}]
      assert logged(fn -> http(agreeing) end) == ""
    end

    test "a listed proxy's header names nobody: the usual cause is named" do
      for value <- ["10.0.0.7", "unknown"] do
        ClientIp.reset_proxy_warnings()
        log = logged(fn -> http([{"x-forwarded-for", value}]) end)

        assert times(log, "sent x-forwarded-for, but it names no visitor") == 1
        assert log =~ "covers the visitors' own"
        refute log =~ "10.0.0.7"
      end

      ClientIp.reset_proxy_warnings()
      assert logged(fn -> http([{"x-forwarded-for", "203.0.113.9"}]) end) == ""
    end

    test "each kind of unlisted address has its own latch" do
      sent = [{"x-forwarded-for", "203.0.113.9"}]

      log =
        logged(fn ->
          http(sent, {198, 51, 100, 1})
          http(sent, {198, 51, 100, 2})
          http(sent, {192, 168, 7, 4})
        end)

      assert times(log, "arrived from a public address") == 1
      assert times(log, "arrived from a private address") == 1
    end

    test "the endpoint's marker is not a forwarding header to any warning" do
      for proxies <- [[], ["10.0.0.0/8"]], peer <- [{10, 0, 0, 1}, {192, 168, 7, 4}] do
        trust(proxies)
        ClientIp.reset_forwarding_warning()
        ClientIp.reset_proxy_warnings()
        assert logged(fn -> socket([{"forwarded", "for=203.0.113.9"}], peer) end) == ""
      end
    end

    test "an unlisted peer sends the chosen header: its kind is named, not its address" do
      for {peer, text, kind} <- [
            {{192, 168, 7, 4}, "192.168.7.4", "private"},
            {{198, 51, 100, 1}, "198.51.100.1", "public"},
            {{127, 0, 0, 1}, "127.0.0.1", "loopback"}
          ] do
        ClientIp.reset_proxy_warnings()
        log = logged(fn -> http([{"x-forwarded-for", "203.0.113.9"}], peer) end)

        assert times(log, "arrived from a #{kind} address that TRUSTED_PROXIES does not list") ==
                 1

        refute log =~ text
        refute log =~ "203.0.113.9"
      end
    end
  end

  # #2494, ADR 0115: the endpoint copies the trusted platform header into an
  # app-owned `x-` header, the only kind a socket handshake can see, and strips
  # every copy a client sends, whatever the configuration.
  describe "forward_platform_header/1 and the socket's copy (#2494)" do
    @fly_env %{"FLY_APP_NAME" => "kiln", "FLY_MACHINE_ID" => "148e123a"}

    defp copies(conn),
      do: for({"x-kiln-client-ip", value} <- conn.req_headers, do: value)

    defp spoofed(headers) do
      Enum.reduce(headers, conn(:get, "/") |> Map.put(:remote_ip, {172, 16, 0, 9}), fn
        {name, value}, conn -> %{conn | req_headers: conn.req_headers ++ [{name, value}]}
      end)
    end

    test "every client-sent copy is stripped when nothing is trusted" do
      for setting <- [
            nil,
            ClientIp.header_setting(%{"CLIENT_IP_HEADER" => "fly-client-ip"})
          ] do
        Application.put_env(:kiln_cms, :client_ip_header, setting)

        conn =
          spoofed([
            {"x-kiln-client-ip", "203.0.113.9"},
            {"fly-client-ip", "203.0.113.9"},
            {"x-kiln-client-ip", "203.0.113.10"}
          ])
          |> ClientIp.forward_platform_header()

        assert copies(conn) == [], "a copy survived under #{inspect(setting)}"
      end
    end

    test "when the platform header is trusted, the copy holds its value and nothing a client sent" do
      Application.put_env(
        :kiln_cms,
        :client_ip_header,
        ClientIp.header_setting(Map.put(@fly_env, "CLIENT_IP_HEADER", "fly-client-ip"))
      )

      conn =
        spoofed([
          {"x-kiln-client-ip", "198.51.100.1"},
          {"fly-client-ip", "203.0.113.9"},
          {"x-kiln-client-ip", "198.51.100.2"}
        ])
        |> ClientIp.forward_platform_header()

      assert copies(conn) == ["203.0.113.9"]

      # Two copies did not come from the platform's proxy: neither is copied.
      assert spoofed([{"fly-client-ip", "203.0.113.9"}, {"fly-client-ip", "203.0.113.10"}])
             |> ClientIp.forward_platform_header()
             |> copies() == []

      # A request without the platform header gets no copy at all.
      assert spoofed([{"x-kiln-client-ip", "198.51.100.1"}])
             |> ClientIp.forward_platform_header()
             |> copies() == []
    end

    test "the HTTP plug never reads the copy, so on its own it cannot be handed an address" do
      Application.put_env(:kiln_cms, :client_ip_header, {:header, "fly-client-ip"})
      Application.put_env(:kiln_cms, :trusted_proxies, [])

      conn = ClientIp.call(spoofed([{"x-kiln-client-ip", "203.0.113.9"}]), [])
      assert conn.remote_ip == {172, 16, 0, 9}
    end

    test "a socket reads the copy only while the platform header is trusted" do
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      proxy = {172, 16, 0, 9}
      x_headers = [{"x-kiln-client-ip", "203.0.113.9"}]

      Application.put_env(:kiln_cms, :client_ip_header, {:header, "fly-client-ip"})
      assert ClientIp.resolve(x_headers, proxy) == {203, 0, 113, 9}
      assert ClientIp.socket_client(x_headers, proxy) == {203, 0, 113, 9}
      assert ClientIp.socket_client([{"x-kiln-client-ip", "not an address"}], proxy) == nil

      # No copy (the request carried no platform header): the socket still
      # can't vouch for the client, and buckets key on the peer.
      assert ClientIp.socket_client([], proxy) == nil
      assert ClientIp.resolve([], proxy) == proxy

      for setting <- [nil, {:refused, "fly-client-ip", "not on Fly"}] do
        Application.put_env(:kiln_cms, :client_ip_header, setting)

        capture_log(fn ->
          # The endpoint's marker is there on every real handshake; without it a
          # refused setting would refuse the peer too (ADR 0123).
          x_headers = [{"x-kiln-forwarded", "0"} | x_headers]
          assert ClientIp.resolve(x_headers, proxy) == proxy
          assert ClientIp.socket_client(x_headers, proxy) == proxy
        end)
      end
    end
  end

  # ADR 0123: a socket receives only `x-` headers, so the endpoint tells it
  # whether the request carried any forwarding header at all.
  describe "mark_forwarding/1" do
    defp markers(conn), do: for({"x-kiln-forwarded", value} <- conn.req_headers, do: value)

    test "states what the request carried, whatever the configuration" do
      for setting <- [nil, {:header, "fly-client-ip"}, {:refused, "x", "no"}],
          proxies <- [[], ["10.0.0.0/8"]] do
        Application.put_env(:kiln_cms, :client_ip_header, setting)
        trust(proxies)

        assert [] |> spoofed() |> ClientIp.mark_forwarding() |> markers() == ["0"]

        for name <- RemoteIp.Options.default(:headers) do
          assert [{name, "x"}] |> spoofed() |> ClientIp.mark_forwarding() |> markers() == ["1"]
        end
      end
    end

    test "replaces every copy a client sent" do
      sent = [{"x-kiln-forwarded", "0"}, {"forwarded", "for=x"}, {"x-kiln-forwarded", "0"}]
      assert sent |> spoofed() |> ClientIp.mark_forwarding() |> markers() == ["1"]
    end
  end
end
