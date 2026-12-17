defmodule KilnCMSWeb.KnownDeviceSignInTest do
  @moduledoc """
  The known-device cookie at the browser doors while sign-ins are under
  crowd pressure (`KilnCMS.Challenge.Gate`): the sign-in page's LiveView, the
  no-JavaScript form POST, and whether the page draws the widget before the
  first submit. Under network pressure and under installation-wide pressure.

  `async: false`: the failed sign-in signal is off for the suite and turned
  on here in application env, as is the challenge configuration; this node's
  reading of installation-wide pressure is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import KilnCMS.EnumerationAssertions
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.User
  alias KilnCMSWeb.KnownDeviceCookie

  @password "password123456"
  @cookie KnownDeviceCookie.name()
  @sign_in_form "form[action='/auth/user/password/sign_in']"
  @asked "Complete the human-verification check below, then sign in again."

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

  defp email, do: "kds-#{System.unique_integer([:positive])}@example.com"

  defp user!(address \\ email()) do
    Ash.Seed.seed!(User, %{
      email: address,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })
  end

  defp cookie!(user) do
    {:ok, raw} =
      KnownDevice.mint(nil, user, Accounts.default_org_id(), KnownDeviceCookie.secret_key_base())

    raw
  end

  # A browser in the pressured /24, a fresh address each time, so neither the
  # address axis nor the router's per-address limit fills.
  defp browser(raw \\ nil) do
    address = {203, 0, 113, 100 + rem(System.unique_integer([:positive]), 150)}

    %Plug.Conn{} =
      conn = Plug.Test.put_peer_data(build_conn(), %{address: address, port: 111, ssl_cert: nil})

    conn = %Plug.Conn{conn | remote_ip: address}
    if raw, do: put_req_cookie(conn, @cookie, raw), else: conn
  end

  defp fail!(identifier, ip) do
    SignInVelocity.record_failure(%{security_request: %{ip: ip, user_agent: nil}}, identifier)
  end

  defp pressure!(:network) do
    for n <- 1..SignInVelocity.threshold(:network_challenge),
        do: fail!(email(), "203.0.113.#{n}")
  end

  defp pressure!(:instance) do
    velocity!(instance_distinct: 3)
    for net <- ["198.51.100.9", "192.0.2.9", "203.0.1.9"], do: fail!(email(), net)
    assert SignInVelocity.instance_pressure() == :challenge
  end

  defp widget?(html), do: html =~ ~s(phx-hook="Challenge")

  defp live_sign_in(conn, address, password) do
    {:ok, view, _html} = live(conn, ~p"/sign-in")

    view
    |> form(@sign_in_form, user: %{email: address, password: password})
    |> render_submit()
  end

  defp post_sign_in(conn, address, password) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> post(~p"/auth/user/password/sign_in", %{
      "user" => %{"email" => address, "password" => password}
    })
  end

  for kind <- [:network, :instance] do
    describe "#{kind} pressure" do
      setup do
        pressure!(unquote(kind))
        :ok
      end

      test "the LiveView asks a fresh browser and not one that signed in to the address before" do
        user = user!()
        address = to_string(user.email)

        assert live_sign_in(browser(), address, @password) =~ @asked

        html = live_sign_in(browser(cookie!(user)), address, @password)
        refute html =~ @asked
        assert AccountThrottle.sign_in_attempts(address) == 0
      end

      test "the LiveView asks a browser whose cookie names another account" do
        raw = cookie!(user!())
        other = to_string(user!().email)

        assert live_sign_in(browser(raw), other, @password) =~ @asked
      end

      test "the form POST asks a fresh browser and not one that signed in to the address before" do
        user = user!()
        address = to_string(user.email)

        assert redirected_to(post_sign_in(browser(), address, @password)) ==
                 "/sign-in?challenge=1"

        signed_in = post_sign_in(browser(cookie!(user)), address, @password)
        refute redirected_to(signed_in) =~ "challenge"
      end

      test "the form POST matches the address as typed: Bob@ with a cookie for bob@" do
        user = user!("bob-#{System.unique_integer([:positive])}@example.com")
        typed = user.email |> to_string() |> String.capitalize()

        refute redirected_to(post_sign_in(browser(cookie!(user)), typed, @password)) =~
                 "challenge"
      end

      test "the form POST asks a browser whose cookie was voided by a password change" do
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

        assert redirected_to(
                 post_sign_in(browser(raw), to_string(user.email), "a-new-password-4711")
               ) ==
                 "/sign-in?challenge=1"
      end

      test "the page draws the widget first only for a browser with no entry for this site" do
        {:ok, _view, fresh} = live(browser(), ~p"/sign-in")
        assert widget?(fresh)

        {:ok, _view, known} = live(browser(cookie!(user!())), ~p"/sign-in")
        refute widget?(known)
      end

      test "whose cookie it is changes nothing on the page" do
        [first, second] = [user!(), user!()]

        assert_indistinguishable(
          fn -> elem(live(browser(cookie!(first)), ~p"/sign-in"), 2) end,
          fn -> elem(live(browser(cookie!(second)), ~p"/sign-in"), 2) end,
          []
        )
      end

      test "a cookie for one account: a known and an unknown address redirect alike" do
        raw = cookie!(user!())
        known = to_string(user!().email)
        unknown = email()

        seen =
          assert_indistinguishable(
            fn -> post_sign_in(browser(raw), known, "wrong") end,
            fn -> post_sign_in(browser(raw), unknown, "wrong") end,
            [known, unknown]
          )

        assert seen.headers == [{"location", "/sign-in?challenge=1"}]
      end

      test "a cookie for one account: another address is answered as with no cookie" do
        raw = cookie!(user!())
        other = to_string(user!().email)

        seen =
          assert_indistinguishable(
            fn -> post_sign_in(browser(raw), other, "wrong") end,
            fn -> post_sign_in(browser(), other, "wrong") end,
            [other]
          )

        assert seen.headers == [{"location", "/sign-in?challenge=1"}]
      end

      test "a cookie for one account: the LiveView renders a known and an unknown address alike" do
        raw = cookie!(user!())
        known = to_string(user!().email)
        unknown = email()

        html =
          assert_indistinguishable(
            fn -> live_sign_in(browser(raw), known, "wrong") end,
            fn -> live_sign_in(browser(raw), unknown, "wrong") end,
            [known, unknown]
          )

        assert html =~ @asked
      end
    end
  end
end
