defmodule KilnCMSWeb.RegistrationClosedTest do
  @moduledoc """
  A site that closed registration, through the web: the console switch, the
  sign-in pages that stop offering a register form, the register endpoint,
  and what an applicant who signed up earlier is told.

  The rules themselves are `KilnCMS.Accounts.RegistrationClosedTest`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Repo

  @moduletag :capture_log

  @password "registration-closed-123"
  @register "form[action='/auth/user/password/register']"

  defp uniq, do: System.unique_integer([:positive])

  defp seed_user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "regclosed-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp site_admin(org) do
    admin = seed_user()

    Ash.Seed.seed!(OrgMembership, %{user_id: admin.id, organization_id: org.id, role: :admin})

    admin
  end

  defp log_in(conn, user) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp close!(org),
    do:
      CMS.save_site_registration!(%{registration_closed: true}, authorize?: false, tenant: org.id)

  # An account that signed up on `org` and has not confirmed its address.
  defp applicant(org) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :register,
        %{
          "email" => "applicant-#{uniq()}@example.com",
          "password" => @password,
          "password_confirmation" => @password
        },
        tenant: org
      )

    user
  end

  defp confirmation_token(user) do
    {:ok, token} =
      AshAuthentication.AddOn.Confirmation.confirmation_token(
        AshAuthentication.Info.strategy!(User, :confirm_new_user),
        Ash.Changeset.new(user),
        user
      )

    token
  end

  defp no_account?(email),
    do: match?({:error, _}, Accounts.get_user_by_email(email, authorize?: false))

  defp flash(conn, kind), do: Phoenix.Flash.get(conn.assigns.flash, kind)

  describe "the console switch" do
    test "closes registration for this site only, and says what that leaves", %{conn: conn} do
      site = org("regclosed-console")
      other = org("regclosed-console-other")

      {:ok, lv, html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      assert html =~ "Close registration on this site"
      refute has_element?(lv, "#registration-closed-notice")

      html =
        lv
        |> form("#registration-settings-form", registration: %{"registration_closed" => "true"})
        |> render_submit()

      assert html =~ "Registration settings saved."
      assert has_element?(lv, "#registration-closed-notice")

      assert has_element?(
               lv,
               "#registration-settings-form input[type=checkbox][name='registration[registration_closed]'][checked]"
             )

      assert {:ok, [%{registration_closed: true}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)

      assert {:ok, []} = CMS.list_site_registration(tenant: other.id, authorize?: false)
    end

    test "saving another setting leaves a closed site closed", %{conn: conn} do
      site = org("regclosed-keeps")
      close!(site)

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      lv
      |> form("#registration-settings-form", registration: %{"approval_required" => "true"})
      |> render_submit()

      assert {:ok, [%{registration_closed: true, approval_required: true}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)
    end
  end

  describe "the sign-in pages of a closed site" do
    test "offer no register form and no link to one" do
      site = org("regclosed-page")
      close!(site)

      {:ok, view, html} = build_conn() |> org_conn(site) |> live(~p"/sign-in")

      refute has_element?(view, @register)
      refute html =~ "Need an account?"
      # Signing in is untouched.
      assert has_element?(view, "form[action='/auth/user/password/sign_in']")
    end

    test "send /register to /sign-in, saying why" do
      site = org("regclosed-register")
      close!(site)

      assert {:error, {:live_redirect, %{to: "/sign-in", flash: flash}}} =
               build_conn() |> org_conn(site) |> live(~p"/register")

      assert flash["error"] == "Registration is closed on this site."
    end

    test "are as they were on a site that is open" do
      site = org("regclosed-open")
      closed = org("regclosed-open-neighbour")
      close!(closed)

      {:ok, _view, html} = build_conn() |> org_conn(site) |> live(~p"/sign-in")
      assert html =~ "Need an account?"

      {:ok, view, _html} = build_conn() |> org_conn(site) |> live(~p"/register")
      assert has_element?(view, @register)
    end
  end

  describe "the register endpoint on a closed site" do
    test "creates nothing, for an address with an account and one without" do
      site = org("regclosed-post")
      close!(site)
      known = seed_user()
      unknown = "unknown-#{uniq()}@example.com"

      for email <- [to_string(known.email), unknown] do
        {conn, _key} = KilnCMS.RateLimitHelpers.client_conn(build_conn())

        conn =
          conn
          |> org_conn(site)
          |> Plug.Test.init_test_session(%{})
          |> post(~p"/auth/user/password/register", %{
            "user" => %{
              "email" => email,
              "password" => @password,
              "password_confirmation" => @password
            }
          })

        assert redirected_to(conn) == ~p"/sign-in"
        assert flash(conn, :error) == "Registration is closed on this site."
        refute get_session(conn, "user_token")
      end

      assert no_account?(unknown)
    end
  end

  describe "an applicant who signed up before the site closed" do
    setup do
      site = org("regclosed-applicant")
      user = applicant(site)
      close!(site)
      %{site: site, user: user}
    end

    test "is told the site is closed when they confirm, and stays unconfirmed", %{user: user} do
      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})
        |> post(~p"/auth/user/confirm_new_user", %{
          "user" => %{"confirm" => confirmation_token(user), "password" => @password}
        })

      assert redirected_to(conn) == ~p"/sign-in"
      assert flash(conn, :error) =~ "Registration is closed"
      assert is_nil(Repo.reload!(user).confirmed_at)
      refute get_session(conn, "user_token")
    end

    test "is told the same by a magic link, which signs nobody in", %{user: user} do
      strategy = AshAuthentication.Info.strategy!(User, :magic_link)
      {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(strategy, user)

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})
        |> post(~p"/auth/user/magic_link", %{"token" => token})

      assert redirected_to(conn) == ~p"/sign-in"
      assert flash(conn, :error) =~ "Registration is closed"
      assert is_nil(Repo.reload!(user).confirmed_at)
      refute get_session(conn, "user_token")
    end

    test "is told the same when they finish a password reset", %{user: user} do
      {:ok, token} =
        AshAuthentication.Strategy.Password.reset_token_for(
          AshAuthentication.Info.strategy!(User, :password),
          user
        )

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})
        |> post(~p"/auth/user/password/reset", %{
          "user" => %{
            "reset_token" => token,
            "password" => "a-new-password-789",
            "password_confirmation" => "a-new-password-789"
          }
        })

      assert redirected_to(conn) == ~p"/sign-in"
      assert flash(conn, :error) =~ "Registration is closed"
      assert is_nil(Repo.reload!(user).confirmed_at)
      refute get_session(conn, "user_token")
    end

    test "with a wrong password is told only that, as on any site", %{user: user} do
      token = confirmation_token(user)

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})
        |> post(~p"/auth/user/confirm_new_user", %{
          "user" => %{"confirm" => token, "password" => "not-the-password-1"}
        })

      assert redirected_to(conn) == ~p"/confirm_new_user/#{token}"
      refute flash(conn, :error) =~ "Registration is closed"
    end
  end
end
