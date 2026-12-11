defmodule KilnCMSWeb.AccountsLiveSignInPauseTest do
  @moduledoc """
  "Lift sign-in pause" on `/editor/accounts/:id` (#2511).

  `async: false`, unlike `AccountsLiveTest`: pausing an account means lowering
  `AccountThrottle`'s budget with `Application.put_env/3`, which is node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  # Some tests make a second site; the console-origin refusal (ADR 0093) would
  # then refuse every platform-admin write, which is not what they test.
  @moduletag :console_host_declared

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.User

  @password "password123456"
  @budget 3

  setup %{conn: conn} do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])
    Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(original, :budget, @budget))
    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)
    KilnCMS.ChallengeFixtures.pin_windows!([:account])

    admin = authed_user(:admin)
    %{conn: log_in(conn, admin), admin: admin}
  end

  defp seeded(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "pause-live-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp authed_user(role) do
    user = seeded(role)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    signed_in
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp pause!(user),
    do: Enum.each(1..@budget, fn _ -> AccountThrottle.consume(to_string(user.email)) end)

  test "a paused account says so, and the button lifts the pause after a confirmation",
       %{conn: conn} do
    subject = seeded(:viewer)
    pause!(subject)

    {:ok, view, html} = live(conn, ~p"/editor/accounts/#{subject.id}")

    assert html =~ "Sign-in paused"
    assert has_element?(view, "#lift-sign-in-pause[data-confirm]")
    refute has_element?(view, "#lift-sign-in-pause[disabled]")
    assert view |> element("#lift-sign-in-pause-hint") |> render() =~ "Sign-in is paused"

    html = view |> element("#lift-sign-in-pause") |> render_click()

    assert html =~ "Sign-in pause lifted."
    refute AccountThrottle.sign_in_paused?(to_string(subject.email))
    refute view |> element("#lift-sign-in-pause-hint") |> render() =~ "Sign-in is paused"
  end

  test "an account that isn't paused can still be reset, and says it wasn't paused",
       %{conn: conn} do
    subject = seeded(:viewer)
    {:ok, view, html} = live(conn, ~p"/editor/accounts/#{subject.id}")

    refute html =~ "Sign-in paused"
    html = view |> element("#lift-sign-in-pause") |> render_click()
    assert html =~ "wasn&#39;t paused"
  end

  test "an account that is not a member of this site has the button off, and says why",
       %{conn: conn} do
    subject = seeded(:viewer)
    site = KilnCMS.OrgFixtures.org("pause-elsewhere")

    # A membership elsewhere makes it no legacy account of the default site.
    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: subject.id,
      organization_id: site.id,
      role: :viewer
    })

    pause!(subject)

    {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

    assert has_element?(view, "#lift-sign-in-pause[disabled]")

    assert view |> element("#lift-sign-in-pause-hint") |> render() =~
             "isn&#39;t a member of this site"

    # A pushed event is refused by the action itself.
    html = render_hook(view, "lift_sign_in_pause", %{})
    assert html =~ "not a member of this site"
    assert AccountThrottle.sign_in_paused?(to_string(subject.email))
  end

  test "pushed on the register, the event is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/editor/accounts")
    assert render_hook(view, "lift_sign_in_pause", %{}) =~ "Accounts"
  end
end
