defmodule KilnCMS.Challenge.DeadlineTest do
  @moduledoc """
  A human-verification check stopped at its deadline before it looked up the
  provider's host. With a built-in provider, whose first act is a request, the
  provider was never asked, so it is reported as this node being busy
  (`{:error, {:overloaded, :busy}}`). A plugin's provider may be doing
  something else, so it still counts as a provider failure.

  The checks never run (`KilnCMS.Test.HeldTasks`), so nothing here depends on
  how fast the machine is. That a built-in provider's check starts with its
  lookup is tested on its own, with checks that do run.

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
  alias KilnCMS.Challenge.Providers.Turnstile
  alias KilnCMS.Challenge.Registry
  alias KilnCMS.Test.HeldTasks
  alias KilnCMS.Test.PinnedFetch
  alias KilnCMS.Webhooks.SafeUrl

  @verify_event [:kiln_cms, :challenge, :verify, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  @busy {:error, {:overloaded, :busy}}
  @timeout {:error, {:unavailable, :timeout}}

  @hosts ["challenges.cloudflare.com", "www.recaptcha.net"]

  defmodule Delegate do
    @moduledoc false
    # A plugin's provider that does exactly what a built-in one does.
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "delegate"

    @impl true
    def label, do: "Delegate"

    @impl true
    def widget, do: KilnCMS.ChallengeFake.widget()

    @impl true
    def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

    @impl true
    defdelegate verify(token, opts), to: Turnstile
  end

  @built_in ["turnstile", "recaptcha"]
  @plugins [{"fake", KilnCMS.ChallengeFake}, {"delegate", Delegate}]

  setup do
    pin_windows!([:account, :ip, :registration])
    attach([@verify_event, @decision_event])
    # For every test, so that none can send a request any other way.
    PinnedFetch.enable!(@hosts, fn _request -> Req.Response.new(status: 503, body: "") end)
  end

  defp attach(events) do
    test = self()
    id = "challenge-deadline-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test, {:event, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # A check by `provider` that never runs.
  defp held!(provider, modules \\ []) do
    enable!(
      provider: provider,
      providers: modules,
      deadline: 100,
      registration: :always,
      req_options: PinnedFetch.req_options(),
      task_supervisor: start_supervised!(HeldTasks, id: make_ref())
    )

    # Not a test of anything if nothing is asked for.
    assert Challenge.enabled?(Challenge.config())
  end

  defp context(ip),
    do: Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(:browser))

  defp attempt(action, token \\ "junk-token", failures \\ 0)

  # A sign-in that needs a challenge: the account axis is spent.
  defp attempt(:sign_in, token, failures) do
    address = "deadline-#{System.unique_integer([:positive])}@example.com"
    ip = client_ip()
    threshold = Challenge.threshold(:account)

    for _ <- 1..threshold, do: AccountThrottle.spend_free_attempt(address, threshold)
    for _ <- 1..failures//1, do: Gate.record_sign_in_failure(context(ip))

    Gate.sign_in(context(ip), address, token)
  end

  defp attempt(:register, token, _failures), do: Gate.registration(context(client_ip()), token)

  defp assert_decided(result, decision) do
    assert_received {:event, @verify_event, %{result: ^result}}
    assert_received {:event, @decision_event, %{decision: ^decision}}
  end

  defp refute_asked do
    refute_received {:lookup, _host}
    refute_received {:pinned_request, _slot}
    refute_received {:challenge_verify, _token, _opts}
  end

  # With ten of its sixty seconds left: a failure extends it.
  defp open_window do
    until = System.monotonic_time(:millisecond) + 10_000
    :persistent_term.put({Challenge, :outage_until}, until)
    until
  end

  defp window_end, do: :persistent_term.get({Challenge, :outage_until})

  test "these are the built-in providers" do
    for id <- @built_in do
      enable!(provider: id, providers: [])
      assert Challenge.config().provider in Registry.built_in()
    end

    assert length(Registry.built_in()) == length(@built_in)

    for {id, module} <- @plugins do
      enable!(provider: id, providers: [module])
      assert Challenge.config().provider == module
      refute module in Registry.built_in()
    end
  end

  for provider <- @built_in do
    describe "#{provider}, stopped before its first request" do
      setup do
        held!(unquote(provider))
        :ok
      end

      test "a sign-in is refused whatever its address has failed, and opens nothing" do
        closed_after = Challenge.threshold(:ip_closed_after)

        for failures <- [0, closed_after - 1, closed_after] do
          assert attempt(:sign_in, "junk-token", failures) == {:refuse, :unavailable}
          refute Challenge.outage?()
          assert_decided(:busy, :overloaded)
        end

        refute_asked()
      end

      test "a registration is refused, and opens nothing" do
        assert attempt(:register) == {:refuse, :unavailable}
        refute Challenge.outage?()
        assert_decided(:busy, :overloaded)
        refute_asked()
      end

      test "a form submission is held, and opens nothing" do
        assert Gate.form(%{challenge: :always}, "junk-token") == {:accept, :unavailable}
        refute Challenge.outage?()
        assert_decided(:busy, :unavailable)
        refute_asked()
      end

      test "with the window open: decided like no token, and never extends it" do
        closed_after = Challenge.threshold(:ip_closed_after)

        for {action, failures, verdict, decision} <- [
              {:sign_in, closed_after - 1, :ok, :fail_open},
              {:sign_in, closed_after, {:refuse, :unavailable}, :fail_closed},
              {:register, 0, :ok, :fail_open}
            ] do
          until = open_window()

          assert attempt(action, nil, failures) == verdict
          assert_decided(:missing, decision)

          assert attempt(action, "junk-token", failures) == verdict
          assert window_end() == until
          assert_decided(:busy, decision)
        end

        refute_asked()
      end
    end
  end

  for {provider, module} <- @plugins, action <- [:sign_in, :register] do
    test "known limit: a plugin's provider (#{provider}), a #{action}: the provider failed" do
      held!(unquote(provider), [unquote(module)])

      assert attempt(unquote(action)) == :ok
      assert Challenge.outage?()
      assert_decided(:timeout, :fail_open)
      refute_asked()
    end
  end

  test "the log says that the check may have been stopped before it asked" do
    held!("turnstile")
    ThrottleStore.Local.set(:challenge_overloaded_logged, :timer.minutes(1), 0)

    log = capture_log(fn -> assert attempt(:register) == {:refuse, :unavailable} end)

    assert log =~ "could not run on this node (busy)"
    assert log =~ "or the check was stopped before it could ask the provider"
    refute log =~ "junk-token"
    refute log =~ "test-secret"
  end

  describe "what a check comes to" do
    @none %{waiting: 0, acquired: 0, resolving: 0, resolved: 0, resolved_ms: 0, no_socket: 0}
    @limit 500

    defp outcome(ended, counts, posts_first?),
      do: Challenge.outcome(ended, Map.merge(@none, Map.new(counts)), @limit, posts_first?)

    test "out of time with no lookup started: busy only if its first act is a request" do
      assert outcome(nil, [], true) == @busy
      assert outcome(nil, [], false) == @timeout
      assert Challenge.outcome(nil, @none, @limit) == @timeout
    end

    test "out of time with a lookup started, it changes nothing" do
      for counts <- [
            [resolving: 1],
            [resolving: 1, resolved: 1],
            [resolving: 1, resolved: 1, resolved_ms: @limit + 1],
            [resolving: 1, resolved: 1, no_socket: 1],
            [resolving: 1, resolved: 1, waiting: 1],
            [resolving: 1, resolved: 1, waiting: 1, acquired: 1]
          ] do
        assert {counts, outcome(nil, counts, true)} == {counts, outcome(nil, counts, false)}
      end

      assert outcome(nil, [resolving: 1, resolved: 1], true) == @timeout
    end

    test "with an answer, or a crash, it changes nothing" do
      for ended <- [
            {:ok, :ok},
            {:ok, {:error, :invalid}},
            {:ok, {:error, {:unavailable, :timeout}}},
            {:exit, :other},
            {:exit, :shutdown}
          ] do
        assert {ended, outcome(ended, [], true)} == {ended, outcome(ended, [], false)}
      end

      assert outcome({:exit, :other}, [], true) == {:error, {:unavailable, :crashed}}
    end

    test "a wait for a slot is still the one reported" do
      assert outcome(nil, [waiting: 1], true) ==
               {:error, {:overloaded, :too_many_outbound_requests}}
    end
  end

  # What the result above rests on. Besides its first report, the calls traced
  # are the ways a check could wait for, or start, anything: another process, a
  # timer, a file, a lookup, its certificates, a connection.
  describe "a check by a built-in provider" do
    @report {Challenge, :count_event, 2}
    @waits [
      {:gen, :call, :_},
      {:gen_server, :call, :_},
      {:erlang, :spawn_monitor, :_},
      {Process, :sleep, 1},
      {:timer, :sleep, 1},
      {:file, :_, :_},
      {Task, :_, :_},
      {SafeUrl, :resolve_pinned, 1},
      {:inet, :_, :_},
      {:public_key, :cacerts_get, 0},
      {Finch, :_, :_},
      {Req, :request, 1},
      {:gen_tcp, :_, :_}
    ]

    # The first of those calls that a task of `checks` makes.
    defp first_call(checks, fun) do
      tracer = start_supervised!({Task, fn -> collect([]) end}, id: make_ref())
      session = :trace.session_create(:challenge_deadline, tracer, [])

      try do
        for {module, _name, _arity} = function <- [@report | @waits] do
          # A trace pattern matches only loaded code: load it, and check it matched.
          Code.ensure_loaded!(module)
          flags = if function == @report, do: [:local], else: []
          assert :trace.function(session, function, true, flags) > 0
        end

        assert :trace.process(session, checks, true, [:call, :set_on_spawn]) == 1
        fun.()

        delivered = :trace.delivered(session, :all)
        assert_receive {:trace_delivered, :all, ^delivered}, 5_000
        send(tracer, {:calls, self()})
        assert_receive {:calls, calls}, 5_000
        calls |> Enum.reject(&match?({^checks, _call}, &1)) |> List.first()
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

    for provider <- @built_in,
        {what, safe_url} <- [
          {"lookups on", []},
          {"lookups off", [resolve_dns: false]},
          {"a lookup that fails", [resolver: quote(do: fn _host -> {:error, :nxdomain} end)]}
        ],
        action <- [:sign_in, :register, :form] do
      test "#{provider}, #{action}, #{what}: first reports that its lookup starts" do
        config = Application.get_env(:kiln_cms, SafeUrl)
        Application.put_env(:kiln_cms, SafeUrl, Keyword.merge(config, unquote(safe_url)))
        checks = start_supervised!(Task.Supervisor)
        slot = PinnedFetch.slot()

        enable!(
          provider: unquote(provider),
          providers: [],
          deadline: 15_000,
          send_remote_ip: true,
          req_options: PinnedFetch.req_options(),
          pool_slots: fn -> [slot] end,
          task_supervisor: checks
        )

        call =
          first_call(checks, fn ->
            Challenge.verify(Challenge.config(), "token", unquote(action), remote_ip: "192.0.2.1")
          end)

        assert {_check, {Challenge, :count_event, [:resolving, _add]}} = call
      end
    end
  end
end
