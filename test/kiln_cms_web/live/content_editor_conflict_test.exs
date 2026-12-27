defmodule KilnCMSWeb.ContentEditorConflictTest do
  @moduledoc """
  When another editor saves a draft first, the optimistic lock rejects this
  editor's save and the content editor shows a conflict banner (saving paused)
  with a Reload that recovers the latest version.

  When someone moves the record to the trash (or purges it) while it is open,
  the banner says so instead: no Reload, since there is nothing to reload, the
  typed text kept to copy, and a way back to the content list. The editor
  hears it from the trash itself (#2529); a trash it never heard of is found
  by the next write, which is refused (#2332). A restore turns the banner
  into a reload offer.
  """
  use KilnCMSWeb.ConnCase, async: true

  use Oban.Testing, repo: KilnCMS.Repo

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing.FireWorker

  @password "password123456"

  defp authed_user(role) do
    email = "conflict-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp slug, do: "conflict-#{System.unique_integer([:positive])}"

  # A publish landing while an editor has the draft open is the race
  # `:autosave`'s row-level `state == :draft` filter exists for (#1015). The
  # LiveView's own `draft?/1` guard reads the SOCKET's record, which is still
  # the stale draft, so it calls the action — and the action refuses at the row.
  #
  # This test is here because the refusal's user-visible half is the promise the
  # fix rests on: `StaleRecord` has to keep landing in `stale_conflict?/1`, so
  # the editor prompts a reload instead of retrying and failing on every
  # keystroke.
  test "a publish landing mid-edit surfaces the same conflict banner", %{conn: conn} do
    editor = authed_user(:editor)
    page = CMS.create_page!(%{title: "Draft in flight", slug: slug()}, actor: editor)

    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    # Typing schedules the debounce and puts the editor in `:saving`.
    lv |> form("#page-editor") |> render_change(%{"form" => %{"title" => "Still typing"}})

    # Someone else publishes — an admin, since publishing is not an editor's to
    # do. The socket still holds a `:draft` struct.
    admin =
      Ash.Seed.seed!(User, %{
        email: "conflict-admin-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    {:ok, _published} = CMS.publish_page(page, %{}, actor: admin)

    # Fire the debounce the way the timer would.
    send(lv.pid, :autosave)
    html = render(lv)

    assert html =~ "This content changed elsewhere"
    assert html =~ ~r/id="edit-conflict"[^>]*role="alert"/
    assert has_element?(lv, ~s(button[type="submit"][disabled]))

    # And the autosave wrote nothing to the now-published document.
    assert CMS.get_page!(page.id, actor: editor).title == "Draft in flight"
  end

  # Save on a draft goes through `:update`, whose `lock_version` a publish does
  # not move: the row's state is what tells the held draft from the live page.
  describe "a publish landing before an explicit Save" do
    for {name, from} <- [draft: :draft, "record in review": :in_review] do
      test "shows the banner on a #{name}, keeps the typed text and writes nothing",
           %{conn: conn} do
        editor = authed_user(:editor)
        admin = admin()
        page = CMS.create_page!(%{title: "Before", slug: slug()}, actor: editor)

        page =
          if unquote(from) == :in_review,
            do: CMS.submit_page_for_review!(page, %{}, actor: editor),
            else: page

        lv = open(conn, editor, page)
        {:ok, live} = CMS.publish_page(page, %{}, actor: admin)

        type_title(lv, "My unsaved words")

        lv
        |> form("#page-editor")
        |> render_submit(%{"form" => %{"unpublish_at" => "2099-01-01T00:00:00Z"}})

        assert has_element?(lv, ~s(#edit-conflict[role="alert"]), "Someone else saved changes")
        assert has_element?(lv, "#edit-conflict button", "Reload latest")
        assert has_element?(lv, ~s(button[type="submit"][disabled]))

        assert has_element?(
                 lv,
                 ~s(#page-editor input[name="form[title]"][value="My unsaved words"])
               )

        stored = reload(live)
        assert stored.state == :published
        assert stored.title == "Before"
        assert is_nil(stored.unpublish_at)
      end
    end
  end

  test "a concurrent save surfaces a conflict banner and Reload recovers", %{conn: conn} do
    editor = authed_user(:editor)
    page = CMS.create_page!(%{title: "Shared draft", slug: slug()}, actor: editor)

    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    # Someone else saves first, bumping lock_version out from under this editor.
    {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: editor)

    # This editor's save is now stale → conflict banner, no clobber.
    html = lv |> form("#page-editor") |> render_submit()
    assert html =~ "Someone else saved changes"
    # #179: the banner is announced to screen readers.
    assert html =~ ~r/id="edit-conflict"[^>]*role="alert"/
    assert CMS.get_page!(page.id, actor: editor).title == "Changed elsewhere"

    # #137: the blocked save also flashes feedback and disables the Save button.
    assert html =~ "This content changed elsewhere"
    assert has_element?(lv, ~s(button[type="submit"][disabled]))

    # Reloading clears the banner, recovers the latest version, and re-enables Save.
    reloaded = lv |> element("#edit-conflict button", "Reload latest") |> render_click()
    refute reloaded =~ "Someone else saved changes"
    assert reloaded =~ "Changed elsewhere"
    refute has_element?(lv, ~s(button[type="submit"][disabled]))
  end

  # #2532: `:restore_version` carries the optimistic lock, so a restore
  # confirmed from a session whose record someone has since saved over is
  # refused. It must pause saving behind the same conflict banner as a stale
  # save and leave the typed text alone, but its flash says the restore did
  # not happen (#2618), not the save conflict's "before saving".
  test "a restore over a concurrent save shows the conflict banner", %{conn: conn} do
    editor = authed_user(:editor)
    page = CMS.create_page!(%{title: "Original", slug: slug()}, actor: editor)
    page = CMS.update_page!(page, %{title: "Revised"}, actor: editor)

    [first | _] =
      CMS.list_page_versions!(actor: editor)
      |> Enum.filter(&(&1.version_source_id == page.id))
      |> Enum.sort_by(& &1.version_inserted_at, DateTime)

    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    lv
    |> form("#page-editor")
    |> render_change(%{
      "form" => %{"title" => "My unsaved words"},
      "_target" => ["form", "title"]
    })

    # Someone else saves first, bumping lock_version out from under this editor.
    {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: editor)

    # The typed text is saved before the preview (#3969), which finds the
    # conflict already.
    html = render_click(lv, "restore", %{"version_id" => first.id})
    refute has_element?(lv, "#restore-preview-dialog")

    assert html =~
             "Someone changed this content after you opened it, so the version wasn&#39;t restored. Reload latest, then restore again."

    refute html =~ "This content changed elsewhere"
    refute html =~ "Restored that version."
    assert has_element?(lv, ~s(#edit-conflict[role="alert"]), "Someone else saved changes")
    assert has_element?(lv, "#edit-conflict button", "Reload latest")
    assert has_element?(lv, ~s(button[type="submit"][disabled]))
    # The person's unsaved text is still in the form.
    assert has_element?(lv, ~s(#page-editor input[name="form[title]"][value="My unsaved words"]))
    # And the row keeps the other session's save.
    assert CMS.get_page!(page.id, actor: editor).title == "Changed elsewhere"
  end

  # Trashed without the broadcast reaching the editor (see
  # `trash_unannounced!/1`): the next write is what finds out.
  describe "the record is moved to the trash while open (#2332)" do
    @gone "This content was moved to the trash or deleted"

    defp admin, do: authed_user(:admin)

    defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

    # Raw, so the trash's read filter does not hide the row.
    defp row(page) do
      %{rows: [[title, working_title, lock_version, archived_at]]} =
        KilnCMS.Repo.query!(
          "SELECT title, working_title, lock_version, archived_at FROM pages WHERE id = $1",
          [Ecto.UUID.dump!(page.id)]
        )

      %{
        title: title,
        working_title: working_title,
        lock_version: lock_version,
        archived_at: archived_at
      }
    end

    # Straight to the row, so no `{:content_lifecycle, :trashed, _}` reaches
    # the editor (#2529): a broadcast lost between nodes, or a trash outside
    # the action. What these tests pin is the write-time fallback (#2332).
    defp trash_unannounced!(page),
      do: Ash.Seed.update!(reload(page), %{archived_at: DateTime.utc_now()})

    defp open(conn, user, page) do
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/page/#{page.id}")
      lv
    end

    defp type_title(lv, title) do
      lv
      |> form("#page-editor")
      |> render_change(%{"form" => %{"title" => title}, "_target" => ["form", "title"]})
    end

    defp assert_gone_banner(lv) do
      assert has_element?(lv, ~s(#edit-conflict[role="alert"]), @gone)
      assert has_element?(lv, ~s(#edit-conflict a[href="/editor"]), "Back to content")
      refute has_element?(lv, "#edit-conflict button", "Reload latest")
      assert has_element?(lv, ~s(button[type="submit"][disabled]))
      # Its tooltip says why, not "Reload" (nothing to reload).
      assert has_element?(lv, ~s(button[type="submit"][disabled][title*="moved to the trash"]))
    end

    # Before the fix the autosave wrote the typed title into the trashed row.
    test "an autosave is refused and the banner says the content is gone", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Before trash", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      type_title(lv, "Typed after the trash")
      trash_unannounced!(page)
      before = row(page)

      send(lv.pid, :autosave)
      render(lv)

      assert_gone_banner(lv)
      refute render(lv) =~ "This content changed elsewhere"
      assert row(page) == before
      assert row(page).title == "Before trash"
      # The typed text is still in the form, to copy.
      assert has_element?(lv, ~s(input[name="form[title]"][value="Typed after the trash"]))

      # And no further autosave is scheduled for a row that is not there.
      type_title(lv, "Still typing")
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer == nil
      assert row(page) == before
    end

    # Before the fix Reload raised on the trashed record and killed the editor.
    test "Reload on a record trashed after a conflict keeps the editor and the text",
         %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Shared draft", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: admin)
      type_title(lv, "Mine")
      lv |> form("#page-editor") |> render_submit()
      assert has_element?(lv, "#edit-conflict button", "Reload latest")

      trash_unannounced!(page)

      html = lv |> element("#edit-conflict button", "Reload latest") |> render_click()

      assert Process.alive?(lv.pid)
      assert_gone_banner(lv)
      refute html =~ "Reloaded the latest version."
      assert has_element?(lv, ~s(input[name="form[title]"][value="Mine"]))
    end

    # Before the fix the held struct published the working copy into the
    # trashed row and re-fired its artifacts.
    test "Publish changes on a trashed live page is refused and fires nothing",
         %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Live title", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()
      lv = open(conn, admin, page)

      type_title(lv, "Working copy title")
      send(lv.pid, :autosave)
      render(lv)
      assert row(page).working_title == "Working copy title"

      trash_unannounced!(page)
      KilnCMS.DataCase.drain_oban()
      before = row(page)

      render_click(lv, "workflow", %{"action" => "publish_changes"})

      assert_gone_banner(lv)
      assert row(page) == before
      assert row(page).title == "Live title"
      refute_enqueued(worker: FireWorker, args: %{"id" => page.id})
    end

    test "a workflow transition on a trashed draft shows the gone banner", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "To publish", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash_unannounced!(page)
      before = row(page)

      render_click(lv, "workflow", %{"action" => "publish"})

      assert_gone_banner(lv)
      assert row(page) == before
    end

    test "Mark reviewed on a trashed record shows the gone banner", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Review me", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash_unannounced!(page)
      before = row(page)

      render_click(lv, "mark_reviewed", %{})

      assert_gone_banner(lv)
      assert row(page) == before
    end

    test "restoring a version of a trashed record shows the gone banner", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Original", slug: slug()}, actor: admin)
      page = CMS.update_page!(page, %{title: "Revised"}, actor: admin)

      [first | _] =
        CMS.list_page_versions!(actor: admin)
        |> Enum.filter(&(&1.version_source_id == page.id))
        |> Enum.sort_by(& &1.version_inserted_at, DateTime)

      lv = open(conn, admin, page)
      render_click(lv, "restore", %{"version_id" => first.id})
      assert has_element?(lv, "#restore-preview-dialog")

      trash_unannounced!(page)
      before = row(page)

      html = render_click(lv, "confirm_restore", %{"version_id" => first.id})

      assert_gone_banner(lv)
      # The gone message, not the restore conflict's "Reload latest" (#2618).
      refute html =~ "the version wasn"
      assert row(page) == before
      assert row(page).title == "Revised"
    end

    # Before the fix the takeover's reload raised on the trashed record.
    test "a field lock handed over after the trash does not crash the editor",
         %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Locked", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash_unannounced!(page)
      send(lv.pid, {:lock_granted, "editing:page:#{page.id}", "title"})
      render(lv)

      assert Process.alive?(lv.pid)
      assert_gone_banner(lv)
    end

    # `:destroy` refuses a row already in the trash (#2332), so the Settings
    # tab's Move to trash on a record a peer trashed first gets `StaleRecord`.
    # What was asked for is done: say so and leave, not "someone else
    # changed this item's status first".
    test "Move to trash on a record someone already trashed", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Trash twice", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash_unannounced!(page)
      before = row(page)

      lv |> element("#inspector-move-to-trash") |> render_click()

      assert {"/editor", flash} = assert_redirect(lv)
      assert flash["info"] == "Someone else already moved this to the trash or deleted it."
      assert row(page) == before
    end
  end

  # A live document's Settings wait for Save, so a takeover by a session that
  # holds some unsaved leaves `save_state` at `:saved`, and its reload used to
  # drop them without a word (#3771).
  describe "a lock takeover with unsaved Settings on a live document (#3771)" do
    defp live_page(admin) do
      %{title: "Live title", slug: slug(), seo_title: "SEO before"}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(%{}, actor: admin)
    end

    defp type_seo(lv, value) do
      lv
      |> form("#page-editor")
      |> render_change(%{"form" => %{"seo_title" => value}, "_target" => ["form", "seo_title"]})

      assert %{settings_dirty?: true, save_state: :saved} = :sys.get_state(lv.pid).socket.assigns
    end

    defp grant_title(lv, page) do
      send(lv.pid, {:lock_granted, "editing:page:#{page.id}", "title"})
      render(lv)
      assert_push_event(lv, "lock_granted", %{field: "title"}, 0)
    end

    test "takes the flushed text and keeps the Settings", %{conn: conn} do
      admin = admin()
      page = live_page(admin)
      lv = open(conn, admin, page)
      type_seo(lv, "My SEO")

      CMS.save_page_working_copy!(page, %{working_title: "Flushed"}, actor: admin)
      grant_title(lv, page)

      assert has_element?(lv, ~s(input[name="form[title]"][value="Flushed"]))
      assert has_element?(lv, ~s([name="form[seo_title]"][value="My SEO"]))
      assert :sys.get_state(lv.pid).socket.assigns.settings_dirty?
      refute has_element?(lv, "#edit-conflict")

      lv |> form("#page-editor") |> render_submit()
      assert reload(page).working_fields["seo_title"] == "My SEO"
    end

    test "holds the form when the peer moved a setting too", %{conn: conn} do
      admin = admin()
      page = live_page(admin)
      lv = open(conn, admin, page)
      type_seo(lv, "My SEO")

      CMS.save_page_working_copy!(
        page,
        %{working_title: "Flushed", fields: %{"seo_title" => "Their SEO"}},
        actor: admin
      )

      grant_title(lv, page)

      assert has_element?(lv, "#edit-conflict", "Someone else saved changes")
      refute has_element?(lv, "#card-notice")
      assert has_element?(lv, ~s([name="form[seo_title]"][value="My SEO"]))
      assert reload(page).working_fields["seo_title"] == "Their SEO"
    end

    test "with nothing unsaved, reloads as before", %{conn: conn} do
      admin = admin()
      page = live_page(admin)
      lv = open(conn, admin, page)

      CMS.save_page_working_copy!(page, %{working_title: "Flushed"}, actor: admin)
      grant_title(lv, page)

      assert has_element?(lv, ~s(input[name="form[title]"][value="Flushed"]))
      refute has_element?(lv, "#edit-conflict")
    end

    test "after a publish in this session, the Settings are still kept", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Draft title", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)
      render_click(lv, "workflow", %{"action" => "publish"})
      type_seo(lv, "My SEO")

      CMS.save_page_working_copy!(reload(page), %{working_title: "Flushed"}, actor: admin)
      grant_title(lv, page)

      refute has_element?(lv, "#edit-conflict")
      assert has_element?(lv, ~s([name="form[seo_title]"][value="My SEO"]))
    end

    test "on a trashed document shows the gone banner and keeps them", %{conn: conn} do
      admin = admin()
      page = live_page(admin)
      lv = open(conn, admin, page)
      type_seo(lv, "My SEO")

      trash_unannounced!(page)
      grant_title(lv, page)

      assert_gone_banner(lv)
      assert has_element?(lv, ~s([name="form[seo_title]"][value="My SEO"]))
    end
  end

  # `Changes.BroadcastContentLifecycle` tells the open editor the moment the
  # trash, purge or restore commits. Every trash here goes through the code
  # interface, as the bulk bar, the API or a background sweep would, and the
  # assertions read the page with no further client event.
  describe "trashed elsewhere, learned without a write (#2529)" do
    @restored "This content was restored from the trash"

    defp trash!(page, actor), do: CMS.destroy_page!(reload(page), actor: actor)

    defp in_trash(page) do
      [trashed] = CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: page.id]])
      trashed
    end

    defp autosave_timer(lv), do: :sys.get_state(lv.pid).socket.assigns.autosave_timer

    test "a trash shows the gone banner and stops the pending autosave", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Open here", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      type_title(lv, "Typed before the trash")
      assert autosave_timer(lv)

      trash!(page, admin)
      render(lv)

      assert_gone_banner(lv)
      assert autosave_timer(lv) == nil
      assert has_element?(lv, ~s(input[name="form[title]"][value="Typed before the trash"]))
      assert row(page).title == "Open here"
    end

    test "a purge of a record trashed unannounced shows the gone banner", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Purge me", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash_unannounced!(page)
      refute has_element?(lv, "#edit-conflict")

      :ok = CMS.purge_page(in_trash(page), actor: admin)
      render(lv)

      assert_gone_banner(lv)
    end

    test "a dynamic-type entry's editor hears it on its type's name", %{conn: conn} do
      admin = admin()

      type =
        CMS.create_type_definition!(
          %{name: "gone#{System.unique_integer([:positive])}", label: "Gone"},
          actor: admin
        )

      entry = ContentTypes.create!(type.name, %{title: "Entry", slug: slug()}, actor: admin)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/content/#{type.name}/#{entry.id}")

      :ok = ContentTypes.destroy(type.name, entry, actor: admin)
      render(lv)

      assert has_element?(lv, ~s(#edit-conflict[role="alert"]), @gone)
      assert has_element?(lv, ~s(#edit-conflict a[href="/editor"]), "Back to content")
    end

    test "a refused trash leaves the editor as it was", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Still here", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.destroy_page(reload(page), actor: authed_user(:editor))

      render(lv)

      refute has_element?(lv, "#edit-conflict")
      refute has_element?(lv, ~s(button[type="submit"][disabled]))
    end

    test "a restore turns the gone banner into a reload offer", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Comes back", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      type_title(lv, "My words")
      trash!(page, admin)
      render(lv)
      assert_gone_banner(lv)

      CMS.restore_page!(in_trash(page), actor: admin)
      render(lv)

      assert has_element?(lv, "#edit-conflict #edit-conflict-restored", @restored)
      # Nor does the gone state's error flash linger beside the restored one.
      refute render(lv) =~ @gone
      refute has_element?(lv, "#edit-conflict", @gone)
      refute has_element?(lv, "#edit-conflict", "Someone else saved changes")
      refute has_element?(lv, "#edit-conflict a", "Back to content")
      assert has_element?(lv, "#edit-conflict button", "Reload latest")
      # Saving stays paused until the reload, and the tooltip no longer says
      # the content is gone.
      assert has_element?(lv, ~s(button[type="submit"][disabled]))
      refute has_element?(lv, ~s(button[type="submit"][title*="moved to the trash"]))
      # Its own tooltip says why, not the edit-conflict one (#3583).
      assert has_element?(
               lv,
               ~s(button[type="submit"][title="Reload to keep editing; saving is paused after a restore."])
             )

      # The typed text is still there to copy, and typing more schedules no
      # autosave over what came back.
      assert has_element?(lv, ~s(input[name="form[title]"][value="My words"]))
      type_title(lv, "My words, more")
      assert autosave_timer(lv) == nil
      assert row(page).title == "Comes back"

      # Nor does a Save sent past the disabled button.
      html = lv |> form("#page-editor") |> render_submit(%{"form" => %{"title" => "Forced"}})
      assert html =~ "saving is paused after a restore"
      assert row(page).title == "Comes back"

      lv |> element("#edit-conflict button", "Reload latest") |> render_click()

      refute has_element?(lv, "#edit-conflict")
      refute has_element?(lv, ~s(button[type="submit"][disabled]))

      refute has_element?(
               lv,
               ~s(button[type="submit"][title="Reload to keep editing; saving is paused after a restore."])
             )

      assert has_element?(lv, ~s(input[name="form[title]"][value="Comes back"]))
      assert %{title: "Comes back", archived_at: nil} = row(page)
    end

    test "trashed again after a restore, the editor is gone again", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Round trip", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash!(page, admin)
      # Let the editor take the trash before the restore: a restore that
      # commits first makes its re-read find the row, and it never goes gone.
      render(lv)
      assert_gone_banner(lv)

      CMS.restore_page!(in_trash(page), actor: admin)
      render(lv)
      assert has_element?(lv, "#edit-conflict-restored")

      trash!(page, admin)
      render(lv)

      assert_gone_banner(lv)
      refute has_element?(lv, "#edit-conflict-restored")
    end

    # Gone, the editor's text is unsaved, so settling first would refuse with
    # "Save your changes…". What was asked for is done.
    test "Move to trash in the gone state says it is done and leaves", %{conn: conn} do
      admin = admin()
      page = CMS.create_page!(%{title: "Already gone", slug: slug()}, actor: admin)
      lv = open(conn, admin, page)

      trash!(page, admin)
      render(lv)
      assert_gone_banner(lv)
      before = row(page)

      lv |> element("#inspector-move-to-trash") |> render_click()

      assert {"/editor", flash} = assert_redirect(lv)
      assert flash["info"] == "Someone else already moved this to the trash or deleted it."
      assert row(page) == before
    end
  end
end
