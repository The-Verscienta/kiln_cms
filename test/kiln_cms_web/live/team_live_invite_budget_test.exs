defmodule KilnCMSWeb.TeamLiveInviteBudgetTest do
  @moduledoc """
  Team names the per-sender invitation budget (#2451) when a platform admin
  hits it, rather than showing the raw exception text, and the platform
  admins' per-address budget in its own words.

  `async: false`: it narrows `KilnCMS.Accounts.AccountThrottle`'s
  `invitation_sender_budget` (and the per-address budget) with
  `Application.put_env`, which every concurrent test would see.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.User

  @moduletag :capture_log
  @password "password123456"

  setup do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])

    Application.put_env(
      :kiln_cms,
      AccountThrottle,
      Keyword.put(original, :invitation_sender_budget, 1)
    )

    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)
  end

  test "a platform admin over the per-sender budget is told so by name", %{conn: conn} do
    email = "team-budget-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    on_exit(fn -> AccountThrottle.forget_invitation_sender(admin.id) end)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    {:ok, view, _html} = live(conn, ~p"/editor/team")

    invite = fn ->
      view
      |> form("#add-member-form", %{
        "member" => %{"email" => "to-#{System.unique_integer([:positive])}@example.com"}
      })
      |> render_submit()
    end

    assert invite.() =~ "Invitation sent to"
    html = invite.()
    assert html =~ "sent too many invitations in the last hour"
    refute html =~ "you have sent too many invitations in the last hour —"
  end

  test "a platform admin over the address's budget is told so in the platform wording",
       %{conn: conn} do
    Application.put_env(
      :kiln_cms,
      AccountThrottle,
      Keyword.merge(Application.get_env(:kiln_cms, AccountThrottle, []),
        invitation_sender_budget: 10,
        mail_budget: 1
      )
    )

    KilnCMS.ChallengeFixtures.pin_windows!([:mail])

    email = "team-addr-budget-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    to = "team-addr-to-#{System.unique_integer([:positive])}@example.com"

    on_exit(fn ->
      AccountThrottle.forget_invitation_sender(admin.id)
      AccountThrottle.reset(to)
    end)

    {:ok, view, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/team")

    assert view
           |> form("#add-member-form", %{"member" => %{"email" => to}})
           |> render_submit() =~ "Invitation sent to"

    [invitation] =
      KilnCMS.Accounts.list_invitations!(authorize?: false, query: [filter: [email: to]])

    # The resend is the address's second invitation, over its budget of one.
    html =
      view
      |> element("#invitation-#{invitation.id} [phx-click='resend_invitation']")
      |> render_click()

    assert html =~
             "That address has been sent too many invitations in the last hour. Try again later."

    refute html =~ "This site has sent that address"
  end
end
