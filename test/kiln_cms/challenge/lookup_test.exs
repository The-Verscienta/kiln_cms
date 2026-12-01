defmodule KilnCMS.Challenge.LookupTest do
  @moduledoc """
  A human-verification check that had no address to send its request to, or
  whose slow lookups left the provider too little time, is reported as that
  (`{:error, {:overloaded, :lookup_unavailable}}`), separately from a provider
  failure, and `KilnCMS.Challenge.Gate` decides it separately.

  Every lookup is answered by the test, and there is no connection
  (`KilnCMS.Test.PinnedFetch`). As in `KilnCMS.Challenge.LocalOverloadTest`,
  the outbound slots are the test's own.

  Limits and counts are tested as numbers. Some of the checks that run have a
  short deadline, or need a lookup to be quick or to start within a short
  limit, which a loaded machine may not manage. Those go by what the test was
  sent on the way (a lookup, a request, and when), and run again if they never
  got there (`PinnedFetch.reach!/3`), whatever they came to.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` and `PinnedFetch` write
  node-wide config, and the outage window is node-wide too.
  """
  use KilnCMS.DataCase, async: false

  @moduletag timeout: 120_000
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures
  import KilnCMS.RateLimitHelpers, only: [client_ip: 0]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Test.PinnedFetch

  @verify_event [:kiln_cms, :challenge, :verify, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  @lookup {:error, {:overloaded, :lookup_unavailable}}
  @pool_full {:error, {:overloaded, :too_many_outbound_requests}}
  @busy {:error, {:overloaded, :busy}}
  @no_socket {:error, {:overloaded, :no_socket}}

  # Where the built-in provider and this file's own send their requests.
  @hosts ["challenges.cloudflare.com", "lookup.example.com"]

  # Long enough for a check to finish by itself on a loaded machine.
  @long 15_000

  # Over the half second after which lookups that work are slow.
  @slow 700

  defmodule Looker do
    @moduledoc false
    # A provider whose token names what it does with its requests.
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "looker"

    @impl true
    def label, do: "Looker"

    @impl true
    def widget, do: KilnCMS.ChallengeFake.widget()

    @impl true
    def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

    @impl true
    def verify(token, opts) do
      act(token, fn -> Keyword.fetch!(opts, :post).("https://lookup.example.com/verify", []) end)
    end

    # What the SDK's own example does with each answer.
    defp act("documented", post) do
      case post.() do
        {:ok, %{status: 200}} -> {:error, :invalid}
        {:ok, %{status: _status}} -> {:error, {:unavailable, :http_status}}
        {:error, :timeout} -> {:error, {:unavailable, :timeout}}
        {:error, _transport} -> {:error, {:unavailable, :transport}}
      end
    end

    defp act("no-clause", post) do
      case post.() do
        {:ok, _response} -> {:error, :invalid}
      end
    end

    defp act("refuses", post) do
      {:error, _error} = post.()
      {:error, :invalid}
    end

    defp act("retries", post) do
      {:error, _error} = post.()

      case post.() do
        {:ok, %{status: 200}} -> {:ok, %{hostname: "localhost", action: "sign_in"}}
        {:ok, %{status: 400}} -> {:error, :invalid}
        {:ok, %{status: _status}} -> {:error, {:unavailable, :http_status}}
      end
    end

    # Its own short timer on the request, two ways: giving up on it, and
    # exiting with it. Started once the resolver (`tell_check/1`), or the
    # request, says it got that far.
    defp act("gives-up", post) do
      task = Task.async(post)
      reached()
      Task.yield(task, 1) || Task.shutdown(task, :brutal_kill)
      {:error, {:unavailable, :timeout}}
    end

    defp act("awaits", post) do
      task = Task.async(post)
      reached()
      Task.await(task, 1)
    end

    # Makes no request.
    defp act("waits", _post) do
      receive do
        :release -> {:error, :invalid}
      after
        10_000 -> {:error, :invalid}
      end
    end

    defp act("exits", _post), do: exit(:other)

    defp act("claims", _post), do: {:error, {:overloaded, :lookup_unavailable}}
    defp act("claims-refusal", _post), do: {:error, :lookup_unavailable}
    defp act("claims-outage", _post), do: {:error, {:unavailable, :lookup_unavailable}}

    defp reached do
      receive do
        :reached -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  setup do
    pin_windows!([:account, :ip, :registration])
    attach([@verify_event, @decision_event])
    # For every test, so that none can send a request any other way.
    stub!(&PinnedFetch.found/1)
    turnstile!()
  end

  defp attach(events) do
    test = self()
    id = "challenge-lookup-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test, {:event, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # How a lookup is answered, and then the request (a refused token, unless
  # `answer:` says otherwise).
  defp stub!(resolve, opts \\ []) do
    {answer, opts} = Keyword.pop(opts, :answer, &refused/1)
    PinnedFetch.enable!(@hosts, answer, [resolve: resolve] ++ opts)
  end

  defp refused(_request),
    do: json(200, %{"success" => false, "error-codes" => ["invalid-input-response"]})

  defp passed(_request),
    do: json(200, %{"success" => true, "hostname" => "localhost", "action" => "sign_in"})

  defp down(_request), do: json(503, %{})

  defp json(status, body), do: Req.Response.new(status: status, body: Jason.encode!(body))

  # Until it is stopped.
  defp stalled(_request) do
    Process.sleep(10_000)
    Req.Response.new(status: 503)
  end

  defp stalled_lookup(host) do
    Process.sleep(10_000)
    PinnedFetch.found(host)
  end

  defp slow_lookup(host) do
    Process.sleep(@slow)
    PinnedFetch.found(host)
  end

  defp turnstile!(opts \\ []), do: enable(opts, provider: "turnstile", providers: [])
  defp looker!(opts \\ []), do: enable(opts, provider: "looker", providers: [Looker])

  defp enable(opts, provider) do
    slots = [PinnedFetch.slot(), PinnedFetch.slot()]

    [
      deadline: @long,
      registration: :always,
      req_options: PinnedFetch.req_options(),
      pool_slots: fn -> slots end
    ]
    |> Keyword.merge(provider)
    |> Keyword.merge(opts)
    |> enable!()

    # Not a test of anything if nothing is asked for.
    assert Challenge.enabled?(Challenge.config())
    :ok
  end

  # Adds to the configuration, without resetting the window.
  defp configure(opts) do
    config = Application.get_env(:kiln_cms, Challenge)
    Application.put_env(:kiln_cms, Challenge, Keyword.merge(config, opts))
  end

  defp context(ip),
    do: Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(:browser))

  defp attempt(action, token \\ "junk-token", failures \\ 0)

  # A sign-in that needs a challenge: the account axis is spent.
  defp attempt(:sign_in, token, failures) do
    address = "lookup-#{System.unique_integer([:positive])}@example.com"
    ip = client_ip()
    threshold = Challenge.threshold(:account)

    for _ <- 1..threshold, do: AccountThrottle.spend_free_attempt(address, threshold)
    for _ <- 1..failures//1, do: Gate.record_sign_in_failure(context(ip))

    Gate.sign_in(context(ip), address, token)
  end

  defp attempt(:register, token, _failures), do: Gate.registration(context(client_ip()), token)

  defp verify(token) do
    Challenge.verify(Challenge.config(), token, :sign_in, hostname?: &(&1 == "localhost"))
  end

  defp assert_decided(result, decision) do
    assert_received {:event, @verify_event, %{result: ^result}}
    assert_received {:event, @decision_event, %{decision: ^decision}}
  end

  # Each attempt has an address and a client address of its own, so there is
  # no count of them to put back.
  defp reset do
    Challenge.clear_outage()
    flush()
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # The window, with ten of its sixty seconds left: a failure extends it.
  defp open_window do
    until = System.monotonic_time(:millisecond) + 10_000
    :persistent_term.put({Challenge, :outage_until}, until)
    until
  end

  defp window_end, do: :persistent_term.get({Challenge, :outage_until})

  # Each way a check can end up with no address: how the lookup goes, and what
  # else is needed for it.
  @no_address [
    "no such name": {:error, :nxdomain},
    "a server failure": {:error, :servfail},
    "a reported timeout": {:error, :timeout},
    "no address": [],
    "a refused address": [{10, 0, 0, 1}],
    "a refused address among others": [{93, 184, 216, 34}, {10, 0, 0, 1}],
    "an unfinished lookup at its limit": [dns_timeout_ms: 100],
    "an unfinished lookup at the deadline": [deadline: 1_000]
  ]

  defp no_address!([{:dns_timeout_ms, _limit}] = opts), do: stub!(&stalled_lookup/1, opts)

  defp no_address!([{:deadline, _deadline}] = opts) do
    stub!(&stalled_lookup/1)
    configure(opts)
  end

  defp no_address!(addresses) when is_list(addresses),
    do: stub!(&PinnedFetch.found(&1, addresses))

  defp no_address!(error), do: stub!(fn _host -> error end)

  # Runs `check` and asserts that it looked the host up, came to `expected`,
  # sent nothing, and opened no window (or, with `:open`, that there is one:
  # `check` opened it). With a short limit, its lookup may never have started.
  # All but the first is then as true, so it is asserted on every try.
  defp assert_looked_up(how, expected, window \\ :closed, check) do
    PinnedFetch.reach!("a lookup that started", &reset/0, fn ->
      assert check.() == expected
      assert Challenge.outage?() == (window == :open)
      refute_received {:pinned_request, _slot}

      started? = PinnedFetch.sent?(&(&1 == {:lookup, "challenges.cloudflare.com"}))

      cond do
        started? -> {:reached, :ok}
        match?([{limit, _}] when limit in [:deadline, :dns_timeout_ms], how) -> :not_reached
        true -> flunk("the host was never looked up")
      end
    end)

    assert_received {:lookup, "challenges.cloudflare.com"}
  end

  for {what, how} <- @no_address do
    @how how

    describe "#{what}, with no outage window open" do
      setup do
        no_address!(unquote(Macro.escape(how)))
      end

      test "refuses a sign-in whatever its address has failed, and opens nothing" do
        closed_after = Challenge.threshold(:ip_closed_after)

        for failures <- [0, closed_after - 1, closed_after] do
          assert_looked_up(@how, {:refuse, :unavailable}, fn ->
            attempt(:sign_in, "junk-token", failures)
          end)

          assert_decided(:lookup_unavailable, :overloaded)
          refute Challenge.outage?()
        end
      end

      test "refuses a registration, and opens nothing" do
        assert_looked_up(@how, {:refuse, :unavailable}, fn -> attempt(:register) end)
        assert_decided(:lookup_unavailable, :overloaded)
        refute Challenge.outage?()
      end

      test "holds a form submission" do
        assert_looked_up(@how, {:accept, :unavailable}, fn ->
          Gate.form(%{challenge: :always}, "junk-token")
        end)

        assert_decided(:lookup_unavailable, :unavailable)
        refute Challenge.outage?()
      end
    end

    test "#{what}, with the window open: decided like no token, and never extends it" do
      no_address!(unquote(Macro.escape(how)))
      closed_after = Challenge.threshold(:ip_closed_after)

      for {action, failures, verdict, decision} <- [
            {:sign_in, closed_after - 1, :ok, :fail_open},
            {:sign_in, closed_after, {:refuse, :unavailable}, :fail_closed},
            {:register, 0, :ok, :fail_open}
          ] do
        # With whether the end of the window stayed where it was.
        assert_looked_up(@how, {verdict, true}, :open, fn ->
          until = open_window()

          assert attempt(action, nil, failures) == verdict
          assert_decided(:missing, decision)

          {attempt(action, "junk-token", failures), window_end() == until}
        end)

        assert_decided(:lookup_unavailable, decision)
      end

      assert_looked_up(@how, {{:accept, :unavailable}, true}, :open, fn ->
        until = open_window()
        {Gate.form(%{challenge: :always}, "junk-token"), window_end() == until}
      end)

      assert_decided(:lookup_unavailable, :unavailable)
    end
  end

  describe "how a lookup's process ends" do
    for {how, expected} <- [
          raise: @lookup,
          other: @lookup,
          normal: @lookup,
          shutdown: @busy,
          killed: @busy,
          noproc: @busy
        ] do
      test "#{how}: refused, as #{inspect(elem(elem(expected, 1), 1))}" do
        stub!(fn _host ->
          if unquote(how) == :raise, do: raise("the resolver failed"), else: exit(unquote(how))
        end)

        {:error, {:overloaded, reason}} = unquote(Macro.escape(expected))

        for action <- [:sign_in, :register] do
          assert attempt(action) == {:refuse, :unavailable}
          assert_received {:lookup, "challenges.cloudflare.com"}
          assert_decided(reason, :overloaded)
        end

        refute_received {:pinned_request, _slot}
        refute Challenge.outage?()
      end
    end
  end

  describe "a slow lookup that works" do
    for action <- [:sign_in, :register] do
      test "and then the deadline: a #{action} is refused, and opens nothing" do
        stub!(&slow_lookup/1, answer: &stalled/1)
        configure(deadline: 3_000)

        PinnedFetch.reach!("a request, after the lookup", &reset/0, fn ->
          # However far it got, and if its lookup never started.
          assert attempt(unquote(action)) == {:refuse, :unavailable}
          refute Challenge.outage?()

          if PinnedFetch.sent?(&match?({:pinned_request, _slot}, &1)),
            do: {:reached, :ok},
            else: :not_reached
        end)

        assert_decided(:lookup_unavailable, :overloaded)
        refute Challenge.outage?()
      end
    end

    test "and then a crash" do
      stub!(&slow_lookup/1, answer: fn _request -> raise "crashed" end)

      assert verify("junk-token") == @lookup
      assert_received {:pinned_request, _slot}
      refute Challenge.outage?()
    end

    test "and then an answer: it stands, and a pass has its claims checked" do
      stub!(&slow_lookup/1)
      assert attempt(:sign_in) == {:refuse, :failed}
      assert_decided(:invalid, :failed)

      stub!(&slow_lookup/1, answer: &passed/1)
      assert verify("token") == :ok

      assert Challenge.verify(Challenge.config(), "token", :register) ==
               {:error, :action_mismatch}

      refute Challenge.outage?()
    end

    test "and then an error answer, or the request timing out: the provider failed" do
      for {answer, reason} <- [
            {&down/1, :http_status},
            {fn _request -> %Req.TransportError{reason: :timeout} end, :timeout},
            {fn _request -> %Req.TransportError{reason: :econnrefused} end, :transport}
          ],
          action <- [:sign_in, :register] do
        Challenge.clear_outage()
        stub!(&slow_lookup/1, answer: answer)

        assert attempt(action) == :ok
        assert_decided(reason, :fail_open)
        assert Challenge.outage?()
      end
    end
  end

  describe "a lookup that works at once" do
    test "and the provider refusing the token: refused, and opens nothing" do
      for action <- [:sign_in, :register] do
        assert attempt(action) == {:refuse, :failed}
        assert_received {:lookup, "challenges.cloudflare.com"}
        assert_received {:pinned_request, _slot}
        assert_decided(:invalid, :failed)
        refute Challenge.outage?()
      end
    end

    test "and then the deadline, an error answer or a crash: the provider failed" do
      for {answer, opts, reason} <- [
            {&stalled/1, [deadline: 2_000], :timeout},
            {&down/1, [], :http_status},
            {fn _request -> raise "crashed" end, [], :crashed}
          ] do
        turnstile!(opts)
        stub!(&PinnedFetch.found/1, answer: answer)
        limit = Challenge.slot_wait(Keyword.get(opts, :deadline, @long))

        # A lookup slowed by the machine would count against these.
        result =
          PinnedFetch.reach!("a request, after a quick lookup", &reset/0, fn ->
            started = System.monotonic_time(:millisecond)
            result = attempt(:sign_in)

            if PinnedFetch.requested_within?(started, limit),
              do: {:reached, result},
              else: :not_reached
          end)

        assert result == :ok
        assert_received {:pinned_request, _slot}
        assert_decided(reason, :fail_open)
        assert Challenge.outage?()
      end
    end
  end

  test "a failed lookup, a real failure, and a failed lookup again" do
    fails = fn _host -> {:error, :nxdomain} end

    stub!(fails)
    assert attempt(:sign_in) == {:refuse, :unavailable}
    refute Challenge.outage?()

    stub!(&PinnedFetch.found/1, answer: &down/1)
    assert attempt(:sign_in) == :ok
    assert Challenge.outage?()

    # Configured longer, so that a second failure would move its end.
    configure(outage_window: :timer.hours(1))
    until = window_end()

    stub!(fails)
    flush()
    assert attempt(:sign_in) == :ok
    assert_decided(:lookup_unavailable, :fail_open)

    assert attempt(:sign_in, "junk-token", Challenge.threshold(:ip_closed_after)) ==
             {:refuse, :unavailable}

    assert attempt(:register) == :ok
    assert window_end() == until
  end

  test "nothing needs clearing once lookups work again" do
    stub!(fn _host -> {:error, :nxdomain} end)
    assert attempt(:register) == {:refuse, :unavailable}

    stub!(&PinnedFetch.found/1, answer: &passed/1)
    assert verify("token") == :ok
  end

  describe "a provider that makes its own requests" do
    setup do
      looker!()
    end

    for {what, token} <- [
          {"maps the error as documented", "documented"},
          {"has no clause for the error", "no-clause"}
        ] do
      test "and a failed lookup: it #{what}" do
        stub!(fn _host -> {:error, :nxdomain} end)

        assert attempt(:sign_in, unquote(token)) == {:refuse, :unavailable}
        assert_received {:lookup, "lookup.example.com"}
        assert_decided(:lookup_unavailable, :overloaded)
        refute Challenge.outage?()
      end
    end

    for {what, token} <- [
          {"gives up on it and answers :timeout", "gives-up"},
          {"exits with it", "awaits"}
        ] do
      test "and an unfinished lookup: it #{what}" do
        stub!(fn host ->
          tell_check()
          stalled_lookup(host)
        end)

        assert attempt(:sign_in, unquote(token)) == {:refuse, :unavailable}
        assert_received {:lookup, "lookup.example.com"}
        assert_decided(:lookup_unavailable, :overloaded)
        refute_received {:pinned_request, _slot}
        refute Challenge.outage?()
      end
    end

    # The check's own process is the first of the callers that isn't the
    # request's: request, check, test.
    defp tell_check do
      [_request, check | _callers] = Process.get(:"$callers")
      send(check, :reached)
    end

    test "and a failed lookup: a refusal stands" do
      stub!(fn _host -> {:error, :nxdomain} end)
      assert attempt(:sign_in, "refuses") == {:refuse, :failed}
      refute Challenge.outage?()
    end

    test "and a failed lookup, then one that works: an answer stands, a failure doesn't" do
      for {answer, result} <- [
            {&passed/1, :ok},
            {fn _request -> json(400, %{}) end, {:error, :invalid}},
            {&down/1, @lookup}
          ] do
        lookups = :counters.new(1, [:atomics])

        stub!(
          fn host ->
            :counters.add(lookups, 1, 1)

            if :counters.get(lookups, 1) == 1,
              do: {:error, :nxdomain},
              else: PinnedFetch.found(host)
          end,
          answer: answer
        )

        assert verify("retries") == result
        assert :counters.get(lookups, 1) == 2
        refute Challenge.outage?()
      end
    end

    test "cannot give this result" do
      assert verify("claims") == {:error, :invalid}
      assert verify("claims-refusal") == {:error, :invalid}
      refute Challenge.outage?()
      assert verify("claims-outage") == {:error, {:unavailable, :crashed}}
    end

    # As it is today, and not something this covers: nothing tells these apart
    # from the provider failing.
    test "known limit: its own timeout after a slow lookup is read as the provider's" do
      stub!(&slow_lookup/1,
        answer: fn request ->
          [check | _callers] = Process.get(:"$callers")
          send(check, :reached)
          stalled(request)
        end
      )

      assert verify("gives-up") == {:error, {:unavailable, :timeout}}
      assert_received {:pinned_request, _slot}
      assert Challenge.outage?()
    end

    test "known limit: a check stopped, or that exits, before any lookup is read as before" do
      assert verify("exits") == {:error, {:unavailable, :crashed}}
      configure(deadline: 200)
      assert verify("waits") == {:error, {:unavailable, :timeout}}
      refute_received {:lookup, _host}
    end
  end

  # Each of a check's counts is one number, and the check, or a process it
  # leaves behind, can be between any two changes when they are read.
  describe "a check's counts" do
    @unavailable {:ok, {:error, {:unavailable, :http_status}}}
    @limit 500

    # The changes `events` make, in order.
    defp changes(events) do
      Enum.flat_map(events, fn event ->
        Challenge.count_event(event, &send(self(), {:change, &1, &2}))
        collect_changes()
      end)
    end

    defp collect_changes do
      receive do
        {:change, count, amount} -> [{count, amount} | collect_changes()]
      after
        0 -> []
      end
    end

    # The counts as read when `applied` says how many of `changes` had been
    # made by each read.
    defp read(changes, applied) do
      reads = :counters.new(1, [:atomics])

      Challenge.read_counts(fn count ->
        made = Enum.at(applied, :counters.get(reads, 1))
        :counters.add(reads, 1, 1)

        changes
        |> Enum.take(made)
        |> Enum.filter(&(elem(&1, 0) == count))
        |> Enum.sum_by(&elem(&1, 1))
      end)
    end

    # The counts with `made` changes made and no more.
    defp read_after(changes, made), do: read(changes, List.duplicate(made, 6))

    # Every way the rest of `changes`, after the first `made`, can fall between
    # the six reads.
    defp reads_while(changes, made),
      do: for(applied <- schedules(made, length(changes), 6), do: read(changes, applied))

    defp schedules(_made, _all, 0), do: [[]]

    defp schedules(made, all, reads) do
      for next <- made..all, rest <- schedules(next, all, reads - 1), do: [next | rest]
    end

    test "are what the events say" do
      events = [:resolving, {:resolved, 300}, :waiting, :acquired, :resolving, {:resolved, 40}]
      changes = changes(events ++ [:no_socket, :no_socket, :resolving])

      assert read_after(changes, length(changes)) == %{
               waiting: 1,
               acquired: 1,
               resolving: 3,
               resolved: 2,
               resolved_ms: 340,
               no_socket: 2
             }
    end

    test "a slow lookup, stopped after each change it makes" do
      changes = changes([:resolving, {:resolved, @limit + 1}])
      assert length(changes) == 3

      for {made, completed, stopped} <- [
            {0, {:unavailable, :http_status}, {:unavailable, :timeout}},
            {1, elem(@lookup, 1), elem(@lookup, 1)},
            {2, elem(@lookup, 1), elem(@lookup, 1)},
            {3, {:unavailable, :http_status}, elem(@lookup, 1)}
          ] do
        counts = read_after(changes, made)
        assert Challenge.outcome(@unavailable, counts, @limit) == {:error, completed}
        assert Challenge.outcome(nil, counts, @limit) == {:error, stopped}
      end
    end

    test "a slow lookup is unfinished or slow, however its changes fall between the reads" do
      changes = changes([:resolving, {:resolved, @limit + 1}])

      for counts <- reads_while(changes, 1) do
        assert Challenge.outcome(nil, counts, @limit) == @lookup
        assert Challenge.outcome({:exit, :other}, counts, @limit) == @lookup
      end
    end

    test "another lookup starting and working between the reads hides no unfinished one" do
      changes = changes([:resolving, :resolving, {:resolved, 1}])

      for counts <- reads_while(changes, 1) do
        assert Challenge.outcome(@unavailable, counts, @limit) == @lookup
        assert Challenge.outcome(nil, counts, @limit) == @lookup
      end
    end

    test "another request waiting and getting a slot between the reads hides no waiting one" do
      changes = changes([:waiting, :waiting, :acquired])

      for counts <- reads_while(changes, 1) do
        assert Challenge.outcome(@unavailable, counts, @limit) == @pool_full
      end
    end

    test "a request with no slot or address, and by the last read no socket, is never neither" do
      for {events, before} <- [
            {[:waiting, :acquired, :no_socket], @pool_full},
            {[:resolving, {:resolved, 1}, :no_socket], @lookup}
          ] do
        changes = changes(events)
        all = length(changes)

        for applied <- schedules(1, all, 6), List.last(applied) == all do
          counts = read(changes, applied)
          assert Challenge.outcome(@unavailable, counts, @limit) in [before, @no_socket]
        end
      end
    end
  end

  describe "what a check comes to" do
    @none %{waiting: 0, acquired: 0, resolving: 0, resolved: 0, resolved_ms: 0, no_socket: 0}

    defp counts(counts), do: Map.merge(@none, Map.new(counts))

    defp outcome(ended, counts), do: Challenge.outcome(ended, counts(counts), @limit)

    test "lookups that worked are slow past the limit, in total, and only with no answer" do
      at = [resolving: 2, resolved: 2, resolved_ms: @limit]
      over = [resolving: 2, resolved: 2, resolved_ms: @limit + 1]

      assert outcome(nil, at) == {:error, {:unavailable, :timeout}}
      assert outcome({:exit, :other}, at) == {:error, {:unavailable, :crashed}}
      assert outcome(nil, over) == @lookup
      assert outcome({:exit, :other}, over) == @lookup

      for reason <- [:timeout, :transport, :http_status, :malformed_response, :crashed] do
        unavailable = {:error, {:unavailable, reason}}
        assert outcome({:ok, unavailable}, over) == unavailable
      end

      # A short deadline has a short limit: none at all, below 3 ms.
      assert Challenge.slot_wait(2) == 0

      assert Challenge.outcome(nil, counts(resolving: 1, resolved: 1, resolved_ms: 1), 0) ==
               @lookup
    end

    test "a pass or a refusal stands, whatever the counts" do
      for counts <- [
            [resolving: 1],
            [resolving: 1, resolved: 1, resolved_ms: 5_000],
            [resolving: 1, waiting: 1],
            [no_socket: 1]
          ] do
        assert outcome({:ok, :ok}, counts) == {:passed, %{}}
        assert outcome({:ok, {:ok, %{action: "a"}}}, counts) == {:passed, %{action: "a"}}
        assert outcome({:ok, {:error, :invalid}}, counts) == {:error, :invalid}
        assert outcome({:ok, {:error, :expired}}, counts) == {:error, :expired}
      end
    end

    test "a request with no socket: every other way a check can end" do
      at = [resolving: 1, resolved: 1, resolved_ms: @limit, no_socket: 1]

      assert outcome(nil, at) == @no_socket
      assert outcome({:exit, :other}, at) == @no_socket

      for reason <- [:timeout, :transport, :http_status, :malformed_response, :crashed] do
        assert outcome({:ok, {:error, {:unavailable, reason}}}, at) == @no_socket
      end

      # Only then: with none, each is what it was.
      assert outcome(nil, Keyword.delete(at, :no_socket)) == {:error, {:unavailable, :timeout}}
    end

    test "a wait for a slot comes first, then a stopped task, a lookup, and no socket" do
      failed = [no_socket: 1]

      assert outcome(@unavailable, [waiting: 1] ++ failed) == @pool_full
      assert outcome(@unavailable, [resolving: 1] ++ failed) == @lookup
      assert outcome(@unavailable, [waiting: 1, acquired: 1] ++ failed) == @no_socket

      for ended <- [nil, {:exit, :other}] do
        assert outcome(ended, [waiting: 1, acquired: 1] ++ failed) == @pool_full
        assert outcome(ended, [resolving: 1] ++ failed) == @lookup
        assert outcome(ended, [resolved_ms: @limit + 1] ++ failed) == @lookup
      end

      for reason <- [:shutdown, {:shutdown, :stopped}, :killed, :noproc] do
        assert outcome({:exit, reason}, failed) == @busy
      end
    end

    test "a wait for a slot comes first, then a stopped task, then a lookup" do
      unfinished = [resolving: 1]
      slow = [resolving: 1, resolved: 1, resolved_ms: @limit + 1]

      for lookup <- [unfinished, slow] do
        waited = [waiting: 1, acquired: 1] ++ lookup

        assert outcome(nil, waited) == @pool_full
        assert outcome({:exit, :other}, waited) == @pool_full
        assert outcome({:exit, :shutdown}, waited) == @pool_full

        for reason <- [:shutdown, {:shutdown, :stopped}, :killed, :noproc] do
          assert outcome({:exit, reason}, lookup) == @busy
        end
      end

      assert outcome(@unavailable, [waiting: 1] ++ unfinished) == @pool_full
      assert outcome(@unavailable, [waiting: 1, acquired: 1] ++ unfinished) == @lookup
    end
  end

  test "the log names the reason, and nothing of the attempt or the lookup" do
    stub!(fn _host -> {:error, :nxdomain} end)
    ThrottleStore.Local.set(:challenge_overloaded_logged, :timer.minutes(1), 0)

    log = capture_log(fn -> assert attempt(:sign_in) == {:refuse, :unavailable} end)

    assert log =~ "could not run on this node (lookup_unavailable): the lookup"
    assert log =~ "not counted as the provider failing"
    refute log =~ "nxdomain"
    refute log =~ "junk-token"
    refute log =~ "test-secret"
    refute log =~ "challenges.cloudflare.com"
  end
end
