defmodule KilnCMSWeb.RestoredAccessRoundTripTest do
  @moduledoc """
  A real backup and restore, end to end: credentials issued on a Kiln
  database, a real `pg_dump -Fc`, the credentials ended or used afterwards,
  then the dump restored with `scripts/restore.sh db` into a new database, and
  every credential tried through the real Endpoint against the restored one.

  What it pins: after the restore, every credential issued before the backup
  is refused (sessions, bearer tokens, the GraphQL socket, API keys,
  remember-me cookies, password-reset links through the web form, magic
  links, the sixty-second sign-in token and invitations), and so is every
  link issued after the backup, which has no row in the restored database. A
  credential issued on the restored database works.

  Each database is a scratch one this test creates
  (`KilnCMS.Test.ScratchDatabase`), migrated with Kiln's own migrations and
  reached through a dynamic repo for this process only; requests are
  dispatched in this process, so they read and write the database under test.
  `:pg_tools`: excluded where `pg_dump`/`pg_restore` are missing.
  `async: false`: it starts its own repos and spawns the restore script.
  """
  use KilnCMSWeb.ConnCase, async: false

  alias AshAuthentication.Jwt
  alias AshAuthentication.TokenResource.Actions, as: TokenActions
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.Test.ScratchDatabase
  alias KilnCMSWeb.GraphqlSocket

  @moduletag :pg_tools
  @moduletag :capture_log
  @moduletag timeout: 600_000

  @script Path.expand("../../scripts/restore.sh", __DIR__)
  @password "password123456"
  @new_password "brand-new-password-789"

  @cookie to_string(
            KilnCMSWeb.SessionCookie.remember_me_key(
              Application.compile_env(:kiln_cms, :secure_session_cookie, false)
            )
          )

  # --- harness ----------------------------------------------------------------

  defp start_repo!(db) do
    {:ok, pid} =
      Repo.start_link(
        name: nil,
        database: db,
        pool: DBConnection.ConnectionPool,
        pool_size: 4
      )

    {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(db))
    ScratchDatabase.assert_connected!(conn, db)
    GenServer.stop(conn)
    pid
  end

  # Caches are node-wide and keyed in ways the scratch databases can share
  # with the test database (the default org's id is the same in every one),
  # so they are emptied before and after the test. A sync module may do this.
  defp cold_caches do
    {:ok, _} = Cachex.clear(KilnCMS.Cache.cache_name())
    :ok = KilnCMS.Security.IpBlocklist.clear()
    :ok = KilnCMS.Cache.Hosts.clear()
    _count = KilnCMS.Firing.Cache.clear()
    {:ok, _} = Cachex.clear(KilnCMS.Cache.generation_cache_name())
    :ok
  end

  defp with_repo(pid, fun) do
    previous = Repo.put_dynamic_repo(pid)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  defp migrate!(pid) do
    Ecto.Migrator.run(Repo, Ecto.Migrator.migrations_path(Repo), :up,
      all: true,
      dynamic_repo: pid,
      log: false,
      log_migrations_sql: false,
      log_migrator_sql: false
    )
  end

  defp pg_dump!(db, path) do
    opts = ScratchDatabase.conn_opts(db)

    {_, 0} =
      System.cmd(
        System.find_executable("pg_dump"),
        ["-Fc", "--no-owner", "--no-privileges", "-f", path, ScratchDatabase.url(db)],
        env: [{"PGPASSWORD", opts[:password]}],
        stderr_to_stdout: true
      )

    path
  end

  # By default the accounts keep their credentials (`RESTORE_KEEP_ACCOUNTS=1`):
  # the first test is about stored access. `keep_admin:` restores with the
  # hold on, keeping that address's account.
  defp restore!(dump, db, opts \\ []) do
    hold =
      case opts[:keep_admin] do
        nil -> [{"RESTORE_KEEP_ADMIN", nil}, {"RESTORE_KEEP_ACCOUNTS", "1"}]
        email -> [{"RESTORE_KEEP_ADMIN", email}, {"RESTORE_KEEP_ACCOUNTS", nil}]
      end

    System.cmd("bash", [@script, "db", dump],
      env:
        [
          {"RESTORE_DATABASE_URL", ScratchDatabase.url(db)},
          {"RESTORE_CONFIRM", "yes"},
          {"RESTORE_REQUIRE_CHECKSUM", nil},
          {"PGPASSWORD", nil}
        ] ++ hold,
      stderr_to_stdout: true
    )
  end

  # --- credentials ------------------------------------------------------------

  defp password, do: AshAuthentication.Info.strategy!(User, :password)
  defp magic_link, do: AshAuthentication.Info.strategy!(User, :magic_link)

  defp seed_user(role) do
    Ash.Seed.seed!(User, %{
      email: "roundtrip-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp session_token(user) do
    {:ok, token, _claims} = Jwt.token_for_user(user)
    token
  end

  defp remember_me_token(user) do
    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        password(),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password, "remember_me" => true},
        []
      )

    signed_in.__metadata__.remember_me.token
  end

  defp reset_token(user) do
    {:ok, token} = AshAuthentication.Strategy.Password.reset_token_for(password(), user)
    token
  end

  defp magic_token(user) do
    {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(magic_link(), user)
    token
  end

  defp sign_in_token(user) do
    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        password(),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        context: %{token_type: :sign_in}
      )

    signed_in.__metadata__.token
  end

  defp api_key(owner, admin) do
    owner.id
    |> Accounts.mint_api_key!(
      "round trip",
      DateTime.add(DateTime.utc_now(), 30, :day),
      %{
        access: :read
      },
      actor: admin
    )
  end

  defp invitation(admin) do
    Accounts.invite_to_org!(
      %{
        organization_id: Accounts.default_org_id(),
        email: "invitee-#{System.unique_integer([:positive])}@example.com",
        role: :editor
      },
      actor: admin
    )
  end

  # --- the Endpoint -----------------------------------------------------------

  defp fresh, do: build_conn() |> unique_ip()

  defp bearer_status(token) do
    fresh()
    |> put_req_header("authorization", "Bearer " <> token)
    |> get("/api/json/posts")
    |> Map.fetch!(:status)
  end

  defp browser_status(token) do
    fresh()
    |> init_test_session(%{"user_token" => token})
    |> get("/editor")
    |> Map.fetch!(:status)
  end

  defp socket_actor(token) do
    case GraphqlSocket.connect(%{"token" => token}, %Phoenix.Socket{}, %{}) do
      {:ok, socket} -> socket.assigns.absinthe.opts[:context][:actor]
      _refused -> nil
    end
  end

  defp remember_me_user(token) do
    conn =
      fresh()
      |> Plug.Test.put_req_cookie(@cookie, token)
      |> get("/sign-in")

    conn.assigns[:current_user]
  end

  defp reset_through_form(token) do
    fresh()
    |> init_test_session(%{})
    |> post("/auth/user/password/reset", %{
      "user" => %{
        "reset_token" => token,
        "password" => @new_password,
        "password_confirmation" => @new_password
      }
    })
  end

  defp magic_through_form(token) do
    fresh()
    |> init_test_session(%{})
    |> post("/auth/user/magic_link", %{"token" => token})
  end

  defp token_sign_in(token) do
    fresh()
    |> init_test_session(%{})
    |> get("/auth/user/password/sign_in_with_token", %{"token" => token})
  end

  defp signed_in?(conn), do: is_binary(get_session(conn, "user_token"))

  defp invitation_page(token), do: fresh() |> get("/auth/invite/#{token}") |> html_response(200)

  defp signs_in_with?(user, pw) do
    match?(
      {:ok, _},
      AshAuthentication.Strategy.action(
        password(),
        :sign_in,
        %{"email" => to_string(user.email), "password" => pw},
        []
      )
    )
  end

  # Nothing here may reach the test database: with the sandbox back in
  # manual mode, this process and anything it spawns has no connection of
  # the default repo, so a stray use of it fails the test instead of
  # writing beside it. Every query goes through a scratch repo.
  #
  # `Application.put_env` (this module is sync for it too): with
  # `KilnCMS.Cache` off, a lookup is computed in the calling process, on its
  # scratch repo, instead of in a cache process that would use the default
  # repo. Returns a scratch directory.
  defp isolate! do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    cold_caches()
    on_exit(&cold_caches/0)

    cache_env = Application.get_env(:kiln_cms, KilnCMS.Cache, [])
    Application.put_env(:kiln_cms, KilnCMS.Cache, Keyword.put(cache_env, :enabled, false))
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Cache, cache_env) end)

    tmp = Path.join(System.tmp_dir!(), "kiln_round_trip_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    tmp
  end

  # --- the scenarios ----------------------------------------------------------

  test "after a restore, credentials from before and after the backup are refused, " <>
         "and new ones work" do
    tmp = isolate!()

    src = ScratchDatabase.create!("rtsrc")
    src_repo = start_repo!(src)
    migrate!(src_repo)

    # Issued before the backup.
    issued =
      with_repo(src_repo, fn ->
        admin = seed_user(:admin)
        user = seed_user(:editor)
        # In the backup, but nothing is issued to it until after the backup.
        other = seed_user(:editor)
        key = api_key(user, admin)
        invite = invitation(admin)

        %{
          admin: admin,
          user: user,
          other: other,
          session: session_token(user),
          remember_me: remember_me_token(user),
          reset: reset_token(user),
          magic: magic_token(user),
          sign_in: sign_in_token(user),
          key: key,
          key_plaintext: Ash.Resource.get_metadata(key, :plaintext_api_key),
          invite: invite,
          invite_token: Ash.Resource.get_metadata(invite, :token)
        }
      end)

    # Controls on the source: everything works before the backup.
    with_repo(src_repo, fn ->
      assert bearer_status(issued.session) == 200
      assert browser_status(issued.session) == 200
      assert socket_actor(issued.session).id == issued.user.id
      assert remember_me_user(issued.remember_me).id == issued.user.id
      assert bearer_status(issued.key_plaintext) == 200
      assert invitation_page(issued.invite_token) =~ "Join"
    end)

    dump = pg_dump!(src, Path.join(tmp, "kiln-db-20261201-000000.dump"))

    # After the backup: everything is ended or used, and three more links are
    # issued and used that the backup never saw.
    later =
      with_repo(src_repo, fn ->
        :ok = TokenActions.revoke(Token, issued.session)
        :ok = TokenActions.revoke(Token, issued.remember_me)
        Accounts.revoke_api_key!(issued.key, actor: issued.admin)
        Accounts.revoke_invitation!(issued.invite, actor: issued.admin)

        assert signed_in?(magic_through_form(issued.magic))
        assert signed_in?(token_sign_in(issued.sign_in))
        assert signed_in?(reset_through_form(issued.reset))

        later = %{
          reset: reset_token(issued.other),
          magic: magic_token(issued.other),
          sign_in: sign_in_token(issued.other)
        }

        assert signed_in?(magic_through_form(later.magic))
        assert signed_in?(token_sign_in(later.sign_in))
        assert signed_in?(reset_through_form(later.reset))
        later
      end)

    # Controls on the source: ended and used is refused there.
    with_repo(src_repo, fn ->
      assert bearer_status(issued.session) == 401
      assert bearer_status(issued.key_plaintext) == 401
      assert remember_me_user(issued.remember_me) == nil
      refute signed_in?(magic_through_form(issued.magic))
      refute signed_in?(token_sign_in(issued.sign_in))
      assert invitation_page(issued.invite_token) =~ "no longer valid"
    end)

    dst = ScratchDatabase.create!("rtdst")
    {out, status} = restore!(dump, dst)
    assert status == 0, out

    dst_repo = start_repo!(dst)

    with_repo(dst_repo, fn ->
      # Every result is collected before any is asserted, so a failure names
      # every credential that was accepted, not only the first.
      results = %{
        # Issued before the backup, ended afterwards: refused.
        session_bearer: bearer_status(issued.session),
        session_browser: browser_status(issued.session) == 200,
        session_socket: socket_actor(issued.session) != nil,
        remember_me: remember_me_user(issued.remember_me) != nil,
        api_key: bearer_status(issued.key_plaintext),
        invitation: invitation_page(issued.invite_token) =~ "no longer valid",
        # Issued before the backup, used afterwards: refused. The reset goes last, since a
        # password change revokes the account's other tokens.
        magic_used: signed_in?(magic_through_form(issued.magic)),
        sign_in_used: signed_in?(token_sign_in(issued.sign_in)),
        reset_used: signed_in?(reset_through_form(issued.reset)),
        # Issued and used after the backup, no row here: refused.
        magic_rowless: signed_in?(magic_through_form(later.magic)),
        sign_in_rowless: signed_in?(token_sign_in(later.sign_in)),
        reset_rowless: signed_in?(reset_through_form(later.reset)),
        new_password_user: signs_in_with?(issued.user, @new_password),
        new_password_other: signs_in_with?(issued.other, @new_password)
      }

      assert results == %{
               session_bearer: 401,
               session_browser: false,
               session_socket: false,
               remember_me: false,
               api_key: 401,
               invitation: true,
               reset_used: false,
               magic_used: false,
               sign_in_used: false,
               reset_rowless: false,
               magic_rowless: false,
               sign_in_rowless: false,
               new_password_user: false,
               new_password_other: false
             }

      assert signs_in_with?(issued.other, @password)

      # Issued on the restored database: works.
      fresh_token = session_token(issued.user)
      assert bearer_status(fresh_token) == 200
      assert browser_status(fresh_token) == 200
      assert signed_in?(token_sign_in(sign_in_token(issued.user)))
    end)

    assert out =~ "\nKILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept\n"
  end

  test "with the hold on, the kept admin signs in, held staff wait for approval, " <>
         "and members are untouched" do
    tmp = isolate!()

    src = ScratchDatabase.create!("rhsrc")
    src_repo = start_repo!(src)
    migrate!(src_repo)

    seeded =
      with_repo(src_repo, fn ->
        %{
          keeper: seed_user(:admin),
          other_admin: seed_user(:admin),
          editor: seed_user(:editor),
          viewer: seed_user(:viewer)
        }
      end)

    dump = pg_dump!(src, Path.join(tmp, "kiln-db-20261201-000000.dump"))

    dst = ScratchDatabase.create!("rhdst")
    {out, status} = restore!(dump, dst, keep_admin: to_string(seeded.keeper.email))
    assert status == 0, out
    assert out =~ "\nKILN_RESTORE_ACCESS_STATUS=ended-held-and-checked\n"
    # The address reaches psql through its environment, never the output.
    refute out =~ to_string(seeded.keeper.email)

    dst_repo = start_repo!(dst)

    with_repo(dst_repo, fn ->
      keeper = Ash.get!(User, seeded.keeper.id, authorize?: false)
      editor = Ash.get!(User, seeded.editor.id, authorize?: false)

      # Before approval: the kept admin and the member sign in with the
      # passwords from the backup; the held staff do not.
      results = %{
        keeper: signs_in_with?(seeded.keeper, @password),
        viewer: signs_in_with?(seeded.viewer, @password),
        other_admin: signs_in_with?(seeded.other_admin, @password),
        editor: signs_in_with?(seeded.editor, @password)
      }

      assert results == %{keeper: true, viewer: true, other_admin: false, editor: false}

      # The kept admin reaches the console with a session issued here.
      assert browser_status(session_token(keeper)) == 200

      held =
        [actor: keeper, page: false]
        |> Accounts.list_restore_held_accounts!()
        |> Enum.map(& &1.id)
        |> Enum.sort()

      assert held == Enum.sort([seeded.other_admin.id, seeded.editor.id])

      # Approval lets the editor back in through a new password, never the old
      # one, and leaves the other held admin held.
      {:ok, _approved} = Accounts.approve_restore_hold(editor, actor: keeper)
      refute signs_in_with?(seeded.editor, @password)

      approved = Ash.get!(User, seeded.editor.id, authorize?: false)
      assert signed_in?(reset_through_form(reset_token(approved)))
      assert signs_in_with?(seeded.editor, @new_password)

      assert [actor: keeper, page: false]
             |> Accounts.list_restore_held_accounts!()
             |> Enum.map(& &1.id) == [seeded.other_admin.id]

      refute signs_in_with?(seeded.other_admin, @password)
    end)
  end
end
