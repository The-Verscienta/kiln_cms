defmodule KilnCMSWeb.RestoreHoldDoorsTest do
  @moduledoc """
  The web doors an account held after a restore (`KilnCMS.Accounts.RestoreHold`)
  must find shut, end to end: the password form, the headless API, the
  remember-me cookie, the collaboration socket, and the sign-in callback's
  backstop. And the two accounts a restore drill leaves usable: the admin
  restore.sh keeps, and an account an admin has approved, both still asked
  for their authenticator code.

  The account-level doors are `KilnCMS.Accounts.RestoreHoldDoorsTest`.
  """
  # `:collab_prototype` is VM-global (`Application.put_env`).
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  require Phoenix.ChannelTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User
  alias KilnCMS.CollabTokenFixtures
  alias KilnCMS.SecondFactorFixtures
  alias KilnCMS.TwoFactorFixtures
  alias KilnCMSWeb.AuthController
  alias KilnCMSWeb.CollabSocket

  @moduletag :capture_log

  @endpoint KilnCMSWeb.Endpoint
  @password "password123456"
  @held_at ~U[2026-12-01 09:30:15Z]

  @cookie to_string(
            KilnCMSWeb.SessionCookie.remember_me_key(
              Application.compile_env(:kiln_cms, :secure_session_cookie, false)
            )
          )

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "web-door-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp hold!(user), do: Ash.Seed.update!(user, %{hashed_password: RestoreHold.sentinel(@held_at)})

  defp for_each_held(fun), do: Enum.each([:editor, :admin], fun)

  defp password_sign_in(user, params \\ %{}) do
    build_conn()
    |> unique_ip()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> post(~p"/auth/user/password/sign_in", %{
      "user" => Map.merge(%{"email" => to_string(user.email), "password" => @password}, params)
    })
  end

  defp api_sign_in(user) do
    build_conn()
    |> unique_ip()
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/auth/sign_in", %{email: to_string(user.email), password: @password})
  end

  describe "the password form" do
    test "signs a held account in as nobody" do
      for_each_held(fn role ->
        conn = password_sign_in(hold!(user(role)))

        refute get_session(conn, :user_token)
        refute get_session(conn, :pending_2fa)
      end)
    end

    test "signs a member in" do
      conn = password_sign_in(user(:editor))

      assert get_session(conn, :user_token)
    end
  end

  describe "the headless API" do
    test "answers a held account 401" do
      for_each_held(fn role ->
        assert api_sign_in(hold!(user(role))).status == 401
      end)
    end

    test "signs a member in" do
      assert %{"token" => token} = json_response(api_sign_in(user(:editor)), 201)
      assert is_binary(token)
    end
  end

  describe "the remember-me cookie" do
    # The token store refuses a held account's session too, and the page
    # looks the same either way; its event says the door was missed.
    setup do
      test_pid = self()
      id = "restore-hold-web-backstop-#{uniq()}"

      :telemetry.attach(
        id,
        [:kiln_cms, :accounts, :restore_hold, :token_refused],
        fn _event, _measurements, meta, _config ->
          send(test_pid, {:token_refused, meta.purpose})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp visit_with(cookie_value) do
      build_conn()
      |> unique_ip()
      |> Plug.Test.put_req_cookie(@cookie, cookie_value)
      |> get(~p"/sign-in")
    end

    test "set before the hold signs a held account in as nobody" do
      for_each_held(fn role ->
        account = user(role)
        cookie = password_sign_in(account, %{"remember_me" => "true"}).resp_cookies[@cookie].value
        hold!(account)

        refute visit_with(cookie).assigns[:current_user]
        refute_received {:token_refused, _purpose}
      end)
    end

    test "signs a member in" do
      member = user(:editor)
      cookie = password_sign_in(member, %{"remember_me" => "true"}).resp_cookies[@cookie].value

      assert visit_with(cookie).assigns.current_user.id == member.id
    end
  end

  describe "the collaboration socket" do
    setup do
      previous = Application.get_env(:kiln_cms, :collab_prototype)
      Application.put_env(:kiln_cms, :collab_prototype, true)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:kiln_cms, :collab_prototype),
          else: Application.put_env(:kiln_cms, :collab_prototype, previous)
      end)

      %{site: org("hold-collab")}
    end

    defp collab_connect(token, site) do
      Phoenix.ChannelTest.connect(CollabSocket, %{"token" => token},
        connect_info: %{
          uri: URI.parse("wss://#{site.slug}.#{KilnCMSWeb.Tenant.base_host()}/ws/collab")
        }
      )
    end

    test "refuses a legacy token issued before the hold", %{site: site} do
      held = hold!(SecondFactorFixtures.editor(site))

      assert :error = collab_connect(CollabTokenFixtures.legacy_collab_token(held), site)
    end

    test "connects a member", %{site: site} do
      member = SecondFactorFixtures.editor(site)

      assert {:ok, _socket} =
               collab_connect(CollabTokenFixtures.legacy_collab_token(member), site)
    end
  end

  # A held account never gets this far: every first factor refuses it before
  # it mints. The callback refuses one anyway, and revokes what it was handed.
  describe "the sign-in callback's backstop" do
    test "refuses a held account and keeps no session" do
      for_each_held(fn role ->
        {account, token} = TwoFactorFixtures.with_first_factor_token(user(role))
        held = %{account | hashed_password: RestoreHold.sentinel(@held_at)}

        conn =
          build_conn()
          |> unique_ip()
          |> Plug.Test.init_test_session(%{})
          |> Phoenix.Controller.fetch_flash([])
          |> AuthController.success({:password, :sign_in}, held, token)

        assert redirected_to(conn) == ~p"/sign-in"
        refute get_session(conn, :user_token)
        assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "administrator approves it"
      end)
    end
  end

  describe "the accounts a drill leaves usable" do
    test "the admin restore.sh kept signs in and is asked for the authenticator code" do
      {kept, _secret} = TwoFactorFixtures.enabled_user(role: :admin)
      _held = hold!(user(:admin))

      conn = password_sign_in(kept)

      assert redirected_to(conn) == ~p"/sign-in/verify"
      refute get_session(conn, :user_token)
    end

    test "an approved editor sets a password, signs in, and is asked for the code" do
      admin = user(:admin)
      {account, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      held = hold!(account)
      on_exit(fn -> KilnCMS.Accounts.AccountThrottle.reset(to_string(held.email)) end)

      {:ok, _approved} = Accounts.approve_restore_hold(held, actor: admin)

      password = AshAuthentication.Info.strategy!(User, :password)
      {:ok, reset_token} = AshAuthentication.Strategy.Password.reset_token_for(password, held)

      {:ok, _reset} =
        AshAuthentication.Strategy.action(
          password,
          :reset,
          %{
            "reset_token" => reset_token,
            "password" => @password,
            "password_confirmation" => @password
          },
          []
        )

      conn = password_sign_in(held)

      assert redirected_to(conn) == ~p"/sign-in/verify"
      refute get_session(conn, :user_token)
    end
  end
end
