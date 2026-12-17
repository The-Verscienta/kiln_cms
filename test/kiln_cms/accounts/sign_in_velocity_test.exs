defmodule KilnCMS.Accounts.SignInVelocityTest do
  @moduledoc """
  The deployment-wide failed sign-in signal (`KilnCMS.Accounts.SignInVelocity`)
  and what it raises (`KilnCMS.Security.SignInVelocityAlert`): what is
  counted, what resolves it, which networks it marks, that a marked network
  is only ever asked for a challenge where the gate already applies, and the
  one platform alert per window.

  `async: false`: the signal is off for the suite (`config/test.exs`) and
  turned on here in application env, the challenge configuration and the
  security alerts switch are application env too, and `:trusted_proxies` is
  set by one test. All VM-global.

  The signal's window, and the gate's, are pinned (`pin_windows!/1`): a
  window boundary inside a test would start every count afresh.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import KilnCMS.EnumerationAssertions

  alias AshAuthentication.Errors.AuthenticationFailed
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Errors.ChallengeRequired
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Accounts.User
  alias KilnCMS.Challenge
  alias KilnCMS.Security
  alias KilnCMS.Security.{AlertDispatch, AlertText, SignInVelocityAlert}
  alias KilnCMS.Security.Changes.DeliverAlert
  alias KilnCMS.Test.{BackupSchedules, SecurityAlerts}

  @password "password123456"

  setup do
    velocity!()
    pin_windows!([:velocity, :account, :ip])
    :ok
  end

  defp velocity!(opts \\ []) do
    original = Application.get_env(:kiln_cms, SignInVelocity, [])

    Application.put_env(
      :kiln_cms,
      SignInVelocity,
      original |> Keyword.put(:enabled, true) |> Keyword.merge(opts)
    )

    on_exit(fn -> Application.put_env(:kiln_cms, SignInVelocity, original) end)
  end

  defp email, do: "velocity-#{System.unique_integer([:positive])}@example.com"

  defp user!(address) do
    Ash.Seed.seed!(User, %{
      email: address,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })
  end

  defp context(ip, surface \\ :browser) do
    Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(surface))
  end

  defp sign_in(address, password, ip, surface \\ :browser) do
    AshAuthentication.Strategy.action(
      AshAuthentication.Info.strategy!(User, :password),
      :sign_in,
      %{"email" => address, "password" => password},
      context: context(ip, surface)
    )
  end

  defp refusal({:error, reason}), do: ChallengeRequired.find(reason)
  defp refusal(_ok), do: nil

  # The window the signal counts in now, by the database clock.
  defp window_index do
    %{rows: [[index]]} =
      Repo.query!(
        "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000 / $1::bigint)::bigint",
        [SignInVelocity.threshold(:window)]
      )

    index
  end

  defp instance(bucket),
    do:
      ThrottleStore.window_sum(bucket, ThrottleStore.sharded_keys("instance", 16), window_index()) ||
        0

  defp unresolved_network(network) do
    window = SignInVelocity.threshold(:window)

    ThrottleStore.peek("velocity:net_distinct", network, window) -
      ThrottleStore.peek("velocity:net_released_distinct", network, window)
  end

  defp fail!(identifier, ip), do: SignInVelocity.record_failure(context(ip), identifier)

  describe "what is counted" do
    test "many failures at one address count it once; Bob@ and bob@ are one address" do
      address = email()

      for _ <- 1..3, do: fail!(address, "203.0.113.10")
      fail!(String.upcase(address), "203.0.113.11")
      fail!("  " <> address <> " ", "203.0.113.12")

      assert instance("velocity:distinct") == 1
      assert instance("velocity:failures") == 5
      assert unresolved_network("203.0.113.0/24") == 1
    end

    test "a network is an IPv4 /24 and an IPv6 /56, a mapped address folded to IPv4" do
      assert SignInVelocity.network(context("203.0.113.7")) == "203.0.113.0/24"
      assert SignInVelocity.network(context("::ffff:203.0.113.7")) == "203.0.113.0/24"
      assert SignInVelocity.network(context("2001:db8:1:2::7")) == "2001:db8:1::/56"
      assert SignInVelocity.network(context("2001:db8:1:ff:abcd::9")) == "2001:db8:1::/56"
      assert SignInVelocity.network(context("2001:db8:1:100::9")) == "2001:db8:1:100::/56"
      assert SignInVelocity.network(%{}) == nil
    end

    test "failures across the /64s of one IPv6 /56 are one network" do
      threshold = SignInVelocity.threshold(:network_challenge)

      for n <- 1..threshold,
          do: fail!(email(), "2001:db8:9:#{Integer.to_string(n, 16)}::1")

      assert unresolved_network("2001:db8:9::/56") == threshold
      assert SignInVelocity.network_pressure(context("2001:db8:9:ff::7")) == :challenge
      assert SignInVelocity.network_pressure(context("2001:db8:9:100::7")) == :none
    end

    test "loopback, private, shared address space, unique local and trusted proxies are no network" do
      for ip <- ["127.0.0.1", "::1", "10.1.2.3", "192.168.1.9", "100.64.0.1", "fd00::1"] do
        assert SignInVelocity.network(context(ip)) == nil, ip
      end

      previous = Application.get_env(:kiln_cms, :trusted_proxies)
      Application.put_env(:kiln_cms, :trusted_proxies, ["198.51.100.0/24"])

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, :trusted_proxies, previous),
          else: Application.delete_env(:kiln_cms, :trusted_proxies)
      end)

      assert SignInVelocity.network(context("198.51.100.9")) == nil
      assert SignInVelocity.network(context("198.51.101.9")) == "198.51.101.0/24"
    end

    test "failures from private space are never pressure, but count for the installation" do
      for n <- 1..(SignInVelocity.threshold(:network_challenge) * 2),
          do: fail!(email(), "10.0.0.#{n}")

      assert SignInVelocity.network_pressure(context("10.0.0.1")) == :none
      assert instance("velocity:distinct") == SignInVelocity.threshold(:network_challenge) * 2
    end

    test "nothing is counted while it is off" do
      Application.put_env(:kiln_cms, SignInVelocity, enabled: false)

      assert fail!(email(), "203.0.113.10") == nil
      assert instance("velocity:failures") == 0
      assert SignInVelocity.network_pressure(context("203.0.113.10")) == :none
    end
  end

  describe "resolving a failure" do
    test "is once per address, however many resolve it at once" do
      [first | _] = addresses = for _ <- 1..3, do: email()
      Enum.each(addresses, &fail!(&1, "203.0.113.20"))

      1..8
      |> Enum.map(fn _ -> Task.async(fn -> SignInVelocity.release(first, "203.0.113.21") end) end)
      |> Task.await_many(10_000)

      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 2
      assert unresolved_network("203.0.113.0/24") == 2
    end

    test "counts only for an address that failed: signing in elsewhere hides nothing" do
      fail!(email(), "203.0.113.30")

      for _ <- 1..5, do: SignInVelocity.release(email(), "203.0.113.30")

      assert instance("velocity:released_distinct") == 0
      assert unresolved_network("203.0.113.0/24") == 1
    end

    test "from another network resolves the installation, not the network it failed from" do
      address = email()
      fail!(address, "203.0.113.40")

      SignInVelocity.release(address, "198.51.100.40")

      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 0
      assert unresolved_network("203.0.113.0/24") == 1
      assert unresolved_network("198.51.100.0/24") == 0
    end

    test "a completed password reset resolves it" do
      address = email()
      user = user!(address)
      strategy = AshAuthentication.Info.strategy!(User, :password)

      assert {:error, _} = sign_in(address, "wrong-password", "203.0.113.50")
      assert unresolved_network("203.0.113.0/24") == 1

      {:ok, reset_token} = AshAuthentication.Strategy.Password.reset_token_for(strategy, user)

      assert {:ok, _user} =
               AshAuthentication.Strategy.action(
                 strategy,
                 :reset,
                 %{
                   "reset_token" => reset_token,
                   "password" => "brand-new-password",
                   "password_confirmation" => "brand-new-password"
                 },
                 context: context("203.0.113.51")
               )

      assert unresolved_network("203.0.113.0/24") == 0
      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 0
    end

    test "a second factor that lands resolves it" do
      {user, secret} = KilnCMS.TwoFactorFixtures.enabled_user(role: :editor)
      address = to_string(user.email)

      fail!(address, "203.0.113.60")

      assert {:ok, _} =
               KilnCMS.Accounts.SecondFactor.check(
                 user,
                 KilnCMS.TwoFactorFixtures.current_code(secret),
                 context: context("203.0.113.61")
               )

      assert unresolved_network("203.0.113.0/24") == 0
      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 0
    end

    test "a passkey sign-in resolves it, per network too" do
      user = KilnCMS.PasskeyFixtures.passkey_user()
      {:ok, _} = KilnCMS.PasskeyFixtures.enroll(user, "velocity-cred-#{user.id}")

      fail!(to_string(user.email), "203.0.113.65")
      assert unresolved_network("203.0.113.0/24") == 1

      assert {:ok, _} =
               KilnCMS.Accounts.WebAuthn.authenticate(
                 KilnCMS.Accounts.WebAuthn.authentication_challenge(),
                 KilnCMS.PasskeyFixtures.assertion("velocity-cred-#{user.id}"),
                 context("203.0.113.66")
               )

      assert unresolved_network("203.0.113.0/24") == 0
      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 0
    end

    test "nothing is resolved inside a transaction, where the counters cannot be written" do
      address = email()
      fail!(address, "203.0.113.70")

      Repo.transaction(fn -> SignInVelocity.release(address, "203.0.113.70") end)

      assert unresolved_network("203.0.113.0/24") == 1
    end

    test "forty people behind one network who mistype once and then sign in leave no pressure" do
      enable!()

      for n <- 1..40 do
        address = email()
        user!(address)
        ip = "198.51.100.#{n}"

        assert {:error, _} = sign_in(address, "wrong-password", ip)
        assert {:ok, _} = sign_in(address, @password, ip)
      end

      assert unresolved_network("198.51.100.0/24") == 0
      assert SignInVelocity.network_pressure(context("198.51.100.200")) == :none
      assert SignInVelocity.unresolved(instance("velocity:distinct"), window_index()) == 0

      address = email()
      user!(address)
      assert {:ok, _} = sign_in(address, @password, "198.51.100.201")
    end
  end

  describe "one network failing on many addresses" do
    test "with a provider, the browser is challenged past network_challenge, known and unknown alike" do
      enable!()
      threshold = SignInVelocity.threshold(:network_challenge)

      # A fresh address in the /24 for every attempt, so the per-address axis
      # never fills, and half the addresses tried have accounts.
      for n <- 1..threshold do
        address = email()
        if rem(n, 2) == 0, do: user!(address)
        refute refusal(sign_in(address, "wrong", "203.0.113.#{n}"))
      end

      assert SignInVelocity.network_pressure(context("203.0.113.250")) == :challenge

      known = email()
      user!(known)
      unknown = email()

      assert %ChallengeRequired{reason: :required} =
               refusal(sign_in(known, @password, "203.0.113.251"))

      assert %ChallengeRequired{reason: :required} =
               refusal(sign_in(unknown, @password, "203.0.113.252"))

      # A refused attempt spent nothing of the account's budget.
      assert AccountThrottle.sign_in_attempts(known) == 0

      # Another network is not affected.
      refute refusal(sign_in(email(), "wrong", "198.51.100.1"))
    end

    test "the exempt API door is not challenged, but is counted" do
      enable!()
      threshold = SignInVelocity.threshold(:network_challenge)

      for n <- 1..(threshold * 2) do
        result = sign_in(email(), "wrong", "203.0.113.#{n}", :api)
        refute refusal(result)
        assert {:error, _} = result
      end

      assert unresolved_network("203.0.113.0/24") == threshold * 2
      assert SignInVelocity.network_pressure(context("203.0.113.250")) == :challenge
    end

    test "the API sign-in is not challenged for its network, even with api_sign_in on" do
      enable!(api_sign_in: true)
      threshold = SignInVelocity.threshold(:network_challenge)

      for n <- 1..threshold, do: sign_in(email(), "wrong", "203.0.113.#{n}", :api)
      assert SignInVelocity.network_pressure(context("203.0.113.250")) == :challenge

      known = email()
      user!(known)

      assert {:ok, _} = sign_in(known, @password, "203.0.113.251", :api)
      refute refusal(sign_in(email(), "wrong", "203.0.113.252", :api))

      # The browser sign-in from the same network is asked.
      assert %ChallengeRequired{reason: :required} =
               refusal(sign_in(email(), "wrong", "203.0.113.253"))
    end

    test "with no provider nothing is refused: the failures are only counted" do
      threshold = SignInVelocity.threshold(:network_challenge)
      known = email()
      user!(known)

      for n <- 1..(threshold * 3) do
        result = sign_in(email(), "wrong", "203.0.113.#{n}")
        refute refusal(result)
      end

      assert unresolved_network("203.0.113.0/24") == threshold * 3
      assert {:ok, _} = sign_in(known, @password, "203.0.113.200")
    end

    test "a known and an unknown address are counted with the same work" do
      enable!()
      known = email()
      user!(known)
      unknown = email()

      counted = [
        {ThrottleStore, :hit, 5},
        {ThrottleStore, :count_sharded, 5},
        {ThrottleStore, :peek, 3}
      ]

      {known_result, known_calls} =
        count_calls(fn -> sign_in(known, "wrong", "203.0.113.61") end, counted)

      {unknown_result, unknown_calls} =
        count_calls(fn -> sign_in(unknown, "wrong", "198.51.100.61") end, counted)

      assert known_calls == unknown_calls
      assert refusal(known_result) == nil and refusal(unknown_result) == nil

      assert_indistinguishable(
        fn -> known_result |> elem(1) |> error_kinds() end,
        fn -> unknown_result |> elem(1) |> error_kinds() end,
        [known, unknown]
      )
    end

    test "the per-account budget still holds an account, whatever the networks" do
      original = Application.get_env(:kiln_cms, AccountThrottle, [])
      Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(original, :budget, 5))
      on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)

      address = email()
      user!(address)

      for n <- 1..5, do: sign_in(address, "wrong", "192.0.2.#{n}")

      assert AccountThrottle.sign_in_paused?(address)
      assert {:error, error} = sign_in(address, @password, "198.51.100.99")
      assert error_kinds(error) == [AuthenticationFailed]
    end
  end

  defp error_kinds(%{errors: errors}), do: Enum.flat_map(errors, &error_kinds/1)
  defp error_kinds(%{__struct__: struct}), do: [struct]

  describe "the platform alert" do
    setup do
      SecurityAlerts.enable()

      # `KilnCMS.Security.AlertTrips` is node-wide and keyed on the window's
      # length and index: two tests in the same second would share a pinned
      # window, and the second would find its crossing already seen. A
      # length of this test's own, opened a little earlier, keeps them apart.
      velocity!(
        window:
          KilnCMS.Test.BudgetWindow.fresh_window_ms() -
            rem(System.unique_integer([:positive]), 100_000) - 1
      )

      %{platform: BackupSchedules.platform_admin()}
    end

    defp alert_rows,
      do: Enum.filter(SecurityAlerts.dispatches(), &(&1["kind"] == "sign_in_velocity"))

    defp events(actor) do
      Security.list_instance_events!(actor: actor, page: [limit: 100])
      |> then(fn
        %{results: results} -> results
        list -> list
      end)
      |> Enum.filter(&(&1.type == :sign_in_velocity_exceeded))
    end

    defp fail_and_check!(identifier, ip),
      do: identifier |> fail!(ip) |> SignInVelocityAlert.check()

    test "unresolved addresses past instance_distinct raise one event and one alert per window, however many cross at once",
         ctx do
      velocity!(instance_distinct: 5)

      1..16
      |> Enum.map(fn n ->
        Task.async(fn -> fail_and_check!(email(), "203.0.#{n}.9") end)
      end)
      |> Task.await_many(30_000)

      for n <- 1..4, do: fail_and_check!(email(), "198.51.100.#{n}")

      assert [event] = events(ctx.platform)
      assert event.actor_id == nil and event.ip == nil
      assert event.metadata["challenge"] == "no_provider"
      assert event.metadata["window_minutes"] == div(SignInVelocity.threshold(:window), 60_000)
      assert event.metadata["distinct"] >= 5
      assert is_integer(event.metadata["failures"])

      assert [raw] = alert_rows()
      assert raw["channel"] == "platform"
      assert raw["scope"] == "platform"
    end

    test "says whether a marked sign-in is challenged on every door, only in the browser, or not at all" do
      assert SignInVelocityAlert.challenge() == "no_provider"

      enable!()
      assert SignInVelocityAlert.challenge() == "api_exempt"

      enable!(api_sign_in: true)
      assert SignInVelocityAlert.challenge() == "enforced"

      enable!(sign_in: :off, api_sign_in: true)
      assert SignInVelocityAlert.challenge() == "no_provider"
    end

    test "the event names the challenge configuration in effect", ctx do
      enable!()
      velocity!(instance_distinct: 3)

      for n <- 1..3, do: fail_and_check!(email(), "203.0.113.#{n}")

      assert [%{metadata: %{"challenge" => "api_exempt"}}] = events(ctx.platform)
    end

    test "resolved addresses do not count towards it", ctx do
      velocity!(instance_distinct: 3)
      first = email()
      fail_and_check!(first, "203.0.113.1")
      SignInVelocity.release(first, "203.0.113.1")
      fail_and_check!(email(), "203.0.113.2")
      fail_and_check!(email(), "203.0.113.3")

      assert events(ctx.platform) == []

      fail_and_check!(email(), "203.0.113.4")
      assert [%{metadata: %{"distinct" => 3}}] = events(ctx.platform)
    end

    test "instance_failures alone raises it, without a distinct count", ctx do
      velocity!(instance_failures: 6)
      address = email()

      for _ <- 1..5, do: fail_and_check!(address, "203.0.113.9")
      assert events(ctx.platform) == []

      fail_and_check!(address, "203.0.113.9")
      assert [event] = events(ctx.platform)
      assert event.metadata["failures"] == 6
      refute Map.has_key?(event.metadata, "distinct")
      assert [%{"threshold_count" => 6}] = alert_rows()
    end

    test "past instance_failures with distinct addresses under their threshold, the alert counts failures",
         ctx do
      velocity!(instance_failures: 6, instance_distinct: 50)

      for n <- 1..6, do: fail_and_check!(email(), "203.0.113.#{n}")

      assert [event] = events(ctx.platform)
      refute Map.has_key?(event.metadata, "distinct")
      assert [%{"threshold_count" => 6}] = alert_rows()
    end

    test "one alert per alert window: a new counting window records the event, not the alert",
         ctx do
      # Two counting windows, each a distinct window number, inside one longer
      # alert window; no boundary of any of them can fall inside this test
      # (`fresh_window_ms/1`). The offsets keep the lengths this test's own.
      offset = 1_000 + rem(System.unique_integer([:positive]), 100_000)
      alert_window = KilnCMS.Test.BudgetWindow.fresh_window_ms(2) - 500

      velocity!(
        instance_distinct: 3,
        window: KilnCMS.Test.BudgetWindow.fresh_window_ms(0) - offset,
        alert_window: alert_window
      )

      assert SignInVelocityAlert.alert_window() == alert_window

      for n <- 1..3, do: fail_and_check!(email(), "203.0.113.#{n}")
      assert [_event] = events(ctx.platform)
      assert [_alert] = alert_rows()

      velocity!(window: KilnCMS.Test.BudgetWindow.fresh_window_ms(1) - offset)
      for n <- 1..3, do: fail_and_check!(email(), "198.51.100.#{n}")

      assert [_, _] = events(ctx.platform)
      assert [_alert] = alert_rows()
    end

    test "the alert window is an hour, or the counting window when that is longer" do
      velocity!(window: :timer.minutes(15), alert_window: nil)
      assert SignInVelocityAlert.alert_window() == :timer.hours(1)

      velocity!(window: :timer.hours(2))
      assert SignInVelocityAlert.alert_window() == :timer.hours(2)
    end

    test "is raised through the sign-in action, and links to the instance log", ctx do
      velocity!(instance_distinct: 3)

      for n <- 1..3, do: sign_in(email(), "wrong", "203.0.113.#{n}")

      assert [_event] = events(ctx.platform)
      assert [raw] = alert_rows()

      %{data: data, bell: bell} = DeliverAlert.build_plan(dispatch(raw), :alert)
      assert ctx.platform.id in Enum.map(bell, & &1.id)
      assert data.console_url =~ "/editor/instance-security-log"

      assert AlertText.headline(AlertText.details(data)) ==
               "Failed sign-ins on many accounts across the installation"

      KilnCMS.Security.AlertMail.deliver!(ctx.platform, data, false)
      Oban.drain_queue(queue: :mail, with_recursion: true)
      assert_received {:email, %{html_body: html}}
      assert html =~ "/editor/instance-security-log"
      assert html =~ "Open the instance security log"
    end

    test "turned off by a platform admin, the event is still recorded and no alert claimed",
         ctx do
      velocity!(instance_distinct: 3)

      Security.save_platform_alert_settings!(%{disabled_kinds: ["sign_in_velocity"]},
        actor: ctx.platform
      )

      for n <- 1..3, do: fail_and_check!(email(), "203.0.113.#{n}")

      assert [_event] = events(ctx.platform)
      assert alert_rows() == []
    end
  end

  defp dispatch(raw) do
    %AlertDispatch{
      id: raw["id"],
      scope: raw["scope"],
      kind: raw["kind"],
      channel: :platform,
      org_id: raw["org_id"],
      window_index: raw["window_index"],
      window_started_at: utc(raw["window_started_at"]),
      window_ends_at: utc(raw["window_ends_at"]),
      notice: raw["notice"],
      inserted_at: utc(raw["inserted_at"])
    }
  end

  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
end
