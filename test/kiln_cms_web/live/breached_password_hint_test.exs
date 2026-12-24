defmodule KilnCMSWeb.BreachedPasswordHintTest do
  @moduledoc """
  The breached-password hint under every box where someone chooses a new
  password: `/register`, the reset link's form and an invitation (#2410), the
  change-password form in account settings and `/setup` (#3803).

  What it must not do is tell anyone about an account or a password: the text
  depends only on the form (and, on an invitation, the tier the page already
  names) and on the deployment's switch, never on a lookup or the account's
  tier. So these tests pin the exact sentence per form, and that it is absent
  when the operator has switched the check off.

  `async: false`: `enable!/2` edits application env, which is node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.BreachedPasswordFixtures, only: [enable!: 2, ok: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMSWeb.AuthPasswordInput

  @moduletag :capture_log

  @flagged "Passwords found in known public data breaches may be flagged, so choose one you don&#39;t use anywhere else."
  @refused "Passwords found in known public data breaches may be flagged or refused, so choose one you don&#39;t use anywhere else."

  defp check_on!, do: enable!(&ok(&1, ""), [])

  describe "the register form" do
    test "says a breached password may be flagged, never refused, and links it to the box", %{
      conn: conn
    } do
      check_on!()
      {:ok, view, html} = live(conn, ~p"/register")

      assert has_element?(view, "[data-breach-hint]")
      assert html =~ @flagged
      refute html =~ @refused

      # The hint is announced with the password box, not the confirmation.
      [id] = view |> element("[data-breach-hint]") |> render() |> attr_values("id")
      assert has_element?(view, ~s(input[type=password][aria-describedby="#{id}"]))
      assert html |> String.split(~s(aria-describedby="#{id}")) |> length() == 2
    end

    test "is silent when the operator has switched the check off", %{conn: conn} do
      # Off in the suite by default (`config/test.exs`).
      {:ok, view, html} = live(conn, ~p"/register")

      refute has_element?(view, "[data-breach-hint]")
      refute html =~ "public data breaches"
      refute html =~ "-breach-hint"
    end
  end

  describe "the reset form" do
    # `AuthResetForm` passes `refusable={true}` as a literal and reads the
    # token only on submit, so the wording cannot follow the account behind it.
    test "says a breached password may be flagged or refused, and links it to the box", %{
      conn: conn
    } do
      check_on!()
      {:ok, view, html} = live(conn, ~p"/password-reset/not-a-real-token")

      assert html =~ @refused
      [id] = view |> element("[data-breach-hint]") |> render() |> attr_values("id")
      assert has_element?(view, ~s(input[type=password][aria-describedby="#{id}"]))
      assert html |> String.split(~s(aria-describedby="#{id}")) |> length() == 2
    end

    test "is silent when the operator has switched the check off", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/password-reset/not-a-real-token")

      refute has_element?(view, "[data-breach-hint]")
    end
  end

  describe "an invitation" do
    defp invite!(role) do
      admin =
        Ash.Seed.seed!(User, %{
          email: "hint-sender-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("sender-password-123"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      invitation =
        Accounts.invite_to_org!(
          %{
            organization_id: Accounts.default_org_id(),
            email: "hint-invitee-#{System.unique_integer([:positive])}@example.com",
            role: role
          },
          actor: admin
        )

      invitation.__metadata__.token
    end

    test "for an editor says flagged", %{conn: conn} do
      check_on!()
      {:ok, view, html} = live(conn, ~p"/auth/invite/#{invite!(:editor)}")

      assert has_element?(view, "#invite-breach-hint")
      assert has_element?(view, ~s(#invite-password[aria-describedby~="invite-breach-hint"]))
      assert html =~ @flagged
      refute html =~ @refused
    end

    # An admin invitation on a Block site is the one anonymous path where a
    # password is refused; the page names the tier already.
    test "for an admin says flagged or refused", %{conn: conn} do
      check_on!()
      {:ok, view, html} = live(conn, ~p"/auth/invite/#{invite!(:admin)}")

      assert has_element?(view, "#invite-breach-hint")
      assert html =~ @refused
    end

    # Taking over an unconfirmed account sets the password on an account that
    # exists, held to the policy of any site it administers, so it may be refused.
    test "taking over an unconfirmed account says flagged or refused", %{conn: conn} do
      check_on!()
      token = invite!(:editor)
      %{email: email} = KilnCMS.Accounts.Invitations.peek(token)

      Ash.Seed.seed!(User, %{
        email: to_string(email),
        hashed_password: Bcrypt.hash_pwd_salt("squatter-password-123"),
        confirmed_at: nil,
        role: :viewer
      })

      {:ok, _view, html} = live(conn, ~p"/auth/invite/#{token}")

      assert html =~ "An unconfirmed account was already started with this address."
      assert html =~ @refused
    end

    test "is silent when the operator has switched the check off", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/auth/invite/#{invite!(:editor)}")

      refute has_element?(view, "#invite-breach-hint")
    end
  end

  describe "the change-password form in account settings" do
    @password "password123456"

    defp authed_user(role) do
      email = "hint-settings-#{System.unique_integer([:positive])}@example.com"

      Ash.Seed.seed!(User, %{
        email: email,
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: role
      })

      {:ok, user} =
        User
        |> AshAuthentication.Info.strategy!(:password)
        |> AshAuthentication.Strategy.action(
          :sign_in,
          %{"email" => email, "password" => @password},
          []
        )

      user
    end

    defp log_in(conn, user) do
      conn
      |> main_host_conn()
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
    end

    # The same sentence for each tier: it must not follow the account's.
    test "says flagged or refused, whatever the account's tier", %{conn: conn} do
      check_on!()

      for role <- [:editor, :admin] do
        {:ok, view, html} =
          conn |> log_in(authed_user(role)) |> live(~p"/editor/settings")

        assert has_element?(view, "#password-form #settings-breach-hint")
        assert html =~ @refused
        refute html =~ @flagged

        # Announced with the new-password box, and with no other.
        assert view
               |> element("#password-form")
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([aria-describedby~="settings-breach-hint"]))
               |> LazyHTML.attribute("name") == ["user[password]"]
      end
    end

    test "is silent when the operator has switched the check off", %{conn: conn} do
      {:ok, view, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert has_element?(view, "#password-form")
      refute has_element?(view, "[data-breach-hint]")
      refute html =~ "settings-breach-hint"
    end
  end

  describe "the first-run setup" do
    test "says flagged or refused, linked to the password box only", %{conn: conn} do
      check_on!()
      {:ok, view, html} = live(conn, ~p"/setup")

      assert has_element?(view, "#setup-admin-form #setup-breach-hint")
      assert html =~ @refused

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([aria-describedby~="setup-breach-hint"]))
             |> LazyHTML.attribute("id") == ["setup-admin-password"]
    end

    test "is silent when the operator has switched the check off", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/setup")

      assert has_element?(view, "#setup-admin-password")
      refute has_element?(view, "[data-breach-hint]")
      refute html =~ "setup-breach-hint"
    end
  end

  defp attr_values(html, attr) do
    html |> LazyHTML.from_fragment() |> LazyHTML.attribute(attr)
  end

  test "the two sentences are fixed text" do
    assert AuthPasswordInput.breach_hint_text(false) ==
             "Passwords found in known public data breaches may be flagged, so choose one you don't use anywhere else."

    assert AuthPasswordInput.breach_hint_text(true) ==
             "Passwords found in known public data breaches may be flagged or refused, so choose one you don't use anywhere else."
  end
end
