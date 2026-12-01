defmodule KilnCMS.Challenge.NoSocketTest do
  @moduledoc """
  A human-verification check whose request failed because this node had
  nothing left to open a connection with is reported as that
  (`{:error, {:overloaded, :no_socket}}`), separately from a provider failure,
  and `KilnCMS.Challenge.Gate` decides it separately.

  Nothing is used up. The error is the one a request down the pinned path
  would end with, given by the test in place of a connection
  (`KilnCMS.Test.PinnedFetch`); `KilnCMS.SafeFetch.PinnedTCPTest` checks its
  shape with real connections. What each set of counts comes to is in
  `KilnCMS.Challenge.LookupTest`.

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
  alias KilnCMS.Test.PinnedFetch

  @verify_event [:kiln_cms, :challenge, :verify, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  @no_socket {:error, {:overloaded, :no_socket}}

  # What this node answers when it has nothing left, and what it doesn't.
  # `gen_tcp`'s `socket` backend can give each one as `{:shutdown, reason}`.
  @local [:emfile, :enfile, :system_limit, :enobufs, :enomem, :eaddrnotavail]
  @local_shutdown Enum.map(@local, &{:shutdown, &1})
  @not_local [
    :econnrefused,
    :closed,
    :econnreset,
    :timeout,
    :etimedout,
    :enetunreach,
    :ehostunreach,
    :eacces,
    :eperm,
    {:shutdown, :econnrefused},
    {:shutdown, :closed},
    {:shutdown, {:shutdown, :emfile}},
    {:tls_alert, {:handshake_failure, ~c"emfile"}}
  ]

  # Where the built-in provider and this file's own send their requests.
  @hosts ["challenges.cloudflare.com", "sender.example.com"]

  # Long enough for a check to finish by itself on a loaded machine.
  @long 15_000

  defmodule Sender do
    @moduledoc false
    # A provider whose token names what it does with its requests. It reports
    # each answer it gets.
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "sender"

    @impl true
    def label, do: "Sender"

    @impl true
    def widget, do: KilnCMS.ChallengeFake.widget()

    @impl true
    def csp_sources, do: KilnCMS.ChallengeFake.csp_sources()

    @impl true
    def verify(token, opts) do
      act(token, fn ->
        answer = Keyword.fetch!(opts, :post).("https://sender.example.com/verify", [])
        send(Application.fetch_env!(:kiln_cms, __MODULE__)[:test], {:post, answer})
        answer
      end)
    end

    # What the SDK's own example does with each answer.
    defp act("documented", post), do: documented(post.())

    defp act("http_status", post), do: unavailable(post, :http_status)
    defp act("timeout", post), do: unavailable(post, :timeout)
    defp act("malformed", post), do: unavailable(post, :malformed_response)
    defp act("not_configured", post), do: unavailable(post, :not_configured)
    defp act("unknown", post), do: unavailable(post, :anything)

    defp act("no-clause", post) do
      case post.() do
        {:ok, _response} -> {:error, :invalid}
      end
    end

    defp act("exits", post) do
      post.()
      exit(:other)
    end

    defp act("waits", post) do
      post.()

      receive do
        :release -> {:error, :invalid}
      after
        10_000 -> {:error, :invalid}
      end
    end

    defp act("refuses", post) do
      post.()
      {:error, :invalid}
    end

    defp act("retries", post) do
      post.()
      documented(post.())
    end

    # Answers of its own, with no request.
    defp act("claims", _post), do: {:error, {:overloaded, :no_socket}}
    defp act("claims-refusal", _post), do: {:error, :no_socket}
    defp act("claims-outage", _post), do: {:error, {:unavailable, :no_socket}}
    defp act("claims-reason", _post), do: {:error, {:unavailable, :emfile}}
    defp act("claims-error", _post), do: %Req.TransportError{reason: :emfile}
    defp act("raises", _post), do: raise(%Req.TransportError{reason: :emfile})
    defp act("exits-error", _post), do: exit(%Req.TransportError{reason: :emfile})

    defp unavailable(post, reason) do
      post.()
      {:error, {:unavailable, reason}}
    end

    defp documented(answer) do
      case answer do
        {:ok, %{status: 200}} -> {:ok, %{hostname: "localhost", action: "sign_in"}}
        {:ok, %{status: 400}} -> {:error, :invalid}
        {:ok, %{status: _status}} -> {:error, {:unavailable, :http_status}}
        {:error, :timeout} -> {:error, {:unavailable, :timeout}}
        {:error, _transport} -> {:error, {:unavailable, :transport}}
      end
    end
  end

  setup do
    pin_windows!([:account, :ip, :registration])
    attach([@verify_event, @decision_event])
    Application.put_env(:kiln_cms, Sender, test: self())
    on_exit(fn -> Application.delete_env(:kiln_cms, Sender) end)
    # For every test, so that none can send a request any other way.
    failing(:emfile)
    turnstile!()
  end

  defp attach(events) do
    test = self()
    id = "no-socket-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test, {:event, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # How every request ends.
  defp failing(reason), do: answering(fn -> %Req.TransportError{reason: reason} end)

  defp answering(answer), do: PinnedFetch.enable!(@hosts, fn _request -> answer.() end)

  # The first request fails, and any later one is answered.
  defp failing_then(reason, answer) do
    requests = :counters.new(1, [:atomics])

    answering(fn ->
      :counters.add(requests, 1, 1)

      if :counters.get(requests, 1) == 1,
        do: %Req.TransportError{reason: reason},
        else: answer.()
    end)
  end

  defp status(status), do: fn -> Req.Response.new(status: status, body: "") end

  defp turnstile!(opts \\ []), do: enable(opts, provider: "turnstile", providers: [])
  defp sender!(opts \\ []), do: enable(opts, provider: "sender", providers: [Sender])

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
    address = "no-socket-#{System.unique_integer([:positive])}@example.com"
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

  for reason <- @local ++ @local_shutdown do
    describe "a request that fails with #{inspect(reason)}" do
      setup do
        failing(unquote(reason))
      end

      test "with no window open: a sign-in is refused whatever its address has failed" do
        closed_after = Challenge.threshold(:ip_closed_after)

        for failures <- [0, closed_after - 1, closed_after] do
          assert attempt(:sign_in, "junk-token", failures) == {:refuse, :unavailable}
          refute Challenge.outage?()
          assert_received {:pinned_request, _slot}
          assert_decided(:no_socket, :overloaded)
        end
      end

      test "with no window open: a registration is refused" do
        assert attempt(:register) == {:refuse, :unavailable}
        refute Challenge.outage?()
        assert_received {:pinned_request, _slot}
        assert_decided(:no_socket, :overloaded)
      end

      test "with no window open: a form submission is held" do
        assert Gate.form(%{challenge: :always}, "junk-token") == {:accept, :unavailable}
        refute Challenge.outage?()
        assert_received {:pinned_request, _slot}
        assert_decided(:no_socket, :unavailable)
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
          assert_received {:pinned_request, _slot}
          assert_decided(:no_socket, decision)
        end

        until = open_window()
        assert Gate.form(%{challenge: :always}, "junk-token") == {:accept, :unavailable}
        assert window_end() == until
        assert_decided(:no_socket, :unavailable)
      end
    end
  end

  describe "a check stopped at its deadline while its connection pool stops" do
    for action <- [:sign_in, :register] do
      test "a #{action} is refused, and opens nothing" do
        deadline = 2_000
        turnstile!(deadline: deadline)

        # A suspended supervisor doesn't stop. It is resumed when the process
        # that suspended it, which is the check, is stopped.
        PinnedFetch.enable!(@hosts, fn request ->
          pool = Process.whereis(Module.concat(request.options[:finch][:name], "Supervisor"))
          true = :erlang.suspend_process(pool)
          %Req.TransportError{reason: :emfile}
        end)

        result =
          PinnedFetch.reach!("the error, after a quick lookup", &reset/0, fn ->
            started = System.monotonic_time(:millisecond)
            result = attempt(unquote(action))
            took = System.monotonic_time(:millisecond) - started
            reached? = PinnedFetch.requested_within?(started, Challenge.slot_wait(deadline))

            # And if its lookup never started. In between, it can be stopped
            # after a quick lookup and before it has the error, which still
            # counts as the provider's timeout.
            if reached? or not PinnedFetch.sent?(&match?({:lookup, _host}, &1)) do
              assert result == {:refuse, :unavailable}
              refute Challenge.outage?()
            end

            if reached?, do: {:reached, {result, took}}, else: :not_reached
          end)

        # It was stopped, and didn't answer.
        assert {{:refuse, :unavailable}, took} = result
        assert took >= deadline
        refute Challenge.outage?()
        assert_decided(:no_socket, :overloaded)
      end
    end
  end

  describe "a request that fails any other way is still the provider failing" do
    for reason <- @not_local do
      test "with #{inspect(reason)}" do
        failing(unquote(Macro.escape(reason)))
        assert_provider_failed()
      end
    end

    # The same reason anywhere but in the error of a connection.
    for {what, error} <- [
          {"an HTTP error", quote(do: %Req.HTTPError{protocol: :http1, reason: :emfile})},
          {"another exception", quote(do: %RuntimeError{message: "emfile"})},
          {"a reason that is text", quote(do: %Req.TransportError{reason: "emfile"})},
          {"a reason within another", quote(do: %Req.TransportError{reason: {:error, :emfile}})}
        ] do
      test "with #{what}" do
        answering(fn -> unquote(error) end)
        assert_provider_failed()
      end
    end

    test "and extends a window that is open" do
      failing(:econnrefused)
      until = open_window()
      assert attempt(:sign_in) == :ok
      assert window_end() > until
    end

    defp assert_provider_failed do
      for action <- [:sign_in, :register] do
        Challenge.clear_outage()
        assert attempt(action) == :ok
        assert_received {:pinned_request, _slot}
        assert_received {:event, @verify_event, %{result: result}}
        assert result in [:transport, :timeout]
        assert_received {:event, @decision_event, %{decision: :fail_open}}
        assert Challenge.outage?()
      end
    end
  end

  describe "a provider that makes its own requests" do
    setup do
      sender!()
    end

    for {what, token} <- [
          {"maps the error as documented", "documented"},
          {"answers :http_status", "http_status"},
          {"answers :timeout", "timeout"},
          {"answers :malformed_response", "malformed"},
          {"answers :not_configured", "not_configured"},
          {"answers a reason Kiln doesn't know", "unknown"},
          {"has no clause for the error", "no-clause"},
          {"exits", "exits"}
        ],
        action <- [:sign_in, :register] do
      test "and #{what}: a #{action} is refused" do
        # A slow lookup comes before the crash of some of these.
        PinnedFetch.reach!("a request, after a quick lookup", &reset/0, fn ->
          started = System.monotonic_time(:millisecond)
          result = attempt(unquote(action), unquote(token))

          assert result == {:refuse, :unavailable}
          refute Challenge.outage?()
          assert_received {:post, {:error, :transport}}

          if PinnedFetch.requested_within?(started, Challenge.slot_wait(@long)),
            do: {:reached, result},
            else: :not_reached
        end)

        assert_decided(:no_socket, :overloaded)
      end
    end

    test "and is stopped at its deadline after the error" do
      assert stopped_after(:emfile) == @no_socket
      refute Challenge.outage?()
    end

    test "and is stopped at its deadline after another error: the provider failed" do
      assert stopped_after(:econnrefused) == {:error, {:unavailable, :timeout}}
      assert Challenge.outage?()
    end

    # Stopped once it had its error, with a request sent so soon after the
    # check started that its lookup can't have been a slow one.
    defp stopped_after(reason) do
      deadline = 2_000
      configure(deadline: deadline)
      failing(reason)

      PinnedFetch.reach!("the error, after a quick lookup", &reset/0, fn ->
        started = System.monotonic_time(:millisecond)
        result = verify("waits")
        failed? = PinnedFetch.sent?(&match?({:post, {:error, _class}}, &1))

        # Even after a slow lookup. With no error yet, nothing can be told: a
        # plugin's check that is stopped then still counts as the provider's
        # timeout.
        if failed? and reason == :emfile do
          assert {:error, {:overloaded, _reason}} = result
          refute Challenge.outage?()
        end

        if PinnedFetch.requested_within?(started, Challenge.slot_wait(deadline)) and failed?,
          do: {:reached, result},
          else: :not_reached
      end)
    end

    test "and refuses the token: the refusal stands" do
      for {action, verdict} <- [sign_in: {:refuse, :failed}, register: {:refuse, :failed}] do
        assert attempt(action, "refuses") == verdict
        assert_received {:post, {:error, :transport}}
        assert_decided(:invalid, :failed)
        refute Challenge.outage?()
      end
    end

    test "and tries again: an answer stands, a failure doesn't" do
      for {answer, result} <- [
            {status(200), :ok},
            {status(400), {:error, :invalid}},
            {status(503), @no_socket},
            {fn -> %Req.TransportError{reason: :econnrefused} end, @no_socket}
          ] do
        failing_then(:emfile, answer)
        assert verify("retries") == result
        refute Challenge.outage?()
      end
    end

    test "and tries again: a pass still has its claims checked" do
      failing_then(:emfile, status(200))

      assert Challenge.verify(Challenge.config(), "retries", :sign_in,
               hostname?: &(&1 == "elsewhere.example")
             ) == {:error, :hostname_mismatch}

      failing_then(:emfile, status(200))

      assert Challenge.verify(Challenge.config(), "retries", :register) ==
               {:error, :action_mismatch}
    end

    test "cannot give this result" do
      assert verify("claims") == {:error, :invalid}
      assert verify("claims-refusal") == {:error, :invalid}
      refute Challenge.outage?()

      for token <- ~w(claims-outage claims-reason claims-error raises exits-error) do
        Challenge.clear_outage()
        assert {token, verify(token)} == {token, {:error, {:unavailable, :crashed}}}
        assert Challenge.outage?()
      end

      refute_received {:pinned_request, _slot}
    end
  end

  test "nothing needs clearing once there are sockets again" do
    assert attempt(:register) == {:refuse, :unavailable}
    refute Challenge.outage?()

    sender!()
    answering(status(200))
    assert verify("documented") == :ok
  end

  test "the log names the reason, and nothing of the attempt" do
    ThrottleStore.Local.set(:challenge_overloaded_logged, :timer.minutes(1), 0)

    log = capture_log(fn -> assert attempt(:sign_in) == {:refuse, :unavailable} end)

    assert log =~ "could not run on this node (no_socket): there was no file descriptor"
    assert log =~ "not counted as the provider failing"
    refute log =~ "emfile"
    refute log =~ "junk-token"
    refute log =~ "test-secret"
    refute log =~ "challenges.cloudflare.com"
  end
end
