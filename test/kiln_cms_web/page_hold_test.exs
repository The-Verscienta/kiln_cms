defmodule KilnCMSWeb.PageHoldTest.Page do
  @moduledoc "Notes what reaches it, in order."
  use Phoenix.LiveView

  alias KilnCMSWeb.PageHold

  @impl true
  def mount(_params, _session, socket),
    do: {:ok, socket |> assign(:seen, []) |> PageHold.attach()}

  @impl true
  def render(assigns), do: ~H"<p>{inspect(Enum.reverse(@seen))}</p>"

  @impl true
  def handle_info({:start, name, result}, socket),
    do: {:noreply, start_async(socket, name, fn -> result end)}

  # Let through, whoever holds the page.
  def handle_info(:kiln_role_expiry, socket), do: {:noreply, PageHold.release(socket, :idle)}

  def handle_info(message, socket), do: {:noreply, update(socket, :seen, &[message | &1])}

  @impl true
  def handle_async(name, {:ok, result}, socket),
    do: {:noreply, update(socket, :seen, &[{name, result} | &1])}
end

defmodule KilnCMSWeb.PageHoldTest.SavingPage do
  @moduledoc "Saves by itself, and its browser sends nothing again."
  use Phoenix.LiveView

  @behaviour KilnCMSWeb.PageHold

  @impl true
  def mount(_params, _session, socket), do: {:ok, KilnCMSWeb.PageHold.attach(socket)}

  @impl true
  def render(assigns), do: ~H""

  @impl KilnCMSWeb.PageHold
  def save_taken_in(socket) do
    send(socket.assigns.test, {:saved_as, socket.assigns.current_user})
    socket
  end

  @impl true
  def handle_info(:kiln_role_expiry, socket),
    do: {:noreply, KilnCMSWeb.PageHold.release(socket, :idle)}
end

