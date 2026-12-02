defmodule KilnCMS.SafeFetch.PinnedTCPTest do
  @moduledoc """
  A request with `:pool` connects to its pinned IPv4 address with no further
  lookup, and TLS still checks the certificate against the host's name.

  The connections are real (Req, Finch, Mint, `ssl`), to a TLS server on
  loopback. `KilnCMS.Webhooks.SafeUrl` refuses that address, as it should, so
  they start one step later: from the options a request is sent with, on a
  slot of the test's own. That a request is sent with those options is checked
  separately, with no connection (`KilnCMS.Test.PinnedFetch`).

  `async: false`: those write node-wide config.
  """
  use KilnCMS.DataCase, async: false

  @moduletag timeout: 30_000
  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures, only: [enable!: 1]

  alias KilnCMS.Challenge
  alias KilnCMS.SafeFetch
  alias KilnCMS.SafeFetch.PinnedTCP
  alias KilnCMS.Test.PinnedFetch

  @loopback {127, 0, 0, 1}
  @name "provider.test"

  # A server that presents a certificate for `@name`, reports the name it was
  # asked for and answers one request. `trusted` are the authorities a client
  # has to trust to accept that certificate.
  defp serve! do
    name = {:Extension, {2, 5, 29, 17}, false, [dNSName: to_charlist(@name)]}
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: key, intermediates: [], peer: key}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{chain | peer: [extensions: [name]] ++ key},
        client_chain: chain
      })

    test = self()

    asked_for = fn name ->
      send(test, {:asked_for, to_string(name)})
      []
    end

    {:ok, listener} =
      :ssl.listen(
        0,
        [ip: @loopback, mode: :binary, active: false, sni_fun: asked_for] ++ server
      )

    on_exit(fn -> :ssl.close(listener) end)
    start_supervised!({Task, fn -> answer(listener) end})
    {:ok, {_address, port}} = :ssl.sockname(listener)

    %{port: port, trusted: client[:cacerts]}
  end

  defp answer(listener) do
    with {:ok, socket} <- :ssl.transport_accept(listener, 10_000),
         {:ok, socket} <- :ssl.handshake(socket, 5_000),
         {:ok, _request} <- :ssl.recv(socket, 0, 5_000) do
      :ssl.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 8\r\n\r\nanswered")
      :ssl.close(socket)
    end
  end

  # What a request to `host` is sent with, once it is pinned to loopback.
  defp target(host, port), do: SafeFetch.connect_target("https://#{host}:#{port}/", @loopback)

  # Only the authorities change, as an operator's own would change them.
  defp trusting(target, authorities),
    do: put_in(target, [:connect_options, :transport_opts, :cacerts], authorities)

  defp request(target) do
    slot = PinnedFetch.slot()
    options = [method: :get, retry: false, redirect: false] ++ target
    SafeFetch.request_on_private_pool(options, slots: fn -> [slot] end)
  end

  # Runs `fun` and returns `{its result, the calls made}`, as
  # `{pid, {module, function, arguments}}`: calls to `functions` made by
  # `process` (this one, unless given) and any process it starts. The calls go
  # to a process of their own, as one that traces itself is sent nothing about
  # its own calls.
  defp calls(functions, process \\ self(), fun) do
    tracer = start_supervised!({Task, fn -> collect([]) end}, id: make_ref())
    session = :trace.session_create(:pinned_tcp, tracer, [])

    try do
      for {module, _name, _arity} = function <- functions do
        # A trace pattern matches only loaded code: load it, and check it matched.
        Code.ensure_loaded!(module)
        assert :trace.function(session, function, true, [:local]) > 0
      end

      assert :trace.process(session, process, true, [:call, :set_on_spawn]) == 1
      result = fun.()

      delivered = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^delivered}, 5_000
      send(tracer, {:calls, self()})
      assert_receive {:calls, calls}, 5_000
      {result, calls}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect(calls) do
    receive do
      {:trace, pid, :call, call} -> collect([{pid, call} | calls])
      {:calls, test} -> send(test, {:calls, Enum.reverse(calls)})
    after
      20_000 -> :ok
    end
  end

  @connect {:gen_tcp, :connect, 4}
  @native {:inet_gethost_native, :gethostbyname, :_}

  defp native(calls), do: for({_pid, {:inet_gethost_native, _name, args}} <- calls, do: args)

  describe "a connection over TLS" do
    setup do
      serve!()
    end

    test "goes to the pinned address with no lookup, and the name is checked", server do
      target = @name |> target(server.port) |> SafeFetch.connect_by_address(@loopback)

      {result, calls} =
        calls([@connect, @native], fn -> request(trusting(target, server.trusted)) end)

      assert {:ok, %Req.Response{status: 200, body: "answered"}} = result
      assert_received {:asked_for, @name}

      # The process that connects is one the trace covers.
      test = self()
      port = server.port
      assert [{^test, {:gen_tcp, :connect, [~c"127.0.0.1", ^port | _]}}] = connects(calls)
      assert native(calls) == []
    end

    # The control for the test above: the trace does see a lookup.
    test "without the option, looks the address up again", server do
      target = target(@name, server.port)

      {result, calls} =
        calls([@connect, @native], fn -> request(trusting(target, server.trusted)) end)

      assert {:ok, %Req.Response{status: 200, body: "answered"}} = result
      assert [{_pid, {:gen_tcp, :connect, [~c"127.0.0.1" | _]}}] = connects(calls)

      # It can only see a lookup by the native resolver, which is OTP's default.
      assert match?([[~c"127.0.0.1" | _] | _], native(calls)), """
      The trace saw no native lookup of 127.0.0.1, so it can't show that the
      pinned connection makes none. It needs OTP's native resolver (`:native`).
      OTP's `lookup` setting here is #{inspect(:inet_db.res_option(:lookup))}: see ERL_INETRC
      and kernel's `inetrc`.
      Native lookups seen: #{inspect(native(calls))}
      """
    end

    defp connects(calls), do: Enum.filter(calls, &match?({_pid, {:gen_tcp, _name, _args}}, &1))

    test "is refused when the certificate is for another name", server do
      target = "other.test" |> target(server.port) |> SafeFetch.connect_by_address(@loopback)

      assert {:error, %Req.TransportError{reason: {:tls_alert, {_class, alert}}}} =
               request(trusting(target, server.trusted))

      assert to_string(alert) =~ "hostname_check_failed"
      assert_received {:asked_for, "other.test"}
    end

    test "is refused when the certificate is not from a trusted authority", server do
      target = @name |> target(server.port) |> SafeFetch.connect_by_address(@loopback)

      assert {:error, %Req.TransportError{reason: {:tls_alert, {:unknown_ca, _alert}}}} =
               request(target)

      assert_received {:asked_for, @name}
    end
  end

  # `KilnCMS.SafeFetch` reads the reason from this struct (`:no_socket`). An
  # address this host doesn't have (TEST-NET-1) is what makes the second one
  # fail, so nothing is used up: the operating system refuses to connect from
  # it, with one of the reasons it has for having nothing left.
  describe "an error in opening a connection" do
    test "has the reason the operating system gave" do
      # Nothing listens on port 1.
      target = @name |> target(1) |> SafeFetch.connect_by_address(@loopback)
      assert request(target) == {:error, %Req.TransportError{reason: :econnrefused}}

      from = put_in(target, [:connect_options, :transport_opts, :ip], {192, 0, 2, 1})
      assert request(from) == {:error, %Req.TransportError{reason: :eaddrnotavail}}
    end
  end

  describe "an address" do
    test "is read as it is" do
      assert PinnedTCP.getaddrs(~c"127.0.0.1", :timer) == {:ok, [@loopback]}
      assert PinnedTCP.getserv(443) == {:ok, 443}
    end

    test "that is anything else is refused with no lookup, and without an exit" do
      for other <- [~c"localhost", ~c"127.1", ~c"::1", ~c"", :localhost, "127.0.0.1"] do
        assert {other, PinnedTCP.getaddrs(other, :timer)} == {other, {:error, :nxdomain}}
      end

      {:ok, listener} = :gen_tcp.listen(0, ip: @loopback)
      {:ok, port} = :inet.port(listener)

      {result, calls} =
        calls([@connect, @native], fn ->
          :gen_tcp.connect(~c"localhost", port, [tcp_module: PinnedTCP], 1_000)
        end)

      assert result == {:error, :nxdomain}
      assert [_connect] = connects(calls)
      assert native(calls) == []
    end
  end

  describe "the option" do
    test "is all that is added, for HTTPS to an IPv4 address" do
      target = SafeFetch.connect_target("https://acme.test/x", {93, 184, 216, 34})
      added = SafeFetch.connect_by_address(target, {93, 184, 216, 34}, :inet)

      assert {PinnedTCP, ^target} =
               pop_in(added, [:connect_options, :transport_opts, :tcp_module])
    end

    test "is not added to anything else" do
      ipv6 = {0x2606, 0x2800, 0, 0, 0, 0, 0, 1}

      for {url, address} <- [
            {"https://acme.test/x", ipv6},
            {"http://acme.test/x", {93, 184, 216, 34}},
            {"https://acme.test/x", nil}
          ] do
        target = SafeFetch.connect_target(url, address)
        assert SafeFetch.connect_by_address(target, address) == target
      end

      # `gen_tcp`'s other backend takes no module but OTP's own.
      target = SafeFetch.connect_target("https://acme.test/x", {93, 184, 216, 34})
      assert SafeFetch.connect_by_address(target, {93, 184, 216, 34}, :socket) == target
    end

    # OTP reads the setting once, at boot. This changes the setting only, never
    # the backend in use, so whichever one this node runs on, one of the two
    # differs from it.
    test "depends on the backend in use, not on its setting since" do
      address = {93, 184, 216, 34}
      target = SafeFetch.connect_target("https://acme.test/x", address)
      backend = :inet.inet_backend()
      expected = SafeFetch.connect_by_address(target, address, backend)
      assert expected == target == (backend == :socket)

      setting = Application.fetch_env(:kernel, :inet_backend)

      on_exit(fn ->
        case setting do
          {:ok, value} -> Application.put_env(:kernel, :inet_backend, value)
          :error -> Application.delete_env(:kernel, :inet_backend)
        end
      end)

      for changed <- [:inet, :socket] do
        Application.put_env(:kernel, :inet_backend, changed)

        assert {changed, SafeFetch.connect_by_address(target, address)} == {changed, expected}
        assert :inet.inet_backend() == backend
      end
    end
  end

  # What the connection pool of a request is started with, down the pinned
  # path and with no connection.
  describe "a request" do
    @start {Finch, :start_link, 1}

    defp tcp_module(calls) do
      assert [{_pid, {Finch, :start_link, [[name: _slot, pools: %{default: pool}]]}}] = calls
      transport_opts = pool[:conn_opts][:transport_opts]

      assert transport_opts[:verify] == :verify_peer

      assert transport_opts[:server_name_indication] in [
               ~c"acme.test",
               ~c"challenges.cloudflare.com"
             ]

      transport_opts[:tcp_module]
    end

    test "has it only with `:pool`" do
      PinnedFetch.enable!(["acme.test"], fn _request -> Req.Response.new(status: 200) end)
      slot = PinnedFetch.slot()

      for {extra, module} <- [{[pool: [slots: fn -> [slot] end]], PinnedTCP}, {[], nil}] do
        {result, calls} =
          calls([@start], fn ->
            SafeFetch.get("https://acme.test/", [req_options: PinnedFetch.req_options()] ++ extra)
          end)

        assert {:ok, %{status: 200}} = result
        assert_received {:pinned_request, _slot}
        assert tcp_module(calls) == module
      end
    end

    test "that checks a token has it" do
      PinnedFetch.enable!(["challenges.cloudflare.com"], fn _request ->
        body = %{"success" => false, "error-codes" => ["invalid-input-response"]}
        Req.Response.new(status: 200, body: Jason.encode!(body))
      end)

      slot = PinnedFetch.slot()
      checks = start_supervised!(Task.Supervisor)

      enable!(
        provider: "turnstile",
        providers: [],
        deadline: 15_000,
        req_options: PinnedFetch.req_options(),
        pool_slots: fn -> [slot] end,
        task_supervisor: checks
      )

      {result, calls} =
        calls([@start], checks, fn -> Challenge.verify(Challenge.config(), "token", :sign_in) end)

      assert result == {:error, :invalid}
      assert_received {:pinned_request, ^slot}
      assert tcp_module(calls) == PinnedTCP
    end
  end
end
