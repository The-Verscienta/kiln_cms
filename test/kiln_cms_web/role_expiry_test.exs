defmodule KilnCMSWeb.RoleExpiryTest do
  @moduledoc """
  A console page opened under a temporary role is judged again when that role
  ends (`KilnCMSWeb.RoleExpiry`), for the site it is on: it leaves when its
  reader may no longer open it, and is mounted afresh when they may.

  Each test opens every page it needs under one long grant and then brings its end
  forward (`end_grant!/3`), so no step has to be done before a role runs out. A
  page's own timer closes it at the expiry, so the tests that show the other hooks
  refuse on their own stop that timer first.
  """
  # async: false — `PrivateFields.all/1` is cached per org in a global cache, and
  # one test defines a private field on the shared default org.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.RoleExpiry

  @moduletag :capture_log

  # Longer than any test takes: a role ends when the test says so (`end_grant!/3`).
  @grant_seconds 3600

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

  # How long a page gets to leave, or to tell its browser something: the default
  # 100 ms is too short on a busy machine, and one that never does fails all the same.
  @leaves_within 10_000

  defp assert_judged_again({_lv, ref}) do
    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :role_ended}}, @leaves_within
  end

  # Ends the role granted on `record` until `expires_at`, for the database and for
  # the open `pages`: the end is moved to a moment from now wherever they hold it,
  # and waited for. A page that still has its timer is judged by it.
  defp end_grant!(record, expires_at, pages) do
    ends_at = DateTime.add(DateTime.utc_now(), 50, :millisecond)
    Ash.Seed.update!(record, %{granted_role_expires_at: ends_at})
    for page <- pages, do: bring_forward(page, expires_at, ends_at)
    Process.sleep(max(DateTime.diff(ends_at, DateTime.utc_now(), :millisecond), 0) + 50)
  end

  defp bring_forward({lv, _ref}, from, to), do: bring_forward(lv, from, to)

  defp bring_forward(lv, from, to) do
    test = self()

    :sys.replace_state(lv.pid, fn state ->
      %{ends: ends, timer: timer} = state.socket.private.kiln_role_expiry
      left = Process.read_timer(timer)
      wait = DateTime.diff(from, DateTime.utc_now(), :millisecond)
      send(test, {lv.pid, Enum.any?(ends, fn {at, _step} -> at == from end), left, wait})

      # What the process remembers of the memberships, and the end components ask for.
      for {key, value} <- Process.get(), do: Process.put(key, move(value, from, to))
      # Not due yet, the page arms its timer again, for the new end.
      if left, do: send(self(), :kiln_role_expiry)
      move(state, from, to)
    end)

    assert_received {pid, noted?, left, wait} when pid == lv.pid
    assert noted?, "the page did not note the end of the role"
    # The timer a page was left with stood for the end it had.
    if left, do: assert_in_delta(left, wait, 60_000)
  end

  # `term` with the moment `from` replaced by `to`, however deep: the account and the
  # membership are held by the page, its forms and its components.
  defp move(from, from, to), do: to

  defp move(%_{} = struct, from, to),
    do: Map.merge(struct, move(Map.from_struct(struct), from, to))

  defp move(%{} = map, from, to), do: Map.new(map, fn {k, v} -> {k, move(v, from, to)} end)
  defp move([head | tail], from, to), do: [move(head, from, to) | move(tail, from, to)]

  defp move(tuple, from, to) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> move(from, to) |> List.to_tuple()

  defp move(term, _from, _to), do: term

  # Runs `fun`, which types into the page, without the autosave that may come due
  # before it is done: what is typed is still unsaved when the role ends.
  defp unsaved(lv, fun) do
    on_socket(lv, fn socket ->
      Phoenix.LiveView.attach_hook(socket, :no_autosave, :handle_info, fn
        :autosave, socket -> {:halt, socket}
        _message, socket -> {:cont, socket}
      end)
      # Ahead of the hook that saves.
      |> update_in([Access.key!(:private), :lifecycle, Access.key!(:handle_info)], fn hooks ->
        {hook, [_ | _] = others} = List.pop_at(hooks, -1)
        [hook | others]
      end)
    end)

    fun.()

    # One that has fired already is handled ahead of the second of these.
    on_socket(lv, fn socket ->
      if timer = socket.assigns.autosave_timer, do: Process.cancel_timer(timer)
      socket
    end)

    on_socket(lv, &Phoenix.LiveView.detach_hook(&1, :no_autosave, :handle_info))
  end

  defp on_socket(lv, fun),
    do: :sys.replace_state(lv.pid, fn state -> %{state | socket: fun.(state.socket)} end)

  defp posts! do
    admin = user!(:admin)

    for title <- ["First trail", "Second trail"] do
      CMS.create_post!(
        %{title: title, slug: unique_slug()},
        actor: admin
      )
    end
  end

  defp draft_page!(admin, title),
    do: CMS.create_page!(%{title: title, slug: unique_slug()}, actor: admin)

  # A private text field on pages, and a word to put in it.
  defp secret_field!(admin) do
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

    "canary-#{System.unique_integer([:positive])}"
  end

  defp reference_field!(admin, type, name, target, extra) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: type,
          name: name,
          label: name,
          field_type: :reference,
          target_type: target,
          multiple: true
        },
        extra
      ),
      actor: admin
    )
  end

  defp change_card(lv, card, field, page, params) do
    lv
    |> element("#{card}-title")
    |> render_change(%{"_kiln_inline" => %{field => %{page.id => params}}})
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

      end_grant!(user, expires_at, [patched, submitted, pushed, idle])

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(first))

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
               render_submit(submitted, "record_consent", %{"consent" => %{"kind" => "photo"}})

      send(pushed.pid, {:trail_updated, first.id})
      assert_redirect(pushed, @admin_denied, @leaves_within)

      assert_redirect(idle, @admin_denied, @leaves_within)
    end

    test "a role granted on the site's membership is judged the same way", %{conn: conn} do
      [first, second] = posts!()
      user = user!(:viewer)
      membership = member!(user, :editor)
      conn = log_in(conn, user)
      expires_at = grant!(membership, :admin)

      patched = conn |> open!(trail_path(first)) |> stop_timer!()
      idle = open!(conn, trail_path(first))
      end_grant!(membership, expires_at, [patched, idle])

      assert {:error, {:live_redirect, %{to: @admin_denied}}} =
               render_patch(patched, trail_path(second))

      assert_redirect(idle, @admin_denied, @leaves_within)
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

      end_grant!(short, expires_at, [])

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
      end_grant!(membership, expires_at, [pushed, idle])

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
      end_grant!(user, expires_at, [alerts, home, trail])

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

      end_grant!(user, expires_at, [in_context, presentation])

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

      end_grant!(membership, expires_at, views)

      for lv <- views,
          do: assert_redirect(lv, "/access-denied?needs=type&type=page", @leaves_within)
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

      end_grant!(user, expires_at, [lv])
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

      unsaved(lv, fn ->
        lv |> form("#page-editor", form: %{title: "Typed title"}) |> render_change()
      end)

      end_grant!(user, expires_at, [lv])
      send(lv.pid, :autosave)
      render(lv)

      assert CMS.get_page!(page.id, actor: admin).title == "Typed title"
    end

    # A record card, the search of a reference field and the list of records
    # connecting here are components that read once and keep what they read.
    test "the content editor's lists of other records are read again", %{conn: conn} do
      admin = user!(:admin)
      reference_field!(admin, :post, "linked", "page", %{edit_inline: true})
      reference_field!(admin, :page, "used_by", "post", %{inverse_label: "Pages using this"})

      linked = draft_page!(admin, "Quiet linked")
      other = draft_page!(admin, "Quiet other")

      post =
        CMS.create_post!(
          %{
            title: "Host",
            slug: unique_slug(),
            custom_fields: %{"linked" => [%{"id" => linked.id, "type" => "page"}]}
          },
          actor: admin
        )

      source =
        CMS.create_page!(
          %{
            title: "Quiet source",
            slug: unique_slug(),
            custom_fields: %{"used_by" => [%{"id" => post.id, "type" => "post"}]}
          },
          actor: admin
        )

      # What the post keeps of the linked record's title is the first one.
      CMS.update_page!(linked, %{title: "Quiet renamed"}, actor: admin)

      # Reads pages only while the temporary role lasts.
      user = user!(:viewer)
      membership = member!(user, :editor)
      Ash.Seed.update!(membership, %{readable_types: ["post"], editable_types: ["post"]})
      conn = log_in(conn, user)
      expires_at = grant!(membership, :admin)

      lv = open!(conn, ~p"/editor/content/post/#{post.id}")
      card = "#cf-ref-linked-#{linked.id}-inline"
      lv |> element("#{card}-toggle") |> render_click()
      change_card(lv, card, "linked", linked, %{"title" => "Typed in the card"})

      lv
      |> element("#custom-field-linked")
      |> render_hook("ref_search", %{"_kiln_ref_q" => %{"linked" => "Quiet"}})

      html = render(lv)
      for title <- ["Quiet renamed", other.title, source.title], do: assert(html =~ title)
      assert has_element?(lv, "#{card}-card")

      end_grant!(membership, expires_at, [lv])
      render(lv)
      html = render(lv)

      for title <- ["Quiet renamed", other.title, source.title, "Typed in the card"],
          do: refute(html =~ title)

      refute has_element?(lv, "#{card}-card")
      refute has_element?(lv, "#{card}-toggle")
      # The row stays: dropping it would unlink the record on the next save.
      assert has_element?(lv, "#cf-ref-linked-#{linked.id}")
      assert %{inline_dirty: dirty} = :sys.get_state(lv.pid).socket.assigns
      assert dirty == %{}
    end

    test "a record card keeps what is typed and may still be written", %{conn: conn} do
      admin = user!(:admin)
      reference_field!(admin, :post, "linked", "page", %{edit_inline: true})
      secret = secret_field!(admin)

      [typed, clean, moved] =
        for title <- ["Typed page", "Clean page", "Moved page"] do
          CMS.create_page!(
            %{
              title: title,
              slug: unique_slug(),
              custom_fields: %{"secret" => "#{secret} #{title}"}
            },
            actor: admin
          )
        end

      post =
        CMS.create_post!(
          %{
            title: "Host",
            slug: unique_slug(),
            custom_fields: %{
              "linked" => for(page <- [typed, clean, moved], do: %{"id" => page.id})
            }
          },
          actor: admin
        )

      user = Ash.Seed.update!(user!(:editor), %{field_read_grants: %{"page" => []}})
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/content/post/#{post.id}")
      card = &"#cf-ref-linked-#{&1.id}-inline"

      for page <- [typed, clean, moved],
          do: lv |> element("#{card.(page)}-toggle") |> render_click()

      for page <- [typed, moved] do
        change_card(lv, card.(page), "linked", page, %{
          "title" => "Typed over #{page.title}",
          "custom_fields" => %{"secret" => "typed secret"}
        })
      end

      CMS.update_page!(moved, %{title: "Changed elsewhere"}, actor: admin)

      end_grant!(user, expires_at, [lv])
      render(lv)
      html = render(lv)

      refute html =~ secret
      refute html =~ "typed secret"
      assert has_element?(lv, "#{card.(clean)}-card[data-inline-status=clean]")
      assert has_element?(lv, "#{card.(typed)}-card[data-inline-status=dirty]")
      # Someone saved it since: nothing is written over that unseen.
      assert has_element?(lv, "#{card.(moved)}-card[data-inline-status=stale]")
      # What was typed there still holds its row, so a removal is refused.
      lv |> element("#custom-field-linked") |> render_hook("ref_remove", %{"id" => moved.id})
      assert has_element?(lv, "#custom-field-linked-refusal", "This record changed since you")
      assert has_element?(lv, "#{card.(moved)}-card")

      lv |> element("#{card.(typed)}-save") |> render_click()
      saved = CMS.get_page!(typed.id, actor: admin)
      assert saved.title == "Typed over Typed page"
      assert saved.custom_fields["secret"] == "#{secret} Typed page"
    end

    test "a comparison made after the role ended leaves its private fields out",
         %{conn: conn} do
      admin = user!(:admin)
      secret = secret_field!(admin)

      page =
        CMS.create_page!(
          %{title: "Theirs", slug: unique_slug(), custom_fields: %{"secret" => "old #{secret}"}},
          actor: admin
        )

      page =
        CMS.update_page!(page, %{custom_fields: %{"secret" => "new #{secret}"}}, actor: admin)

      user = Ash.Seed.update!(user!(:editor), %{field_read_grants: %{"page" => []}})
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)

      lv = open!(conn, ~p"/editor/content/page/#{page.id}")
      lv |> form("#page-editor", form: %{title: "Typed title"}) |> render_change()
      # Saved by someone else meanwhile, so the page keeps the record it holds.
      CMS.update_page!(page, %{title: "Changed elsewhere"}, actor: admin)

      end_grant!(user, expires_at, [lv])
      render(lv)
      assigns = :sys.get_state(lv.pid).socket.assigns
      assert assigns.record.lock_version == page.lock_version
      refute inspect(assigns.record) =~ secret

      first = List.last(assigns.versions)

      for pick <- [first.id, "current"],
          do: render_click(lv, "toggle_compare", %{"version_id" => pick})

      html = render_click(lv, "open_compare", %{})
      assert html =~ "Compare versions"
      refute html =~ secret
    end

    test "a value typed into a field that is now private does not stop a save",
         %{conn: conn} do
      admin = user!(:admin)
      secret = secret_field!(admin)

      page =
        CMS.create_page!(
          %{title: "Theirs", slug: unique_slug(), custom_fields: %{"secret" => secret}},
          actor: admin
        )

      user = Ash.Seed.update!(user!(:editor), %{field_read_grants: %{"page" => []}})
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/content/page/#{page.id}")

      unsaved(lv, fn ->
        lv
        |> form("#page-editor",
          form: %{title: "Typed title", custom_fields: %{"secret" => "typed secret"}}
        )
        |> render_change()
      end)

      end_grant!(user, expires_at, [lv])
      send(lv.pid, :autosave)
      render(lv)

      saved = CMS.get_page!(page.id, actor: admin)
      assert saved.title == "Typed title"
      assert saved.custom_fields["secret"] == secret
    end

    test "an analysis the end stopped is not reported as failed", %{conn: conn} do
      page = CMS.create_page!(%{title: "Theirs", slug: unique_slug()}, actor: user!(:admin))
      user = user!(:editor)
      conn = log_in(conn, user)
      grant!(user, :admin)
      lv = open!(conn, ~p"/editor/content/page/#{page.id}")
      socket = :sys.get_state(lv.pid).socket
      socket = Phoenix.Component.assign(socket, :intel_loading?, true)

      assert {:noreply, socket} =
               KilnCMSWeb.ContentEditorLive.handle_async(
                 :content_intel,
                 {:exit, {:shutdown, :cancel}},
                 socket
               )

      refute socket.assigns.intel_loading?
      assert socket.assigns.flash == %{}
    end

    test "the SEO table keeps its typed rows and drops those it may not write",
         %{conn: conn} do
      admin = user!(:admin)
      [first, second, moved] = for n <- 1..3, do: draft_page!(admin, "Row #{n}")

      user = Ash.Seed.update!(user!(:editor), %{field_grants: %{"page" => ["seo_title"]}})
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/seo?type=page&state=draft")
      clean = conn |> open!(~p"/editor/seo?type=page") |> watch()

      lv
      |> form("#seo-bulk-form", %{
        "rows" => %{
          first.id => %{"seo_title" => "Typed title", "seo_description" => "Typed words"},
          moved.id => %{"seo_title" => "Typed over"}
        }
      })
      |> render_change()

      CMS.update_page!(moved, %{title: "Changed elsewhere"}, actor: admin)
      end_grant!(user, expires_at, [lv, clean])
      html = render(lv)

      # One that holds nothing typed starts afresh.
      assert_judged_again(clean)

      assert html =~ "Typed title"
      refute html =~ "Typed words"
      assert has_element?(lv, "#seo-row-#{second.id}")
      assert has_element?(lv, "#seo-row-#{moved.id} [role=alert]")
      assert has_element?(lv, "#seo-#{first.id}-seo_description[disabled]")

      lv |> form("#seo-bulk-form") |> render_submit()
      assert CMS.get_page!(first.id, actor: admin).seo_title == "Typed title"
    end

    test "the SEO table leaves when its typed rows can't be saved", %{conn: conn} do
      page = draft_page!(user!(:admin), "Row")
      user = user!(:viewer)
      membership = member!(user, :editor)
      Ash.Seed.update!(membership, %{editable_types: ["post"]})
      conn = log_in(conn, user)
      expires_at = grant!(membership, :admin)
      lv = open!(conn, ~p"/editor/seo?type=page")

      lv
      |> form("#seo-bulk-form", %{"rows" => %{page.id => %{"seo_title" => "Typed title"}}})
      |> render_change()

      end_grant!(membership, expires_at, [lv])
      assert_redirect(lv, "/access-denied?needs=type&type=page", @leaves_within)
    end

    test "an unsaved new document joins again", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      new = conn |> open!(~p"/editor/content/page/new") |> watch()
      end_grant!(user, expires_at, [new])
      assert_judged_again(new)
    end

    # The page asks what is left by its reader's membership.
    test "a page that can't read what is left stays, and asks again", %{conn: conn} do
      user = user!(:editor)
      member!(user, :editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = conn |> open!(~p"/editor/content/page/new") |> stop_timer!()
      {_lv, ref} = watched = watch(lv)
      end_grant!(user, expires_at, [lv])

      KilnCMS.Test.FailingReads.error_reads(:org_membership, fn ->
        send(lv.pid, :kiln_role_expiry)

        assert %{waiting: %{}, timer: timer} =
                 :sys.get_state(lv.pid).socket.private.kiln_role_expiry

        assert is_integer(Process.read_timer(timer))
      end)

      refute_received {:DOWN, ^ref, :process, _pid, _reason}
      send(lv.pid, :kiln_role_expiry_again)
      assert_judged_again(watched)
    end

    test "the form builder keeps its drafts when only a platform role ends", %{conn: conn} do
      user = user!(:editor)
      member!(user, :admin)
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: user!(:admin))
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/forms/#{form.id}")
      end_grant!(user, expires_at, [lv])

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

      editor_until = grant!(editor, :editor)
      admin_until = grant!(admin, :admin)
      platform_until = grant!(platform, :admin)

      media = open!(editor_conn, ~p"/media")
      compliance = open!(admin_conn, ~p"/editor/compliance")
      accounts = open!(platform_conn, ~p"/editor/accounts")

      end_grant!(editor, editor_until, [media])
      end_grant!(admin, admin_until, [compliance])
      end_grant!(platform, platform_until, [accounts])

      flash = assert_redirect(media, @editor_denied, @leaves_within)
      assert flash["info"] =~ "Your temporary access has ended"
      assert_redirect(compliance, @admin_denied, @leaves_within)
      assert_redirect(accounts, @platform_denied, @leaves_within)
    end

    test "the result of a task started before the expiry is not taken", %{conn: conn} do
      user = user!(:editor)
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = conn |> open!(~p"/editor/compliance") |> stop_timer!()
      end_grant!(user, expires_at, [lv])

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
               KilnCMSWeb.PresentationLive,
               KilnCMSWeb.SeoBulkLive
             ]
    end

    # A page that stays open has to have its components read again too. One
    # that keeps what it read must do that when its actor changes, so a new
    # component is a decision to review: `ReferencePicker`, `ReferenceInline`,
    # `ReverseField` and `NavBadge` read again; `NotificationBell` reads the
    # person's own rows; the inspector's tabs keep nothing; `HoursPaste` reads
    # no record and keeps the text typed into it; `HoursOpenNow` reads none
    # either, and says only what the input it is under holds, as its page hands
    # it over; `SpecialDateDialog` reads nothing, and its page judges what it
    # asks for when it asks.
    test "holds no component that has not been looked at" do
      {:ok, modules} = :application.get_key(:kiln_cms, :modules)

      components =
        for module <- modules,
            Code.ensure_loaded!(module),
            function_exported?(module, :__live__, 0),
            module.__live__()[:kind] == :component,
            name = inspect(module),
            not String.starts_with?(name, "KilnCMSWeb.Auth"),
            do: name

      assert Enum.sort(components) == [
               "KilnCMSWeb.ContentEditor.HoursOpenNow",
               "KilnCMSWeb.ContentEditor.HoursPaste",
               "KilnCMSWeb.ContentEditor.InspectorHistoryComponent",
               "KilnCMSWeb.ContentEditor.InspectorPreviewComponent",
               "KilnCMSWeb.ContentEditor.InspectorSettingsComponent",
               "KilnCMSWeb.ContentEditor.ReferenceInline",
               "KilnCMSWeb.ContentEditor.ReferencePicker",
               "KilnCMSWeb.ContentEditor.ReverseField",
               "KilnCMSWeb.NavBadge",
               "KilnCMSWeb.NotificationBell",
               "KilnCMSWeb.SpecialDateDialog"
             ]
    end
  end

  describe "a read that fails when the role ends" do
    alias Phoenix.LiveView.Lifecycle

    test "is tried again, and only a refusal or an absence is an answer" do
      reads = fn answers ->
        {:ok, agent} = Agent.start_link(fn -> answers end)
        fn -> Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end) end
      end

      failed = {:error, %DBConnection.ConnectionError{message: "timeout"}}
      refused = {:error, %Ash.Error.Forbidden{}}
      absent = {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}}

      assert {:ok, 1} = RoleExpiry.reread(reads.([failed, {:ok, 1}]))
      assert :undecided = RoleExpiry.reread(reads.([failed, failed]))

      for answer <- [refused, absent, :gone],
          do: assert(RoleExpiry.reread(reads.([answer])) == answer)
    end

    test "decides nothing on any page that stays open", %{conn: conn} do
      admin = user!(:admin)
      slug = unique_slug()
      page = CMS.create_page!(%{title: "Theirs", slug: slug}, actor: admin)
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: admin)
      conn = log_in(conn, admin)

      for {view, path, key} <- [
            {KilnCMSWeb.ContentEditorLive, ~p"/editor/content/page/#{page.id}", :record},
            {KilnCMSWeb.InContextEditLive, ~p"/editor/site/page/#{slug}", :record},
            {KilnCMSWeb.PresentationLive, ~p"/editor/presentation/page/#{slug}", :record},
            {KilnCMSWeb.FormBuilderLive, ~p"/editor/forms/#{form.id}", :form}
          ] do
        socket = :sys.get_state(open!(conn, path).pid).socket
        # An id the read fails on, neither refused nor absent.
        unreadable = %{socket.assigns[key] | id: "not an id"}
        socket = Phoenix.Component.assign(socket, key, unreadable)
        assert view.role_ended(socket) == :undecided, inspect(view)
      end
    end

    # The page stays as it is, with the text, and takes nothing in until the
    # question is answered.
    test "holds the page as it is and asks again", %{conn: conn} do
      user = user!(:editor)
      member!(user, :admin)
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: user!(:admin))
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = conn |> open!(~p"/editor/forms/#{form.id}") |> stop_timer!()
      end_grant!(user, expires_at, [lv])

      held = :sys.get_state(lv.pid).socket
      broken = Phoenix.Component.assign(held, :form, %{held.assigns.form | id: "not an id"})

      assert {:halt, waiting} = Lifecycle.handle_event("set_tab", %{"tab" => "entries"}, broken)
      assert waiting.assigns == broken.assigns
      assert waiting.redirected == nil
      assert Process.read_timer(waiting.private.kiln_role_expiry.timer) > 1_000
      Process.cancel_timer(waiting.private.kiln_role_expiry.timer)

      answered = Phoenix.Component.assign(waiting, :form, held.assigns.form)
      assert {:cont, %{assigns: assigns}} = Lifecycle.handle_event("set_tab", %{}, answered)
      assert %{role: :editor, granted_role: nil} = assigns.actor
    end

    # Its browser can't bring the drafts to a new process.
    test "waits ten minutes with a page that can't send again", %{conn: conn} do
      Process.flag(:trap_exit, true)
      user = user!(:editor)
      member!(user, :admin)
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: user!(:admin))
      conn = log_in(conn, user)
      expires_at = grant!(user, :admin)
      lv = open!(conn, ~p"/editor/forms/#{form.id}")

      :sys.replace_state(lv.pid, fn state ->
        update_in(state.socket.assigns.form, &%{&1 | id: "not an id"})
      end)

      end_grant!(user, expires_at, [lv])
      assert_push_event(lv, "kiln:undecided", %{send_again: false}, @leaves_within)
      {_lv, ref} = watched = watch(lv)

      waited = fn minutes ->
        :sys.replace_state(lv.pid, fn state ->
          since = System.monotonic_time(:millisecond) - :timer.minutes(minutes)
          put_in(state.socket.private.kiln_role_expiry.waiting.since, since)
        end)

        send(lv.pid, :kiln_role_expiry_again)
      end

      waited.(9)
      :sys.get_state(lv.pid)
      refute_received {:DOWN, ^ref, :process, _pid, _reason}
      waited.(10)
      assert_judged_again(watched)
    end
  end

  # The database does not answer when the role ends, and later it does. What the
  # browser puts into its answer to `kiln:undecided` is
  # `e2e/tests/editor_undecided.spec.js`.
  describe "the content editor while nobody can say" do
    @citation "form[blocks][0][citation]"

    setup %{conn: conn} do
      admin = user!(:admin)
      blocks = [%{"_type" => "quote", "text" => "Words"}, %{"_type" => "rich_text"}]

      page =
        CMS.create_page!(%{title: "Theirs", slug: unique_slug(), blocks: blocks}, actor: admin)

      user = user!(:editor)
      conn = log_in(conn, user)

      # Two sessions of one document are two writers, as in production.
      on_exit(fn -> Application.put_env(:kiln_cms, :collab_prototype, true) end)
      Application.put_env(:kiln_cms, :collab_prototype, false)
      %{admin: admin, page: page, user: user, conn: conn}
    end

    # Open under a temporary role that has ended, on a database that is away.
    defp undecided!(ctx, before_end \\ fn _lv -> :ok end) do
      expires_at = grant!(ctx.user, :admin)
      lv = open!(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
      # The autosave comes only when a test sends it.
      unsaved(lv, fn -> before_end.(lv) end)
      database(lv, "not an id")
      end_grant!(ctx.user, expires_at, [lv])
      assert_push_event(lv, "kiln:undecided", %{send_again: false}, @leaves_within)
      lv
    end

    # The record's id decides whether the read of it is answered.
    defp database(lv, id) do
      :sys.replace_state(lv.pid, fn state ->
        update_in(state.socket.assigns.record, &%{&1 | id: id})
      end)
    end

    defp tick(lv) do
      send(lv.pid, :kiln_role_expiry_again)
      :sys.get_state(lv.pid)
      lv
    end

    defp stamp(lv) do
      %{assigns: assigns} = :sys.get_state(lv.pid).socket
      html = render(lv)
      [stamp] = Regex.run(~r/name="_form_version" value="([^"]*)"/, html, capture: :all_but_first)
      assert String.starts_with?(stamp, assigns.form_nonce)
      stamp
    end

    # The form as the page has it, typed into while nothing was taken in.
    defp send_again(lv, ctx, typed, list \\ %{}) do
      [quote_block, _rich] = ctx.page.blocks

      form = %{
        "title" => Map.get(typed, "form[title]", "Theirs"),
        "slug" => ctx.page.slug,
        "blocks" => %{
          "0" => %{
            "id" => quote_block.value.id,
            "text" => "Words",
            "citation" => Map.get(typed, @citation, "")
          }
        }
      }

      list = Map.merge(%{"names" => Map.keys(typed)}, list)

      render_hook(lv, "recover_form", %{
        "_form_version" => stamp(lv),
        "_form_unsaved" => Jason.encode!(list),
        "form" => form
      })
    end

    defp prose(text) do
      %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => text}]}
        ]
      }
    end

    defp type_title(lv, title),
      do: lv |> form("#page-editor", form: %{title: title}) |> render_change()

    defp autosaved!(lv) do
      %{assigns: %{autosave_timer: timer}} = :sys.get_state(lv.pid).socket
      assert is_reference(timer)
      send(lv.pid, :autosave)
      render(lv)
    end

    test "text typed meanwhile is saved once it is decided", ctx do
      lv = undecided!(ctx)
      [_quote, rich] = ctx.page.blocks

      refute type_title(lv, "Typed title") =~ "Typed title"
      body = %{"id" => rich.value.id, "doc" => prose("Typed prose")}
      render_hook(lv, "rich_text_body", body)
      # The page counts a body as had only when it is told so.
      assert_reply(lv, %{taken: false})

      database(lv, ctx.page.id)
      # Any other event, or the timer, would draw the old text over the new.
      refute render_hook(lv, "switch_inspector_tab", %{"tab" => "history"}) =~ "Typed title"
      tick(lv)
      assert_push_event(lv, "kiln:undecided", %{send_again: true}, @leaves_within)
      assert %{actor: %{granted_role: :admin}} = :sys.get_state(lv.pid).socket.assigns

      typed = %{"form[title]" => "Typed title", @citation => "Typed too"}
      html = send_again(lv, ctx, typed, %{"texts" => %{rich.value.id => prose("Typed prose")}})
      assert_push_event(lv, "kiln:decided", %{}, @leaves_within)
      assert html =~ "Typed title"
      refute html =~ "some could not be restored"

      autosaved!(lv)
      saved = CMS.get_page!(ctx.page.id, actor: ctx.admin)
      assert saved.title == "Typed title"
      assert [%{value: %{citation: "Typed too"}}, %{value: rich}] = saved.blocks
      assert inspect(rich) =~ "Typed prose"
      assert %{granted_role: nil} = :sys.get_state(lv.pid).socket.assigns.actor
    end

    test "an autosave that came due meanwhile runs after all", ctx do
      lv = undecided!(ctx, &type_title(&1, "Typed before"))
      send(lv.pid, :autosave)
      render(lv)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Theirs"

      database(lv, ctx.page.id)
      tick(lv)
      render(lv)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Typed before"
    end

    test "text taken back meanwhile is not saved", ctx do
      lv = undecided!(ctx, &type_title(&1, "Typed before"))
      type_title(lv, "Theirs")
      database(lv, ctx.page.id)
      refute send_again(lv, ctx, %{}) =~ "Typed before"
      send(lv.pid, :autosave)
      render(lv)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Theirs"
    end

    # A single-line input can't show a line break, so the browser posts these
    # without. A heading with no level shows the one it is published with.
    @code "<pre><code>one\ntwo</code></pre>"
    @lines "Said here\r\nand there"

    defp columns_page!(ctx) do
      children = [
        %{"_type" => "rich_text", "body" => KilnCMS.Blocks.PortableText.from_html(@code)},
        %{"_type" => "quote", "text" => @lines, "citation" => "Theirs"},
        %{"_type" => "heading", "text" => "No level"}
      ]

      children = Enum.map(children, &Map.put(&1, "id", Ash.UUID.generate()))

      blocks = [
        %{"_type" => "columns", "columns" => [%{"blocks" => children}, %{"blocks" => []}]},
        %{"_type" => "quote", "text" => @lines, "citation" => @lines}
      ]

      page =
        CMS.create_page!(%{title: "Theirs", slug: unique_slug(), blocks: blocks},
          actor: ctx.admin
        )

      %{ctx | page: page}
    end

    # As the browser has them: `typed` by the last part of the name.
    defp send_columns(lv, ctx, title, typed, names) do
      [%{value: columns}, %{value: quote_block}] = ctx.page.blocks
      [%{"blocks" => children}, _empty] = columns.columns
      [rich, said, heading] = Enum.map(children, & &1["id"])

      render_hook(lv, "recover_form", %{
        "_form_version" => stamp(lv),
        "_form_unsaved" => Jason.encode!(%{"names" => names.(columns.id, said)}),
        "col_child" => %{
          columns.id => %{
            rich => %{"html" => "<pre><code>onetwo</code></pre>"},
            said => Map.merge(%{"text" => "Said hereand there", "citation" => "Theirs"}, typed),
            heading => %{"text" => "No level", "level" => "2"}
          }
        },
        "form" => %{
          "title" => title,
          "slug" => ctx.page.slug,
          "blocks" => %{
            "0" => %{"id" => columns.id},
            "1" => %{
              "id" => quote_block.id,
              "text" => "Said here\nand there",
              "citation" => "Said hereand there"
            }
          }
        }
      })
    end

    defp column(page) do
      [%{value: %{columns: [%{"blocks" => children} | _]}} | _] = page.blocks
      children
    end

    test "what the browser shows without its line breaks is left alone", ctx do
      ctx = columns_page!(ctx)
      lv = undecided!(ctx)
      assert render(lv) =~ "one\ntwo"
      render_hook(lv, "switch_inspector_tab", %{"tab" => "history"})
      database(lv, ctx.page.id)
      send_columns(lv, ctx, "Theirs", %{}, fn _block, _child -> [] end)
      assert_push_event(lv, "kiln:decided", %{}, @leaves_within)

      assert has_element?(lv, "#page-editor[data-dirty=false]")
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer == nil
      send(lv.pid, :autosave)
      render(lv)
      saved = CMS.get_page!(ctx.page.id, actor: ctx.admin)
      assert saved.blocks == ctx.page.blocks
      assert saved.lock_version == ctx.page.lock_version
    end

    test "so it is beside what was typed", ctx do
      ctx = columns_page!(ctx)
      lv = undecided!(ctx)
      type_title(lv, "Typed title")
      database(lv, ctx.page.id)

      send_columns(lv, ctx, "Typed title", %{"citation" => "Typed too"}, fn block, child ->
        ["form[title]", "col_child[#{block}][#{child}][citation]"]
      end)

      autosaved!(lv)
      saved = CMS.get_page!(ctx.page.id, actor: ctx.admin)
      assert saved.title == "Typed title"
      [rich, said, heading] = column(ctx.page)
      assert column(saved) == [rich, %{said | "citation" => "Typed too"}, heading]
    end

    test "a child's text taken back meanwhile is not saved", ctx do
      ctx = columns_page!(ctx)
      [_rich, said, _heading] = column(ctx.page)
      [%{value: %{id: block}} | _] = ctx.page.blocks

      lv =
        undecided!(ctx, fn lv ->
          render_hook(lv, "col_update_child", %{
            "id" => block,
            "child" => said["id"],
            "field" => "citation",
            "value" => "Typed before"
          })
        end)

      type_title(lv, "Theirs")
      database(lv, ctx.page.id)
      refute send_columns(lv, ctx, "Theirs", %{}, fn _, _ -> [] end) =~ "Typed before"
      send(lv.pid, :autosave)
      render(lv)
      saved = CMS.get_page!(ctx.page.id, actor: ctx.admin)
      assert column(saved) == column(ctx.page)
    end

    test "a sign-out from another device does not wait, and nothing is saved", ctx do
      lv = undecided!(ctx, &type_title(&1, "Typed before"))
      send(lv.pid, :autosave)
      render(lv)

      %{assigns: %{current_session_jti: jti}} = :sys.get_state(lv.pid).socket
      send(lv.pid, {:session_revoked, jti})
      assert_redirect(lv, "/sign-in", @leaves_within)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Theirs"
    end

    test "someone else's save meanwhile is a conflict", ctx do
      lv = undecided!(ctx)
      type_title(lv, "Typed title")
      theirs = open!(log_in(build_conn(), ctx.admin), ~p"/editor/content/page/#{ctx.page.id}")
      theirs |> form("#page-editor", form: %{title: "Saved by them"}) |> render_submit()

      database(lv, ctx.page.id)
      send_again(lv, ctx, %{"form[title]" => "Typed title"})
      html = render(lv)
      assert has_element?(lv, "#edit-conflict")
      assert html =~ "Typed title"

      send(lv.pid, :autosave)
      render(lv)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Saved by them"
    end

    test "text the page knows to stand over a newer save is a conflict", ctx do
      lv = undecided!(ctx)
      type_title(lv, "Typed title")
      database(lv, ctx.page.id)

      render_hook(lv, "recover_form", %{
        "_form_version" => String.replace(stamp(lv), ~r/[^-]*\z/, ""),
        "_form_unsaved" => Jason.encode!(%{"names" => ["form[title]"]}),
        "form" => %{"title" => "Typed title", "slug" => ctx.page.slug}
      })

      assert has_element?(lv, "#edit-conflict")
    end

    test "nothing is saved for someone who may not stay", ctx do
      lv = undecided!(ctx, &type_title(&1, "Typed before"))
      type_title(lv, "Typed title")
      send(lv.pid, :autosave)
      render(lv)
      # What they may not read is not there for them.
      database(lv, Ash.UUID.generate())
      send_again(lv, ctx, %{"form[title]" => "Typed title"})
      assert_redirect(lv, "/access-denied?needs=type&type=page", @leaves_within)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Theirs"
    end

    test "is given up after a minute, for a fresh page", ctx do
      # The test's own page ends with it.
      Process.flag(:trap_exit, true)
      lv = undecided!(ctx)
      type_title(lv, "Typed title")
      {_lv, ref} = watched = watch(lv)
      tick(lv)
      refute_received {:DOWN, ^ref, :process, _pid, _reason}

      :sys.replace_state(lv.pid, fn state ->
        update_in(state.socket.private.kiln_role_expiry.waiting.since, &(&1 - 60_000))
      end)

      send(lv.pid, :kiln_role_expiry_again)
      assert_judged_again(watched)
      assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Theirs"
    end

    test "is asked at its own pace, whatever a component is sent", ctx do
      lv = undecided!(ctx) |> stop_timer!()
      # It may have been asked again by then.
      flush_undecided()
      for _event <- 1..3, do: send(lv.pid, :kiln_role_expiry)
      render(lv)
      refute_push_event(lv, "kiln:undecided", _payload, 200)
    end

    defp flush_undecided do
      receive do
        {_ref, {:push_event, "kiln:undecided", _payload}} -> flush_undecided()
      after
        0 -> :ok
      end
    end

    test "the page has the notice, hidden until it is needed", ctx do
      lv = undecided!(ctx)
      assert has_element?(lv, "#undecided-notice[role=status][hidden]", "Nothing is being saved")
    end
  end

  # The card's own process is the page's, but it is refused ahead of the page: what the
  # page then decides, and when, must not leave the text with the browser alone.
  describe "what a record card was not given as the role ended" do
    setup %{conn: conn} do
      admin = user!(:admin)
      reference_field!(admin, :post, "linked", "page", %{edit_inline: true})
      linked = draft_page!(admin, "Linked")

      post =
        CMS.create_post!(
          %{
            title: "Host",
            slug: unique_slug(),
            custom_fields: %{"linked" => [%{"id" => linked.id}]}
          },
          actor: admin
        )

      user = user!(:editor)
      expires_at = grant!(user, :admin)
      lv = conn |> log_in(user) |> open!(~p"/editor/content/post/#{post.id}") |> stop_timer!()
      card = "#cf-ref-linked-#{linked.id}-inline"
      lv |> element("#{card}-toggle") |> render_click()
      end_grant!(user, expires_at, [lv])
      %{lv: lv, card: card, linked: linked, post: post, admin: admin}
    end

    defp held?(lv), do: KilnCMSWeb.PageHold.held?(:sys.get_state(lv.pid).socket)

    defp type_in_card(ctx),
      do: change_card(ctx.lv, ctx.card, "linked", ctx.linked, %{"title" => "Typed"})

    # What `FormUnsaved.sendAgain` sends: the form, with nothing unsaved of its own, and
    # the card's input, which has a change event of its own.
    defp answer(%{lv: lv} = ctx) do
      [stamp] =
        Regex.run(~r/name="_form_version" value="([^"]*)"/, render(lv), capture: :all_but_first)

      render_hook(lv, "recover_form", %{
        "_form_version" => stamp,
        "_form_unsaved" => Jason.encode!(%{"names" => []}),
        "form" => %{"title" => ctx.post.title, "slug" => ctx.post.slug}
      })

      assert_push_event(lv, "kiln:decided", %{}, @leaves_within)
      type_in_card(ctx)
    end

    defp taken_and_saved(%{lv: lv, card: card} = ctx) do
      refute held?(lv)
      refute :sys.get_state(lv.pid).socket.assigns.conflict
      assert has_element?(lv, "#{card}-card[data-inline-status=dirty]")
      # The Save is the person's to click: nothing wrote for them.
      assert CMS.get_page!(ctx.linked.id, actor: ctx.admin).title == "Linked"
      lv |> element("#{card}-save") |> render_click()
      assert CMS.get_page!(ctx.linked.id, actor: ctx.admin).title == "Typed"
    end

    test "is asked for when the page goes on", %{lv: lv} = ctx do
      type_in_card(ctx)
      assert_push_event(lv, "kiln:dropped", %{})
      assert_push_event(lv, "kiln:undecided", %{send_again: true}, @leaves_within)
      assert held?(lv)
      assert %{granted_role: nil} = :sys.get_state(lv.pid).socket.assigns.actor
      assert has_element?(lv, "#{ctx.card}-card[data-inline-status=clean]")

      # A browser that didn't hear it is asked again.
      send(lv.pid, :kiln_role_expiry_again)
      assert_push_event(lv, "kiln:undecided", %{send_again: true}, @leaves_within)

      answer(ctx)
      taken_and_saved(ctx)
    end

    test "is asked for when the timer had the page judged first", %{lv: lv} = ctx do
      :sys.replace_state(lv.pid, fn state ->
        send(self(), :kiln_role_expiry)
        false = KilnCMSWeb.RoleExpiry.component_event?()
        state
      end)

      assert_push_event(lv, "kiln:undecided", %{send_again: true}, @leaves_within)
      assert held?(lv)
      answer(ctx)
      taken_and_saved(ctx)
    end

    test "is asked for once a page nobody could judge can be", %{lv: lv} = ctx do
      put_id = fn id ->
        :sys.replace_state(lv.pid, fn state ->
          update_in(state.socket.assigns.record, &%{&1 | id: id})
        end)
      end

      put_id.("not an id")
      type_in_card(ctx)
      assert_push_event(lv, "kiln:undecided", %{send_again: false}, @leaves_within)
      assert held?(lv)

      put_id.(ctx.post.id)
      send(lv.pid, :kiln_role_expiry_again)
      assert_push_event(lv, "kiln:undecided", %{send_again: true}, @leaves_within)
      assert held?(lv)
      answer(ctx)
      taken_and_saved(ctx)
    end

    test "a page that can't be asked is told to go on, and its forms send by themselves", ctx do
      form = CMS.create_form!(%{name: "Contact", slug: unique_slug()}, actor: ctx.admin)
      user = user!(:editor)
      member!(user, :admin)
      expires_at = grant!(user, :admin)
      conn = log_in(Phoenix.ConnTest.build_conn(), user)
      lv = conn |> open!(~p"/editor/forms/#{form.id}") |> stop_timer!()
      end_grant!(user, expires_at, [lv])

      :sys.replace_state(lv.pid, fn state ->
        send(self(), :kiln_role_expiry)
        false = KilnCMSWeb.RoleExpiry.component_event?()
        state
      end)

      assert_push_event(lv, "kiln:decided", %{}, @leaves_within)
      refute held?(lv)
    end
  end

  # A component's events reach no LiveView hook (`IdleSession.ComponentActivity`).
  test "an event a component handles is not run once the role has ended" do
    socket = %Phoenix.LiveView.Socket{}
    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Process.put({KilnCMSWeb.RoleExpiry, :ends_at}, past)

    refute KilnCMSWeb.RoleExpiry.component_event?()
    assert_receive :kiln_role_expiry_component_dropped, 2_000

    # The browser hears in the answer itself that nothing was taken.
    assert {:noreply, dropped} =
             KilnCMSWeb.NotificationBell.handle_event("not-an-event", %{}, socket)

    assert dropped == KilnCMSWeb.PageHold.dropped(socket)
    refute dropped == socket

    Process.put({KilnCMSWeb.RoleExpiry, :ends_at}, DateTime.add(past, 60, :second))
    assert KilnCMSWeb.RoleExpiry.component_event?()
  end
end
