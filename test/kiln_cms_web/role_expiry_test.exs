defmodule KilnCMSWeb.RoleExpiryTest do
  @moduledoc """
  A console page opened under a temporary role closes when that role ends
  (`KilnCMSWeb.RoleExpiry`), judged for the site the page is on.

  Each test opens every page it needs under one short grant and waits for it
  once. A page's own timer closes it at the expiry, so the tests that show the
  other hooks refuse on their own stop that timer first.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  # Long enough for the mounts on a busy host to finish first.
  @grant_seconds 6

  defp user!(role) do
    email = "role-expiry-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => "password123456"},
        []
      )

    user
  end

  defp member!(user, role) do
    Ash.Seed.seed!(OrgMembership, %{
      user_id: user.id,
      organization_id: Accounts.default_org_id(),
      role: role
    })
  end

  defp grant!(record, role, seconds \\ @grant_seconds) do
    expires_at = DateTime.add(DateTime.utc_now(), seconds, :second)
    Ash.Seed.update!(record, %{granted_role: role, granted_role_expires_at: expires_at})
    expires_at
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp open!(conn, path) do
    {:ok, lv, _html} = live(conn, path)
    lv
  end

  defp stop_timer!(lv) do
    case :sys.get_state(lv.pid).socket.private do
      %{kiln_role_expiry: %{timer: timer}} -> Process.cancel_timer(timer)
      _no_timer -> :ok
    end

    lv
  end

  defp wait_past(expires_at) do
    Process.sleep(max(DateTime.diff(expires_at, DateTime.utc_now(), :millisecond), 0) + 50)
  end

  defp posts! do
    admin = user!(:admin)

    for title <- ["First trail", "Second trail"] do
      CMS.create_post!(
        %{title: title, slug: "role-expiry-#{System.unique_integer([:positive])}"},
        actor: admin
      )
    end
  end

  defp trail_path(post), do: ~p"/editor/governance/post/#{post.id}"

  @admin_denied "/access-denied?needs=admin"
  @editor_denied "/access-denied?needs=editor"
  @platform_denied "/access-denied?needs=platform"

  describe "the governance page after a temporary admin role ends" do
    test "a patch, an event, a pushed update and an idle page all leave", %{conn: conn} do
      [first, second] = posts!()
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)

      patched = conn |> open!(trail_path(first)) |> stop_timer!()
      submitted = conn |> open!(trail_path(first)) |> stop_timer!()
      pushed = conn |> open!(trail_path(first)) |> stop_timer!()
      idle = open!(conn, trail_path(first))

      # Before the expiry the same moves work.
      assert render_patch(patched, trail_path(second)) =~ "Second trail"

      wait_past(expires_at)

      assert {:error, {:redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(first))

      assert {:error, {:redirect, %{to: @admin_denied}}} =
               render_submit(submitted, "record_consent", %{"consent" => %{"kind" => "photo"}})

      send(pushed.pid, {:trail_updated, first.id})
      assert_redirect(pushed, @admin_denied)

      assert_redirect(idle, @admin_denied)
    end

    test "a role granted on the site's membership is judged the same way", %{conn: conn} do
      [first, second] = posts!()
      user = user!(:viewer)
      membership = member!(user, :editor)
      conn = log_in(conn, user)
      expires_at = grant!(membership, :admin)

      patched = conn |> open!(trail_path(first)) |> stop_timer!()
      idle = open!(conn, trail_path(first))
      wait_past(expires_at)

      assert {:error, {:redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(second))

      assert_redirect(idle, @admin_denied)
    end
  end

  describe "who keeps the page" do
    test "a live grant, a standing admin, and a site admin whose platform grant ended",
         %{conn: conn} do
      [first, second] = posts!()

      temporary = user!(:editor)
      grant!(temporary, :admin, 3600)

      site_admin = user!(:editor)
      member!(site_admin, :admin)

      standing_conn = log_in(conn, user!(:admin))
      temporary_conn = log_in(conn, temporary)
      site_admin_conn = log_in(conn, site_admin)
      expires_at = grant!(site_admin, :admin)

      views =
        for c <- [standing_conn, temporary_conn, site_admin_conn], do: open!(c, trail_path(first))

      wait_past(expires_at)

      for lv <- views, do: assert(render_patch(lv, trail_path(second)) =~ "Second trail")
    end
  end

  describe "the other pages" do
    test "each leaves for the role it needs", %{conn: conn} do
      # A temporary editor on an editor page, a temporary admin on an admin
      # page, and a site admin with a temporary platform role on a page that
      # needs that one.
      editor = user!(:viewer)
      admin = user!(:editor)
      platform = user!(:editor)
      member!(platform, :admin)

      editor_conn = log_in(conn, editor)
      admin_conn = log_in(conn, admin)
      platform_conn = log_in(conn, platform)

      grant!(editor, :editor)
      grant!(admin, :admin)
      expires_at = grant!(platform, :admin)

      media = open!(editor_conn, ~p"/media")
      compliance = open!(admin_conn, ~p"/editor/compliance")
      # Still an editor, whom this page admits.
      home = open!(admin_conn, ~p"/editor/overview")
      accounts = open!(platform_conn, ~p"/editor/accounts")
      security_log = open!(platform_conn, ~p"/editor/security-log")

      wait_past(expires_at)

      assert_redirect(media, @editor_denied)
      assert_redirect(compliance, @admin_denied)
      assert_redirect(accounts, @platform_denied)
      assert render(home) =~ "main"
      assert render(security_log) =~ "main"
    end

    test "the result of a task started before the expiry is not taken", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = conn |> open!(~p"/editor/compliance") |> stop_timer!()
      wait_past(expires_at)

      socket = :sys.get_state(lv.pid).socket

      assert {:halt, %{redirected: {:redirect, %{to: @admin_denied}}}} =
               Phoenix.LiveView.Lifecycle.handle_async(:report, {:ok, :late}, socket)
    end
  end

  test "every page that asks for a platform admin at mount declares it" do
    views =
      for %{metadata: %{phoenix_live_view: {view, _action, _opts, %{name: :admin_routes}}}} <-
            KilnCMSWeb.Router.__routes__(),
          uniq: true,
          do: view

    assert KilnCMSWeb.GovernanceLive in views

    # The pages whose own mount sends a site admin away, by what they return.
    declared =
      for view <- views,
          Enum.any?(view.__live__().lifecycle.mount, &match?({KilnCMSWeb.RoleExpiry, _}, &1.id)),
          do: view

    needing =
      for view <- views,
          source = File.read!(view.module_info(:compile)[:source]),
          source =~ "AccessDenied.path(:platform)",
          do: view

    assert needing != []
    assert Enum.sort(declared) == Enum.sort(needing)
  end
end
