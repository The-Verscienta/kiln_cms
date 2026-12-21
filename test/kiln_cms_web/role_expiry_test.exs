defmodule KilnCMSWeb.RoleExpiryTest do
  @moduledoc """
  A console page opened under a temporary role is judged again when that role
  ends (`KilnCMSWeb.RoleExpiry`), for the site it is on: it leaves when its
  reader may no longer open it, and is mounted afresh when they may.

  Each test opens every page it needs under one short grant and waits for it
  once. A page's own timer closes it at the expiry, so the tests that show the
  other hooks refuse on their own stop that timer first.
  """
  # async: false — `PrivateFields.all/1` is cached per org in a global cache, and
  # one test defines a private field on the shared default org.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @moduletag :capture_log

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

  # The page's process ends for the client to join again, which mounts it.
  defp watch(lv) do
    Process.unlink(lv.pid)
    {lv, Process.monitor(lv.pid)}
  end

  # What is on the page, or nothing once its process has ended.
  defp shown({lv, _ref}) do
    render(lv)
  catch
    :exit, _reason -> ""
  end

  defp assert_judged_again({_lv, ref}) do
    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :role_ended}}, 2_000
  end

  defp wait_past(expires_at) do
    Process.sleep(max(DateTime.diff(expires_at, DateTime.utc_now(), :millisecond), 0) + 50)
  end

  defp posts! do
    admin = user!(:admin)

    for title <- ["First trail", "Second trail"] do
      CMS.create_post!(
        %{title: title, slug: unique_slug()},
        actor: admin
      )
    end
  end

  defp unique_slug, do: "role-expiry-#{System.unique_integer([:positive])}"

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

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(first))

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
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

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(second))

      assert_redirect(idle, @admin_denied)
    end
  end

  describe "who keeps the page" do
    test "a live grant and a standing admin", %{conn: conn} do
      [first, second] = posts!()

      temporary = user!(:editor)
      grant!(temporary, :admin, 3600)

      short = user!(:editor)
      expires_at = grant!(short, :admin)

      views =
        for user <- [user!(:admin), temporary],
            do: conn |> log_in(user) |> open!(trail_path(first))

      wait_past(expires_at)

      for lv <- views, do: assert(render_patch(lv, trail_path(second)) =~ "Second trail")
    end
  end

  describe "a page that still admits its reader" do
    setup do: %{trap: Process.flag(:trap_exit, true)}

    test "is mounted again, so nothing of the ended role stays or arrives", %{conn: conn} do
      # Reads pages only while the temporary role lasts.
      user = user!(:viewer)
      membership = member!(user, :editor)
      Ash.Seed.update!(membership, %{readable_types: ["post"], editable_types: ["post"]})
      draft = CMS.create_page!(%{title: "Quiet draft", slug: unique_slug()}, actor: user!(:admin))

      conn = log_in(conn, user)
      path = ~p"/editor/preview/page/#{draft.id}"
      expires_at = grant!(membership, :admin)

      pushed = conn |> open!(path) |> stop_timer!() |> watch()
      idle = conn |> open!(path) |> watch()
      wait_past(expires_at)

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        KilnCMSWeb.PreviewLive.topic("page", draft.id),
        {:preview_update, %{title: "Later words", blocks: []}}
      )

      refute shown(pushed) =~ "Later words"
      assert_judged_again(pushed)
      assert_judged_again(idle)
      # The join that follows meets the person's own role.
      assert_raise Ash.Error.Invalid, fn -> live(conn, path) end
    end

    test "is mounted again when a platform role ends and the site role stays", %{conn: conn} do
      user = user!(:editor)
      member!(user, :admin)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)

      alerts = open!(conn, ~p"/editor/security-alerts")
      assert has_element?(alerts, "#security-alerts-platform")
      home = conn |> open!(~p"/editor/overview") |> watch()
      trail = conn |> open!(~p"/editor/governance") |> watch()
      alerts = watch(alerts)
      wait_past(expires_at)

      for view <- [alerts, home, trail], do: assert_judged_again(view)

      refute conn
             |> open!(~p"/editor/security-alerts")
             |> has_element?("#security-alerts-platform")
    end

    test "holding text only the server has stays open, as the person's own role", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      slug = unique_slug()

      page =
        CMS.create_page!(
          %{
            title: "Open page",
            slug: slug,
            blocks: [%{"_type" => "heading", "text" => "Before", "level" => 2}]
          },
          actor: user!(:admin)
        )

      expires_at = grant!(user, :admin)
      in_context = open!(conn, ~p"/editor/site/page/#{slug}")
      presentation = open!(conn, ~p"/editor/presentation/page/#{slug}")
      [%{id: block_id} | _] = :sys.get_state(in_context.pid).socket.assigns.blocks

      for lv <- [in_context, presentation],
          do: render_hook(lv, "update_block", %{"id" => block_id, "value" => "Typed words"})

      wait_past(expires_at)

      for lv <- [in_context, presentation] do
        render(lv)
        assigns = :sys.get_state(lv.pid).socket.assigns
        assert %{role: :editor, granted_role: nil} = assigns.current_user
        assert assigns.actor == assigns.current_user
        assert inspect(assigns.block_inputs) =~ "Typed words"
      end

      render_click(in_context, "save")
      assert inspect(CMS.get_page!(page.id, actor: user!(:admin)).blocks) =~ "Typed words"
    end

    test "holding text leaves when the person may not edit it", %{conn: conn} do
      user = user!(:viewer)
      membership = member!(user, :editor)
      Ash.Seed.update!(membership, %{readable_types: ["post"], editable_types: ["post"]})
      slug = unique_slug()
      page = CMS.create_page!(%{title: "Not theirs", slug: slug}, actor: user!(:admin))
      conn = log_in(conn, user)
      expires_at = grant!(membership, :admin)

      views =
        for path <- [
              ~p"/editor/site/page/#{slug}",
              ~p"/editor/presentation/page/#{slug}",
              ~p"/editor/content/page/#{page.id}",
              ~p"/editor/content/page/new"
            ],
            do: open!(conn, path)

      wait_past(expires_at)
      for lv <- views, do: assert_redirect(lv, "/access-denied?needs=type&type=page")
    end

    test "the content editor keeps what is typed and drops what the role allowed",
         %{conn: conn} do
      admin = user!(:admin)
      secret = "canary-#{System.unique_integer([:positive])}"

      CMS.create_field_definition!(
        %{
          content_type: :page,
          label: "Secret",
          name: "secret",
          field_type: :string,
          private: true
        },
        actor: admin
      )

      page =
        CMS.create_page!(
          %{title: "Theirs", slug: unique_slug(), custom_fields: %{"secret" => secret}},
          actor: admin
        )

      user = Ash.Seed.update!(user!(:editor), %{field_read_grants: %{"page" => []}})
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)

      lv = open!(conn, ~p"/editor/content/page/#{page.id}")
      assert render(lv) =~ secret
      assert has_element?(lv, "[phx-click=move_to_trash]")
      lv |> form("#page-editor", form: %{title: "Typed title"}) |> render_change()

      wait_past(expires_at)
      html = render(lv)

      assert html =~ "Typed title"
      refute html =~ secret
      refute has_element?(lv, "[phx-click=move_to_trash]")

      lv |> form("#page-editor", form: %{title: "Typed on"}) |> render_submit()
      saved = CMS.get_page!(page.id, actor: admin)
      assert saved.title == "Typed on"
      assert saved.custom_fields["secret"] == secret
    end

    test "typing the ended role left unsaved is saved by the one that is left", %{conn: conn} do
      admin = user!(:admin)
      page = CMS.create_page!(%{title: "Theirs", slug: unique_slug()}, actor: admin)
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)

      lv = open!(conn, ~p"/editor/content/page/#{page.id}")
      lv |> form("#page-editor", form: %{title: "Typed title"}) |> render_change()
      wait_past(expires_at)
      send(lv.pid, :autosave)
      render(lv)

      assert CMS.get_page!(page.id, actor: admin).title == "Typed title"
    end

    test "an unsaved new document joins again", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      new = conn |> open!(~p"/editor/content/page/new") |> watch()
      wait_past(expires_at)
      assert_judged_again(new)
    end

    test "the form builder keeps its drafts when only a platform role ends", %{conn: conn} do
      user = user!(:editor)
      member!(user, :admin)
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: user!(:admin))
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/forms/#{form.id}")
      wait_past(expires_at)

      assert render(lv) =~ "Contact"
      assigns = :sys.get_state(lv.pid).socket.assigns
      assert %{role: :editor, granted_role: nil} = assigns.actor
    end
  end

  describe "the other pages" do
    setup do: %{trap: Process.flag(:trap_exit, true)}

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
      accounts = open!(platform_conn, ~p"/editor/accounts")

      wait_past(expires_at)

      flash = assert_redirect(media, @editor_denied)
      assert flash["info"] =~ "Your temporary access has ended"
      assert_redirect(compliance, @admin_denied)
      assert_redirect(accounts, @platform_denied)
    end

    test "the result of a task started before the expiry is not taken", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = conn |> open!(~p"/editor/compliance") |> stop_timer!()
      wait_past(expires_at)

      socket = :sys.get_state(lv.pid).socket

      assert {:halt, %{redirected: {:live, :redirect, %{to: @admin_denied}}}} =
               Phoenix.LiveView.Lifecycle.handle_async(:report, {:ok, :late}, socket)
    end
  end

  describe "every console page" do
    defp console_views do
      for %{metadata: %{phoenix_live_view: {view, _action, _opts, %{name: name}}}} <-
            KilnCMSWeb.Router.__routes__(),
          name in [:editor_routes, :admin_routes],
          uniq: true,
          do: view
    end

    test "that refuses at mount for want of a platform admin declares it" do
      views = console_views()
      assert KilnCMSWeb.GovernanceLive in views

      declared =
        for view <- views,
            Enum.any?(
              view.__live__().lifecycle.mount,
              &match?({KilnCMSWeb.RoleExpiry, _}, &1.id)
            ),
            do: view

      needing =
        for view <- views,
            source = File.read!(view.module_info(:compile)[:source]),
            source =~ "AccessDenied.path(:platform)",
            do: view

      assert needing != []
      assert Enum.sort(declared) == Enum.sort(needing)
    end

    # Joining again is the safe default: a new page gets it by doing nothing.
    # A page that decides for itself may stay open, and must then drop whatever
    # the ended role allowed, so adding one here is a decision to review.
    test "joins again unless it may hold unsaved text and decides itself" do
      deciding =
        for view <- console_views(),
            Code.ensure_loaded!(view),
            function_exported?(view, :role_ended, 1),
            do: view

      assert Enum.sort(deciding) == [
               KilnCMSWeb.ContentEditorLive,
               KilnCMSWeb.FormBuilderLive,
               KilnCMSWeb.InContextEditLive,
               KilnCMSWeb.PresentationLive
             ]
    end
  end

  # A component's events reach no LiveView hook (`IdleSession.ComponentActivity`).
  test "an event a component handles is not run once the role has ended" do
    socket = %Phoenix.LiveView.Socket{}
    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Process.put({KilnCMSWeb.RoleExpiry, :ends_at}, past)

    refute KilnCMSWeb.RoleExpiry.component_event?()
    assert_receive :kiln_role_expiry

    assert {:noreply, ^socket} =
             KilnCMSWeb.NotificationBell.handle_event("not-an-event", %{}, socket)

    Process.put({KilnCMSWeb.RoleExpiry, :ends_at}, DateTime.add(past, 60, :second))
    assert KilnCMSWeb.RoleExpiry.component_event?()
  end
end
