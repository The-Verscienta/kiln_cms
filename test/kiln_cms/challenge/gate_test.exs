defmodule KilnCMS.Challenge.GateTest do
  @moduledoc """
  When a sign-in or a registration needs a human-verification challenge, and
  what an answer from the provider does to it (#2249).

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes application env
  and an OS variable, both node-wide.

  Every axis's window is pinned (`pin_windows!/1`, #2649): these tests spend
  an axis and then expect a challenge, and a window boundary in between would
  make the gate's charge free.
  """
  use KilnCMS.DataCase, async: false

  # The crash and fail-closed cases log; the assertions are on the verdicts.
  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import KilnCMS.RateLimitHelpers, only: [client_ip: 0]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate

  @free_ip "challenge:free_signin_ip"
  @failed_ip "challenge:signin_ip"

  defp email, do: "gate-#{System.unique_integer([:positive])}@example.com"

  defp context(ip, surface \\ :browser) do
    Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(surface))
  end

  # Spend the account axis's free attempts without going near the gate.
  defp spend_account(address, n \\ Challenge.threshold(:account)),
    do:
      Enum.each(1..n//1, fn _ ->
        AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))
      end)

  # The same on the API sign-in's own count, per address and client range.
  defp spend_api_account(address, ip),
    do:
      Enum.each(1..Challenge.threshold(:account)//1, fn _ ->
        AccountThrottle.spend_free_api_attempt(
          address,
          Gate.address_key(ip),
          Challenge.threshold(:account)
        )
      end)

  # The address axis counts an IPv4 address as itself and an IPv6 one as its
  # `/64` (`Gate.address_key/1`).
  defp spend_ip(ip, n \\ Challenge.threshold(:ip)),
    do:
      Enum.each(1..n//1, fn _ ->
        ThrottleStore.hit(@free_ip, Gate.address_key(ip), ip_window(), 1_000_000)
      end)

  defp free_spent(ip), do: ThrottleStore.peek(@free_ip, Gate.address_key(ip), ip_window())
  defp failed(ip), do: ThrottleStore.peek(@failed_ip, Gate.address_key(ip), ip_window())

  defp ip_failures(ip, n),
    do: Enum.each(1..n//1, fn _ -> Gate.record_sign_in_failure(context(ip)) end)

  defp ip_window, do: Challenge.threshold(:ip_window)

  # The gate's `[:kiln_cms, :challenge, :decision]` events, sent to this test.
  # The handler runs in the process that decides, which is this one.
  defp attach_decisions do
    id = "gate-test-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach(
      id,
      [:kiln_cms, :challenge, :decision],
      fn _event, _measurements, metadata, _config -> send(test, {:gate_decision, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp decisions do
    receive do
      {:gate_decision, metadata} -> [metadata | decisions()]
    after
      0 -> []
    end
  end

  setup do
    pin_windows!([:account, :ip, :registration])
  end

  describe "a sign-in under :adaptive" do
    setup do
      enable!()
      :ok
    end

    test "below both thresholds needs nothing, and never asks the provider" do
      address = email()
      spend_account(address, Challenge.threshold(:account) - 1)

      assert Gate.sign_in(context(client_ip()), address, "fail") == :ok
      refute_received {:challenge_verify, _, _}
    end

    test "the account axis: attempts on the submitted address" do
      address = email()

      for _ <- 1..Challenge.threshold(:account),
          do: assert(Gate.sign_in(context(client_ip()), address, nil) == :ok)

      assert Gate.sign_in(context(client_ip()), address, nil) == {:refuse, :required}
      assert Gate.sign_in(context(client_ip()), address, "fail") == {:refuse, :failed}
      assert Gate.sign_in(context(client_ip()), address, "expired") == {:refuse, :failed}
      assert Gate.sign_in(context(client_ip()), address, "pass") == :ok
    end

    test "a completed sign-in gives the account its free attempts back" do
      address = email()
      spend_account(address)
      assert Gate.sign_in(context(client_ip()), address, nil) == {:refuse, :required}

      AccountThrottle.forgive(address)
      assert Gate.sign_in(context(client_ip()), address, nil) == :ok
    end

    test "the address axis: attempts from the caller's address" do
      ip = client_ip()

      for _ <- 1..Challenge.threshold(:ip),
          do: assert(Gate.sign_in(context(ip), email(), nil) == :ok)

      assert Gate.sign_in(context(ip), email(), nil) == {:refuse, :required}
      assert Gate.sign_in(context(ip), email(), "pass") == :ok

      # Another address is not affected.
      assert Gate.sign_in(context(client_ip()), email(), nil) == :ok
    end

    test "a successful sign-in hands the address's free attempt back" do
      ip = client_ip()
      spend_ip(ip)

      assert {{:refuse, :required}, reservation} =
               Gate.sign_in_reserving(context(ip), email(), nil)

      assert Map.values(reservation) == [true]

      # The refused attempt spent one too; two successes clear both.
      Gate.record_sign_in_success(Map.merge(context(ip), reservation))
      Gate.record_sign_in_success(Map.merge(context(ip), reservation))
      assert Gate.sign_in(context(ip), email(), nil) == :ok
    end

    test "a success hands back only what its own attempt reserved" do
      ip = client_ip()
      spend_ip(ip)
      spent = free_spent(ip)

      Gate.record_sign_in_success(context(ip))
      assert free_spent(ip) == spent
    end

    test "the exempt API door reserves nothing, so its successes hand nothing back" do
      ip = client_ip()
      spend_ip(ip)
      spent = free_spent(ip)

      assert {:ok, reservation} = Gate.sign_in_reserving(context(ip, :api), email(), nil)
      assert Map.values(reservation) == [false]
      Gate.record_sign_in_success(context(ip, :api))

      assert free_spent(ip) == spent
      assert Gate.sign_in(context(ip), email(), nil) == {:refuse, :required}
    end

    test "past ip_threshold failures, a reserved success hands nothing back" do
      ip = client_ip()
      ip_failures(ip, Challenge.threshold(:ip))

      {_verdict, reservation} = Gate.sign_in_reserving(context(ip), email(), nil)
      assert Map.values(reservation) == [true]
      spent = free_spent(ip)

      Gate.record_sign_in_success(Map.merge(context(ip), reservation))
      assert free_spent(ip) == spent
    end

    test "the address axis counts one client per range" do
      for n <- 1..Challenge.threshold(:ip) do
        ip = "2001:db8:77:1::#{Integer.to_string(n, 16)}"
        assert Gate.sign_in(context(ip), email(), nil) == :ok
      end

      assert Gate.sign_in(context("2001:db8:77:1:ffff::1"), email(), nil) == {:refuse, :required}
      # Another /64 is another client.
      assert Gate.sign_in(context("2001:db8:77:2::1"), email(), nil) == :ok
    end

    test "an IPv4-mapped address is the IPv4 client it carries" do
      ip = client_ip()
      spend_ip(ip)

      assert Gate.sign_in(context("::ffff:" <> ip), email(), nil) == {:refuse, :required}
    end

    test "a simultaneous burst cannot all skip the challenge" do
      address = email()
      ip = client_ip()

      results =
        1..20
        |> Enum.map(fn _ ->
          Task.async(fn -> Gate.sign_in(context(ip), address, nil) end)
        end)
        |> Task.await_many(10_000)

      # Both axes are spent atomically: the tighter one (the account's) bounds
      # how many get through without a challenge.
      free = Enum.count(results, &(&1 == :ok))
      assert free == Challenge.threshold(:account)
      assert Enum.count(results, &(&1 == {:refuse, :required})) == 20 - free
    end

    test "deciding never charges the account's budget or the failure counter" do
      address = email()
      ip = client_ip()

      for _ <- 1..10, do: Gate.sign_in(context(ip), address, nil)

      assert AccountThrottle.sign_in_attempts(address) == 0
      assert failed(ip) == 0
    end

    test "verifies at most once per decision" do
      address = email()
      spend_account(address)

      assert Gate.sign_in(context(client_ip()), address, "pass") == :ok
      assert_received {:challenge_verify, "pass", opts}
      assert opts[:action] == "sign_in"
      refute_received {:challenge_verify, _, _}
    end

    test "a malformed token is refused without asking the provider" do
      address = email()
      spend_account(address)

      too_long = String.duplicate("a", 2049)

      for token <- [too_long, "pass\nthe-rest", 42, %{"x" => 1}] do
        assert Gate.sign_in(context(client_ip()), address, token) == {:refuse, :failed}
      end

      refute_received {:challenge_verify, _, _}
    end

    test "the client address is not sent to the provider unless the operator says so" do
      address = email()
      ip = client_ip()
      spend_account(address)

      Gate.sign_in(context(ip), address, "pass")
      assert_received {:challenge_verify, "pass", opts}
      assert opts[:remote_ip] == nil

      enable!(send_remote_ip: true)
      Gate.sign_in(context(ip), address, "pass")
      assert_received {:challenge_verify, "pass", opts}
      assert opts[:remote_ip] == ip
    end
  end

  describe "a sign-in when the provider cannot be asked" do
    setup do
      enable!()
      :ok
    end

    test "fails open on the account axis — the account's own budget is the bound" do
      address = email()
      spend_account(address)

      assert Gate.sign_in(context(client_ip()), address, "down") == :ok
    end

    test "fails open on the address axis until ip_closed_after, then closed" do
      ip = client_ip()
      spend_ip(ip)
      ip_failures(ip, Challenge.threshold(:ip))
      assert Gate.sign_in(context(ip), email(), "down") == :ok

      ip_failures(ip, Challenge.threshold(:ip_closed_after) - Challenge.threshold(:ip))
      assert Gate.sign_in(context(ip), email(), "down") == {:refuse, :unavailable}
    end

    test "a crash or a timeout is unavailable, never a pass by accident" do
      enable!(deadline: 50)
      ip = client_ip()
      spend_ip(ip)
      ip_failures(ip, Challenge.threshold(:ip_closed_after))

      assert Gate.sign_in(context(ip), email(), "crash") == {:refuse, :unavailable}
      assert Gate.sign_in(context(ip), email(), "slow") == {:refuse, :unavailable}
    end

    test "with no outage seen, a missing token is required" do
      address = email()
      spend_account(address)

      refute Challenge.outage?()
      assert Gate.sign_in(context(client_ip()), address, nil) == {:refuse, :required}
    end

    test "once an outage is seen, a missing token gets the same bounded fail-open" do
      address = email()
      ip = client_ip()
      spend_account(address)

      # Some attempt's token came back unavailable on this node.
      assert Challenge.verify(Challenge.config(), "down", :sign_in) ==
               {:error, {:unavailable, :transport}}

      assert Challenge.outage?()
      assert Gate.sign_in(context(ip), address, nil) == :ok

      # ...and closed past the address bound, exactly as a "down" token is.
      ip_failures(ip, Challenge.threshold(:ip_closed_after))
      assert Gate.sign_in(context(ip), address, nil) == {:refuse, :unavailable}

      # A token the provider refuses is still refused during an outage.
      assert Gate.sign_in(context(client_ip()), address, "fail") == {:refuse, :failed}
    end

    test "the outage lapses on its own" do
      window = 50
      enable!(outage_window: window)
      started = System.monotonic_time(:millisecond)
      Challenge.verify(Challenge.config(), "down", :sign_in)
      finished = System.monotonic_time(:millisecond)

      # The window may already have elapsed when the test resumes.
      until = :persistent_term.get({Challenge, :outage_until})
      assert until in (started + window)..(finished + window)
      KilnCMS.Test.Eventually.eventually(fn -> not Challenge.outage?() end)
      assert System.monotonic_time(:millisecond) >= until
    end
  end

  describe "the hostname a token was solved on" do
    setup do
      enable!()
      address = email()
      spend_account(address)
      %{address: address}
    end

    test "any host of this deployment is accepted, not only the one dialled", %{address: address} do
      org = KilnCMS.OrgFixtures.org("gate")

      assert Gate.sign_in(context(client_ip()), address, "host:#{org.slug}.localhost") == :ok
      assert Gate.sign_in(context(client_ip()), address, "host:localhost") == :ok
    end

    # Answered `:ok` once, with every window pinned, and passed every rerun
    # (#3322). The message names the path a recurrence took: the gate's
    # decision is `:not_required` when the account axis read as unspent,
    # `:passed` when the host was accepted, `:fail_open` when the provider
    # read as down.
    test "a host the deployment does not serve is refused", %{address: address} do
      attach_decisions()
      verdict = Gate.sign_in(context(client_ip()), address, "wrong-host")

      assert verdict == {:refuse, :failed}, """
      expected {:refuse, :failed}, got #{inspect(verdict)}
      gate decisions: #{inspect(decisions())}
      outage?: #{Challenge.outage?()}
      evil.example.net allowed?: #{Challenge.hostname_allowed?("evil.example.net")}
      free attempts counted: #{ThrottleStore.spent("challenge:free_signin", AccountThrottle.digest(address))}
      """
    end

    test "the operator can list hostnames of their own", %{address: address} do
      enable!(hostnames: ["Evil.Example.net"])
      assert Gate.sign_in(context(client_ip()), address, "wrong-host") == :ok
    end

    test "the operator can turn the hostname check off", %{address: address} do
      enable!(verify_hostname: false)
      assert Gate.sign_in(context(client_ip()), address, "wrong-host") == :ok
    end
  end

  describe "the headless door" do
    test "is never challenged while api_sign_in is off" do
      enable!(api_sign_in: false)
      address = email()
      spend_account(address)

      assert Gate.sign_in(context(client_ip(), :api), address, nil) == :ok
      refute_received {:challenge_verify, _, _}
    end

    test "is challenged once api_sign_in is on, counting the address per client range" do
      enable!(api_sign_in: true)
      address = email()
      ip = client_ip()
      spend_api_account(address, ip)

      assert Gate.sign_in(context(ip, :api), address, nil) == {:refuse, :required}
      assert Gate.sign_in(context(ip, :api), address, "pass") == :ok
    end
  end

  describe "the API sign-in's account axis, per client range" do
    setup do
      enable!(api_sign_in: true)
      :ok
    end

    test "failures from one range do not ask another range; its own do" do
      address = email()
      [range_a, range_b] = ["198.51.100.10", "192.0.2.10"]

      for _ <- 1..Challenge.threshold(:account),
          do: assert(Gate.sign_in(context(range_a, :api), address, nil) == :ok)

      assert Gate.sign_in(context(range_a, :api), address, nil) == {:refuse, :required}
      assert Gate.sign_in(context(range_b, :api), address, nil) == :ok

      for _ <- 2..Challenge.threshold(:account)//1,
          do: assert(Gate.sign_in(context(range_b, :api), address, nil) == :ok)

      assert Gate.sign_in(context(range_b, :api), address, nil) == {:refuse, :required}
    end

    test "one IPv6 /64 is one range" do
      address = email()

      for n <- 1..Challenge.threshold(:account),
          do: Gate.sign_in(context("2001:db8:5:6::#{n}", :api), address, nil)

      assert Gate.sign_in(context("2001:db8:5:6::ff", :api), address, nil) ==
               {:refuse, :required}

      assert Gate.sign_in(context("2001:db8:5:7::1", :api), address, nil) == :ok
    end

    test "rotating ranges meets a challenge once the address passes the account-wide ceiling" do
      address = email()
      ceiling = Challenge.threshold(:api_account_ceiling)
      assert ceiling == 10
      assert ceiling < AccountThrottle.sign_in_budget()

      # Three ranges spend their three each, a fourth its first: ten in all.
      for range <- 1..3,
          _ <- 1..Challenge.threshold(:account),
          do: assert(Gate.sign_in(context("198.51.#{range}.10", :api), address, nil) == :ok)

      assert Gate.sign_in(context("198.51.4.10", :api), address, nil) == :ok

      # The eleventh, from a range that has tried nothing.
      assert Gate.sign_in(context("198.51.5.10", :api), address, nil) == {:refuse, :required}
    end

    test "known and unknown addresses meet the ceiling alike" do
      known = email()

      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: known,
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :editor
      })

      unknown = email()

      verdicts =
        for address <- [known, unknown] do
          for n <- 1..Challenge.threshold(:api_account_ceiling),
              do: Gate.sign_in(context("198.51.#{n}.20", :api), address, nil)

          Gate.sign_in(context("198.51.100.20", :api), address, nil)
        end

      assert verdicts == [{:refuse, :required}, {:refuse, :required}]
    end

    test "the ceiling stays below the account's sign-in budget, however it is configured" do
      original = Application.get_env(:kiln_cms, AccountThrottle, [])
      Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(original, :budget, 6))
      on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)

      assert Challenge.threshold(:api_account_ceiling) == 5

      enable!(api_sign_in: true, api_account_ceiling: 50)
      assert Challenge.threshold(:api_account_ceiling) == 5
    end

    test "every API attempt still counts towards the browser's account-wide allowance" do
      address = email()

      for n <- 1..Challenge.threshold(:account),
          do: Gate.sign_in(context("198.51.100.#{n}", :api), address, nil)

      assert Gate.sign_in(context(client_ip()), address, nil) == {:refuse, :required}
    end

    test "the browser counts the address from anywhere, as before" do
      address = email()

      for n <- 1..Challenge.threshold(:account),
          do: Gate.sign_in(context("198.51.100.#{n}"), address, nil)

      assert Gate.sign_in(context("192.0.2.200"), address, nil) == {:refuse, :required}
    end

    test "a completed sign-in from a range clears that range's count, and only that one's" do
      address = email()

      for ip <- ["198.51.100.20", "192.0.2.20"],
          _ <- 1..Challenge.threshold(:account),
          do: Gate.sign_in(context(ip, :api), address, nil)

      Gate.forgive_sign_in(context("198.51.100.20", :api), address)

      assert Gate.sign_in(context("198.51.100.20", :api), address, nil) == :ok
      assert Gate.sign_in(context("192.0.2.20", :api), address, nil) == {:refuse, :required}
    end
  end

  describe "nothing is required" do
    test "with no provider configured" do
      address = email()
      for _ <- 1..10, do: assert(Gate.sign_in(context(client_ip()), address, nil) == :ok)
      assert Gate.registration(context(client_ip()), nil) == :ok
    end

    test "with the kill switch on" do
      enable!(disabled: true, registration: :always)
      address = email()

      for _ <- 1..10, do: assert(Gate.sign_in(context(client_ip()), address, nil) == :ok)
      assert Gate.registration(context(client_ip()), nil) == :ok
      refute Challenge.enabled?(Challenge.config())
    end

    test "with a provider named but no secret configured — and it says so" do
      enable!()
      System.delete_env(secret_var())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ets.match_delete(ThrottleStore.Local, {{:challenge_unusable_logged, :_}, :_, :_})
          assert Challenge.config().provider == nil
        end)

      assert log =~ "no usable secret key"
      refute log =~ "test-secret"
    end

    test "with an unknown provider or no site key" do
      enable!(provider: "nope")
      assert Challenge.config().provider == nil

      enable!(site_key: "")
      assert Challenge.config().provider == nil
    end

    test "with sign-in :off" do
      enable!(sign_in: :off)
      address = email()
      for _ <- 1..10, do: assert(Gate.sign_in(context(client_ip()), address, nil) == :ok)
    end
  end

  describe "the secret" do
    test "comes from a mounted file instead of the environment" do
      path = Path.join(System.tmp_dir!(), "kiln-challenge-#{System.unique_integer([:positive])}")
      File.write!(path, "file-secret\n")
      on_exit(fn -> File.rm(path) end)

      enable!(secret_key: {:file, %{"path" => path}})
      assert Challenge.config().provider == KilnCMS.ChallengeFake
      assert Challenge.verify(Challenge.config(), "pass", :sign_in) == :ok
    end

    test "is never read to decide whether the feature is on" do
      enable!(secret_key: {:file, %{"path" => "/nonexistent/kiln-challenge-secret"}})

      # Configured, so challenges stay on...
      assert Challenge.config().provider == KilnCMS.ChallengeFake

      # ...and a read that fails when a token is checked is unavailable —
      # the bounded fail-open — not "challenges off".
      # The error is logged at most once a minute per node: start this test
      # with that allowance unspent, whatever ran before it.
      KilnCMS.Accounts.ThrottleStore.Local.set(
        :challenge_secret_refused_logged,
        :timer.minutes(1),
        0
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Challenge.verify(Challenge.config(), "pass", :sign_in) ==
                   {:error, {:unavailable, :not_configured}}
        end)

      # Failing open on a bad secret is never silent.
      assert log =~ "could not use its secret key"
      refute log =~ "/nonexistent/kiln-challenge-secret"
      refute_received {:challenge_verify, _, _}
    end

    test "never comes from the database: a site could write that" do
      enable!(secret_key: {:database, %{"encrypted" => "x"}})
      assert Challenge.config().provider == nil
    end
  end

  describe "failures counted against an address" do
    test "only while sign-in is :adaptive" do
      enable!(sign_in: :off)
      ip = client_ip()
      Gate.record_sign_in_failure(context(ip))
      assert failed(ip) == 0

      enable!()
      Gate.record_sign_in_failure(context(ip))
      assert failed(ip) == 1
    end

    test "not at all without an address" do
      enable!()
      assert Gate.record_sign_in_failure(%{}) == :ok
      assert Gate.record_sign_in_success(%{}) == :ok
    end
  end

  describe "a registration" do
    test ":always asks every time, and an admitted one passes" do
      enable!(registration: :always)

      assert Gate.registration(context(client_ip()), nil) == {:refuse, :required}
      assert Gate.registration(context(client_ip()), "fail") == {:refuse, :failed}
      assert Gate.registration(context(client_ip()), "pass") == :ok
      assert_received {:challenge_verify, "pass", opts}
      assert opts[:action] == "register"
    end

    test ":adaptive asks once an address has registered past the threshold" do
      enable!(registration: :adaptive)
      ip = client_ip()

      for _ <- 1..Challenge.threshold(:registration) do
        assert Gate.registration(context(ip), nil) == :ok
      end

      assert Gate.registration(context(ip), nil) == {:refuse, :required}
      assert Gate.registration(context(ip), "pass") == :ok
      assert Gate.registration_preshow?(context(ip))
      refute Gate.registration_preshow?(context(client_ip()))
    end

    test "a simultaneous burst cannot all skip the challenge" do
      enable!(registration: :adaptive)
      ip = client_ip()

      results =
        1..10
        |> Enum.map(fn _ -> Task.async(fn -> Gate.registration(context(ip), nil) end) end)
        |> Task.await_many(10_000)

      assert Enum.count(results, &(&1 == :ok)) == Challenge.threshold(:registration)
    end

    test "fails open while the provider is down — the :register bucket bounds it" do
      enable!(registration: :always)
      assert Gate.registration(context(client_ip()), "down") == :ok
    end

    test "a missing token during a seen outage fails open too" do
      enable!(registration: :always)
      refute Gate.registration(context(client_ip()), nil) == :ok

      Challenge.verify(Challenge.config(), "down", :register)
      assert Gate.registration(context(client_ip()), nil) == :ok
    end

    test ":off asks nothing" do
      enable!(registration: :off)
      assert Gate.registration(context(client_ip()), nil) == :ok
      refute Gate.registration_preshow?(context(client_ip()))
    end
  end
end
