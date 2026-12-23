defmodule KilnCMSWeb.ReturnToTest do
  @moduledoc """
  A signed-out visitor to a console page goes back to it after signing in
  (`KilnCMSWeb.Plugs.ReturnTo`), whichever way they sign in; the address is
  used once, is never off-site, and gets past nothing the page or the site
  would refuse. The operator's single sign-on is in `KilnCMSWeb.OperatorSsoTest`
  and a site's own in `KilnCMSWeb.SiteSsoControllerTest`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.PasskeyFixtures, only: [passkey_user: 1, enroll: 2, assertion: 1]

  alias KilnCMS.Accounts.User
  alias KilnCMS.TwoFactorFixtures

  @password "password123456"
  @page "/editor/content/page/0190c7a1-0000-7000-8000-000000000001?focus=block-3&x=a%20b"

  defp account(role \\ :editor) do
    Ash.Seed.seed!(User, %{
      email: "return-to-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp ask(conn, path) do
    conn = get(conn, path)
    assert redirected_to(conn) == "/sign-in"
    conn
  end

  defp password(conn, user, params \\ %{}) do
    post(conn, ~p"/auth/user/password/sign_in", %{
      "user" => Map.merge(%{"email" => to_string(user.email), "password" => @password}, params)
    })
  end

  describe "every way of signing in goes back to the page, query and all" do
    test "a password, once: the next sign-in lands on the default", %{conn: conn} do
      user = account()
      signed_in = conn |> ask(@page) |> password(user)

      assert redirected_to(signed_in) == @page
      assert get_session(signed_in, :return_to) == nil

      signed_out = delete(signed_in, ~p"/sign-out")
      assert redirected_to(signed_out) == "/"
      assert signed_out |> password(user) |> redirected_to() == "/editor/overview"
    end

    test "a password and an authenticator code", %{conn: conn} do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      prompted = conn |> ask(@page) |> password(user)
      assert redirected_to(prompted) == "/sign-in/verify"

      verified =
        post(prompted, ~p"/sign-in/verify", %{"code" => TwoFactorFixtures.current_code(secret)})

      assert redirected_to(verified) == @page
      assert get_session(verified, :return_to) == nil
    end

    test "a passkey", %{conn: conn} do
      credential = "return-to-#{System.unique_integer([:positive])}"
      {:ok, _} = :editor |> passkey_user() |> enroll(credential)

      conn =
        conn
        |> ask(@page)
        |> post(~p"/auth/passkey/options")
        |> post(~p"/auth/passkey/verify", assertion(credential))

      assert %{"redirect_to" => @page} = json_response(conn, 200)
      assert get_session(conn, :return_to) == nil
    end

    test "an emailed link opened in the same browser", %{conn: conn} do
      user = account()
      strategy = AshAuthentication.Info.strategy!(User, :magic_link)
      {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(strategy, user)

      conn = conn |> ask(@page) |> get(~p"/magic_link/#{token}")
      assert html_response(conn, 200)

      conn = post(conn, ~p"/auth/user/magic_link", %{"token" => token})
      assert redirected_to(conn) == @page
    end

    test "a remember-me cookie, straight from the sign-in page", %{conn: conn} do
      user = account()
      name = to_string(KilnCMSWeb.SessionCookie.remember_me_key(false))
      cookie = password(conn, user, %{"remember_me" => "true"}).resp_cookies[name].value

      conn =
        build_conn()
        |> Plug.Test.put_req_cookie(name, cookie)
        |> ask(@page)
        |> get(~p"/sign-in")

      assert redirected_to(conn) == @page
      assert get_session(conn, :return_to) == nil
      assert is_binary(get_session(conn, "user_token"))

      # With nothing to go back to, the sign-in page is served as it was.
      plain = build_conn() |> Plug.Test.put_req_cookie(name, cookie) |> get(~p"/sign-in")
      assert html_response(plain, 200)
    end
  end

  describe "what is kept" do
    test "the last page asked for, admin pages and /media included", %{conn: conn} do
      conn = conn |> ask("/editor/webhooks") |> ask("/media?q=cat")
      assert get_session(conn, :return_to) == "/media?q=cat"
    end

    test "nothing off-site, and it forgets the page before it", %{conn: conn} do
      # `//editor/overview` splits into the console's own path segments, so it
      # routes there; as a redirect it would name the host `editor`. Spelled
      # with a host, which `get/2` would otherwise read out of the path.
      conn = conn |> ask("/editor") |> get("http://www.example.com//editor/overview")
      assert conn.request_path == "//editor/overview"
      assert redirected_to(conn) == "/sign-in"
      assert get_session(conn, :return_to) == nil
    end

    test "an address too long for the session cookie loses its query", %{conn: conn} do
      conn = ask(conn, "/editor?q=" <> String.duplicate("a", 600))
      assert get_session(conn, :return_to) == "/editor"
    end

    test "no download, form post, HEAD, setup, sign-in or sign-out address", %{conn: conn} do
      for {method, path} <- [
            {:get, "/editor/content/export.csv"},
            {:get, "/editor/account/export.json"},
            {:post, "/editor/admin-allowlist/confirm"},
            {:head, "/editor"},
            {:get, "/setup"},
            {:get, "/sign-in"},
            {:get, "/sign-out"},
            {:get, "/account"}
          ] do
        answered = dispatch(conn, @endpoint, method, path)
        assert {path, get_session(answered, :return_to)} == {path, nil}
      end
    end

    test "nothing for a signed-in visitor", %{conn: conn} do
      conn = conn |> password(account()) |> get("/editor/tasks")
      assert html_response(conn, 200)
      assert get_session(conn, :return_to) == nil
    end
  end

  describe "public pages" do
    test "write no session and set no cookie, so a shared cache may store them" do
      page =
        Ash.Seed.seed!(KilnCMS.CMS.Page, %{
          title: "Public",
          slug: "return-to-#{System.unique_integer([:positive])}",
          state: :published
        })

      conn = get(build_conn(), "/#{page.slug}?focus=x")
      assert html_response(conn, 200)
      assert [cache_control] = get_resp_header(conn, "cache-control")
      assert cache_control =~ "public"
      assert get_resp_header(conn, "set-cookie") == []
    end

    test "only the console's scope runs the plug that writes" do
      # The pipelines are compiled into the router, so ask each GET route's
      # own: a page that is not the console's must not be in the list.
      writing =
        for %{verb: :get, path: path} <- KilnCMSWeb.Router.__routes__(),
            %{pipe_through: pipes} = route_info(path),
            :console_return_to in pipes,
            do: path

      assert "/editor" in writing
      assert "/media" in writing

      assert Enum.reject(writing, fn path ->
               path in ["/setup", "/media"] or String.starts_with?(path, "/editor")
             end) == plugin_console_paths()
    end

    test "the console's redirect is not cacheable", %{conn: conn} do
      conn = ask(conn, "/editor")
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end
  end

  describe "it is a destination, not a permission" do
    test "a reader who asked for the console is still refused by it", %{conn: conn} do
      conn = conn |> ask("/editor") |> password(account(:viewer))
      assert redirected_to(conn) == "/editor"
      assert conn |> get("/editor") |> redirected_to() =~ "/access-denied"
    end

    test "an account held for a second factor sets one up first, then goes on" do
      site = KilnCMS.OrgFixtures.org("return-to-held")
      KilnCMS.SecondFactorFixtures.policy_row!(site, :editors)
      user = account()

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: site.id,
        user_id: user.id,
        role: :editor
      })

      asked = build_conn() |> org_conn(site) |> get(@page)
      held = asked |> recycle() |> org_conn(site) |> password(user)

      # A site's own host sends it to the main host's setup page, whatever
      # was asked for.
      assert redirected_to(held) == KilnCMSWeb.SecondFactorGate.main_setup_url()

      assert "/account/two-factor?" <> query =
               asked
               |> Map.put(:host, URI.parse(KilnCMSWeb.Endpoint.url()).host)
               |> KilnCMSWeb.AuthController.sign_in_destination(user)

      assert URI.decode_query(query) == %{"return_to" => @page}
    end
  end

  defp route_info(path),
    do: Phoenix.Router.route_info(KilnCMSWeb.Router, "GET", path, "localhost")

  defp plugin_console_paths do
    for %{
          verb: :get,
          path: path,
          metadata: %{phoenix_live_view: {_view, _action, _opts, %{name: name}}}
        } <-
          KilnCMSWeb.Router.__routes__(),
        name in [:editor_routes, :admin_routes],
        path != "/media" and not String.starts_with?(path, "/editor"),
        do: path
  end
end