defmodule KilnCMSWeb.PageHoldTest do
  @moduledoc """
  What an open page does with messages, async results and patches while its
  session can't be judged, or a role behind it has ended and nobody can say what
  is left (`KilnCMSWeb.PageHold`). What the browser sends again is
  `e2e/tests/editor_undecided.spec.js`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.SecondFactorFixtures
  import KilnCMS.Test.FailingReads
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.Token
  alias KilnCMS.CMS
  alias KilnCMSWeb.PageHold

  @moduletag :capture_log

  defp change(view, change) do
    :sys.replace_state(view.pid, fn state -> update_in(state.socket, change) end)
    view
  end

  defp socket(view), do: :sys.get_state(view.pid).socket

  describe "a held page" do
    setup %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, __MODULE__.Page)
      %{view: view}
    end

    test "keeps messages and async results, and gets them in order", %{view: view} do
      # Started before, answered after.
      send(view.pid, {:start, :report, :early})
      change(view, &PageHold.hold(&1, :idle))
      send(view.pid, :first)
      render_async(view, 2_000)
      send(view.pid, :last)
      assert render(view) =~ "[]"

      change(view, fn socket ->
        # Came while the page was given back.
        send(self(), :after)
        PageHold.release(socket, :idle)
      end)

      assert_push_event(view, "kiln:decided", %{})
      seen = Enum.reverse(socket(view).assigns.seen)
      assert Enum.sort(seen) == Enum.sort([:first, :last, :after, {:report, :early}])
      assert [:first, :last, :after] = Enum.filter(seen, &is_atom/1)
    end

    test "is given back only when no rule holds it", %{view: view} do
      change(view, &(&1 |> PageHold.hold(:idle) |> PageHold.hold(:role)))
      send(view.pid, :kept)
      change(view, &PageHold.release(&1, :idle))
      refute_push_event(view, "kiln:decided", %{}, 50)
      assert render(view) =~ "[]"

      change(view, &PageHold.release(&1, :role))
      assert_push_event(view, "kiln:decided", %{})
      assert render(view) =~ "[:kept]"
    end

    test "mounts afresh rather than keep messages without end", %{view: view} do
      Process.flag(:trap_exit, true)
      ref = Process.monitor(view.pid)
      change(view, &PageHold.hold(&1, :idle))
      for n <- 1..501, do: send(view.pid, {:message, n})
      assert %{kept: :too_many} = socket(view).private.kiln_page_hold

      # Not before the question is answered.
      refute_received {:DOWN, ^ref, :process, _pid, _reason}

      send(view.pid, :kiln_role_expiry)
      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :held_too_long}}, 2_000
    end
  end

  # --- pages of the console ----------------------------------------------------

  defp admin_member(site) do
    user = editor(site)

    user.id
    |> KilnCMS.Accounts.get_org_membership!(site.id, authorize?: false)
    |> Ash.Seed.update!(%{role: :admin})

    user
  end

  defp timeout!(site) do
    CMS.save_site_session_policy!(%{idle_timeout_minutes: 15},
      authorize?: false,
      tenant: site.id
    )

    KilnCMS.Repo.query!(
      "UPDATE site_session_policy SET policy_changed_at = (now() AT TIME ZONE 'utc') - interval '1 day' WHERE org_id = $1",
      [Ecto.UUID.dump!(site.id)]
    )

    KilnCMS.Cache.bust_session_policy(site.id)
  end

  defp jti(conn), do: conn |> Plug.Conn.get_session(:user_token) |> Token.peeked_jti()

  defp used!(conn, seconds_ago) do
    KilnCMS.Repo.query!(
      "UPDATE tokens SET last_used_at = (now() AT TIME ZONE 'utc') - make_interval(secs => $1) WHERE jti = $2",
      [seconds_ago * 1.0, jti(conn)]
    )
  end

  # `fun`, while the session can't be read and is past the timeout by the page's
  # own clock.
  defp unjudged(view, conn, fun) do
    error_reads(
      :token,
      fn ->
        send(view.pid, {:kiln_idle_check, jti(conn)})
        at = System.monotonic_time(:millisecond) - :timer.minutes(16)
        change(view, &put_in(&1.private.kiln_idle.last_use_at, at))
        result = fun.()
        # A read the page is in the middle of would keep the failing repo.
        if Process.alive?(view.pid), do: :sys.get_state(view.pid)
        result
      end,
      action: :session_activity
    )
  end

  defp check(view, conn, used_seconds_ago) do
    used!(conn, used_seconds_ago)
    send(view.pid, {:kiln_idle_check, jti(conn)})
    view
  end

  test "the last patch dropped is made up for", %{conn: conn} do
    site = org("hold-patch")
    timeout!(site)
    conn = signed_in(conn, admin_member(site), site)
    {:ok, view, _html} = live(conn, ~p"/editor/security-log")

    unjudged(view, conn, fn ->
      render_patch(view, ~p"/editor/security-log?type=sign_in")
      render_patch(view, ~p"/editor/security-log?type=sign_in_failed")
    end)

    # The browser's own.
    assert_patch(view, ~p"/editor/security-log?type=sign_in")
    assert_patch(view, ~p"/editor/security-log?type=sign_in_failed")
    before = render(view)

    check(view, conn, 60)
    assert_patch(view, ~p"/editor/security-log?type=sign_in_failed")
    assert_push_event(view, "kiln:decided", %{})
    refute render(view) == before
    refute_patched(view)
  end

  test "a kept patch never names another host", %{conn: conn} do
    site = org("hold-slashes")
    timeout!(site)
    conn = signed_in(conn, admin_member(site), site)
    {:ok, view, _html} = live(conn, ~p"/editor/security-log")

    for {path, patched?} <- [{"//editor/security-log", true}, {"/editor/\\security-log", false}] do
      unjudged(view, conn, fn ->
        change(view, fn socket ->
          socket
          |> PageHold.hold(:idle)
          |> PageHold.keep_patch("https://any.test#{path}?type=sign_in")
        end)
      end)

      check(view, conn, 60)
      assert_push_event(view, "kiln:decided", %{})
      if patched?, do: assert_patch(view, ~p"/editor/security-log?type=sign_in")
      refute_patched(view)
      assert render(view) =~ "security-log"
    end
  end

  test "a requirement turned off and on again in a hold still ends at its deadline", %{conn: conn} do
    site = org("hold-off-on")
    timeout!(site)
    conn = signed_in(conn, admin_member(site), site)
    # Long enough for the page to open on a busy host.
    since = DateTime.add(DateTime.utc_now(), 10 - 14 * 86_400, :second)
    row = policy_row!(site, :editors, since: since, grace_days: 14)
    {:ok, view, _html} = live(conn, ~p"/editor/security-log")
    assert {:grace, deadline} = socket(view).assigns.second_factor_status

    unjudged(view, conn, fn ->
      Enum.reduce([:off, :editors], row, fn required_for, row ->
        row = change_policy!(row, %{required_for: required_for})
        policy = KilnCMS.Accounts.TwoFactorRequirement.policy(site.id)
        send(view.pid, {:second_factor_policy_changed, policy})
        :sys.get_state(view.pid)
        row
      end)
    end)

    check(view, conn, 60)
    assert_push_event(view, "kiln:decided", %{})
    render(view)
    assert {:grace, ^deadline} = socket(view).assigns.second_factor_status

    {to, _flash} = assert_redirect(view, 13_000)
    assert to =~ "/account/two-factor"
  end

  test "a second-factor deadline is shown after the hold", %{conn: conn} do
    site = org("hold-factor")
    timeout!(site)
    conn = signed_in(conn, admin_member(site), site)
    {:ok, view, _html} = live(conn, ~p"/editor/security-log")
    assert socket(view).assigns.second_factor_status == :not_required
    policy_row!(site, :editors, since: DateTime.utc_now(), grace_days: 14)

    unjudged(view, conn, fn ->
      render_hook(view, "no_such_event", %{})
      send(view.pid, :second_factor_deadline)
      assert socket(view).assigns.second_factor_status == :not_required
    end)

    check(view, conn, 60)
    assert_push_event(view, "kiln:decided", %{})
    assert {:grace, _deadline} = socket(view).assigns.second_factor_status
  end

  describe "the content editor" do
    setup %{conn: conn} do
      site = org("hold-editor")
      timeout!(site)
      admin = admin_member(site)
      blocks = [%{"_type" => "rich_text"}]

      page =
        CMS.create_page!(%{title: "Before", slug: "hold-#{site.slug}", blocks: blocks},
          actor: admin,
          tenant: site.id
        )

      %{site: site, admin: admin, page: page, conn: signed_in(conn, admin, site)}
    end

    defp open!(ctx) do
      {:ok, view, _html} = live(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
      view
    end

    defp type_title(view, title),
      do: view |> form("#page-editor", form: %{title: title}) |> render_change()

    defp prose(text) do
      %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => text}]}
        ]
      }
    end

    defp send_again(view, ctx, title, texts \\ %{}) do
      [stamp] =
        Regex.run(~r/name="_form_version" value="([^"]*)"/, render(view), capture: :all_but_first)

      render_hook(view, "recover_form", %{
        "_form_version" => stamp,
        "_form_unsaved" => Jason.encode!(%{"names" => ["form[title]"], "texts" => texts}),
        "form" => %{"title" => title, "slug" => ctx.page.slug}
      })
    end

    defp saved(ctx), do: CMS.get_page!(ctx.page.id, actor: ctx.admin, tenant: ctx.site.id)

    # Not to come of itself: only when a test sends it.
    defp stop_autosave(view) do
      timer = socket(view).assigns.autosave_timer
      assert is_reference(timer)
      Process.cancel_timer(timer)
    end

    defp peer_saves!(ctx, attrs) do
      CMS.update_page!(saved(ctx), attrs, actor: ctx.admin, tenant: ctx.site.id)
    end

    test "is not drawn by another editor's save, nor by who else is there", ctx do
      view = open!(ctx)
      [rich] = ctx.page.blocks

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed title")
        render_hook(view, "rich_text_body", %{"id" => rich.value.id, "doc" => prose("Typed")})
        before = render(view)

        peer_saves!(ctx, %{title: "Theirs"})
        send(view.pid, {:record_saved, {spawn(fn -> :ok end), "a nonce"}})

        topic = "editing:page:#{ctx.page.id}"
        peer = %{user_id: "someone", name: "Peer", pid: self()}
        send(view.pid, {:field_locks, topic, %{"title" => peer}})

        KilnCMSWeb.Presence.track(self(), topic, "peer", %{name: "Peer", id: "peer"})
        broadcast = %Phoenix.Socket.Broadcast{event: "presence_diff", topic: topic, payload: %{}}
        send(view.pid, broadcast)

        assert render(view) == before
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      # Still held, until the browser has sent what it holds.
      send(view.pid, {:record_saved, {spawn(fn -> :ok end), "a nonce"}})
      refute render(view) =~ "Theirs"

      html = send_again(view, ctx, "Typed title", %{rich.value.id => prose("Typed prose")})
      assert html =~ "Typed title"
      assert_push_event(view, "kiln:decided", %{})

      # The save arrives now, and takes nothing that was typed.
      assert render(view) =~ "Typed title"
      assert inspect(socket(view).assigns.rich_bodies) =~ "Typed prose"
    end

    test "is held by the clock alone, with nothing dropped yet", ctx do
      view = open!(ctx)

      unjudged(view, ctx.conn, fn ->
        peer_saves!(ctx, %{title: "Theirs"})
        send(view.pid, {:record_saved, {spawn(fn -> :ok end), "a nonce"}})
        refute render(view) =~ "Theirs"
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:decided", %{})
      assert render(view) =~ "Theirs"
    end

    test "autosaves after the hold what it had before", ctx do
      view = open!(ctx)
      type_title(view, "Typed before")
      stop_autosave(view)

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed meanwhile")
        before = render(view)
        send(view.pid, :autosave)
        assert render(view) == before
        assert saved(ctx).title == "Before"
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      send_again(view, ctx, "Typed meanwhile")
      render(view)
      assert saved(ctx).title == "Typed meanwhile"
    end

    # Held, with "Typed before" taken in and not saved.
    defp held_with_text!(ctx) do
      view = open!(ctx)
      type_title(view, "Typed before")
      stop_autosave(view)

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed meanwhile")
        send(view.pid, :autosave)
        assert saved_title(view, ctx) == "Before"
      end)

      view
    end

    defp stored_title(ctx),
      do: CMS.get_page!(ctx.page.id, authorize?: false, tenant: ctx.site.id).title

    defp revoke!(ctx, reason) do
      KilnCMS.Repo.query!(
        "UPDATE tokens SET purpose = 'revocation', revoked_reason = $1 WHERE jti = $2",
        [reason, jti(ctx.conn)]
      )
    end

    defp membership(ctx),
      do: KilnCMS.Accounts.get_org_membership!(ctx.admin.id, ctx.site.id, authorize?: false)

    defp leaves_idle!(view, ctx) do
      check(view, ctx.conn, 1800)
      {"/sign-in", %{"info" => message}} = assert_redirect(view, 2_000)
      assert message =~ "inactivity"
    end

    test "saves what it had before when the session ended by going idle", ctx do
      view = held_with_text!(ctx)
      leaves_idle!(view, ctx)
      assert stored_title(ctx) == "Typed before"
    end

    for {name, reason} <- [
          {"was signed out", nil},
          {"was ended by the site's sign out everyone", Token.sign_out_all_reason()},
          {"was ended by the installation's", Token.instance_sign_out_all_reason()}
        ] do
      test "saves nothing when a check finds the session #{name}", ctx do
        view = held_with_text!(ctx)
        revoke!(ctx, unquote(reason))
        send(view.pid, {:kiln_idle_check, jti(ctx.conn)})
        assert_redirect(view, ~p"/sign-in", 2_000)
        assert stored_title(ctx) == "Before"
      end
    end

    test "saves nothing when the session is gone", ctx do
      view = held_with_text!(ctx)
      KilnCMS.Repo.query!("DELETE FROM tokens WHERE jti = $1", [jti(ctx.conn)])
      send(view.pid, {:kiln_idle_check, jti(ctx.conn)})
      assert_redirect(view, ~p"/sign-in", 2_000)
      assert stored_title(ctx) == "Before"
    end

    test "saves nothing when the session is another site's", ctx do
      view = held_with_text!(ctx)

      KilnCMS.Repo.query!("UPDATE tokens SET org_id = $1 WHERE jti = $2", [
        Ecto.UUID.dump!(org("hold-other").id),
        jti(ctx.conn)
      ])

      send(view.pid, {:kiln_idle_check, jti(ctx.conn)})
      assert_redirect(view, ~p"/sign-in", 2_000)
      assert stored_title(ctx) == "Before"
    end

    test "saves nothing when told that the session was ended, whatever the reason", ctx do
      for reason <- [nil, Token.sign_out_all_reason(), Token.idle_reason()] do
        ctx = %{ctx | conn: signed_in(build_conn(), ctx.admin, ctx.site)}
        view = held_with_text!(ctx)
        revoke!(ctx, reason)
        send(view.pid, {:session_revoked, jti(ctx.conn)})
        assert_redirect(view, ~p"/sign-in", 2_000)
        assert stored_title(ctx) == "Before"
      end
    end

    test "saves nothing when the account is held for a second factor", ctx do
      view = held_with_text!(ctx)
      policy_row!(ctx.site, :editors)
      send(view.pid, :second_factor_deadline)
      {to, _flash} = assert_redirect(view, 2_000)
      assert to =~ "/account/two-factor"
      assert stored_title(ctx) == "Before"
    end

    defp withdraw!(:membership_ended, ctx),
      do: Ash.Seed.update!(membership(ctx), %{status: :rejected})

    defp withdraw!(:demoted, ctx), do: Ash.Seed.update!(membership(ctx), %{role: :viewer})

    defp withdraw!(:type_taken_away, ctx),
      do: Ash.Seed.update!(membership(ctx), %{role: :editor, editable_types: ["post"]})

    defp withdraw!(:password_changed, ctx),
      do: Ash.Seed.update!(ctx.admin, %{hashed_password: "another"})

    defp withdraw!(:anonymized, ctx),
      do: Ash.Seed.update!(ctx.admin, %{anonymized_at: DateTime.utc_now()})

    defp withdraw!(:second_factor_owed, ctx), do: policy_row!(ctx.site, :editors)

    for what <-
          ~w(membership_ended demoted type_taken_away password_changed anonymized second_factor_owed)a do
      test "saves nothing for an idle session after: #{what}", ctx do
        view = held_with_text!(ctx)
        withdraw!(unquote(what), ctx)
        leaves_idle!(view, ctx)
        assert stored_title(ctx) == "Before"
      end
    end

    test "saves nothing for an idle session whose membership row is gone", ctx do
      view = held_with_text!(ctx)
      member = membership(ctx)
      # As remembered from a moment ago; only a fresh read tells.
      remember(view, ctx, member)

      KilnCMS.Repo.query!("DELETE FROM org_memberships WHERE id = $1", [
        Ecto.UUID.dump!(member.id)
      ])

      leaves_idle!(view, ctx)
      assert stored_title(ctx) == "Before"
    end

    test "saves nothing for an idle session when the account's own role was lowered", ctx do
      Ash.Seed.update!(membership(ctx), %{role: :viewer})
      Ash.Seed.update!(ctx.admin, %{role: :admin})
      view = held_with_text!(ctx)

      KilnCMS.Repo.query!("UPDATE users SET role = 'viewer' WHERE id = $1", [
        Ecto.UUID.dump!(ctx.admin.id)
      ])

      leaves_idle!(view, ctx)
      assert stored_title(ctx) == "Before"
    end

    test "saves nothing for an idle session when access can't be read", ctx do
      for resource <- [:org_membership, :user] do
        ctx = %{ctx | conn: signed_in(build_conn(), ctx.admin, ctx.site)}
        view = held_with_text!(ctx)
        error_reads(resource, fn -> leaves_idle!(view, ctx) end)
        assert stored_title(ctx) == "Before"
      end
    end

    # What the page's process keeps of a membership for a few seconds.
    defp remember(view, ctx, member) do
      change(view, fn socket ->
        later = System.monotonic_time(:millisecond) + :timer.minutes(1)
        key = {KilnCMS.Accounts.Scoping, ctx.admin.id, ctx.site.id}
        Process.put(key, {{:member, Ash.load!(member, :custom_role, authorize?: false)}, later})
        socket
      end)
    end

    defp saved_title(view, ctx) do
      render(view)
      stored_title(ctx)
    end
  end

  describe "a page that mounts afresh because too much was kept" do
    setup %{conn: conn} do
      Process.flag(:trap_exit, true)
      site = org("hold-afresh")
      user = editor(site)
      {:ok, view, _html} = live_isolated(conn, __MODULE__.SavingPage)
      test = self()

      change(view, fn socket ->
        socket
        |> Phoenix.Component.assign(test: test, current_user: user, current_org: site)
        |> PageHold.hold(:idle)
      end)

      for n <- 1..501, do: send(view.pid, {:message, n})
      %{view: view, user: user, id: user.id}
    end

    defp mounts_afresh!(view) do
      ref = Process.monitor(view.pid)
      send(view.pid, :kiln_role_expiry)
      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :held_too_long}}, 2_000
    end

    test "saves first what it had, as the account is now", %{view: view, user: user, id: id} do
      Ash.Seed.update!(user, %{name: "New name"})
      mounts_afresh!(view)
      assert_received {:saved_as, %{id: ^id, name: "New name"}}
    end

    test "saves nothing once a role behind it has ended, judged since or not", %{view: view} do
      change(view, &(&1 |> PageHold.hold(:role) |> PageHold.release(:role)))
      mounts_afresh!(view)
      refute_received {:saved_as, _user}
    end

    test "saves nothing once the password was changed", %{view: view, user: user} do
      Ash.Seed.update!(user, %{hashed_password: "another"})
      mounts_afresh!(view)
      refute_received {:saved_as, _user}
    end
  end

  # What its browser keeps and sends is `assets/test/inline_regions.test.mjs`
  # and `e2e/tests/in_context_undecided.spec.js`.
  describe "the page edited in place" do
    setup %{conn: conn} do
      site = org("hold-inline")
      timeout!(site)
      admin = admin_member(site)
      [first, second] = ids = [Ash.UUID.generate(), Ash.UUID.generate()]
      blocks = for id <- ids, do: %{"_type" => "heading", "text" => "Before", "id" => id}

      page =
        CMS.create_page!(%{title: "Inline", slug: "hold-#{site.slug}", blocks: blocks},
          actor: admin,
          tenant: site.id
        )

      conn = signed_in(conn, admin, site)
      {:ok, view, _html} = live(conn, ~p"/editor/site/page/#{page.slug}")

      %{
        view: view,
        site: site,
        page: page,
        admin: admin,
        conn: conn,
        first: first,
        second: second
      }
    end

    defp texts(ctx) do
      page = CMS.get_page!(ctx.page.id, authorize?: false, tenant: ctx.site.id)
      for block <- page.blocks, do: {block.value.id, block.value.text}
    end

    defp edit(view, id, value),
      do: render_hook(view, "update_block", %{"id" => id, "value" => value})

    defp rejoined(ctx, id, version) do
      render_hook(ctx.view, "resend_blocks", %{
        "blocks" => [%{"id" => id, "value" => "Typed offline", "version" => to_string(version)}],
        "rejoined" => true
      })
    end

    test "asks for text and order it dropped, and saves them", ctx do
      %{view: view, first: first, second: second} = ctx
      edit(view, first, "Typed before")
      assert_reply(view, %{taken: true})
      Process.cancel_timer(socket(view).assigns.autosave_timer)

      unjudged(view, ctx.conn, fn ->
        edit(view, first, "Typed meanwhile")
        assert_reply(view, %{taken: false})
        send(view.pid, :autosave)
        assert [{^first, "Before"}, _second] = texts(ctx)
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:undecided", %{send_again: true})

      # Nothing else is taken in first, nor does the autosave draw the page.
      edit(view, second, "Too early")
      assert_reply(view, %{taken: false})
      assert [{^first, "Before"}, _second] = texts(ctx)

      render_hook(view, "resend_blocks", %{
        "blocks" => [%{"id" => first, "value" => "Typed meanwhile", "version" => "1"}],
        "order" => [second, first]
      })

      assert_reply(view, %{taken: [^first]})
      assert_push_event(view, "kiln:decided", %{})
      assert render(view) =~ "Typed meanwhile"
      assert texts(ctx) == [{second, "Before"}, {first, "Typed meanwhile"}]
    end

    test "an answer with nothing in it leaves the page as it was", ctx do
      unjudged(ctx.view, ctx.conn, fn -> render_hook(ctx.view, "open_add", %{"at" => "end"}) end)
      check(ctx.view, ctx.conn, 60)
      assert_push_event(ctx.view, "kiln:undecided", %{send_again: true})

      render_hook(ctx.view, "resend_blocks", %{"blocks" => [], "order" => [ctx.first, ctx.second]})

      assert_push_event(ctx.view, "kiln:decided", %{})
      assert socket(ctx.view).assigns.save_state == :saved
    end

    test "a new process shows and holds what the one before it had not saved", ctx do
      assert rejoined(ctx, ctx.first, ctx.page.lock_version) =~ "Typed offline"
      send(ctx.view.pid, :autosave)
      render(ctx.view)
      assert [{_first, "Typed offline"}, {_second, "Before"}] = texts(ctx)
    end

    test "it says so when somebody saved since, and takes nothing in", ctx do
      html = rejoined(ctx, ctx.first, ctx.page.lock_version - 1)
      assert_reply(ctx.view, %{taken: []})
      assert html =~ "saved elsewhere while you were offline"
      refute html =~ "Typed offline"
      assert socket(ctx.view).assigns.save_state == :saved
    end

    test "of several texts it refuses the ones typed over an older record", ctx do
      %{first: first, second: second, page: %{lock_version: version}} = ctx

      html =
        render_hook(ctx.view, "resend_blocks", %{
          "blocks" => [
            %{"id" => first, "value" => "Typed offline", "version" => to_string(version - 1)},
            %{"id" => second, "value" => "Typed after", "version" => to_string(version)}
          ],
          "rejoined" => true
        })

      assert_reply(ctx.view, %{taken: [^second]})
      assert html =~ "saved elsewhere while you were offline"
      assert html =~ "Typed after"
      refute html =~ "Typed offline"
      send(ctx.view.pid, :autosave)
      render(ctx.view)
      assert [{^first, "Before"}, {^second, "Typed after"}] = texts(ctx)
    end

    test "with nothing to take in, a new process still draws its regions", ctx do
      before = socket(ctx.view).assigns.region_version
      render_hook(ctx.view, "resend_blocks", %{"blocks" => [], "rejoined" => true})
      assert_reply(ctx.view, %{taken: []})
      assert socket(ctx.view).assigns.region_version == before + 1
      assert socket(ctx.view).assigns.save_state == :saved
    end

    test "it says so when the block was never saved", ctx do
      html = rejoined(ctx, Ash.UUID.generate(), ctx.page.lock_version)
      assert html =~ "some could not be restored"
      assert socket(ctx.view).assigns.save_state == :saved
    end

    test "text sent again is no use of the session, and a malformed one is nothing", ctx do
      refute KilnCMSWeb.IdleSession.activity_event?("resend_blocks")

      for blocks <- [nil, "x", [nil], [%{"id" => ctx.first, "value" => [%{}]}]],
          more <- [%{}, %{"rejoined" => true}] do
        render_hook(
          ctx.view,
          "resend_blocks",
          Map.merge(%{"blocks" => blocks, "order" => 1}, more)
        )
      end

      assert socket(ctx.view).assigns.save_state == :saved
    end
  end

  describe "the pane beside a preview" do
    setup %{conn: conn} do
      site = org("hold-pane")
      timeout!(site)
      admin = admin_member(site)
      id = Ash.UUID.generate()

      page =
        CMS.create_page!(
          %{
            title: "Pane",
            slug: "hold-#{site.slug}",
            blocks: [%{"_type" => "heading", "text" => "Before", "id" => id}]
          },
          actor: admin,
          tenant: site.id
        )

      conn = signed_in(conn, admin, site)
      {:ok, view, html} = live(conn, ~p"/editor/presentation/page/#{page.slug}")

      # Without these the browser neither says that nothing is taken in, nor
      # brings the text.
      assert html =~ ~s(id="undecided-notice")
      assert has_element?(view, "#presentation-bar[phx-hook=InlineUnsaved][data-state=saved]")
      assert has_element?(view, "#presentation-bar[data-version='#{page.lock_version}']")

      %{view: view, site: site, page: page, conn: conn, id: id}
    end

    defp typed(id, value, version),
      do: %{"id" => id, "value" => value, "version" => to_string(version)}

    defp stored(ctx) do
      page = CMS.get_page!(ctx.page.id, authorize?: false, tenant: ctx.site.id)
      {page.title, hd(page.blocks).value.text}
    end

    test "asks for the text it dropped, and a save has it", ctx do
      %{view: view, id: id} = ctx
      render_hook(view, "edit_field", %{"field" => "title"})
      assert has_element?(view, "#scalar-title[phx-hook=InlineField]")
      render_hook(view, "update_scalar", %{"field" => "title", "value" => "Typed before"})
      assert_reply(view, %{taken: true})
      render_hook(view, "edit_field", %{"block" => id})

      unjudged(view, ctx.conn, fn ->
        edit(view, id, "Typed meanwhile")
        assert_reply(view, %{taken: false})
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:undecided", %{send_again: true})

      # A save before the text is back would store the old one.
      render_hook(view, "save", %{})
      assert stored(ctx) == {"Pane", "Before"}

      render_hook(view, "resend_blocks", %{
        "blocks" => [
          typed(id, "Typed meanwhile", 1),
          typed("title", "Typed title", 1),
          typed("excerpt", "Not on a page", 1)
        ]
      })

      assert_reply(view, %{taken: [^id, "title"]})
      assert_push_event(view, "kiln:decided", %{})
      assert has_element?(view, "#presentation-bar[data-state=unsaved]")
      assert render_hook(view, "save", %{}) =~ "Saved."
      assert stored(ctx) == {"Typed title", "Typed meanwhile"}
    end

    test "a new process holds what the one before it had not saved, and can save it", ctx do
      version = ctx.page.lock_version

      html =
        render_hook(ctx.view, "resend_blocks", %{
          "blocks" => [typed("title", "Typed title", version), typed(ctx.id, "Typed", version)],
          "rejoined" => true
        })

      assert html =~ "Typed"
      ctx.view |> element("button", "Save") |> render_click()
      assert stored(ctx) == {"Typed title", "Typed"}
    end

    test "it says so when somebody saved since, or some of it has no place", ctx do
      send_all = fn blocks ->
        render_hook(ctx.view, "resend_blocks", %{"blocks" => blocks, "rejoined" => true})
      end

      html = send_all.([typed(ctx.id, "Typed offline", ctx.page.lock_version - 1)])
      assert_reply(ctx.view, %{taken: []})
      assert html =~ "saved elsewhere while you were offline"
      refute html =~ "Typed offline"
      assert socket(ctx.view).assigns.save_state == :saved

      html = send_all.([typed("excerpt", "Typed offline", ctx.page.lock_version)])
      assert html =~ "some could not be restored"
      assert socket(ctx.view).assigns.save_state == :saved
      assert stored(ctx) == {"Pane", "Before"}
    end

    test "a malformed answer is nothing", ctx do
      for blocks <- [nil, "x", [nil], [typed("title", %{}, 1)], [typed(ctx.id, [%{}], 1)]] do
        render_hook(ctx.view, "resend_blocks", %{"blocks" => blocks})
      end

      assert socket(ctx.view).assigns.save_state == :saved
    end
  end

  # What a `phx-change` event does. One that saves, sends or deletes is not sent again
  # after a hold: somebody else may have made another change since.
  @writes_at_once ~w(
    adopt block_task_link item_tag move_parent section_layout set_columns switch_variant
    update_condition update_field
  )
  @stores_typing_only ~w(
    @change @event assist_instruction block_task_draft category_new_draft change
    change_note change_send check_everyone_phrase check_member_email check_recipient
    col_update_child comment_draft draft_form edit field_filter_draft filter
    filter_change flags item_type_validate link_validate markdown_mode_change
    mint_form_changed person_filter_search pick_run pick_step_type pick_type preview
    ref_filter ref_new_change ref_search ref_select release_draft_change search
    search_av_media search_file_media search_media search_readers search_subscribers
    select_vendor_locale task_draft_change try typed validate validate_admin validate_edit
    validate_import validate_invite validate_member validate_password
    validate_picker_upload validate_profile validate_readback validate_role
    validate_role_edit validate_segment validate_site validate_subscriber validate_tier
  )

  # `data-writes-at-once` says so to `assets/js/held_typing.js`. An event in neither
  # list is a new one: read its handler, put it in one, and mark it if it writes.
  test "every control that writes on change is marked as such, and no other" do
    controls =
      for file <- Path.wildcard("lib/kiln_cms_web/**/*.ex"),
          [_all, event | marked] <-
            Regex.scan(
              ~r/phx-change=["{]([^"}]+)["}](\s+data-writes-at-once\b)?/,
              File.read!(file)
            ),
          do: {file, event, marked != []}

    assert Enum.sort(@writes_at_once ++ @stores_typing_only) ==
             controls |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()

    for {file, event, marked?} <- controls do
      assert marked? == event in @writes_at_once, "#{event} in #{file}"
    end
  end

  # `assets/js/held_typing.js` sends these again; which ones is its own test and
  # `e2e/tests/forms_undecided.spec.js`.
  describe "a form of the console" do
    setup %{conn: conn} do
      site = org("hold-form")
      timeout!(site)
      admin = admin_member(site)
      %{site: site, admin: admin, conn: signed_in(conn, admin, site)}
    end

    # Dropped, then sent again: taken in, and no use of the session.
    defp sent_again(view, ctx, event, params) do
      unjudged(view, ctx.conn, fn -> render_hook(view, event, params) end)
      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:decided", %{})
      change(view, &put_in(&1.private.kiln_idle.touched_at, nil))
      html = render_hook(view, event, Map.put(params, "_resent", "true"))
      assert socket(view).private.kiln_idle.touched_at == nil
      html
    end

    test "the SEO table takes in what it dropped", ctx do
      page =
        CMS.create_page!(%{title: "Row", slug: "hold-#{ctx.site.slug}"},
          actor: ctx.admin,
          tenant: ctx.site.id
        )

      {:ok, view, _html} = live(ctx.conn, ~p"/editor/seo?type=page")
      rows = %{"rows" => %{page.id => %{"seo_title" => "Typed meanwhile"}}}
      assert sent_again(view, ctx, "edit", rows) =~ "One document has unsaved changes."
      view |> element("#seo-bulk-form") |> render_submit()

      assert CMS.get_page!(page.id, authorize?: false, tenant: ctx.site.id).seo_title ==
               "Typed meanwhile"
    end

    test "text that found no place after a hold is said to be lost", ctx do
      {:ok, view, html} = live(ctx.conn, ~p"/editor/seo")
      refute html =~ "some could not be restored"
      assert render_hook(view, "typing_lost", %{}) =~ "some could not be restored"
      refute KilnCMSWeb.IdleSession.activity_event?("typing_lost")
    end

    test "the form builder takes in what it dropped", ctx do
      form =
        CMS.create_form!(%{name: "Contact", slug: "hold-#{ctx.site.slug}"},
          actor: ctx.admin,
          tenant: ctx.site.id
        )

      {:ok, view, _html} = live(ctx.conn, ~p"/editor/forms/#{form.id}?tab=general")
      assert has_element?(view, "#form-builder[data-drafts=false]")

      sent_again(view, ctx, "draft_form", %{
        "_target" => ["form", "name"],
        "form" => %{"name" => "Typed meanwhile"}
      })

      # Said to be lost if this process goes.
      assert has_element?(view, "#form-builder[data-drafts=true]")
      assert has_element?(view, "input[name='form[name]'][value='Typed meanwhile']")
    end
  end

  describe "a role that ends while the session can't be judged" do
    setup %{conn: conn} do
      site = org("hold-role")
      timeout!(site)
      user = editor(site)
      admin = admin_member(site)

      page =
        CMS.create_page!(%{title: "Before", slug: "hold-#{site.slug}"},
          actor: admin,
          tenant: site.id
        )

      # Long enough for the page to open on a busy host.
      ends = DateTime.add(DateTime.utc_now(), 6, :second)
      conn = signed_in(conn, user, site)

      user.id
      |> KilnCMS.Accounts.get_org_membership!(site.id, authorize?: false)
      |> Ash.Seed.update!(%{granted_role: :admin, granted_role_expires_at: ends})

      %{site: site, admin: admin, page: page, conn: conn, ends: ends}
    end

    defp wait_past(ends),
      do: Process.sleep(max(DateTime.diff(ends, DateTime.utc_now(), :millisecond), 0) + 50)

    defp role_ended?(view), do: not PageHold.held?(socket(view), :role) and not ending?(view)
    defp ending?(view), do: socket(view).private.kiln_role_expiry.ends != []

    test "is judged after it, and the page is given back once", ctx do
      view = open!(ctx)

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed meanwhile")
        before = render(view)
        wait_past(ctx.ends)
        send(view.pid, :kiln_role_expiry)
        send(view.pid, :kiln_role_expiry_again)
        assert render(view) == before
        refute role_ended?(view)
      end)

      check(view, ctx.conn, 60)
      assert_push_event(view, "kiln:undecided", %{send_again: true})
      send(view.pid, :kiln_role_expiry_again)
      refute role_ended?(view)
      refute_push_event(view, "kiln:decided", %{}, 50)

      # One answer from the browser is enough for both.
      assert send_again(view, ctx, "Typed meanwhile") =~ "Typed meanwhile"
      assert role_ended?(view)
      assert_push_event(view, "kiln:decided", %{})
      refute_push_event(view, "kiln:decided", %{}, 50)
    end

    test "keeps the page held when the session is judged first", ctx do
      view = open!(ctx)
      record = socket(view).assigns.record
      # The read of an id like this is not answered.
      change(view, &put_in(&1.assigns.record, %{record | id: "not an id"}))
      wait_past(ctx.ends)
      assert_push_event(view, "kiln:undecided", %{send_again: false}, 2_000)

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed meanwhile")
        assert PageHold.held?(socket(view), :idle)
      end)

      check(view, ctx.conn, 60)
      send_again(view, %{ctx | page: record}, "Typed meanwhile")
      refute PageHold.held?(socket(view), :idle)
      assert PageHold.held?(socket(view), :role)
      refute_push_event(view, "kiln:decided", %{}, 50)

      change(view, &put_in(&1.assigns.record, record))
      assert send_again(view, ctx, "Typed meanwhile") =~ "Typed meanwhile"
      assert_push_event(view, "kiln:decided", %{})
    end

    test "is not what a save before leaving goes by", ctx do
      view = open!(ctx)
      type_title(view, "Typed before")
      stop_autosave(view)

      unjudged(view, ctx.conn, fn ->
        type_title(view, "Typed meanwhile")
        wait_past(ctx.ends)
      end)

      check(view, ctx.conn, 1800)
      assert_redirect(view, ~p"/sign-in", 2_000)
      assert saved(ctx).title == "Before"
    end
  end
end
