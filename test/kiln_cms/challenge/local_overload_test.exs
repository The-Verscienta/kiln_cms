defmodule KilnCMS.Challenge.LocalOverloadTest do
  @moduledoc """
  A human-verification check that this node could not run is reported as that
  (`{:error, {:overloaded, reason}}`), separately from a provider failure, and
  `KilnCMS.Challenge.Gate` decides it separately.

  The outbound slots and the task supervisor are the test's own (the
  `pool_slots` and `task_supervisor` seams): the node's are never taken, filled
  or stopped. The checks that need a slot go down the real pinned path
  (`KilnCMS.Test.PinnedFetch`), with no connection.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` and `PinnedFetch` write
  node-wide config, and the outage window is node-wide too.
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
  alias KilnCMS.Challenge.Registry
  alias KilnCMS.Test.PinnedFetch

  @verify_event [:kiln_cms, :challenge, :verify, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  @pool_full {:error, {:overloaded, :too_many_outbound_requests}}
  @busy {:error, {:overloaded, :busy}}

  # Where the built-in provider and this file's own send their requests.
  @hosts ["challenges.cloudflare.com", "poster.example.com"]

  # Never started: a task supervisor that is not running.
  @not_running __MODULE__.NotRunning

  # Long enough for a check to finish by itself on a loaded machine: what the
  # result is must come from the check, not from its deadline.
  @long 15_000

  defmodule Poster do
    @moduledoc false
    # A provider whose token names what it does with its requests.
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "poster"

    @impl true
    def label, do: "Poster"

    @impl true
    def widget, do: KilnCMS.ChallengeFake.widget()

    @impl true
    def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

    @impl true
    def verify(token, opts) do
      post = fn -> Keyword.fetch!(opts, :post).("https://poster.example.com/verify", []) end
      act(token, post)
    end

    # What the SDK's own example does with each answer.
    defp act("documented", post) do
      case report(post.()) do
        {:ok, %{status: 200}} -> {:error, :invalid}
        {:ok, %{status: _status}} -> {:error, {:unavailable, :http_status}}
        {:error, :timeout} -> {:error, {:unavailable, :timeout}}
        {:error, _transport} -> {:error, {:unavailable, :transport}}
      end
    end

    defp act("no-clause", post) do
      case report(post.()) do
        {:ok, _response} -> {:error, :invalid}
        {:error, :timeout} -> {:error, {:unavailable, :timeout}}
      end
    end

    defp act("exits", post) do
      {:error, _error} = report(post.())
      exit(:shutdown)
    end

    defp act("refuses", post) do
      {:error, _error} = report(post.())
      {:error, :invalid}
    end

    # Its own short timer on the request, two ways: giving up on it, and
    # exiting with it. Started once the request is waiting for a slot.
    defp act("gives-up", post) do
      task = waiting_request(post)

      case Task.yield(task, 1) || Task.shutdown(task, :brutal_kill) do
        nil -> {:error, {:unavailable, :timeout}}
        _answered -> {:error, {:unavailable, :transport}}
      end
    end

    defp act("awaits", post) do
      post |> waiting_request() |> Task.await(1)
      {:error, :invalid}
    end

    # Answers while a process it started, and which outlives it, still waits.
    defp act("leaves-waiting", post) do
      parent = self()

      spawn(fn ->
        Process.put(:"$callers", [parent])
        post.()
      end)

      await_second_pass()
      {:error, {:unavailable, :http_status}}
    end

    defp act("retries:" <> host, post) do
      {:error, _error} = report(post.())
      reopen()

      case report(post.()) do
        {:ok, %{status: 200}} -> {:ok, %{hostname: host, action: "sign_in"}}
        {:ok, %{status: _status}} -> {:error, {:unavailable, :http_status}}
      end
    end

    defp act("posts-twice", post) do
      report(post.())
      report(post.())
      {:error, {:unavailable, :transport}}
    end

    # `pool_slots` (`tell_caller/0`) tells the process that started the
    # request when it is asked for names a second time, which is after the
    # request was counted as waiting.
    defp waiting_request(post) do
      task = Task.async(post)
      await_second_pass()
      task
    end

    # And tells the test that it was: if not, what it does next is too soon.
    defp await_second_pass do
      receive do
        :second_pass ->
          send(Application.fetch_env!(:kiln_cms, __MODULE__)[:test], :second_pass_seen)
      after
        1_000 -> :ok
      end
    end

    defp reopen do
      slot = Application.fetch_env!(:kiln_cms, __MODULE__)[:slot]
      config = Application.get_env(:kiln_cms, KilnCMS.Challenge)
      config = Keyword.put(config, :pool_slots, fn -> [slot] end)
      Application.put_env(:kiln_cms, KilnCMS.Challenge, config)
    end

    defp report(answer) do
      send(Application.fetch_env!(:kiln_cms, __MODULE__)[:test], {:post, answer})
      answer
    end
  end

  defmodule Blocker do
    @moduledoc false
    # A provider that makes no request. It reports that it has started, and
    # waits to be stopped.
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "blocker"

    @impl true
    def label, do: "Blocker"

    @impl true
    def widget, do: KilnCMS.ChallengeFake.widget()

    @impl true
    def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

    @impl true
    def verify("exit:" <> reason, _opts) do
      case reason do
        "shutdown" -> exit(:shutdown)
        "shutdown-tuple" -> exit({:shutdown, :stopped})
        "killed" -> exit(:killed)
        "noproc" -> exit(:noproc)
        "other" -> exit(:other)
      end
    end

    def verify(_token, _opts) do
      send(Application.fetch_env!(:kiln_cms, __MODULE__)[:test], {:started, self()})

      receive do
        :release -> {:error, :invalid}
      after
        10_000 -> {:error, :invalid}
      end
    end
  end

  setup do
    pin_windows!([:account, :ip, :registration])
    attach([@verify_event, @decision_event])
    # For every test, so that none can send a request any other way.
    answering(200)

    for module <- [Poster, Blocker] do
      Application.put_env(:kiln_cms, module, test: self(), slot: PinnedFetch.slot())
      on_exit(fn -> Application.delete_env(:kiln_cms, module) end)
    end

    :ok
  end

  defp attach(events) do
    test = self()
    id = "local-overload-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test, {:event, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp email, do: "overload-#{System.unique_integer([:positive])}@example.com"

  defp context(ip),
    do: Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(:browser))

  # A sign-in that needs a challenge: the account axis is spent.
  defp sign_in(token, opts \\ []) do
    address = Keyword.get_lazy(opts, :address, &email/0)
    ip = Keyword.get_lazy(opts, :ip, &client_ip/0)

    for _ <- 1..Challenge.threshold(:account),
        do: AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))

    Gate.sign_in(context(ip), address, token)
  end

  defp register(token), do: Gate.registration(context(client_ip()), token)

  defp verify(token, action \\ :sign_in), do: Challenge.verify(Challenge.config(), token, action)

  # Client addresses that have failed this many sign-ins.
  defp failed_ip(failures) do
    ip = client_ip()
    for _ <- 1..failures//1, do: Gate.record_sign_in_failure(context(ip))
    ip
  end

  # Adds to the configuration `enable!/1` set, without resetting the window.
  defp configure(opts) do
    config = Application.get_env(:kiln_cms, Challenge)
    Application.put_env(:kiln_cms, Challenge, Keyword.merge(config, opts))
  end

  # Nothing short: a slot of the test's own, and the node's task supervisor.
  defp enough,
    do: [
      pool_slots: fn -> [PinnedFetch.slot()] end,
      task_supervisor: KilnCMS.TaskSupervisor
    ]

  defp poster!(opts) do
    [
      provider: "poster",
      providers: [Poster],
      deadline: @long,
      req_options: PinnedFetch.req_options()
    ]
    |> Keyword.merge(opts)
    |> enable!()
  end

  defp blocker!(opts \\ []) do
    [provider: "blocker", providers: [Blocker], deadline: @long]
    |> Keyword.merge(opts)
    |> enable!()
  end

  defp turnstile!(opts) do
    [
      provider: "turnstile",
      providers: [],
      deadline: @long,
      registration: :always,
      req_options: PinnedFetch.req_options()
    ]
    |> Keyword.merge(opts)
    |> enable!()
  end

  defp answering(
         status,
         body \\ %{"success" => false, "error-codes" => ["invalid-input-response"]}
       ) do
    PinnedFetch.enable!(@hosts, fn _request ->
      Req.Response.new(status: status, body: Jason.encode!(body))
    end)
  end

  defp counter, do: :counters.new(1, [:atomics])

  defp count(counter) do
    :counters.add(counter, 1, 1)
    :counters.get(counter, 1)
  end

  # Runs `check` with every slot taken on its first pass and `next.()` after
  # that. A check may wait for half a second at most, and on a loaded machine
  # the first pass alone can take it: the scenario never happened then, so it
  # is set up again. So it is when `reached?`, which is given what the check
  # came to once there was a second pass, says it didn't get further.
  defp after_a_wait(next, check, reached? \\ fn _result -> true end) do
    PinnedFetch.reach!("a second pass over the slots, and what follows it", &reset/0, fn ->
      passes = counter()
      configure(pool_slots: fn -> if count(passes) == 1, do: [], else: next.() end)
      started = System.monotonic_time(:millisecond)
      result = check.()
      took = System.monotonic_time(:millisecond) - started
      second_pass? = :counters.get(passes, 1) > 1
      unless second_pass?, do: assert_never_had_a_slot(result, took)

      if second_pass? and reached?.(result), do: {:reached, result}, else: :not_reached
    end)
  end

  # With no second pass, a built-in provider's check never had a slot, so it is
  # an overload. One try can't be told: if the check may have been stopped at
  # its deadline, after its lookup started, that can have been between a quick
  # lookup and its first pass being counted, which still counts as the
  # provider's timeout. A plugin's provider can also give up first, and that
  # counts as its own failure, so nothing is asserted for one.
  defp assert_never_had_a_slot(result, took) do
    stopped? = took >= Application.get_env(:kiln_cms, Challenge)[:deadline]
    looked_up? = PinnedFetch.sent?(&match?({:lookup, _host}, &1))

    if Challenge.config().provider in Registry.built_in() and not (stopped? and looked_up?) do
      assert {:error, {:overloaded, _reason}} = result
      refute Challenge.outage?()
    end
  end

  # Each attempt has an address and a client address of its own, so there is
  # no count of them to put back.
  defp reset do
    Challenge.clear_outage()
    flush()
  end

  # For a check stopped at its deadline after a second pass, which comes to
  # this however far it got after that. It got there if the test was sent a
  # `{tag, _}`.
  defp stopped_after?(tag) do
    fn result ->
      assert result == @pool_full
      refute Challenge.outage?()
      PinnedFetch.sent?(&match?({^tag, _}, &1))
    end
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  defp assert_checked(result),
    do: assert_received({:event, @verify_event, %{result: ^result}})

  defp assert_decided(decision),
    do: assert_received({:event, @decision_event, %{decision: ^decision}})

  # Each way this node can be unable to run a check, as configuration over
  # `enable!/1`'s, with the reason it is reported under.
  defp overloads do
    full = start_supervised!({Task.Supervisor, max_children: 0}, id: make_ref())

    [
      {:too_many_outbound_requests, [pool_slots: fn -> [] end]},
      {:busy, [task_supervisor: full]},
      {:busy, [task_supervisor: @not_running]}
    ]
  end

  describe "every outbound slot taken, down the pinned path" do
    for {name, action} <- [{"a sign-in", :sign_in}, {"a registration", :register}] do
      test "#{name} with a token is refused, and nothing is sent or noted" do
        slot = PinnedFetch.slot()
        start_supervised!({Finch, name: slot}, id: :holder)

        for slots <- [fn -> [] end, fn -> [slot] end] do
          turnstile!(pool_slots: slots)

          assert attempt(unquote(action), "junk-token") == {:refuse, :unavailable}
          assert_checked(:too_many_outbound_requests)
          assert_decided(:overloaded)
          refute_received {:pinned_request, _slot}
          refute Challenge.outage?()
        end
      end

      test "#{name} with a token and a free slot reaches the provider, and is refused by it" do
        slot = PinnedFetch.slot()
        turnstile!(pool_slots: fn -> [slot] end)

        assert attempt(unquote(action), "junk-token") == {:refuse, :failed}
        assert_received {:pinned_request, ^slot}
        assert_checked(:invalid)
        assert_decided(:failed)
        refute Challenge.outage?()
      end
    end

    defp attempt(:sign_in, token), do: sign_in(token)
    defp attempt(:register, token), do: register(token)

    test "a form submission is held" do
      turnstile!(pool_slots: fn -> [] end)

      assert Gate.form(%{challenge: :always}, "junk-token") == {:accept, :unavailable}
      assert_checked(:too_many_outbound_requests)
      assert_decided(:unavailable)
      refute Challenge.outage?()
    end
  end

  describe "how long a check waits for a slot" do
    test "a third of its deadline, and never over half a second" do
      assert Challenge.slot_wait(3_000) == 500
      assert Challenge.slot_wait(1_500) == 500
      assert Challenge.slot_wait(900) == 300
      assert Challenge.slot_wait(1) == 0
    end

    test "counts from the start of the check, and is shared by its requests" do
      test = self()

      # The second request's one pass is told apart by the report between them.
      poster!(
        pool_slots: fn ->
          send(test, :pass)
          []
        end
      )

      assert verify("posts-twice") == @pool_full

      {:messages, messages} = Process.info(self(), :messages)
      order = Enum.filter(messages, &(&1 == :pass or match?({:post, _}, &1)))
      {first, [{:post, {:error, :transport}} | second]} = Enum.split_while(order, &(&1 == :pass))

      # A pass is 25 ms after the last, so this holds however slow the machine.
      assert length(first) in 1..21
      assert [:pass, {:post, {:error, :transport}}] = second
    end
  end

  describe "a check that waits for a slot" do
    test "and is stopped at its deadline while it waits" do
      test = self()
      turnstile!(deadline: 2_000, pool_slots: fn -> [] end)

      blocked = fn ->
        send(test, {:blocked, self()})

        receive do
          :release -> []
        after
          10_000 -> []
        end
      end

      assert after_a_wait(blocked, fn -> verify("junk-token") end, stopped_after?(:blocked)) ==
               @pool_full

      assert_received {:blocked, pid}
      refute Process.alive?(pid)
      assert_checked(:too_many_outbound_requests)
      refute_received {:pinned_request, _slot}
      refute Challenge.outage?()
    end

    test "gets one, and is stopped at its deadline" do
      PinnedFetch.enable!(@hosts, fn _request ->
        Process.sleep(10_000)
        Req.Response.new(status: 503)
      end)

      slot = PinnedFetch.slot()
      turnstile!(deadline: 2_000, pool_slots: fn -> [] end)

      assert after_a_wait(
               fn -> [slot] end,
               fn -> verify("junk-token") end,
               stopped_after?(:pinned_request)
             ) == @pool_full

      assert_received {:pinned_request, ^slot}
      assert_checked(:too_many_outbound_requests)
      refute Challenge.outage?()
    end

    test "gets one, and then crashes" do
      PinnedFetch.enable!(@hosts, fn _request -> raise "crashed" end)
      slot = PinnedFetch.slot()
      turnstile!(pool_slots: fn -> [] end)

      assert after_a_wait(fn -> [slot] end, fn -> verify("junk-token") end) == @pool_full
      assert_received {:pinned_request, ^slot}
      refute Challenge.outage?()
    end
  end

  describe "a provider failure is still one" do
    test "past the deadline with a slot at once" do
      PinnedFetch.enable!(@hosts, fn _request ->
        Process.sleep(10_000)
        Req.Response.new(status: 503)
      end)

      slot = PinnedFetch.slot()
      turnstile!(deadline: 1_500, pool_slots: fn -> [slot] end)

      # A lookup slowed by the machine would count against this.
      result =
        PinnedFetch.reach!("a request, after a quick lookup", &reset/0, fn ->
          started = System.monotonic_time(:millisecond)
          result = verify("junk-token")

          if PinnedFetch.requested_within?(started, Challenge.slot_wait(1_500)),
            do: {:reached, result},
            else: :not_reached
        end)

      assert result == {:error, {:unavailable, :timeout}}
      assert_received {:pinned_request, ^slot}
      assert Challenge.outage?()
    end

    test "an error answer after a wait for a slot" do
      answering(503)
      slot = PinnedFetch.slot()
      turnstile!(pool_slots: fn -> [] end)

      assert after_a_wait(fn -> [slot] end, fn -> verify("junk-token") end) ==
               {:error, {:unavailable, :http_status}}

      assert_received {:pinned_request, ^slot}
      assert Challenge.outage?()
    end

    test "a request that times out on its own after a wait for a slot" do
      PinnedFetch.enable!(@hosts, fn _request -> %Req.TransportError{reason: :timeout} end)
      slot = PinnedFetch.slot()
      turnstile!(pool_slots: fn -> [] end)

      assert after_a_wait(fn -> [slot] end, fn -> verify("junk-token") end) ==
               {:error, {:unavailable, :timeout}}

      assert_received {:pinned_request, ^slot}
      assert Challenge.outage?()
    end

    test "a crash or an exit of the provider's own" do
      enable!(deadline: @long)
      assert verify("crash") == {:error, {:unavailable, :crashed}}
      assert Challenge.outage?()

      blocker!()
      assert verify("exit:other") == {:error, {:unavailable, :crashed}}
      assert Challenge.outage?()
      assert sign_in("exit:other") == :ok
      assert_decided(:fail_open)
    end
  end

  describe "a provider that makes its own requests, with every slot taken" do
    setup do
      poster!(pool_slots: fn -> [] end)
      :ok
    end

    for {what, token} <- [
          {"maps the error as documented", "documented"},
          {"has no clause for the error", "no-clause"},
          {"exits :shutdown on the error", "exits"}
        ] do
      test "and #{what}" do
        assert sign_in(unquote(token)) == {:refuse, :unavailable}
        assert_received {:post, {:error, :transport}}
        assert_checked(:too_many_outbound_requests)
        assert_decided(:overloaded)
        refute Challenge.outage?()
      end
    end

    for {what, token} <- [
          {"gives up on it and answers :timeout", "gives-up"},
          {"exits with it", "awaits"},
          {"answers while it still waits", "leaves-waiting"}
        ] do
      test "and leaves a waiting request unfinished: it #{what}" do
        # There was a second pass, so the wait was counted, and well before the
        # provider gives up on being told of it.
        seen? = fn result ->
          assert result == {:refuse, :unavailable}
          refute Challenge.outage?()
          PinnedFetch.sent?(&(&1 == :second_pass_seen))
        end

        assert after_a_wait(&tell_caller/0, fn -> sign_in(unquote(token)) end, seen?) ==
                 {:refuse, :unavailable}

        assert_checked(:too_many_outbound_requests)
        assert_decided(:overloaded)
        refute_received {:pinned_request, _slot}
        refute Challenge.outage?()
      end
    end

    defp tell_caller do
      [parent | _callers] = Process.get(:"$callers")
      send(parent, :second_pass)
      []
    end

    test "and gets one for a second request: a pass stands, and its claims are checked" do
      assert verify_on_localhost("retries:localhost") == :ok
      assert_received {:post, {:error, :transport}}
      assert_received {:post, {:ok, %{status: 200}}}

      configure(pool_slots: fn -> [] end)

      assert verify_on_localhost("retries:elsewhere.example") == {:error, :hostname_mismatch}
      refute Challenge.outage?()
    end

    defp verify_on_localhost(token) do
      Challenge.verify(Challenge.config(), token, :sign_in, hostname?: &(&1 == "localhost"))
    end

    test "and gets one for a second request that fails: the first still had none" do
      answering(503)

      assert verify("retries:localhost") == @pool_full
      assert_received {:post, {:error, :transport}}
      assert_received {:post, {:ok, %{status: 503}}}
      refute Challenge.outage?()
    end

    test "and refuses the token: the refusal stands" do
      assert sign_in("refuses") == {:refuse, :failed}
      assert_received {:post, {:error, :transport}}
      refute Challenge.outage?()
    end
  end

  describe "a provider cannot give this result" do
    defmodule Claims do
      @moduledoc false
      use Kiln.Challenge.Provider

      @impl true
      def id, do: "claims"

      @impl true
      def label, do: "Claims"

      @impl true
      def widget, do: KilnCMS.ChallengeFake.widget()

      @impl true
      def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

      @impl true
      def verify("busy", _opts), do: {:error, {:unavailable, :busy}}
      def verify("pool", _opts), do: {:error, {:unavailable, :too_many_outbound_requests}}
      def verify("overloaded", _opts), do: {:error, {:overloaded, :busy}}
    end

    test "its reasons and its shape are read as any other unknown answer" do
      enable!(provider: "claims", providers: [Claims], deadline: @long)

      assert verify("busy") == {:error, {:unavailable, :crashed}}
      assert verify("pool") == {:error, {:unavailable, :crashed}}
      assert verify("overloaded") == {:error, :invalid}
    end
  end

  describe "a task supervisor that cannot run the check" do
    test "full or not running: reported, and the provider is never called" do
      for {:busy, config} <- overloads(), action <- [:sign_in, :register, :form] do
        enable!([deadline: @long] ++ config)

        assert verify("pass", action) == @busy
        assert_checked(:busy)
        refute_received {:challenge_verify, _, _}
        refute Challenge.outage?()
      end
    end

    test "full or not running: a sign-in and a registration are refused, a form is held" do
      for {:busy, config} <- overloads() do
        enable!([deadline: @long, registration: :always] ++ config)

        assert sign_in("pass") == {:refuse, :unavailable}
        assert_decided(:overloaded)
        assert register("pass") == {:refuse, :unavailable}
        assert_decided(:overloaded)
        assert Gate.form(%{challenge: :always}, "pass") == {:accept, :unavailable}
        assert_decided(:unavailable)

        for _ <- 1..3, do: assert_checked(:busy)
        refute_received {:challenge_verify, _, _}
        refute Challenge.outage?()
      end
    end

    for {how, action} <- [{"shut down", :shutdown}, {"killed", :kill}] do
      test "#{how} while the check runs" do
        supervisor =
          start_supervised!(
            Supervisor.child_spec(Task.Supervisor, id: :checks, restart: :temporary)
          )

        blocker!(task_supervisor: supervisor, registration: :always)

        caller = Task.async(fn -> register("token") end)
        assert_receive {:started, check}, 10_000
        ref = Process.monitor(check)
        stop(unquote(action), supervisor)

        assert_receive {:DOWN, ^ref, :process, ^check, _reason}, 5_000

        assert {:ok, {:refuse, :unavailable}} =
                 Task.yield(caller, 5_000) || Task.shutdown(caller, :brutal_kill)

        assert_checked(:busy)
        assert_decided(:overloaded)
        refute Challenge.outage?()
      end
    end

    defp stop(:shutdown, _supervisor), do: stop_supervised!(:checks)

    defp stop(:kill, supervisor) do
      ref = Process.monitor(supervisor)
      Process.exit(supervisor, :kill)
      assert_receive {:DOWN, ^ref, :process, ^supervisor, :killed}, 5_000
    end

    test "every way a task is stopped with its supervisor" do
      blocker!()

      for reason <- ~w(shutdown shutdown-tuple killed noproc) do
        assert {reason, verify("exit:" <> reason)} == {reason, @busy}
      end

      refute Challenge.outage?()
    end
  end

  describe "with no outage window open" do
    setup do
      poster!([])
      :ok
    end

    test "a sign-in is refused whatever its address has failed, and nothing is charged" do
      for {reason, config} <- overloads(),
          failures <- [
            0,
            Challenge.threshold(:ip_closed_after) - 1,
            Challenge.threshold(:ip_closed_after)
          ] do
        configure(Keyword.merge(enough(), config))
        address = email()
        ip = failed_ip(failures)

        assert sign_in("documented", address: address, ip: ip) == {:refuse, :unavailable}
        assert_checked(reason)
        assert_decided(:overloaded)

        assert AccountThrottle.sign_in_attempts(address) == 0

        assert ThrottleStore.peek(
                 "challenge:signin_ip",
                 Gate.address_key(ip),
                 Challenge.threshold(:ip_window)
               ) == failures

        refute Challenge.outage?()
      end
    end

    test "an attempt after the overload is checked as usual, with nothing to clear" do
      for {_reason, config} <- overloads() do
        enable!([deadline: @long, registration: :always] ++ config)
        if config[:pool_slots], do: poster!([registration: :always] ++ config)

        assert sign_in("documented") == {:refuse, :unavailable}
        assert register("documented") == {:refuse, :unavailable}
        refute Challenge.outage?()
        assert sign_in(nil) == {:refuse, :required}

        configure([provider: "fake", providers: [KilnCMS.ChallengeFake]] ++ enough())

        assert sign_in("pass") == :ok
        assert register("pass") == :ok
        assert sign_in("fail") == {:refuse, :failed}
      end
    end

    test "a window that opens during the check does not admit it" do
      test = self()

      # A real failure, seen by another attempt while this one's check waits.
      opens = fn ->
        send(test, :waiting)
        open_window()
        []
      end

      for attempt <- [&sign_in/1, &register/1] do
        poster!(registration: :always, pool_slots: opens)

        assert attempt.("documented") == {:refuse, :unavailable}
        assert_received :waiting
        assert_decided(:overloaded)
        assert Challenge.outage?()
      end
    end

    # The window as a provider failure opens it, without another check.
    defp open_window do
      until = System.monotonic_time(:millisecond) + 60_000
      :persistent_term.put({Challenge, :outage_until}, until)
    end
  end

  describe "with an outage window already open" do
    # A real failure opens it. The window is then configured longer, so that
    # a second failure would move its end.
    setup do
      enable!(deadline: @long, registration: :always)
      assert verify("down") == {:error, {:unavailable, :transport}}
      assert Challenge.outage?()
      configure(outage_window: :timer.hours(1))
      flush()
      :ok
    end

    defp window_end, do: :persistent_term.get({Challenge, :outage_until})

    defp overload!(config) do
      poster = [
        provider: "poster",
        providers: [Poster],
        req_options: PinnedFetch.req_options()
      ]

      configure(poster ++ Keyword.merge(enough(), config))
    end

    test "an attempt whose check cannot run is decided like one with no token" do
      closed_after = Challenge.threshold(:ip_closed_after)

      for {reason, config} <- overloads() do
        overload!(config)
        opened_until = window_end()

        for {failures, verdict, decision} <- [
              {closed_after - 1, :ok, :fail_open},
              {closed_after, {:refuse, :unavailable}, :fail_closed}
            ] do
          assert sign_in(nil, ip: failed_ip(failures)) == verdict
          assert_checked(:missing)
          assert_decided(decision)

          assert sign_in("documented", ip: failed_ip(failures)) == verdict
          assert_checked(reason)
          assert_decided(decision)
        end

        assert register(nil) == :ok
        assert_checked(:missing)
        assert_decided(:fail_open)

        assert register("documented") == :ok
        assert_checked(reason)
        assert_decided(:fail_open)

        refute_received {:event, @decision_event, _metadata}
        refute_received {:pinned_request, _slot}
        assert window_end() == opened_until
      end
    end

    test "the end of the window does not move, and a real failure would move it" do
      opened_until = window_end()

      for {_reason, config} <- overloads() do
        overload!(config)
        assert {:error, {:overloaded, _reason}} = verify("documented")
        assert {:error, {:overloaded, _reason}} = verify("documented", :register)
        assert window_end() == opened_until
      end

      configure([provider: "fake", providers: [KilnCMS.ChallengeFake]] ++ enough())

      assert verify("down") == {:error, {:unavailable, :transport}}
      assert window_end() > opened_until
    end

    test "a form submission is still held, and a refusal is still a refusal" do
      for {reason, config} <- overloads() do
        overload!(config)
        assert Gate.form(%{challenge: :always}, "documented") == {:accept, :unavailable}
        assert_checked(reason)
      end

      overload!(pool_slots: fn -> [] end)
      assert sign_in("refuses") == {:refuse, :failed}
    end
  end

  describe "the log" do
    test "names the reason and what was short, at most once a minute, and nothing else" do
      for {reason, config} <- overloads() do
        poster!(config)

        log =
          within_a_minute(fn ->
            ThrottleStore.Local.set(:challenge_overloaded_logged, :timer.minutes(1), 0)
            assert sign_in("documented") == {:refuse, :unavailable}
            assert sign_in("documented") == {:refuse, :unavailable}
          end)

        assert [_before, _after] = String.split(log, "could not run on this node")
        assert log =~ "(#{reason})"

        assert log =~
                 if(reason == :busy, do: "KilnCMS.TaskSupervisor", else: "outbound request slot")

        refute log =~ "documented"
        refute log =~ "test-secret"
        refute log =~ "poster.example.com"
      end
    end

    # The limit is per clock minute, so a run that crosses into the next one
    # may log twice: it is run again.
    defp within_a_minute(fun, tries \\ 5) do
      minute = fn -> div(System.system_time(:millisecond), :timer.minutes(1)) end
      before = minute.()
      log = capture_log(fun)

      if minute.() == before or tries == 1, do: log, else: within_a_minute(fun, tries - 1)
    end
  end
end
