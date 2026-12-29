defmodule KilnCMS.Challenge.OutageProbeTest do
  @moduledoc """
  The outage probe (#2499): a required sign-in or registration with no token
  asks the provider whether it is up, at most once per node per interval, and
  only an "unavailable" answer arms the outage window
  (`KilnCMS.Challenge.probe_outage/1`).

  Through `KilnCMS.Challenge.Gate` and the real Turnstile/reCAPTCHA modules,
  so the transport, the deadline and the slot are the real ones. The network
  is a `Req.Test` stub (`config/test.exs`). The interval is moved with
  `OutageProbe.rewind/1` rather than slept through.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes node-wide
  config, and the outage window and the probe's slot are node-wide too.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures
  import KilnCMS.RateLimitHelpers, only: [client_ip: 0]
  import KilnCMS.Test.Eventually, only: [eventually: 2]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Challenge.OutageProbe

  @probe_event [:kiln_cms, :challenge, :probe, :stop]
  @verify_event [:kiln_cms, :challenge, :verify, :stop]
  @decision_event [:kiln_cms, :challenge, :decision]

  @healthy %{"success" => false, "error-codes" => ["invalid-input-response"]}

  setup do
    pin_windows!([:account, :ip, :registration])
    # A generous deadline: a healthy probe must never time out under load.
    enable!(provider: "turnstile", providers: [], deadline: 2_000)
    :ok
  end

  defp email, do: "probe-#{System.unique_integer([:positive])}@example.com"

  defp context(ip, surface \\ :browser),
    do: Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(surface))

  # A sign-in that needs a challenge (the account axis spent) and carries none.
  defp tokenless_sign_in(ip \\ client_ip(), surface \\ :browser) do
    address = email()

    for _ <- 1..Challenge.threshold(:account),
        do: AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))

    Gate.sign_in(context(ip, surface), address, nil)
  end

  # Answers siteverify with `body` (a map, JSON-encoded) and `status`, and
  # reports each request to the test.
  defp stub(body, status \\ 200) do
    test = self()

    Req.Test.stub(Challenge, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test, {:siteverify, conn.host, conn.request_path, URI.decode_query(raw)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end)
  end

  defp down, do: stub(%{"error" => "unavailable"}, 503)

  defp hits do
    receive do
      {:siteverify, _host, _path, _fields} -> 1 + hits()
    after
      0 -> 0
    end
  end

  defp forward_traces(test) do
    receive do
      message ->
        send(test, message)
        forward_traces(test)
    end
  end

  defp attach(events) do
    test = self()
    id = "outage-probe-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, metadata, _ ->
        send(test, {:event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  describe "a provider that is down" do
    test "a tokenless sign-in probes once, arms the window and fails open" do
      down()
      attach([@decision_event])

      assert tokenless_sign_in() == :ok
      assert hits() == 1
      assert Challenge.outage?()
      assert_received {:event, @decision_event, _, %{action: :sign_in, decision: :fail_open}}

      # Armed: the next one needs no probe.
      assert tokenless_sign_in() == :ok
      assert hits() == 0
    end

    test "a tokenless registration under :always probes and fails open" do
      enable!(provider: "turnstile", providers: [], deadline: 2_000, registration: :always)
      down()

      assert Gate.registration(context(client_ip()), nil) == :ok
      assert hits() == 1
      assert Challenge.outage?()
    end

    test "a probe that runs past the deadline arms the window" do
      enable!(provider: "turnstile", providers: [], deadline: 50)
      attach([@probe_event])
      test = self()

      Req.Test.stub(Challenge, fn conn ->
        send(test, {:siteverify, conn.host, conn.request_path, %{}})
        Process.sleep(1_000)
        Plug.Conn.send_resp(conn, 200, Jason.encode!(@healthy))
      end)

      assert tokenless_sign_in() == :ok
      assert Challenge.outage?()
      assert_received {:event, @probe_event, _, %{result: :timeout, armed: true}}
    end

    test "a client address past ip_closed_after is not probed: an outage refuses it anyway" do
      down()
      ip = client_ip()

      for _ <- 1..Challenge.threshold(:ip_closed_after),
          do: Gate.record_sign_in_failure(context(ip))

      assert tokenless_sign_in(ip) == {:refuse, :required}
      assert hits() == 0
      refute Challenge.outage?()
    end

    test "a secret the provider refuses arms the window, and says so without the secret" do
      stub(%{"success" => false, "error-codes" => ["invalid-input-secret"]})
      attach([@probe_event])

      KilnCMS.Accounts.ThrottleStore.Local.set(
        :challenge_secret_refused_logged,
        :timer.minutes(1),
        0
      )

      log = capture_log(fn -> assert tokenless_sign_in() == :ok end)

      assert Challenge.outage?()
      assert_received {:event, @probe_event, _, %{result: :not_configured, armed: true}}
      assert log =~ "could not use its secret key"
      refute log =~ "test-secret"
      refute log =~ "kiln-outage-probe"
    end

    # What Cloudflare really sends for a wrong secret (#4016).
    test "a secret refused with a 400 arms nothing, and says so without the secret" do
      Req.Test.stub(Challenge, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"success" => false, "error-codes" => ["invalid-input-secret"]})
      end)

      KilnCMS.Accounts.ThrottleStore.Local.set(
        :challenge_secret_rejected_logged,
        :timer.minutes(1),
        0
      )

      log = capture_log(fn -> assert tokenless_sign_in() == {:refuse, :required} end)

      refute Challenge.outage?()
      assert log =~ "the provider says the secret key is wrong"
      refute log =~ "test-secret"
    end

    test "a secret that cannot be read arms the window with no request sent" do
      enable!(
        provider: "turnstile",
        providers: [],
        deadline: 2_000,
        secret_key: {:file, %{"path" => "/nonexistent/kiln-challenge-secret"}}
      )

      down()
      attach([@probe_event])

      assert tokenless_sign_in() == :ok
      assert hits() == 0
      assert_received {:event, @probe_event, _, %{result: :not_configured, armed: true}}
    end

    test "the window lapses on its own, and a healthy probe does not re-arm it" do
      # Wide enough that a scheduler pause between the sign-in and the first
      # check cannot lapse it early; the lapse itself is polled for.
      enable!(provider: "turnstile", providers: [], deadline: 2_000, outage_window: 500)
      down()

      assert tokenless_sign_in() == :ok
      assert Challenge.outage?()

      eventually(fn -> not Challenge.outage?() end,
        timeout_ms: 5_000,
        message: "the outage window never lapsed"
      )

      stub(@healthy)
      OutageProbe.rewind(:timer.seconds(30))
      flush_hits()

      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 1
      refute Challenge.outage?()
    end
  end

  describe "a provider that is up" do
    test "a burst of tokenless sign-ins is refused, with one probe at most per interval" do
      stub(@healthy)

      results =
        1..100
        |> Task.async_stream(fn _ -> tokenless_sign_in() end,
          max_concurrency: 20,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, verdict} -> verdict end)

      assert Enum.all?(results, &(&1 == {:refuse, :required}))
      assert hits() == 1
      refute Challenge.outage?()

      OutageProbe.rewind(:timer.seconds(30))

      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 1
      refute Challenge.outage?()
    end

    test "one probe per interval: an outage that starts after one is seen at the next" do
      stub(@healthy)
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 1

      down()
      OutageProbe.rewind(:timer.seconds(29))
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 0

      OutageProbe.rewind(:timer.seconds(1))
      assert tokenless_sign_in() == :ok
      assert hits() == 1
      assert Challenge.outage?()
    end

    test "the interval is never shorter than twice the deadline" do
      enable!(
        provider: "turnstile",
        providers: [],
        deadline: 1_000,
        outage_probe_interval: 10
      )

      stub(@healthy)
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 1

      OutageProbe.rewind(1_000)
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 0

      OutageProbe.rewind(1_000)
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 1
    end

    test "a real answer within the interval means no probe" do
      stub(@healthy)
      assert Challenge.verify(Challenge.config(), "a-real-token", :sign_in) == {:error, :invalid}
      assert hits() == 1

      down()
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 0
      refute Challenge.outage?()

      OutageProbe.rewind(:timer.seconds(30))
      assert tokenless_sign_in() == :ok
      assert hits() == 1
    end

    test "a public form's answer does not hold the probe off" do
      stub(@healthy)
      assert Challenge.verify(Challenge.config(), "a-real-token", :form) == {:error, :invalid}
      assert hits() == 1

      down()
      assert tokenless_sign_in() == :ok
      assert hits() == 1
      assert Challenge.outage?()
    end
  end

  test "only one probe is in flight; every other request is answered without waiting" do
    test = self()

    Req.Test.stub(Challenge, fn conn ->
      send(test, {:siteverify, conn.host, conn.request_path, %{}})
      send(test, {:probe_started, self()})

      receive do
        :release -> :ok
      after
        1_900 -> :ok
      end

      Plug.Conn.send_resp(conn, 503, "")
    end)

    for _ <- 1..20 do
      Task.async(fn -> send(test, {:verdict, tokenless_sign_in()}) end)
    end

    assert_receive {:probe_started, stub}, 5_000

    # While the one probe is held, the other nineteen are all answered.
    for _ <- 1..19, do: assert_receive({:verdict, {:refuse, :required}}, 5_000)

    send(stub, :release)
    assert_receive {:verdict, :ok}, 5_000
    assert hits() == 1
    assert Challenge.outage?()
  end

  describe "no probe is sent" do
    setup do
      down()
      :ok
    end

    test "when the operator turned it off" do
      enable!(provider: "turnstile", providers: [], deadline: 2_000, outage_probe: false)
      assert tokenless_sign_in() == {:refuse, :required}
      assert hits() == 0
      refute Challenge.outage?()
    end

    test "for a provider that is not built in" do
      enable!(provider: "fake", providers: [KilnCMS.ChallengeFake])
      assert tokenless_sign_in() == {:refuse, :required}
      assert Challenge.probe_outage(Challenge.config()) == :skipped
      assert hits() == 0
      refute_received {:challenge_verify, _, _}
    end

    test "with the kill switch on, sign-in off, or the API not opted in" do
      enable!(provider: "turnstile", providers: [], disabled: true)
      assert tokenless_sign_in() == :ok

      enable!(provider: "turnstile", providers: [], sign_in: :off)
      assert tokenless_sign_in() == :ok

      enable!(provider: "turnstile", providers: [], api_sign_in: false)
      assert tokenless_sign_in(client_ip(), :api) == :ok

      assert hits() == 0
      refute Challenge.outage?()
    end

    test "under the free allowance" do
      assert Gate.sign_in(context(client_ip()), email(), nil) == :ok
      assert hits() == 0
    end

    test "for a form, whatever it asks for" do
      assert Gate.form(%{challenge: :always}, nil) == {:accept, :missing}
      assert hits() == 0
      refute Challenge.outage?()
    end

    test "while the window is already armed" do
      assert Challenge.verify(Challenge.config(), "junk", :sign_in) ==
               {:error, {:unavailable, :http_status}}

      assert hits() == 1
      assert Challenge.outage?()

      assert tokenless_sign_in() == :ok
      assert Challenge.probe_outage(Challenge.config()) == :skipped
      assert hits() == 0
    end

    test "for a malformed token, which is a refusal" do
      address = email()

      for _ <- 1..Challenge.threshold(:account),
          do: AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))

      assert Gate.sign_in(context(client_ip()), address, "bad\ntoken") == {:refuse, :failed}
      assert hits() == 0
    end
  end

  describe "the request" do
    test "carries the secret and the probe token, and nothing else" do
      enable!(provider: "turnstile", providers: [], deadline: 2_000, send_remote_ip: true)
      stub(@healthy)

      assert tokenless_sign_in() == {:refuse, :required}

      assert_received {:siteverify, "challenges.cloudflare.com", "/turnstile/v0/siteverify",
                       fields}

      assert fields == %{"secret" => "test-secret", "response" => "kiln-outage-probe"}
    end

    test "goes to recaptcha.net for reCAPTCHA" do
      enable!(provider: "recaptcha", providers: [], deadline: 2_000, send_remote_ip: true)
      stub(@healthy)

      assert tokenless_sign_in() == {:refuse, :required}

      assert_received {:siteverify, "www.recaptcha.net", "/recaptcha/api/siteverify", fields}
      assert fields == %{"secret" => "test-secret", "response" => "kiln-outage-probe"}
    end
  end

  describe "telemetry" do
    setup do
      attach([@probe_event, @verify_event])
      :ok
    end

    test "a probe that arms is counted by its class, never as a token check" do
      down()

      log = capture_log(fn -> assert tokenless_sign_in() == :ok end)

      assert_received {:event, @probe_event, %{duration: duration}, metadata}
      assert is_integer(duration)
      assert metadata == %{provider: "turnstile", result: :http_status, armed: true}

      # The gate's own check of the missing token, and nothing for the probe.
      assert_received {:event, @verify_event, _, %{result: :missing}}
      refute_received {:event, @verify_event, _, _}
      refute log =~ "test-secret"
    end

    test "a healthy probe is :healthy and arms nothing" do
      stub(@healthy)

      assert tokenless_sign_in() == {:refuse, :required}
      assert_received {:event, @probe_event, _, metadata}
      assert metadata == %{provider: "turnstile", result: :healthy, armed: false}
    end

    test "nothing is emitted when no probe was sent" do
      stub(@healthy)
      assert tokenless_sign_in() == {:refuse, :required}
      assert_received {:event, @probe_event, _, _}

      assert tokenless_sign_in() == {:refuse, :required}
      refute_received {:event, @probe_event, _, _}
    end
  end

  test "the secret is read by the request, outside the bounded task, as for a token" do
    # The deadline bounds the network call alone: a slow key store delays the
    # attempt, and is never mistaken for the provider timing out.
    stub(@healthy)

    # A trace session of its own, so nothing else tracing is disturbed: every
    # read of the secret by this test or a process started after this point.
    # The tracer is a forwarder, not this process: a process that is its own
    # tracer receives no trace messages for its own calls.
    test = self()
    forwarder = spawn_link(fn -> forward_traces(test) end)
    session = :trace.session_create(:outage_probe_secret_read, forwarder, [])
    on_exit(fn -> :trace.session_destroy(session) end)
    # A trace pattern matches only loaded code: load it, and check it matched.
    Code.ensure_loaded!(KilnCMS.Keys)
    assert :trace.function(session, {KilnCMS.Keys, :fetch, 1}, true, [:local]) == 1
    :trace.process(session, self(), true, [:call])
    :trace.process(session, :new_processes, true, [:call])

    assert tokenless_sign_in() == {:refuse, :required}
    assert hits() == 1
    refute Challenge.outage?()

    assert_receive {:trace, reader, :call, {KilnCMS.Keys, :fetch, [:challenge_secret]}}, 1_000
    assert reader == self()
    refute_received {:trace, _, :call, {KilnCMS.Keys, :fetch, [:challenge_secret]}}
  end

  test "Kiln's own task failing never arms the window" do
    attach([@probe_event])
    Req.Test.stub(Challenge, fn _conn -> raise "the probe's own task crashed" end)

    assert tokenless_sign_in() == {:refuse, :required}
    refute Challenge.outage?()
    assert_received {:event, @probe_event, _, %{result: :crashed, armed: false}}
  end

  defp flush_hits, do: hits()
end
