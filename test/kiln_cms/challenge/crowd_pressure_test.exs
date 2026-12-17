defmodule KilnCMS.Challenge.CrowdPressureTest do
  @moduledoc """
  Crowd pressure at the human-verification gate (`KilnCMS.Challenge.Gate`):
  a client network, or the whole installation, with many failed sign-ins
  across many accounts asks the browser sign-in for a challenge, and a
  browser whose known-device cookie (`KilnCMS.Accounts.KnownDevice`) names
  the address typed is not asked for it. Also what the API sign-in reads of
  it, and what a check this node could not run does to an attempt asked for
  one only because of it.

  `async: false`: the failed sign-in signal is off for the suite
  (`config/test.exs`) and turned on here in application env, the challenge
  configuration is application env, and this node's reading of
  installation-wide pressure is VM-global.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import KilnCMS.EnumerationAssertions

  alias AshAuthentication.Errors.AuthenticationFailed
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Errors.ChallengeRequired
  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Accounts.User
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.KnownDeviceCookie

  @password "password123456"

  # A name no task supervisor runs under: every check is one this node could
  # not run (`{:overloaded, :busy}`).
  @not_running __MODULE__.NotRunning

  setup do
    velocity!(cache_ms: 0)
    pin_windows!([:velocity, :account, :ip])
    SignInVelocity.reset_cache()
    on_exit(&SignInVelocity.reset_cache/0)
    enable!()
    :ok
  end

  defp velocity!(opts) do
    original = Application.get_env(:kiln_cms, SignInVelocity, [])

    Application.put_env(
      :kiln_cms,
      SignInVelocity,
      original |> Keyword.put(:enabled, true) |> Keyword.merge(opts)
    )

    on_exit(fn -> Application.put_env(:kiln_cms, SignInVelocity, original) end)
  end

  defp email, do: "crowd-#{System.unique_integer([:positive])}@example.com"

  defp user!(address \\ email()) do
    Ash.Seed.seed!(User, %{
      email: address,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })
  end

  defp cookie!(user, org_id \\ Accounts.default_org_id()) do
    {:ok, raw} = KnownDevice.mint(nil, user, org_id, KnownDeviceCookie.secret_key_base())
    raw
  end

  # A fresh address in the pressured /24 for every attempt, so the address
  # axis never fills by accident.
  defp ip, do: "203.0.113.#{100 + rem(System.unique_integer([:positive]), 150)}"

  defp context(ip, opts \\ []) do
    extra =
      case Keyword.get(opts, :cookie) do
        nil -> %{}
        raw -> %{known_device_cookie: raw}
      end

    %{security_request: %{ip: ip, user_agent: nil}}
    |> Map.put(Recorder.tenant_key(), Keyword.get(opts, :org, Accounts.default_org_id()))
    |> Map.merge(Challenge.context(Keyword.get(opts, :surface, :browser), extra))
  end

  defp sign_in(address, password, ip, opts \\ []) do
    params =
      case Keyword.get(opts, :token) do
        nil -> %{"email" => address, "password" => password}
        token -> %{"email" => address, "password" => password, "challenge_token" => token}
      end

    AshAuthentication.Strategy.action(
      AshAuthentication.Info.strategy!(User, :password),
      :sign_in,
      params,
      context: context(ip, opts)
    )
  end

  # What a caller sees of a refused sign-in: the kinds of error, and why a
  # challenge was asked for, if one was.
  defp seen({:error, error} = result) do
    {error_kinds(error), with(%ChallengeRequired{reason: reason} <- refusal(result), do: reason)}
  end

  defp refusal({:error, reason}), do: ChallengeRequired.find(reason)
  defp refusal(_ok), do: nil

  defp error_kinds(%{errors: errors}), do: Enum.flat_map(errors, &error_kinds/1)
  defp error_kinds(%{__struct__: struct}), do: [struct]

  defp fail!(identifier, ip),
    do: SignInVelocity.record_failure(context(ip), identifier)

  # Pressure of each kind, with nothing else spent: the network axis from one
  # /24 failing on `network_challenge` addresses, and the installation from
  # three networks failing once each, none of them near its own threshold.
  defp pressure!(:network) do
    for n <- 1..SignInVelocity.threshold(:network_challenge),
        do: fail!(email(), "203.0.113.#{n}")

    assert SignInVelocity.network_pressure(context(ip())) == :challenge
  end

  defp pressure!(:instance) do
    velocity!(instance_distinct: 3)
    for net <- ["198.51.100.9", "192.0.2.9", "203.0.1.9"], do: fail!(email(), net)

    assert SignInVelocity.instance_pressure() == :challenge
    assert SignInVelocity.network_pressure(context(ip())) == :none
  end

  defp spend_account(address),
    do:
      for(
        _ <- 1..Challenge.threshold(:account),
        do: AccountThrottle.spend_free_attempt(address, Challenge.threshold(:account))
      )

  defp spend_ip(ip),
    do:
      for(
        _ <- 1..Challenge.threshold(:ip),
        do:
          ThrottleStore.hit(
            "challenge:free_signin_ip",
            Gate.address_key(ip),
            Challenge.threshold(:ip_window),
            1_000_000
          )
      )

  defp listen_for_velocity! do
    handler = "crowd-velocity-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach(
      handler,
      [:kiln_cms, :sign_in, :velocity],
      fn _event, _measurements, metadata, _config -> send(test, {:velocity, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  for kind <- [:network, :instance] do
    describe "#{kind} pressure, and the known-device cookie" do
      setup do
        pressure!(unquote(kind))
        :ok
      end

      test "a fresh browser is asked; one that signed in to the address before is not" do
        user = user!()
        raw = cookie!(user)

        assert Gate.sign_in(context(ip()), user.email, nil) == {:refuse, :required}
        assert Gate.sign_in(context(ip(), cookie: raw), user.email, nil) == :ok
        assert {:ok, _} = sign_in(to_string(user.email), @password, ip(), cookie: raw)
      end

      test "the address is matched as the limits key it: Bob@ with a cookie for bob@" do
        user = user!("bob-#{System.unique_integer([:positive])}@example.com")
        raw = cookie!(user)
        typed = user.email |> to_string() |> String.capitalize()

        assert typed != to_string(user.email)
        assert Gate.sign_in(context(ip(), cookie: raw), typed, nil) == :ok
      end

      test "a cookie for one account does not lift it for another, known or not" do
        raw = cookie!(user!())
        other = user!()

        assert Gate.sign_in(context(ip(), cookie: raw), other.email, nil) == {:refuse, :required}
        assert Gate.sign_in(context(ip(), cookie: raw), email(), nil) == {:refuse, :required}
      end

      test "a cookie voided by a password change is asked" do
        user = user!()
        raw = cookie!(user)

        assert {:ok, _} =
                 Accounts.change_password(
                   user,
                   %{
                     current_password: @password,
                     password: "a-new-password-4711",
                     password_confirmation: "a-new-password-4711"
                   },
                   actor: user
                 )

        assert Gate.sign_in(context(ip(), cookie: raw), user.email, nil) == {:refuse, :required}
      end

      test "a cookie from another site is asked" do
        user = user!()
        raw = cookie!(user)
        site = KilnCMS.OrgFixtures.org("crowd-site")

        assert Gate.sign_in(context(ip(), cookie: raw, org: site.id), user.email, nil) ==
                 {:refuse, :required}
      end

      test "the account and the address allowances still ask, cookie or not" do
        user = user!()
        raw = cookie!(user)

        spend_account(to_string(user.email))
        assert Gate.sign_in(context(ip(), cookie: raw), user.email, nil) == {:refuse, :required}

        other = user!()
        spent = ip()
        spend_ip(spent)

        assert Gate.sign_in(context(spent, cookie: cookie!(other)), other.email, nil) ==
                 {:refuse, :required}
      end

      test "says which signal asked, and when a cookie lifted it" do
        listen_for_velocity!()
        user = user!()
        raw = cookie!(user)
        event = unquote(:"#{kind}_pressure")

        Gate.sign_in(context(ip()), user.email, nil)
        assert_received {:velocity, %{event: ^event}}

        Gate.sign_in(context(ip(), cookie: raw), user.email, nil)
        assert_received {:velocity, %{event: :known_device, axis: unquote(kind)}}
        refute_received {:velocity, %{event: ^event}}
      end

      test "the page shows the widget first unless the browser carries an entry for this site" do
        raw = cookie!(user!())
        site = KilnCMS.OrgFixtures.org("crowd-preshow")

        assert Gate.sign_in_preshow?(context(ip()))
        refute Gate.sign_in_preshow?(context(ip(), cookie: raw))
        assert Gate.sign_in_preshow?(context(ip(), cookie: raw, org: site.id))
        assert Gate.sign_in_preshow?(context(ip(), cookie: "not-a-cookie"))

        spent = ip()
        spend_ip(spent)
        assert Gate.sign_in_preshow?(context(spent, cookie: raw))
      end

      test "a cookie for one account costs the same with a known or an unknown address" do
        holder = user!()
        raw = cookie!(holder)
        known = to_string(user!().email)
        unknown = email()

        {known_result, known_calls} =
          count_calls(fn -> sign_in(known, "wrong", ip(), cookie: raw) end, counted())

        {unknown_result, unknown_calls} =
          count_calls(fn -> sign_in(unknown, "wrong", ip(), cookie: raw) end, counted())

        assert known_calls == unknown_calls
        assert known_calls[{KnownDevice, :load_stamp, 1}] == 0
        assert known_calls[{Plug.Crypto, :decrypt, 4}] == 1
        assert %ChallengeRequired{} = refusal(known_result)

        assert_indistinguishable(
          fn -> seen(known_result) end,
          fn -> seen(unknown_result) end,
          [known, unknown]
        )
      end

      test "a cookie for one account costs another address what no cookie costs" do
        raw = cookie!(user!())
        other = to_string(user!().email)

        {with_cookie, with_calls} =
          count_calls(fn -> sign_in(other, "wrong", ip(), cookie: raw) end, counted())

        {without_cookie, without_calls} =
          count_calls(fn -> sign_in(other, "wrong", ip()) end, counted())

        assert with_calls == without_calls
        assert with_calls[{Plug.Crypto, :decrypt, 4}] == 1
        assert with_calls[{KnownDevice, :load_stamp, 1}] == 0

        assert {[AuthenticationFailed], :required} =
                 assert_indistinguishable(
                   fn -> seen(with_cookie) end,
                   fn -> seen(without_cookie) end,
                   [other]
                 )
      end
    end
  end

  defp counted,
    do: [
      {ThrottleStore, :hit, 5},
      {ThrottleStore, :peek, 3},
      {ThrottleStore, :count_sharded, 5},
      {Plug.Crypto, :decrypt, 4},
      {KnownDevice, :load_stamp, 1},
      {Ash, :get, 3}
    ]

  describe "the API sign-in" do
    test "is never asked for installation-wide pressure, whether api_sign_in is on or off" do
      pressure!(:instance)

      for api? <- [true, false] do
        enable!(api_sign_in: api?)
        address = email()

        assert Gate.sign_in(context(ip(), surface: :api), address, nil) == :ok
        assert {:ok, _} = sign_in(to_string(user!().email), @password, ip(), surface: :api)
      end

      refute_received {:challenge_verify, _, _}
    end

    test "from IPv6, is asked for its /56's pressure only while api_sign_in is on" do
      for n <- 1..SignInVelocity.threshold(:network_challenge),
          do: fail!(email(), "2001:db8:42:#{n}::1")

      # Inside the same /56: the fourth group's first byte stays 00.
      v6 = fn ->
        "2001:db8:42:#{Integer.to_string(0x20 + rem(System.unique_integer([:positive]), 0xD0), 16)}::9"
      end

      enable!(api_sign_in: false)
      assert Gate.sign_in(context(v6.(), surface: :api), email(), nil) == :ok

      enable!(api_sign_in: true)
      assert Gate.sign_in(context(v6.(), surface: :api), email(), nil) == {:refuse, :required}

      user = user!()

      assert %ChallengeRequired{reason: :required} =
               refusal(sign_in(to_string(user.email), @password, v6.(), surface: :api))

      # A network under no pressure is not asked.
      assert Gate.sign_in(context("2001:db8:43::9", surface: :api), email(), nil) == :ok
    end

    test "from IPv4, is never asked for its /24's pressure: a /24 is often shared" do
      pressure!(:network)
      enable!(api_sign_in: true)

      assert Gate.sign_in(context(ip(), surface: :api), email(), nil) == :ok
      assert {:ok, _} = sign_in(to_string(user!().email), @password, ip(), surface: :api)

      # The browser from the same /24 still is.
      assert Gate.sign_in(context(ip()), email(), nil) == {:refuse, :required}
    end
  end

  describe "a check this node could not run" do
    setup do
      pressure!(:network)
      enable!(task_supervisor: @not_running)
      :ok
    end

    test "admits an attempt asked for one only by crowd pressure, to the password check" do
      user = user!()
      address = to_string(user.email)

      assert Gate.sign_in(context(ip()), address, "junk-token") == :ok

      # The account's own budget is charged for it as for any admitted attempt.
      assert {:error, error} = sign_in(address, "wrong", ip(), token: "junk-token")
      assert error_kinds(error) == [AuthenticationFailed]
      assert AccountThrottle.sign_in_attempts(address) == 1
    end

    test "stops admitting once the client address has failed ip_closed_after times" do
      closed = ip()

      for _ <- 1..Challenge.threshold(:ip_closed_after),
          do: Gate.record_sign_in_failure(context(closed))

      assert Gate.sign_in(context(closed), email(), "junk-token") == {:refuse, :unavailable}
    end

    test "still refuses an attempt the account's allowance asked for" do
      address = email()
      spend_account(address)

      assert Gate.sign_in(context(ip()), address, "junk-token") == {:refuse, :unavailable}
    end

    test "still refuses an attempt the address's allowance asked for" do
      spent = ip()
      spend_ip(spent)

      assert Gate.sign_in(context(spent), email(), "junk-token") == {:refuse, :unavailable}
    end
  end
end
