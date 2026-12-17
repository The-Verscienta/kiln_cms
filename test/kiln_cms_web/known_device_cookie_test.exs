defmodule KilnCMSWeb.KnownDeviceCookieTest do
  @moduledoc """
  The known-device cookie on the wire (`KilnCMSWeb.KnownDeviceCookie`): its
  attributes, which sign-ins write it and which do not, that sign-out keeps
  it, which site it vouches for on each host, and that its value reaches the
  sign-in page's LiveView.

  `async: false` because the console-host case sets `:console_host`, which is
  VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.PasskeyFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMS.Accounts.PendingSignIn
  alias KilnCMS.Accounts.User
  alias KilnCMS.Challenge
  alias KilnCMS.Security.Recorder
  alias KilnCMS.TwoFactorFixtures
  alias KilnCMSWeb.AuthController
  alias KilnCMSWeb.KnownDeviceCookie
  alias KilnCMSWeb.SessionCookie
  alias KilnCMSWeb.Tenant

  @moduletag :capture_log

  @password "password123456"
  @cookie KnownDeviceCookie.name()
  @secure Application.compile_env(:kiln_cms, :secure_session_cookie, false)
  @remember_me to_string(SessionCookie.remember_me_key(@secure))

  defp user!(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "kdc-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        },
        attrs
      )
    )
  end

  defp password_sign_in(conn, user, params \\ %{}) do
    conn
    |> unique_ip()
    |> init_test_session(%{})
    |> post(~p"/auth/user/password/sign_in", %{
      "user" => Map.merge(%{"email" => to_string(user.email), "password" => @password}, params)
    })
  end

  # `AuthController.success/4` as a strategy's callback reaches it, on the
  # main host's site.
  defp succeed(activity, user) do
    {user, token} = TwoFactorFixtures.with_first_factor_token(user)

    build_conn()
    |> unique_ip()
    |> init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> assign(:current_org, Accounts.default_org())
    |> AuthController.success(activity, user, token)
  end

  defp issued(conn), do: conn.resp_cookies[@cookie]

  defp vouches?(%{value: value}, user, org_id),
    do: KnownDevice.vouches?(value, user.email, org_id, KnownDeviceCookie.secret_key_base())

  defp main_org, do: Accounts.default_org_id()

  defp next(conn) do
    conn
    |> recycle()
    |> Map.put(:remote_ip, conn.remote_ip)
    |> Map.put(:host, conn.host)
  end

  describe "attributes" do
    test "host-only, HttpOnly, SameSite=Lax, Path=/, 90 days", %{conn: conn} do
      signed_in = password_sign_in(conn, user!())

      assert %{value: value} = cookie = issued(signed_in)
      assert is_binary(value)
      assert cookie.http_only == true
      assert cookie.same_site == "Lax"
      assert cookie.path == "/"
      assert cookie.secure == @secure
      assert cookie.max_age == 90 * 24 * 60 * 60
      refute Map.has_key?(cookie, :domain)

      assert [header] =
               signed_in
               |> get_resp_header("set-cookie")
               |> Enum.filter(&String.starts_with?(&1, @cookie <> "="))

      assert header =~ "HttpOnly"
      assert header =~ "SameSite=Lax"
      assert header =~ "path=/"
      assert header =~ "max-age=7776000"
      refute header =~ ~r/domain=/i
    end

    test "the production shape: the __Host- name with Secure, Path=/ and no Domain" do
      assert SessionCookie.known_device_key(true) == "__Host-kiln_known_device"
      assert SessionCookie.known_device_key(false) == "kiln_known_device"
      assert @cookie == SessionCookie.known_device_key(@secure)

      options = SessionCookie.known_device_options(true)
      assert options[:secure] == true
      assert options[:path] == "/"
      assert options[:http_only] == true
      assert options[:same_site] == "Lax"
      refute Keyword.has_key?(options, :domain)

      assert_raise ArgumentError, fn -> SessionCookie.known_device_key("false") end
      assert_raise ArgumentError, fn -> SessionCookie.known_device_options("true") end
    end

    test "the value is opaque: neither the address nor the account id is in it", %{conn: conn} do
      user = user!()
      %{value: value} = conn |> password_sign_in(user) |> issued()

      decoded =
        value
        |> String.split(".")
        |> Enum.map_join(fn part ->
          case Base.url_decode64(part, padding: false) do
            {:ok, bytes} -> bytes
            :error -> ""
          end
        end)

      for needle <- [to_string(user.email), user.id, AccountThrottle.digest(user.email)] do
        refute value =~ needle
        refute decoded =~ needle
      end
    end
  end

  describe "written by every completed browser sign-in" do
    test "the password form", %{conn: conn} do
      user = user!()
      assert conn |> password_sign_in(user) |> issued() |> vouches?(user, main_org())
    end

    test "the sign-in page's token exchange", %{conn: conn} do
      user = user!()

      {:ok, signed_in} =
        AshAuthentication.Strategy.action(
          AshAuthentication.Info.strategy!(User, :password),
          :sign_in,
          %{"email" => to_string(user.email), "password" => @password},
          context: %{token_type: :sign_in}
        )

      exchanged =
        conn
        |> unique_ip()
        |> get("/auth/user/password/sign_in_with_token", %{
          "token" => signed_in.__metadata__.token
        })

      assert redirected_to(exchanged)
      assert exchanged |> issued() |> vouches?(user, main_org())
    end

    test "a magic link, single sign-on and a password reset" do
      for activity <- [{:magic_link, :sign_in}, {:site_sso, :callback}, {:password, :reset}] do
        user = user!()

        assert succeed(activity, user) |> issued() |> vouches?(user, main_org()),
               "#{inspect(activity)} wrote no cookie"
      end
    end

    test "a passkey", %{conn: conn} do
      user = passkey_user()
      {:ok, _} = enroll(user, "kdc-#{user.id}")

      optioned = conn |> unique_ip() |> post(~p"/auth/passkey/options")

      signed_in =
        optioned
        |> next()
        |> post(~p"/auth/passkey/verify", assertion("kdc-#{user.id}"))

      assert json_response(signed_in, 200)
      assert signed_in |> issued() |> vouches?(user, main_org())
    end

    test "the second-factor code", %{conn: conn} do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {user, _token} = TwoFactorFixtures.with_first_factor_token(user)

      signed_in =
        conn
        |> unique_ip()
        |> put_private(:plug_skip_csrf_protection, true)
        |> init_test_session(%{
          pending_2fa: PendingSignIn.mint_and_hold(:session, KilnCMSWeb.Endpoint, user),
          sign_in_method: "password"
        })
        |> post(~p"/sign-in/verify", %{"code" => TwoFactorFixtures.current_code(secret)})

      assert redirected_to(signed_in)
      assert signed_in |> issued() |> vouches?(user, main_org())
    end

    test "a passkey at the second-factor prompt", %{conn: conn} do
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      cred = "kdc-step-#{user.id}"
      {:ok, _} = enroll(user, cred)
      on_exit(fn -> AccountThrottle.forgive_second_factor(user.id) end)
      {user, _token} = TwoFactorFixtures.with_first_factor_token(user)

      optioned =
        conn
        |> unique_ip()
        # The canonical host, where passkey ceremonies run.
        |> Map.put(:host, "localhost")
        |> put_private(:plug_skip_csrf_protection, true)
        |> init_test_session(%{
          pending_2fa: PendingSignIn.mint_and_hold(:session, KilnCMSWeb.Endpoint, user),
          sign_in_method: "password"
        })
        |> post(~p"/sign-in/verify/passkey/options")

      done =
        optioned
        |> next()
        |> put_private(:plug_skip_csrf_protection, true)
        |> post(~p"/sign-in/verify/passkey", assertion(cred))

      assert %{"redirect_to" => _} = json_response(done, 200)
      assert done |> issued() |> vouches?(user, main_org())
    end
  end

  describe "not written" do
    test "by a wrong password", %{conn: conn} do
      user = user!()
      refused = password_sign_in(conn, user, %{"password" => "not-the-password"})

      refute issued(refused)
    end

    test "by a first factor still waiting for its second", %{conn: conn} do
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      pending = password_sign_in(conn, user)

      assert redirected_to(pending) == ~p"/sign-in/verify"
      refute issued(pending)
    end

    test "by the API", %{conn: conn} do
      user = user!()

      answered =
        conn
        |> unique_ip()
        |> post(~p"/api/auth/sign_in", %{
          "email" => to_string(user.email),
          "password" => @password
        })

      assert json_response(answered, 201)
      refute issued(answered)
    end

    test "when a remember-me cookie restores the session", %{conn: conn} do
      user = user!()

      %{value: remembered} =
        conn
        |> password_sign_in(user, %{"remember_me" => "true"})
        |> then(& &1.resp_cookies[@remember_me])

      restored =
        build_conn()
        |> unique_ip()
        |> put_req_cookie(@remember_me, remembered)
        |> get(~p"/sign-in")

      assert restored.assigns.current_user.id == user.id
      refute issued(restored)
    end
  end

  describe "across sign-ins and sign-out" do
    test "signing out keeps it", %{conn: conn} do
      signed_in = password_sign_in(conn, user!())
      assert issued(signed_in)

      signed_out = signed_in |> next() |> delete(~p"/sign-out")

      assert redirected_to(signed_out)
      refute Map.has_key?(signed_out.resp_cookies, @cookie)
    end

    test "a second account is added beside the first", %{conn: conn} do
      a = user!()
      b = user!()
      %{value: first} = conn |> password_sign_in(a) |> issued()

      both =
        build_conn()
        |> put_req_cookie(@cookie, first)
        |> password_sign_in(b)
        |> issued()

      assert vouches?(both, a, main_org())
      assert vouches?(both, b, main_org())
    end
  end

  describe "which site a host's cookie vouches for" do
    setup do
      previous = Application.get_env(:kiln_cms, :console_host)
      console = "kdcconsole#{System.unique_integer([:positive])}.#{Tenant.base_host()}"
      Application.put_env(:kiln_cms, :console_host, console)
      KilnCMS.Cache.Hosts.clear()

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, :console_host, previous),
          else: Application.delete_env(:kiln_cms, :console_host)

        KilnCMS.Cache.Hosts.clear()
      end)

      %{console: console, site: org("kdc-site")}
    end

    # What the sign-in action sees on `host` for a browser holding `raw`: the
    # site, and whether the cookie vouches for `user` there.
    defp seen_on(host, raw, user) do
      conn =
        build_conn()
        |> unique_ip()
        |> Map.put(:host, host)
        |> put_req_cookie(@cookie, raw)
        |> get(~p"/sign-in")

      context = Ash.PlugHelpers.get_context(conn)
      org_id = context[Recorder.tenant_key()]
      raw = context[Challenge.context_key()][:known_device_cookie]

      {org_id, KnownDevice.vouches?(raw, user.email, org_id, KnownDeviceCookie.secret_key_base())}
    end

    test "a cookie from the main host vouches on the main host only", %{
      conn: conn,
      site: site,
      console: console
    } do
      user = user!()
      %{value: raw} = conn |> password_sign_in(user) |> issued()
      main = main_org()

      assert {^main, true} = seen_on("www.example.com", raw, user)
      assert {site_id, false} = seen_on("#{site.slug}.#{Tenant.base_host()}", raw, user)
      assert site_id == site.id
      assert {^site_id, false} = seen_on("#{site.slug}.#{console}", raw, user)
    end

    test "a cookie from a site's host vouches there and not on the main host", %{site: site} do
      user = user!()

      %{value: raw} =
        build_conn()
        |> Map.put(:host, "#{site.slug}.#{Tenant.base_host()}")
        |> password_sign_in(user)
        |> issued()

      site_id = site.id
      main = main_org()

      assert {^site_id, true} = seen_on("#{site.slug}.#{Tenant.base_host()}", raw, user)
      assert {^main, false} = seen_on("www.example.com", raw, user)
    end
  end

  describe "the sign-in page" do
    test "hands the cookie to the LiveView's sign-in context", %{conn: conn} do
      raw = conn |> password_sign_in(user!()) |> issued() |> Map.fetch!(:value)

      {:ok, view, _html} =
        build_conn()
        |> unique_ip()
        |> put_req_cookie(@cookie, raw)
        |> live(~p"/sign-in")

      context = :sys.get_state(view.pid).socket.assigns.context
      assert context[Challenge.context_key()][:known_device_cookie] == raw
      assert context[Challenge.context_key()][:surface] == :browser
    end

    test "without a cookie the context has no such key", %{conn: conn} do
      {:ok, view, _html} = conn |> unique_ip() |> live(~p"/sign-in")

      context = :sys.get_state(view.pid).socket.assigns.context
      refute Map.has_key?(context[Challenge.context_key()], :known_device_cookie)
    end

    test "is never stored by a cache", %{conn: conn} do
      page = conn |> unique_ip() |> get(~p"/sign-in")

      assert html_response(page, 200)
      assert get_resp_header(page, "cache-control") == ["private, no-store"]
    end
  end
end
