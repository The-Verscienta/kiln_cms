defmodule KilnCMS.Challenge.CACertificatesTest do
  @moduledoc """
  The CA certificates a human-verification check needs are loaded at boot when
  a provider is configured (`KilnCMS.Challenge.load_ca_certificates/0`), so a
  check doesn't have to load them while this node has nothing left to read
  them with. A load that fails, or takes long, never stops boot.

  What boot does, and what a check comes to, are tested in a VM of their own
  (`KilnCMS.Test.NoDescriptors`): the certificates are kept for the whole VM,
  and these tests clear them. They are read from a file of the test's own
  (`public_key`'s `cacerts_path`), with the code that reads a CA bundle on
  Linux. The error for a missing one can differ: it is `:enoent` here, and
  `:no_cacerts_found` when Linux has none of the bundles OTP looks for. On
  macOS, OTP's own default runs a program instead.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes node-wide
  config.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures

  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Providers.Turnstile
  alias KilnCMS.Test.NoDescriptors
  alias KilnCMS.Test.PinnedFetch
  alias KilnCMS.Webhooks.SafeUrl

  @failed_warning "CA certificates could not be loaded at boot"
  @late_warning "CA certificates were still loading"

  describe "loading them" do
    # Short: a load that is waited for forever should fail, not just stall.
    @describetag timeout: 20_000
    @describetag :capture_log

    # The result, and what was logged about it. Anything else in a captured log
    # may be another process's, such as a crash of an earlier test, but none of
    # it names any of these.
    defp load(load, limit \\ 10_000) do
      {result, log} = with_log(fn -> Challenge.load_ca_certificates(load, limit) end)

      for private <- ["/private/path", "failed_load_cacerts", "test-secret", "test-site-key"],
          do: refute(log =~ private)

      {result, for(line <- String.split(log, "\n"), line =~ "CA certificates", do: line)}
    end

    defp never, do: flunk("loaded the certificates")

    test "is skipped when no provider is configured, or it is turned off" do
      for opts <- [[provider: nil], [provider: ""], [disabled: true]] do
        enable!(opts)
        assert load(&never/0) == {:skipped, []}
      end
    end

    test "says nothing when it works" do
      enable!()
      test = self()

      assert load(fn ->
               send(test, {:loading, self()})
               [:certificate]
             end) == {:loaded, []}

      # Not in the process that boots.
      assert_received {:loading, pid}
      assert pid != test
    end

    for {what, load} <- [
          {"raises", quote(do: fn -> :erlang.error({:failed_load_cacerts, :enoent}) end)},
          {"exits", quote(do: fn -> exit({:noproc, "/private/path"}) end)},
          {"throws", quote(do: fn -> throw("/private/path") end)},
          {"is killed", quote(do: fn -> Process.exit(self(), :kill) end)},
          {"finds none", quote(do: fn -> [] end)}
        ] do
      test "is logged once, and no more, when it #{what}" do
        enable!()
        reported = report_crashes()

        {result, logged} =
          load(fn ->
            send(reported, {:loading, self()})
            unquote(load).()
          end)

        assert result == :failed
        assert_received {:loading, pid}
        refute pid in crashes_reported()

        assert [line] = logged
        assert line =~ "[warning]"
        assert line =~ @failed_warning
        refute line =~ "enoent"
        refute_received _anything
      end
    end

    # Sends this process the pid of each process whose crash is reported. The
    # runtime reports one after the process is gone, so a log captured while
    # something runs can miss it.
    defp report_crashes do
      test = self()
      id = :"ca-certificates-#{System.unique_integer([:positive])}"
      :ok = :logger.add_handler(id, __MODULE__, %{config: %{test: test}})
      on_exit(fn -> :logger.remove_handler(id) end)
      test
    end

    # Reports come in order, so once this one has, so has any before it.
    defp crashes_reported do
      last = spawn(fn -> raise "the last of them" end)
      assert_receive {:reported, ^last}, 5_000
      received_crashes()
    end

    defp received_crashes do
      receive do
        {:reported, pid} -> [pid | received_crashes()]
      after
        0 -> []
      end
    end

    @doc false
    def log(%{level: :error, meta: %{pid: pid}}, %{config: %{test: test}}),
      do: send(test, {:reported, pid})

    def log(_event, _config), do: :ok

    test "is waited for no longer than its limit, and then left to finish" do
      enable!()
      test = self()

      report_crashes()

      {result, logged} =
        load(
          fn ->
            send(test, {:loading, self()})
            receive do: (:finish -> raise("the load failed, late"))
          end,
          50
        )

      assert result == :late
      assert [line] = logged
      assert line =~ "[warning]"
      assert line =~ @late_warning

      assert_received {:loading, pid}
      assert Process.alive?(pid)

      # Nothing of it reaches the process that boots, or the log, later.
      ref = Process.monitor(pid)
      send(pid, :finish)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

      refute pid in crashes_reported()
      refute_received _anything
    end

    test "is waited for for two seconds at most, unless it is told otherwise" do
      enable!()
      test = self()
      started = System.monotonic_time(:millisecond)

      log =
        capture_log(fn ->
          assert Challenge.load_ca_certificates(fn ->
                   send(test, {:loading, self()})
                   Process.sleep(:infinity)
                 end) == :late
        end)

      # Two seconds, and time to spare on a loaded machine.
      assert (System.monotonic_time(:millisecond) - started) in 2_000..15_000
      assert log =~ @late_warning

      assert_received {:loading, pid}
      Process.exit(pid, :kill)
    end
  end

  # A bundle of one certificate.
  defp bundle! do
    path =
      Path.join(
        System.tmp_dir!(),
        "kiln-ca-#{System.pid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}.pem"
      )

    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: key, intermediates: [], peer: key}

    %{client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    entry = {:Certificate, hd(client[:cacerts]), :not_encrypted}
    File.write!(path, :public_key.pem_encode([entry]))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp vm(_context) do
    bundle = bundle!()

    peer =
      NoDescriptors.start!(
        provider: "turnstile",
        site_key: "test-site-key",
        secret_key: {:env, %{"var" => secret_var()}},
        registration: :always,
        verify_hostname: false
      )

    path = String.to_charlist(bundle)

    NoDescriptors.run(peer, :free, [
      {System, :put_env, [secret_var(), "test-secret"]},
      {Application, :put_env, [:public_key, :cacerts_path, path]},
      {:public_key, :cacerts_clear, []}
    ])

    %{peer: peer, bundle: bundle}
  end

  # Whether OTP has them, without loading them.
  defp loaded, do: {:persistent_term, :get, [:pubkey_os_cacerts, :not_loaded]}

  # Everything boot does before it starts anything: the name its supervisor
  # needs is taken, so it starts no child.
  defp bootable(%{peer: peer}) do
    taken = %{
      id: :taken,
      start: {Agent, :start_link, [Map, :new, [], [name: KilnCMS.Supervisor]]}
    }

    {:ok, pid} = :peer.call(peer, :supervisor, :start_child, [:kernel_safe_sup, taken])
    [{challenge, []}] = NoDescriptors.run(peer, :free, [env(:get_env, [Challenge])])

    # This build's own configuration, but for what that VM was given, and for
    # what the environment these tests run in can add: warnings about its
    # variables, and tracing.
    kept = [KilnCMS.Repo, KilnCMSWeb.Endpoint, KilnCMS.Accounts.AccountThrottle, Challenge]

    config =
      Application.get_all_env(:kiln_cms)
      |> Keyword.drop(kept)
      |> Keyword.merge(config_warnings: [], otel_enabled: false)

    NoDescriptors.run(peer, :free, for({key, value} <- config, do: env(:put_env, [key, value])))

    # Boot's other warnings also go to Sentry, which must be running. With no
    # DSN it sends nothing. It has to be set to none: left unset, it is read
    # from SENTRY_DSN, which that VM is given too. Starting it starts
    # OpenTelemetry, which is to export nothing either, and something that
    # needs the certificates and has loaded them by then, so they are cleared.
    assert [{:ok, []}, {:ok, []}, {{:ok, _started}, _reports}, {_cleared, []}] =
             NoDescriptors.run(peer, :free, [
               {Application, :put_env, [:sentry, :dsn, nil]},
               {Application, :put_env, [:opentelemetry, :traces_exporter, :none]},
               {Application, :ensure_all_started, [:sentry]},
               {:public_key, :cacerts_clear, []}
             ])

    %{taken: pid, challenge: challenge}
  end

  defp env(function, arguments), do: {Application, function, [:kiln_cms | arguments]}

  defp boot(peer, taken) do
    boot = {KilnCMS.Application, :start, [:normal, []]}

    assert [{{:error, {:already_started, ^taken}}, reports}, {loaded, []}] =
             NoDescriptors.run(peer, :free, [boot, loaded()])

    warnings =
      for {:logged, "Human verification is configured, but this server's" <> _ = text} <-
            reports,
          do: text

    {loaded, warnings}
  end

  describe "boot" do
    setup [:vm, :bootable]

    test "loads them when a provider is configured, before it starts anything", vm do
      assert {[_certificate], []} = boot(vm.peer, vm.taken)
    end

    test "doesn't load them when none is, or it is turned off", vm do
      for opts <- [[provider: nil], [disabled: true]] do
        config = Keyword.merge(vm.challenge, opts)
        NoDescriptors.run(vm.peer, :free, [env(:put_env, [Challenge, config])])
        assert boot(vm.peer, vm.taken) == {:not_loaded, []}
      end
    end

    test "goes on when they can't be loaded, and says so once", vm do
      missing = String.to_charlist(vm.bundle <> "-missing")
      path = {Application, :put_env, [:public_key, :cacerts_path, missing]}
      NoDescriptors.run(vm.peer, :free, [path])

      assert {:not_loaded, [warning]} = boot(vm.peer, vm.taken)
      assert warning =~ @failed_warning
      for private <- [vm.bundle, "test-secret", "enoent"], do: refute(warning =~ private)
    end
  end

  describe "boot, when the environment these tests run in adds to its configuration" do
    setup [:added, :vm, :bootable]

    # As `config/runtime.exs` sets them for a variable it can't read and for
    # tracing, and a DSN in the environment, which that VM is given. Nothing
    # listens on port 1.
    defp added(_context) do
      for key <- [:config_warnings, :otel_enabled] do
        before = Application.fetch_env(:kiln_cms, key)
        on_exit(fn -> restore(key, before) end)
      end

      dsn = System.get_env("SENTRY_DSN")
      on_exit(fn -> System.put_env(%{"SENTRY_DSN" => dsn}) end)

      warning = {"KILN_TEST_ADDED", "maybe", :boolean}
      Application.put_env(:kiln_cms, :config_warnings, [warning])
      Application.put_env(:kiln_cms, :otel_enabled, true)
      System.put_env("SENTRY_DSN", "https://public@127.0.0.1:1/1")
      :ok
    end

    defp restore(key, {:ok, value}), do: Application.put_env(:kiln_cms, key, value)
    defp restore(key, :error), do: Application.delete_env(:kiln_cms, key)

    test "still loads them, with none of it, and can send Sentry nothing", vm do
      assert [{"https://public@127.0.0.1:1/1", []}] =
               NoDescriptors.run(vm.peer, :free, [{System, :get_env, ["SENTRY_DSN"]}])

      boot = {KilnCMS.Application, :start, [:normal, []]}

      assert [{{:error, {:already_started, _pid}}, reports}, {[_certificate], []} | rest] =
               NoDescriptors.run(vm.peer, :free, [
                 boot,
                 loaded(),
                 {Sentry.Config, :dsn, []},
                 {Sentry, :capture_message, ["nothing is sent"]},
                 {:telemetry, :list_handlers, [[]]}
               ])

      assert [{nil, []}, {:ignored, []}, {handlers, []}] = rest

      refute inspect(reports, limit: :infinity, printable_limit: :infinity) =~ "KILN_TEST_ADDED"
      assert handlers != []
      refute Enum.any?(handlers, &(inspect(&1.id) =~ "Opentelemetry"))
    end
  end

  describe "a check with no descriptors left" do
    setup :vm

    # The address a lookup would give is never connected to: there is nothing
    # left to open a connection with. That is checked before and after.
    setup %{peer: peer} do
      found = [resolve_dns: true, resolver: &PinnedFetch.found/1]

      NoDescriptors.run(peer, :free, [{Application, :put_env, [:kiln_cms, SafeUrl, found]}])
      [{config, []}] = NoDescriptors.run(peer, :free, [{Challenge, :config, []}])
      assert config.provider == Turnstile
      %{config: config}
    end

    defp check(%{peer: peer, bundle: bundle, config: config}) do
      read = {File, :read, [bundle]}
      outage? = {Challenge, :outage?, []}
      unread = {{:error, :emfile}, []}

      assert [^unread, {kept, []}, {result, reports}, {outage, []}, ^unread] =
               NoDescriptors.run(peer, :full, [
                 read,
                 loaded(),
                 {Challenge, :verify, [config, "junk-token", :sign_in]},
                 outage?,
                 read
               ])

      assert [{:checked, reported}] = Enum.filter(reports, &match?({:checked, _result}, &1))
      {is_list(kept), result, reported, outage}
    end

    test "gets past the certificates that boot loaded, and is reported as `:no_socket`", vm do
      assert [{:loaded, []}] =
               NoDescriptors.run(vm.peer, :free, [{Challenge, :load_ca_certificates, []}])

      assert check(vm) == {true, {:error, {:overloaded, :no_socket}}, :no_socket, false}
    end

    test "known limit: without them, it crashes, which counts as the provider", vm do
      assert check(vm) == {false, {:error, {:unavailable, :crashed}}, :crashed, true}
    end
  end
end
