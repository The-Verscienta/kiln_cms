defmodule KilnCMSWeb.PendingSignInRowTest do
  @moduledoc """
  Finishing a two-factor sign-in through each door when the first-factor
  token's stored row is gone (`KilnCMS.Accounts.PendingSignIn.claim/1`).

  The browser's pending blob carries no spend id: releasing the held row is
  what makes it single-use. With no row there is nothing to release, and the
  exchange is over (`:taken`), so a valid blob and a correct factor can never
  turn a token the store no longer holds into a session or a new remember-me
  cookie, however often the blob is sent or by how many callers at once.

  The healthy flows are pinned beside them: one winner, with its cookie.

  `async: false`: the concurrent cases share the sandbox with spawned
  processes.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.PasskeyFixtures, only: [enroll: 2, assertion: 1]
  import Plug.Conn

  alias KilnCMS.Accounts.PendingSignIn
  alias KilnCMS.TwoFactorFixtures
  alias KilnCMSWeb.Endpoint

  @moduletag :capture_log

  @cookie to_string(
            KilnCMSWeb.SessionCookie.remember_me_key(
              Application.compile_env(:kiln_cms, :secure_session_cookie, false)
            )
          )

  @api_salt "api two-factor pending"

  defp drop_row!(token) do
    {:ok, %{"jti" => jti}} = AshAuthentication.Jwt.peek(token)
    %{num_rows: 1} = KilnCMS.Repo.query!("DELETE FROM tokens WHERE jti = $1", [jti])
    :ok
  end

  # A browser waiting at the code prompt, with the box ticked: the blob is the
  # one `AuthController.success/4` would have put in the session.
  defp browser_blob(user) do
    {user, token} = TwoFactorFixtures.with_first_factor_token(user)
    {PendingSignIn.mint_and_hold(:session, Endpoint, user, remember_me?: true), token}
  end

  defp with_blob(conn, blob) do
    conn
    |> unique_ip()
    |> Map.put(:host, "localhost")
    |> put_private(:plug_skip_csrf_protection, true)
    |> init_test_session(%{})
    |> put_session(:pending_2fa, blob)
  end

  defp submit_code(blob, secret) do
    build_conn()
    |> with_blob(blob)
    |> post(~p"/sign-in/verify", %{"code" => TwoFactorFixtures.current_code(secret)})
  end

  defp submit_passkey(blob, credential) do
    optioned = build_conn() |> with_blob(blob) |> post(~p"/sign-in/verify/passkey/options")

    optioned
    |> recycle()
    |> Map.put(:host, "localhost")
    |> Map.put(:remote_ip, optioned.remote_ip)
    |> put_private(:plug_skip_csrf_protection, true)
    |> post(~p"/sign-in/verify/passkey", assertion(credential))
  end

  defp signed_in?(conn), do: is_binary(get_session(conn, "user_token"))
  defp cookie?(conn), do: match?(%{value: value} when value != "", conn.resp_cookies[@cookie])

  defp concurrently(n, fun) do
    parent = self()

    1..n
    |> Enum.map(fn _ ->
      Task.async(fn ->
        Ecto.Adapters.SQL.Sandbox.allow(KilnCMS.Repo, parent, self())
        fun.()
      end)
    end)
    |> Enum.map(&Task.await(&1, 15_000))
  end

  describe "the browser code prompt" do
    test "with its row: signs in once, with the remember-me cookie" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {blob, _token} = browser_blob(user)

      conn = submit_code(blob, secret)
      assert redirected_to(conn) != ~p"/sign-in"
      assert signed_in?(conn)
      assert cookie?(conn)
    end

    test "with its row gone: no session and no remember-me cookie" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {blob, token} = browser_blob(user)
      drop_row!(token)

      conn = submit_code(blob, secret)
      assert redirected_to(conn) == ~p"/sign-in"
      refute signed_in?(conn)
      refute cookie?(conn)
    end

    test "with its row gone, one blob sent three times issues nothing" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {blob, token} = browser_blob(user)
      drop_row!(token)

      for _ <- 1..3 do
        conn = submit_code(blob, secret)
        refute signed_in?(conn)
        refute cookie?(conn)
      end
    end

    test "with its row gone, two callers at once: neither is signed in" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {blob, token} = browser_blob(user)
      drop_row!(token)

      results = concurrently(2, fn -> submit_code(blob, secret) end)
      refute Enum.any?(results, &cookie?/1)
      refute Enum.any?(results, &signed_in?/1)
    end

    test "with its row, two callers at once: exactly one is signed in" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {blob, _token} = browser_blob(user)

      results = concurrently(2, fn -> submit_code(blob, secret) end)
      assert Enum.count(results, &cookie?/1) == 1
      assert Enum.count(results, &signed_in?/1) == 1
    end
  end

  describe "the browser passkey prompt" do
    test "with its row: signs in, with the remember-me cookie" do
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {:ok, _} = enroll(user, "row-ok-#{user.id}")
      {blob, _token} = browser_blob(user)

      conn = submit_passkey(blob, "row-ok-#{user.id}")
      assert json_response(conn, 200)
      assert signed_in?(conn)
      assert cookie?(conn)
    end

    test "with its row gone: refused, with no session and no cookie" do
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {:ok, _} = enroll(user, "row-gone-#{user.id}")
      {blob, token} = browser_blob(user)
      drop_row!(token)

      conn = submit_passkey(blob, "row-gone-#{user.id}")
      assert conn.status == 401
      refute signed_in?(conn)
      refute cookie?(conn)
    end
  end

  describe "the headless verify step" do
    defp api_pending(user) do
      {user, token} = TwoFactorFixtures.with_first_factor_token(user)
      {PendingSignIn.mint_and_hold(:encrypted, Endpoint, user), token}
    end

    defp api_verify(pending, secret) do
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/auth/sign_in/verify", %{
        pending_token: pending,
        code: TwoFactorFixtures.current_code(secret)
      })
    end

    test "with its row: one 201" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {pending, _token} = api_pending(user)
      assert %{"token" => _} = json_response(api_verify(pending, secret), 201)
    end

    test "with its row gone: refused, and no token" do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {pending, token} = api_pending(user)
      assert {:ok, _} = Phoenix.Token.decrypt(Endpoint, @api_salt, pending)
      drop_row!(token)

      conn = api_verify(pending, secret)
      assert conn.status == 401
      refute Map.has_key?(Jason.decode!(conn.resp_body), "token")
    end
  end
end
