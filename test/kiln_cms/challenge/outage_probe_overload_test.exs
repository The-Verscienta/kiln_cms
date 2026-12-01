defmodule KilnCMS.Challenge.OutageProbeOverloadTest do
  @moduledoc """
  The outage probe (`KilnCMS.Challenge.probe_outage/1`) when this node could
  not run it: reported as that, separately from a provider failure, and the
  attempt that sent it is refused as `:required`.

  As in `KilnCMS.Challenge.LocalOverloadTest`, the outbound slots and the task
  supervisor are the test's own, and a probe goes down the real pinned path
  with no connection (`KilnCMS.Test.PinnedFetch`). A probe that may not get as
  far as its test needs on a loaded machine is sent again if it didn't
  (`PinnedFetch.reach!/3`), whatever it came to.

  A probe that can't read its secret's file for want of a descriptor is sent
  in a VM of its own that really has none left (`KilnCMS.Test.NoDescriptors`).

  `async: false`: the configuration, the outage window and the probe's clocks
  are node-wide.
  """
  use KilnCMS.DataCase, async: false

  @moduletag timeout: 60_000
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures
  import KilnCMS.RateLimitHelpers, only: [client_ip: 0]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Challenge.OutageProbe
  alias KilnCMS.Keys
  alias KilnCMS.Test.HeldTasks
  alias KilnCMS.Test.NoDescriptors
  alias KilnCMS.Test.PinnedFetch

  @probe_event [:kiln_cms, :challenge, :probe, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  # Never started: a task supervisor that is not running.
  @not_running __MODULE__.NotRunning

  # Long enough for a probe to finish by itself on a loaded machine.
  @long 14_000

  @interval :timer.seconds(30)

  setup do
    pin_windows!([:account, :ip, :registration])
    attach([@probe_event, @decision_event])
    answering(200)
    turnstile!([])
  end

  defp attach(events) do
    test = self()
    id = "probe-overload-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test, {:event, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp answering(status) do
    body = Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
    answer_with(fn _request -> Req.Response.new(status: status, body: body) end)
  end

  defp answer_with(answer, opts \\ []) do
    {hosts, opts} = Keyword.pop(opts, :hosts, ["challenges.cloudflare.com"])
    PinnedFetch.enable!(hosts, answer, opts)
  end

  # Nothing short unless `opts` says so: a slot of the test's own, and the
  # node's task supervisor.
  defp turnstile!(opts) do
    [
      provider: "turnstile",
      providers: [],
      deadline: @long,
      registration: :always,
      req_options: PinnedFetch.req_options(),
      pool_slots: fn -> [PinnedFetch.slot()] end,
      task_supervisor: KilnCMS.TaskSupervisor
    ]
    |> Keyword.merge(opts)
    |> enable!()
  end

  # Adds to that, without resetting the window or the probe's clocks.
  defp configure(opts) do
    config = Application.get_env(:kiln_cms, Challenge)
    Application.put_env(:kiln_cms, Challenge, Keyword.merge(config, opts))
  end

  defp context,
    do:
      Map.merge(
        %{security_request: %{ip: client_ip(), user_agent: nil}},
        Challenge.context(:browser)
      )

  # An attempt that needs a challenge.
  defp attempt(action, token \\ nil)

  defp attempt(:sign_in, token) do
    address = "probe-overload-#{System.unique_integer([:positive])}@example.com"

    for _ <- 1..Challenge.threshold(:account),
        do: AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))

    Gate.sign_in(context(), address, token)
  end

  defp attempt(:register, token), do: Gate.registration(context(), token)

  defp assert_probed(result, armed) do
    assert_received {:event, @probe_event, %{result: ^result, armed: ^armed}}
    refute_received {:event, @probe_event, _metadata}
  end

  # Runs `check` with every slot taken on the probe's first pass and `next.()`
  # after that (see `KilnCMS.Challenge.LocalOverloadTest`): set up again when
  # the first pass took all the time a probe may wait, or when `reached?`,
  # which is given what the check came to once there was a second pass, says
  # it didn't get further.
  #
  # With no second pass the probe never had a slot, so its attempt is refused.
  # One try can't be told: if the probe may have been stopped at its deadline,
  # after its lookup started, that can have been between a quick lookup and its
  # first pass being counted, which still counts as the provider's timeout.
  defp after_a_wait(next, check, reached? \\ fn _result -> true end) do
    PinnedFetch.reach!("a second pass over the slots, and what follows it", &reset/0, fn ->
      passes = :counters.new(1, [:atomics])

      configure(
        pool_slots: fn ->
          :counters.add(passes, 1, 1)
          if :counters.get(passes, 1) == 1, do: [], else: next.()
        end
      )

      started = System.monotonic_time(:millisecond)
      result = check.()
      took = System.monotonic_time(:millisecond) - started
      second_pass? = :counters.get(passes, 1) > 1

      stopped? = took >= Application.get_env(:kiln_cms, Challenge)[:deadline]
      looked_up? = PinnedFetch.sent?(&match?({:lookup, _host}, &1))
      unless second_pass? or (stopped? and looked_up?), do: assert_refused(result)

      if second_pass? and reached?.(result), do: {:reached, result}, else: :not_reached
    end)
  end

  # For a probe stopped at its deadline after a second pass, whose attempt is
  # refused however far it got after that. It got there if the test was sent a
  # `{tag, _}`.
  defp stopped_after?(tag) do
    fn result ->
      assert_refused(result)
      PinnedFetch.sent?(&match?({^tag, _}, &1))
    end
  end

  defp assert_refused(result) do
    assert result == {:refuse, :required}
    refute Challenge.outage?()
  end

  # Each attempt has an address and a client address of its own, so there is
  # no count of them to put back.
  defp reset do
    Challenge.clear_outage()
    OutageProbe.reset()
    flush()
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  for action <- [:sign_in, :register] do
    describe "a #{action} with no token" do
      test "and every outbound slot taken is refused, and its probe opens nothing" do
        slot = PinnedFetch.slot()
        start_supervised!({Finch, name: slot}, id: :holder)

        for slots <- [fn -> [] end, fn -> [slot] end] do
          turnstile!(pool_slots: slots)

          assert attempt(unquote(action)) == {:refuse, :required}
          assert_probed(:too_many_outbound_requests, false)
          assert_received {:event, @decision_event, %{decision: :missing}}
          refute_received {:pinned_request, _slot}
          refute Challenge.outage?()

          # The probe was used: no other is sent within the interval.
          assert attempt(unquote(action)) == {:refuse, :required}
          refute_received {:event, @probe_event, _metadata}
        end
      end

      test "and a free slot reaches the provider, which is up" do
        slot = PinnedFetch.slot()
        configure(pool_slots: fn -> [slot] end)

        assert attempt(unquote(action)) == {:refuse, :required}
        assert_received {:pinned_request, ^slot}
        assert_probed(:healthy, false)
        refute Challenge.outage?()
      end

      test "and a task supervisor that is full or not running is refused" do
        full = start_supervised!({Task.Supervisor, max_children: 0})

        for supervisor <- [full, @not_running] do
          turnstile!(task_supervisor: supervisor)

          assert attempt(unquote(action)) == {:refuse, :required}
          assert_probed(:busy, false)
          refute_received {:pinned_request, _slot}
          refute Challenge.outage?()
        end
      end
    end
  end

  describe "a probe that waits for a slot" do
    test "and is stopped at its deadline while it waits opens nothing" do
      test = self()
      turnstile!(deadline: 2_000)

      blocked = fn ->
        send(test, {:blocked, self()})

        receive do
          :release -> []
        after
          10_000 -> []
        end
      end

      assert after_a_wait(blocked, fn -> attempt(:sign_in) end, stopped_after?(:blocked)) ==
               {:refuse, :required}

      assert_received {:blocked, pid}
      refute Process.alive?(pid)
      assert_probed(:too_many_outbound_requests, false)
      refute Challenge.outage?()
    end

    test "gets one, and is stopped at its deadline opens nothing" do
      answer_with(fn _request ->
        Process.sleep(10_000)
        Req.Response.new(status: 503)
      end)

      turnstile!(deadline: 2_000)
      slot = PinnedFetch.slot()

      assert after_a_wait(
               fn -> [slot] end,
               fn -> attempt(:register) end,
               stopped_after?(:pinned_request)
             ) == {:refuse, :required}

      assert_received {:pinned_request, ^slot}
      assert_probed(:too_many_outbound_requests, false)
      refute Challenge.outage?()
    end

    test "gets one, and an error answer, opens the window" do
      answering(503)
      slot = PinnedFetch.slot()

      assert after_a_wait(fn -> [slot] end, fn -> attempt(:sign_in) end) == :ok
      assert_received {:pinned_request, ^slot}
      assert_probed(:http_status, true)
      assert Challenge.outage?()
    end
  end

  for {how, action} <- [{"shut down", :shutdown}, {"killed", :kill}] do
    test "a task supervisor #{how} while a probe runs" do
      supervisor =
        start_supervised!(
          Supervisor.child_spec(Task.Supervisor, id: :probes, restart: :temporary)
        )

      turnstile!(task_supervisor: supervisor)
      test = self()

      answer_with(fn _request ->
        send(test, {:started, self()})

        receive do
          :release -> Req.Response.new(status: 503)
        after
          10_000 -> Req.Response.new(status: 503)
        end
      end)

      caller = Task.async(fn -> attempt(:register) end)
      assert_receive {:started, probe}, 10_000
      ref = Process.monitor(probe)
      stop(unquote(action), supervisor)
      assert_receive {:DOWN, ^ref, :process, ^probe, _reason}, 5_000

      assert {:ok, {:refuse, :required}} =
               Task.yield(caller, 5_000) || Task.shutdown(caller, :brutal_kill)

      assert_probed(:busy, false)
      refute Challenge.outage?()
    end
  end

  defp stop(:shutdown, _supervisor), do: stop_supervised!(:probes)

  defp stop(:kill, supervisor) do
    ref = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)
    assert_receive {:DOWN, ^ref, :process, ^supervisor, :killed}, 5_000
  end

  # The provider would be seen to be down, if a request ever reached it.
  defp lookup(resolve, opts \\ []),
    do: answer_with(&down/1, [resolve: resolve] ++ opts)

  defp down(_request), do: Req.Response.new(status: 503, body: "")

  defp stalled(_request) do
    Process.sleep(10_000)
    Req.Response.new(status: 503)
  end

  defp stalled_lookup(host) do
    Process.sleep(10_000)
    PinnedFetch.found(host)
  end

  # Over the half second after which lookups that work are slow.
  defp slow_lookup(host) do
    Process.sleep(700)
    PinnedFetch.found(host)
  end

  # Looked up once, refused for want of a token, and no second probe.
  defp assert_skipped(action, reason) do
    assert attempt(action) == {:refuse, :required}
    assert_used(action, reason)
  end

  # The same, for a probe with a short limit on its lookup or on all of it: it
  # may be stopped before the lookup starts, or before it gets as far as
  # `reached?` asks. Its attempt is refused however far it got.
  defp assert_skipped_in_time(action, reason, reached?) do
    PinnedFetch.reach!("a lookup that started, and what follows it", &reset/0, fn ->
      action |> attempt() |> assert_refused()

      if PinnedFetch.sent?(&match?({:lookup, _host}, &1)) and reached?.(),
        do: {:reached, :ok},
        else: :not_reached
    end)

    assert_used(action, reason)
  end

  defp assert_used(action, reason) do
    assert_received {:lookup, "challenges.cloudflare.com"}
    assert_probed(reason, false)
    assert_received {:event, @decision_event, %{decision: :missing}}
    refute Challenge.outage?()

    assert attempt(action) == {:refuse, :required}
    refute_received {:lookup, _host}
    refute_received {:event, @probe_event, _metadata}
    refute Challenge.outage?()
  end

  for action <- [:sign_in, :register] do
    describe "a #{action} with no token, and a probe" do
      for {what, resolve} <- [
            {"that finds no such name", quote(do: fn _host -> {:error, :nxdomain} end)},
            {"whose lookup fails", quote(do: fn _host -> {:error, :servfail} end)},
            {"whose lookup gives no address", quote(do: &PinnedFetch.found(&1, []))},
            {"whose lookup gives a refused address",
             quote(do: &PinnedFetch.found(&1, [{10, 0, 0, 1}]))},
            {"whose lookup crashes", quote(do: fn _host -> raise "the resolver failed" end)}
          ] do
        test "#{what}: skipped, and used" do
          lookup(unquote(resolve))
          assert_skipped(unquote(action), :lookup_unavailable)
          refute_received {:pinned_request, _slot}
        end
      end

      test "whose lookup runs out of time: skipped, and used" do
        lookup(&stalled_lookup/1, dns_timeout_ms: 100)

        assert_skipped_in_time(unquote(action), :lookup_unavailable, fn -> true end)
        refute_received {:pinned_request, _slot}
      end

      test "stopped at its deadline during its lookup: skipped, and used" do
        turnstile!(deadline: 1_000)
        lookup(&stalled_lookup/1)
        assert_skipped_in_time(unquote(action), :lookup_unavailable, fn -> true end)
        refute_received {:pinned_request, _slot}
      end

      test "stopped at its deadline after a slow lookup: skipped, and used" do
        turnstile!(deadline: 3_000)
        answer_with(&stalled/1, resolve: &slow_lookup/1)

        assert_skipped_in_time(unquote(action), :lookup_unavailable, fn ->
          PinnedFetch.sent?(&match?({:pinned_request, _slot}, &1))
        end)

        assert_received {:pinned_request, _slot}
      end

      test "stopped at its deadline after a quick lookup opens the window" do
        turnstile!(deadline: 2_000)
        answer_with(&stalled/1)

        # A lookup slowed by the machine would count against this.
        result =
          PinnedFetch.reach!("a request, after a quick lookup", &reset/0, fn ->
            started = System.monotonic_time(:millisecond)
            result = attempt(unquote(action))

            if PinnedFetch.requested_within?(started, Challenge.slot_wait(2_000)),
              do: {:reached, result},
              else: :not_reached
          end)

        assert result == :ok
        assert_received {:pinned_request, _slot}
        assert_probed(:timeout, true)
        assert Challenge.outage?()
      end

      test "given an error answer after a slow lookup opens the window" do
        lookup(&slow_lookup/1)

        assert attempt(unquote(action)) == :ok
        assert_received {:pinned_request, _slot}
        assert_probed(:http_status, true)
        assert Challenge.outage?()
      end
    end
  end

  for action <- [:sign_in, :register] do
    describe "a #{action} with no token, and a probe this node had no socket for" do
      for local <- [:emfile, :enfile, :system_limit, :enobufs, :enomem, :eaddrnotavail],
          reason <- [local, {:shutdown, local}] do
        test "#{inspect(reason)}: skipped, and used" do
          failing(unquote(reason))
          assert_skipped(unquote(action), :no_socket)
          assert_received {:pinned_request, _slot}
          refute_received {:pinned_request, _slot}
          refute OutageProbe.answered_within?(@interval)
        end
      end
    end

    describe "a #{action} with no token, and a probe that fails any other way" do
      for {reason, result} <- [
            {:econnrefused, :transport},
            {:closed, :transport},
            {:timeout, :timeout},
            {:enetunreach, :transport},
            {:ehostunreach, :transport},
            {:eacces, :transport},
            {:eperm, :transport},
            {{:shutdown, :econnrefused}, :transport},
            {{:shutdown, :closed}, :transport},
            {{:shutdown, {:shutdown, :emfile}}, :transport},
            {{:tls_alert, {:unknown_ca, ~c"emfile"}}, :transport}
          ] do
        test "#{inspect(reason)}: opens the window" do
          failing(unquote(Macro.escape(reason)))

          assert attempt(unquote(action)) == :ok
          assert_received {:pinned_request, _slot}
          assert_probed(unquote(result), true)
          assert Challenge.outage?()
        end
      end
    end
  end

  defp failing(reason), do: answer_with(fn _request -> %Req.TransportError{reason: reason} end)

  for provider <- ["turnstile", "recaptcha"], action <- [:sign_in, :register] do
    test "#{provider}, a #{action}: a probe stopped before its first request is skipped, and used" do
      turnstile!(
        provider: unquote(provider),
        deadline: 100,
        task_supervisor: start_supervised!(HeldTasks)
      )

      assert_refused(attempt(unquote(action)))
      assert_probed(:busy, false)
      assert_received {:event, @decision_event, %{decision: :missing}}
      refute OutageProbe.answered_within?(@interval)

      assert_refused(attempt(unquote(action)))
      refute_received {:event, @probe_event, _metadata}
      refute_received {:lookup, _host}
      refute_received {:pinned_request, _slot}

      # Nothing to clear: the provider really is down at the next probe.
      configure(deadline: @long, task_supervisor: KilnCMS.TaskSupervisor)
      answer_with(&down/1, hosts: ["challenges.cloudflare.com", "www.recaptcha.net"])
      OutageProbe.rewind(@interval)

      assert attempt(unquote(action)) == :ok
      assert_probed(:http_status, true)
    end
  end

  test "a probe stopped before its first request is no answer of the provider's" do
    turnstile!(deadline: 100, task_supervisor: start_supervised!(HeldTasks))

    assert Challenge.probe_outage(Challenge.config()) == :skipped
    assert_probed(:busy, false)
    refute Challenge.outage?()
  end

  # What those rest on, as `KilnCMS.Challenge.DeadlineTest` checks for a token:
  # of the ways a probe could wait for, or start, anything, and its first
  # report, the report is the first call it makes.
  describe "a probe" do
    @calls [
      {Challenge, :count_event, 2},
      {:gen, :call, :_},
      {:gen_server, :call, :_},
      {:erlang, :spawn_monitor, :_},
      {Process, :sleep, 1},
      {:timer, :sleep, 1},
      {:file, :_, :_},
      {Task, :_, :_},
      {KilnCMS.Webhooks.SafeUrl, :resolve_pinned, 1},
      {:inet, :_, :_},
      {:public_key, :cacerts_get, 0},
      {Finch, :_, :_},
      {Req, :request, 1},
      {:gen_tcp, :_, :_}
    ]

    for provider <- ["turnstile", "recaptcha"] do
      test "by #{provider} first reports that its lookup starts" do
        checks = start_supervised!(Task.Supervisor)
        turnstile!(provider: unquote(provider), task_supervisor: checks)
        answer_with(&down/1, hosts: ["challenges.cloudflare.com", "www.recaptcha.net"])

        tracer = start_supervised!({Task, fn -> first_call(checks) end})
        session = :trace.session_create(:challenge_probe, tracer, [])

        try do
          for {module, _name, _arity} = function <- @calls do
            # A trace pattern matches only loaded code: load it, and check it matched.
            Code.ensure_loaded!(module)
            flags = if module == Challenge, do: [:local], else: []
            assert :trace.function(session, function, true, flags) > 0
          end

          assert :trace.process(session, checks, true, [:call, :set_on_spawn]) == 1
          assert Challenge.probe_outage(Challenge.config()) == :armed

          send(tracer, {:which, self()})
          assert_receive {:first, {Challenge, :count_event, [:resolving, _add]}}, 5_000
        after
          :trace.session_destroy(session)
        end
      end
    end

    # The first by anything but `checks`, which starts the probe's process.
    defp first_call(checks) do
      receive do
        {:trace, pid, :call, call} when pid != checks ->
          receive do: ({:which, test} -> send(test, {:first, call}))
      after
        20_000 -> :ok
      end
    end
  end

  test "only a built-in provider is probed, at its own address" do
    for {provider, host} <- [
          {"turnstile", "challenges.cloudflare.com"},
          {"recaptcha", "www.recaptcha.net"}
        ] do
      turnstile!(provider: provider)
      answer_with(&down/1, hosts: [host])

      assert Challenge.probe_outage(Challenge.config()) == :armed
      assert_received {:lookup, ^host}
      refute_received {:unexpected_host, _host}
    end

    enable!(provider: "fake", providers: [KilnCMS.ChallengeFake])
    assert Challenge.probe_outage(Challenge.config()) == :skipped
    refute_received {:lookup, _host}
    refute_received {:challenge_verify, _token, _opts}
  end

  describe "a probe whose secret file this node has no descriptor left to read" do
    setup do
      # The directory is shared with every other run on this machine.
      unique = "#{System.pid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
      path = Path.join(System.tmp_dir!(), "kiln-probe-secret-#{unique}")

      File.write!(path, "file-secret\n")
      on_exit(fn -> File.rm(path) end)

      # The secret is never read, so nothing should be sent. If something were,
      # it could go nowhere: a resolver that gives no answer finds no host.
      peer =
        NoDescriptors.start!(
          provider: "turnstile",
          site_key: "test-site-key",
          secret_key: {:file, %{"path" => path}},
          registration: :always,
          verify_hostname: false
        )

      # Not a test of anything if nothing is asked for. This also resolves the
      # provider, which is done once, while there are descriptors.
      no_hosts = [resolve_dns: true, resolver: &Function.identity/1]

      [{:ok, []}, {{:error, _unknown}, []}, {:ok, []}, {config, []}] =
        NoDescriptors.run(peer, :free, [
          {Application, :put_env, [:kiln_cms, KilnCMS.Webhooks.SafeUrl, no_hosts]},
          {KilnCMS.Webhooks.SafeUrl, :resolve_pinned, ["https://challenges.cloudflare.com/"]},
          {OutageProbe, :setup, []},
          {Challenge, :config, []}
        ])

      assert config.provider == Challenge.Providers.Turnstile
      %{peer: peer, path: path, config: config}
    end

    test "is skipped, and used, and its attempt is refused", %{peer: peer, path: path} do
      read = {Keys, :fetch, [:challenge_secret]}
      unread = {{:error, {:unreadable, path, :emfile}}, []}
      outage? = {Challenge, :outage?, []}
      spent = spent_sign_in(peer)

      for attempt <- [{Gate, :registration, [context(), nil]}, {Gate, :sign_in, spent ++ [nil]}] do
        NoDescriptors.run(peer, :free, [
          {OutageProbe, :reset, []},
          {ThrottleStore.Local, :set, [:challenge_overloaded_logged, :timer.minutes(1), 0]},
          {ThrottleStore.Local, :set, [:challenge_secret_refused_logged, :timer.minutes(1), 0]}
        ])

        # The reads show that there were none left throughout.
        assert [^unread, first, {false, []}, second, {false, []}, ^unread] =
                 NoDescriptors.run(peer, :full, [read, attempt, outage?, attempt, outage?, read])

        assert {{:refuse, :required}, reports} = first

        assert Enum.reject(reports, &match?({:logged, _text}, &1)) == [
                 {:checked, :missing},
                 {:probed, :no_socket, false},
                 {:decided, :missing}
               ]

        logged = for {:logged, "Human verification" <> text} <- reports, do: text
        assert [text] = logged
        assert text =~ "could not run on this node (no_socket)"

        for private <- [path, Path.basename(path), "file-secret", "could not use its secret"],
            do: refute(text =~ private)

        # No other probe within the interval.
        assert {{:refuse, :required}, reports} = second

        assert Enum.reject(reports, &match?({:logged, _text}, &1)) == [
                 {:checked, :missing},
                 {:decided, :missing}
               ]
      end

      # Nor is it an answer, or anything to clear: once the interval is over,
      # a probe whose secret is missing opens the window as ever.
      [{configured, []}] =
        NoDescriptors.run(peer, :free, [{Application, :get_env, [:kiln_cms, Challenge]}])

      missing = Keyword.put(configured, :secret_key, {:file, %{"path" => path <> "-missing"}})

      assert [{:ok, []}, {false, []}, {:ok, []}, {:ok, reports}, {true, []}] =
               NoDescriptors.run(peer, :free, [
                 {Application, :put_env, [:kiln_cms, Challenge, missing]},
                 {OutageProbe, :answered_within?, [@interval]},
                 {OutageProbe, :rewind, [@interval]},
                 {Gate, :registration, [context(), nil]},
                 outage?
               ])

      assert {:probed, :not_configured, true} in reports
      assert {:decided, :fail_open} in reports
    end

    test "gives no answer of the provider's", %{peer: peer, config: resolved} do
      assert [{:skipped, reports}, {false, []}] =
               NoDescriptors.run(peer, :full, [
                 {Challenge, :probe_outage, [resolved]},
                 {Challenge, :outage?, []}
               ])

      assert {:probed, :no_socket, false} in reports
    end

    # A sign-in's arguments but for its token, once it needs a challenge.
    defp spent_sign_in(peer) do
      address = "probe-secret-#{System.unique_integer([:positive])}@example.com"
      threshold = Challenge.threshold(:account)
      spend = {AccountThrottle, :spend_free_attempt, [address, threshold]}
      NoDescriptors.run(peer, :free, List.duplicate(spend, threshold))
      [context(), address]
    end
  end

  test "a probe with no socket is no answer of the provider's" do
    failing(:emfile)
    assert Challenge.probe_outage(Challenge.config()) == :skipped
    assert_probed(:no_socket, false)
    refute Challenge.outage?()
  end

  test "a real outage after a probe with no socket is seen at the next one" do
    failing(:emfile)
    assert_skipped(:sign_in, :no_socket)

    failing(:econnrefused)
    OutageProbe.rewind(@interval)

    assert attempt(:sign_in) == :ok
    assert_probed(:transport, true)
    assert Challenge.outage?()
  end

  test "a token check with no socket is no answer, and holds no probe off" do
    for action <- [:sign_in, :register] do
      turnstile!([])
      failing(:emfile)

      assert attempt(action, "junk-token") == {:refuse, :unavailable}
      refute OutageProbe.answered_within?(@interval)
      refute Challenge.outage?()

      # The provider really is down: the next attempt's probe is sent.
      failing(:econnrefused)

      assert attempt(action) == :ok
      assert_probed(:transport, true)
    end
  end

  test "a probe whose lookup is stopped is skipped as any stopped task is" do
    lookup(fn _host -> exit(:shutdown) end)
    assert_skipped(:sign_in, :busy)
  end

  test "a real outage after a probe whose lookup failed is seen at the next one" do
    lookup(fn _host -> {:error, :nxdomain} end)
    assert_skipped(:sign_in, :lookup_unavailable)

    lookup(&PinnedFetch.found/1)
    OutageProbe.rewind(@interval)

    assert attempt(:sign_in) == :ok
    assert_probed(:http_status, true)
    assert Challenge.outage?()
  end

  test "a token check whose lookup failed is no answer, and holds no probe off" do
    for action <- [:sign_in, :register] do
      turnstile!([])
      lookup(fn _host -> {:error, :nxdomain} end)

      assert attempt(action, "junk-token") == {:refuse, :unavailable}
      refute OutageProbe.answered_within?(@interval)
      refute Challenge.outage?()

      # The provider really is down: the next attempt's probe is sent.
      lookup(&PinnedFetch.found/1)

      assert attempt(action) == :ok
      assert_probed(:http_status, true)
    end
  end

  test "a real outage after an overloaded probe is seen at the next one" do
    configure(pool_slots: fn -> [] end)
    assert attempt(:sign_in) == {:refuse, :required}
    assert_probed(:too_many_outbound_requests, false)

    answering(503)
    configure(pool_slots: fn -> [PinnedFetch.slot()] end)
    OutageProbe.rewind(@interval)

    assert attempt(:sign_in) == :ok
    assert_probed(:http_status, true)
    assert Challenge.outage?()
  end

  test "a token check this node could not run is no answer, and holds no probe off" do
    for overload <- [[pool_slots: fn -> [] end], [task_supervisor: @not_running]],
        action <- [:sign_in, :register] do
      answering(503)
      turnstile!(overload)

      assert attempt(action, "junk-token") == {:refuse, :unavailable}
      refute OutageProbe.answered_within?(@interval)
      refute Challenge.outage?()
      refute_received {:event, @probe_event, _metadata}

      # The provider really is down: the next attempt's probe is sent.
      configure(
        pool_slots: fn -> [PinnedFetch.slot()] end,
        task_supervisor: KilnCMS.TaskSupervisor
      )

      assert attempt(action) == :ok
      assert_probed(:http_status, true)
    end
  end

  test "an overloaded probe is logged by its reason, without the secret" do
    configure(pool_slots: fn -> [] end)
    ThrottleStore.Local.set(:challenge_overloaded_logged, :timer.minutes(1), 0)

    log = capture_log(fn -> assert attempt(:sign_in) == {:refuse, :required} end)

    assert log =~ "could not run on this node (too_many_outbound_requests)"
    refute log =~ "test-secret"
    refute log =~ "kiln-outage-probe"
  end
end
