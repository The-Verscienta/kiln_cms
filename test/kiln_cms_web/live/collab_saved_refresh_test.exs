defmodule KilnCMSWeb.CollabSavedRefreshTest do
  @moduledoc """
  A co-editor's view of the *saved* record follows the persister's writes (#694).

  Under active collaboration only the elected persister autosaves — everyone else
  stands down (`KilnCMSWeb.CollabPersisterTest`). The cost was that a
  non-persisting session's `assign_record/2` never ran again, so its `@record`
  and `@versions` stayed at whatever they were on mount: the version list quietly
  stopped growing, and the version-compare modal (#467) turned that into a
  confidently wrong statement — "These two versions are identical" about a
  document that had since changed.

  A `{:record_saved, actor_id}` broadcast on the Presence editing topic now makes
  those sessions re-read. What they must NOT re-read is their own in-flight
  edits, which is asserted here too: refreshing the form on someone else's save
  would throw away what the person is typing, a worse bug than the one being
  fixed.
  """
  # async: false — "a peer's save cannot be silently clobbered by a session
  # mid-edit" flips `:collab_prototype` off, and that flag is global application
  # env read at mount by every editor session in the VM (`Crdt.enabled?/0`), not
  # something scoped to this test's processes. Run async, that flip switched
  # collaboration off underneath whatever else happened to be mounting an editor
  # at that moment. A session that mounts with the flag off never stands down,
  # so `KilnCMSWeb.CollabPersisterTest` got an ordinary autosave where it
  # expected "Synced live", and `KilnCMSWeb.CollabFragmentTest` lost its
  # `data-collab-fragment` attributes entirely (`@collab_token` is nil, so the
  # attribute is not rendered at all). Both failed only under a full run, passed
  # in isolation, and moved between tests with the seed — the shape a
  # global-state leak takes, not the presence race it reads as.
  # `KilnCMSWeb.CollabChannelTest` is sync for the same reason.
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest
  import KilnCMS.TipTapFixtures

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.WorkingCopy

  @password "password123456"

  defp authed_user(role \\ :editor) do
    email = "csr-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "csr-#{System.unique_integer([:positive])}"

  # Presence diffs and the saved broadcast both arrive asynchronously; never
  # assert on a fixed sleep. Deadline-based (#1349): the previous `tries` count
  # was exactly the budget shape ConnCase.eventually/4's docstring post-mortems.
  defp await(lv, fun) do
    KilnCMS.Test.Eventually.eventually(
      fn ->
        html = render(lv)
        fun.(html) && html
      end,
      message: fn -> "condition never held; last render:\n#{render(lv)}" end
    )
  end

  # The persister is the lowest user id among those present — the same
  # deterministic election the advisory field locks use.
  defp two_editors do
    a = authed_user()
    b = authed_user()
    {Enum.min_by([a, b], & &1.id), Enum.max_by([a, b], & &1.id)}
  end

  defp both_present(conn, page) do
    {low, high} = two_editors()

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")

    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    %{low: low, high: high, persister: lv_low, co_editor: lv_high}
  end

  defp pick(lv, id), do: render_click(lv, "toggle_compare", %{"version_id" => id})

  # Production's default (`KilnCMS.Collab.CRDT.enabled?/0`): two editors are two
  # independent writers. VM-global, so only safe while this module is
  # `async: false` (see the note above `use`).
  defp collab_off do
    previous = Application.get_env(:kiln_cms, :collab_prototype)
    Application.put_env(:kiln_cms, :collab_prototype, false)
    on_exit(fn -> Application.put_env(:kiln_cms, :collab_prototype, previous) end)
  end

  defp two_sessions(conn, page, role \\ :editor) do
    editor_a = authed_user(role)
    editor_b = authed_user(role)

    {:ok, lv_a, _} = conn |> log_in(editor_a) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_b, _} = build_conn() |> log_in(editor_b) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_b, &(&1 =~ "2 editing"))

    %{a: editor_a, lv_a: lv_a, lv_b: lv_b}
  end

  defp session(conn, page, user) do
    {:ok, lv, _} = conn |> recycle() |> log_in(user) |> live(~p"/editor/content/page/#{page.id}")
    lv
  end

  defp edit(lv, field, value) do
    lv
    |> form("#page-editor")
    |> render_change(%{"form" => %{field => value}, "_target" => ["form", field]})
  end

  defp rich_text_page(actor) do
    CMS.create_page!(
      %{title: "Alpha", slug: slug(), blocks: [%{"_type" => "rich_text", "legacy_html" => ""}]},
      actor: actor
    )
  end

  defp body_text(page, actor) do
    [%Ash.Union{value: %{body: [%{"children" => [%{"text" => text}]}]}}] =
      CMS.get_page!(page.id, actor: actor).blocks

    text
  end

  # The element id of the rich-text editor host, which carries the editor
  # generation: a new id is a TipTap remount.
  defp rich_host_id(lv) do
    [id] = Regex.run(~r/id="(rt-[^"]+)"/, render(lv), capture: :all_but_first)
    id
  end

  # The editor generation the rich-text host was mounted under, as the hook
  # reads it and sends it with every body push (#3284).
  defp editor_version(lv) do
    [version] =
      Regex.run(~r/data-editor-version="([^"]+)"/, render(lv), capture: :all_but_first)

    version
  end

  # The form generation its inputs were rendered under: the hidden
  # `_form_version` every change posts (#3284, #3877).
  defp form_version(lv) do
    [version] =
      Regex.run(~r/name="_form_version" value="([0-9a-f]+-\d+-[0-9a-f]*)"/, render(lv),
        capture: :all_but_first
      )

    version
  end

  # The same without the saved content it was built from, which a session's own
  # save moves too.
  defp generation(lv), do: lv |> form_version() |> String.replace(~r/-[^-]*\z/, "")

  # The element id of a date input's `phx-update="ignore"` wrapper: within a
  # session a new id is the only way a new date reaches the browser.
  defp date_host_id(lv, name \\ "scheduled-at") do
    [id] = Regex.run(~r/id="(#{name}-v?\d+)(?:-locked)?"/, render(lv), capture: :all_but_first)
    id
  end

  # A form change as the browser posts it, under the stamp it was rendered with.
  defp post_change(lv, stamp, field, params) do
    lv
    |> form("#page-editor")
    |> render_change(Map.merge(stamp, %{"form" => params, "_target" => ["form", field]}))
  end

  # What the `FormFocus` hook (assets/js/form_focus.js) sends: the field holding
  # typing the server has not had, or `nil`.
  defp report_unsent(lv, field, stamp \\ nil),
    do: render_hook(lv, "unsent_field", %{"field" => field, "stamp" => stamp || form_version(lv)})

  # The same form as another process rendered it: the page of a session whose
  # line dropped, which `lv` now answers.
  defp from_another_process(stamp) do
    [_nonce, version, saved] = String.split(stamp, "-")
    "0123456789abcdef-#{version}-#{saved}"
  end

  defp conflict?(lv), do: has_element?(lv, "#edit-conflict")

  # Runs `fun` once, between `lv`'s next write of `event` and its re-read of the
  # record: `EditorTelemetry.span/3` emits in the writing process as the write
  # returns.
  defp between_write_and_read(lv, event, fun) do
    id = {__MODULE__, make_ref()}
    pid = lv.pid

    :telemetry.attach(
      id,
      [:kiln_cms, :editor, event],
      fn _event, _measurements, _meta, _config ->
        if self() == pid do
          :telemetry.detach(id)
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp versions(page, actor) do
    CMS.list_page_versions!(actor: actor)
    |> Enum.filter(&(&1.version_source_id == page.id))
    |> Enum.sort_by(& &1.version_inserted_at, DateTime)
  end

  # How many rows this session's OWN version panel is rendering — one
  # `toggle_compare` control per version.
  defp version_rows(lv),
    do: lv |> render() |> String.split(~s(phx-click="toggle_compare")) |> length()

  # Asserted on the CO-EDITOR'S OWN RENDER, not on the database. An earlier
  # version of this test counted rows with `versions/2` and then waited for
  # "Beta" to appear anywhere in the co-editor's HTML — which `@record` alone
  # satisfies. Removing `load_versions/1` from the refresh left it green.
  test "the co-editor's version list follows the persister's autosave", %{conn: conn} do
    page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
    %{persister: persister, co_editor: co_editor} = both_present(conn, page)

    before = version_rows(co_editor)

    persister |> form("#page-editor", form: %{title: "Beta"}) |> render_change()
    send(persister.pid, :autosave)
    await(persister, &(&1 =~ "Saved"))

    # The panel grows without the co-editor doing anything.
    await(co_editor, fn _html -> version_rows(co_editor) > before end)
  end

  # The bug as #694 reported it: the modal states a conclusion, and the
  # conclusion was about a document that no longer existed.
  test "the compare modal does not call a changed draft identical", %{conn: conn} do
    page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
    %{low: low, persister: persister, co_editor: co_editor} = both_present(conn, page)

    [creation | _] = versions(page, low)

    pick(co_editor, creation.id)
    pick(co_editor, "current")
    assert render_click(co_editor, "open_compare", %{}) =~ "Compare versions"

    persister |> form("#page-editor", form: %{title: "Beta"}) |> render_change()
    send(persister.pid, :autosave)
    await(persister, &(&1 =~ "Saved"))

    # The comparison recomputes through `refresh_compare/2`, so the co-editor's
    # open modal now reports the change instead of denying it.
    html = await(co_editor, &(&1 =~ "Beta"))
    assert html =~ "Compare versions"
    refute html =~ "These two versions are identical"
  end

  # THE regression this fix originally shipped, and the reason `adopt_saved/2`
  # has a guard clause.
  #
  # `:autosave` carries `optimistic_lock(:lock_version)` and `do_autosave/1`
  # builds its changeset from `@record`. Advancing that assign while this
  # session's `@form` still holds older data handed the lock a version it
  # accepted — and the stale form then wrote straight over the peer's save, with
  # no conflict flash at all.
  #
  # Run with the collaboration prototype OFF, which is production's default
  # (`KilnCMS.Collab.CRDT.enabled?/0`). With it on, a non-persisting session
  # stands down instead of saving, so the lock is never reached and the bug is
  # invisible — the config the suite happens to run under was hiding it.
  #
  # The flag is VM-global, so this flip is only safe because the module is
  # `async: false` (see the note above `use`). Keep it that way: turning this
  # module async again silently breaks every other collab test that happens to
  # overlap it.
  #
  # Both sides edit the SAME field: `AshPhoenix.Form.params/1` is touched-only,
  # so sessions editing different fields merge harmlessly and prove nothing.
  test "a peer's save cannot be silently clobbered by a session mid-edit", %{conn: conn} do
    previous = Application.get_env(:kiln_cms, :collab_prototype)
    Application.put_env(:kiln_cms, :collab_prototype, false)
    on_exit(fn -> Application.put_env(:kiln_cms, :collab_prototype, previous) end)

    editor_a = authed_user()
    editor_b = authed_user()
    page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: editor_a)

    {:ok, lv_a, _} = conn |> log_in(editor_a) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_b, _} = build_conn() |> log_in(editor_b) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_b, &(&1 =~ "2 editing"))

    lv_b |> form("#page-editor", form: %{title: "From B"}) |> render_change()

    lv_a |> form("#page-editor", form: %{title: "From A"}) |> render_change()
    send(lv_a.pid, :autosave)
    await(lv_a, &(&1 =~ "Saved"))

    # B's autosave must fail the lock and say so, rather than reverting A.
    send(lv_b.pid, :autosave)
    await(lv_b, &(&1 =~ "changed elsewhere"))

    assert CMS.get_page!(page.id, actor: editor_a).title == "From A"
  end

  # The line this fix must not cross. In a collab session the co-editor's own
  # edits live in their form (and, for text, in the shared Y.Doc) — not in the
  # record that was just written. Rebuilding the form on someone else's save
  # would silently discard what they are typing.
  test "the co-editor's own unsaved edits survive the refresh", %{conn: conn} do
    page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
    %{persister: persister, co_editor: co_editor} = both_present(conn, page)

    co_editor
    |> form("#page-editor", form: %{seo_title: "Typed by the co-editor"})
    |> render_change()

    before = version_rows(co_editor)

    persister |> form("#page-editor", form: %{title: "Beta"}) |> render_change()
    send(persister.pid, :autosave)
    await(persister, &(&1 =~ "Saved"))

    # The version panel still follows — it is read-only and cannot lose
    # anything. `@record` deliberately does NOT, because this session has an
    # edit in flight and its next save has to keep failing the optimistic lock.
    await(co_editor, fn _html -> version_rows(co_editor) > before end)

    assert render(co_editor) =~ "Typed by the co-editor"
  end

  # One person, two tabs. The first echo guard compared ACTOR ids, which made a
  # session's own second window look like an echo and skip the refresh — so the
  # reported symptom still reproduced for one person with the document open
  # twice, which is at least as common as two people.
  test "a second tab of the same user is refreshed, not treated as an echo", %{conn: conn} do
    editor = authed_user()
    page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: editor)

    {:ok, tab_one, _} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    {:ok, tab_two, _} =
      build_conn() |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    tab_one |> form("#page-editor", form: %{title: "From tab one"}) |> render_change()
    send(tab_one.pid, :autosave)
    await(tab_one, &(&1 =~ "Saved"))

    await(tab_two, &(&1 =~ "From tab one"))
  end

  # Not a test of the echo guard — a solo re-read would be wasteful, not wrong,
  # so nothing here can observe it. What this pins is that adding a broadcast to
  # every persisting write left the single-editor path exactly as it was: the
  # session receives its own message and its in-flight edits are still there.
  test "a solo editor's autosave still behaves as before", %{conn: conn} do
    editor = authed_user()
    page = CMS.create_page!(%{title: "Solo", slug: slug()}, actor: editor)

    {:ok, lv, _} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    lv |> form("#page-editor", form: %{seo_title: "Untouched"}) |> render_change()
    send(lv.pid, :autosave)
    await(lv, &(&1 =~ "Saved"))

    assert render(lv) =~ "Untouched"
  end

  # #2772: with collaboration off the block is a plain editor from the start,
  # with no room to fail to reach, so it carries no collab attributes and no
  # "collaboration unavailable" notice for the hook to reveal.
  test "collaboration off renders no collab attributes and no unavailable notice", %{conn: conn} do
    collab_off()
    editor = authed_user()
    page = rich_text_page(editor)

    {:ok, lv, _} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    assert has_element?(lv, "[phx-hook=RichText]")
    refute has_element?(lv, "[data-collab-token]")
    refute has_element?(lv, "[data-collab-unavailable]")
  end

  # #2775. An idle session adopted the peer's lock version but kept its own
  # stale form, so its next edit posted that form whole (as the browser and
  # `render_change/2` both do) and the autosave wrote it over the peer's save
  # with no conflict. Now the idle session is rebuilt from the save.
  describe "an idle session, collaboration off" do
    setup do
      collab_off()
      :ok
    end

    test "takes in a peer's save, and its next edit keeps it", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From B")))

      edit(lv_a, "seo_title", "From A")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      saved = CMS.get_page!(page.id, actor: a)
      assert saved.title == "From B"
      assert saved.seo_title == "From A"
    end

    test "takes in a peer's rich-text body, and its next edit keeps it", %{conn: conn} do
      page = rich_text_page(authed_user())
      [%Ash.Union{value: block}] = page.blocks
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)
      host = rich_host_id(lv_a)

      render_hook(lv_b, "rich_text_body", %{
        "id" => block.id,
        "idx" => "0",
        "doc" => doc([para("written by B")])
      })

      send(lv_b.pid, :autosave)
      # Without a collaboration room TipTap only shows what it was mounted
      # with, so the body reaches the screen through a remount.
      await(lv_a, fn _html -> rich_host_id(lv_a) != host end)

      edit(lv_a, "seo_title", "From A")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      assert body_text(page, a) == "written by B"
      assert CMS.get_page!(page.id, actor: a).seo_title == "From A"
    end

    # Unsaved Settings on a live page are not lost to a peer's text autosave:
    # they go back on the rebuilt form, as after this session's own autosave,
    # and its Save then holds them on top of the peer's text.
    test "keeps its unsaved Settings over a peer's text autosave", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      edit(lv_a, "seo_title", "Typed by A")

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      html = await(lv_a, &(&1 =~ ~s(value="From B")))

      refute html =~ ~s(id="edit-conflict")
      assert has_element?(lv_a, ~s(input[name="form[seo_title]"][value="Typed by A"]))
      assert html =~ "Unsaved changes"

      html = lv_a |> form("#page-editor") |> render_submit()
      assert html =~ "Readers see these changes once you publish them."

      view = page.id |> CMS.get_page!(actor: a) |> WorkingCopy.view()
      assert view.title == "From B"
      assert view.seo_title == "Typed by A"
    end
  end

  # #3284: what a rebuild cannot reach in the browser. Both would write this
  # idle session's old text over the peer's save, under the lock version the
  # rebuild had just taken, with no conflict shown.
  describe "an idle session's browser, collaboration off" do
    setup do
      collab_off()
      :ok
    end

    # LiveView does not patch the focused input, so after a rebuild the title
    # would still read "Alpha" in A's browser, and A's next keystroke would post
    # it. The `field_focus` is what the input itself sends on focus.
    test "a focused field the peer changed is held and flagged", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      lv_a |> element(~s(input[name="form[title]"])) |> render_focus()

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_b, &(&1 =~ "Saved"))

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))

      # The keystroke the browser would send from the unpatched input.
      edit(lv_a, "title", "Alphax")
      send(lv_a.pid, :autosave)
      # A call to the LiveView, so the :autosave ahead of it has been handled.
      render(lv_a)

      assert CMS.get_page!(page.id, actor: a).title == "From B"
    end

    # Switching to another window or tab blurs the input (the field lock goes)
    # while it stays the document's active element, which LiveView still does
    # not patch: the idle background tab the issue is about.
    test "a field blurred by a window switch is still held", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      title = element(lv_a, ~s(input[name="form[title]"]))
      render_focus(title)
      render_blur(title)

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_b, &(&1 =~ "Saved"))

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))

      edit(lv_a, "title", "Alphax")
      send(lv_a.pid, :autosave)
      render(lv_a)

      assert CMS.get_page!(page.id, actor: a).title == "From B"
    end

    # A block's own textarea reports focus under its form name
    # (`form[blocks][0][text]`); it is compared on the block at that position.
    test "a focused block field the peer changed is held and flagged", %{conn: conn} do
      page =
        CMS.create_page!(
          %{title: "Alpha", slug: slug(), blocks: [%{"_type" => "quote", "text" => "First"}]},
          actor: authed_user()
        )

      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      lv_a |> element(~s(textarea[name="form[blocks][0][text]"])) |> render_focus()

      lv_b
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{"blocks" => %{"0" => %{"text" => "From B"}}},
        "_target" => ["form", "blocks", "0", "text"]
      })

      send(lv_b.pid, :autosave)
      await(lv_b, &(&1 =~ "Saved"))

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))

      lv_a
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{"blocks" => %{"0" => %{"text" => "Firstx"}}},
        "_target" => ["form", "blocks", "0", "text"]
      })

      send(lv_a.pid, :autosave)
      render(lv_a)

      [%Ash.Union{value: block}] = CMS.get_page!(page.id, actor: a).blocks
      assert block.text == "From B"
    end

    # A debounced change from the inputs rendered before the rebuild posts
    # every input, the old title included.
    test "a form change from before the rebuild is dropped", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)
      stale = form_version(lv_a)

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From B")))
      refute form_version(lv_a) == stale

      html =
        lv_a
        |> form("#page-editor")
        |> render_change(%{
          "_form_version" => stale,
          "form" => %{"title" => "Alpha", "seo_title" => "From A"},
          "_target" => ["form", "seo_title"]
        })

      assert html =~ "while your last edit was on its way"
      refute html =~ "Unsaved changes"

      # A Save clicked in that moment posts the same old inputs.
      html =
        lv_a
        |> form("#page-editor")
        |> render_submit(%{"_form_version" => stale, "form" => %{"title" => "Alpha"}})

      assert html =~ "while your last edit was on its way"
      assert CMS.get_page!(page.id, actor: a).title == "From B"

      edit(lv_a, "seo_title", "From A")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      saved = CMS.get_page!(page.id, actor: a)
      assert saved.title == "From B"
      assert saved.seo_title == "From A"
    end

    test "a focused field the peer left alone does not stop the rebuild", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      lv_a |> element(~s(input[name="form[seo_title]"])) |> render_focus()

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)

      html = await(lv_a, &(&1 =~ ~s(value="From B")))
      refute html =~ ~s(id="edit-conflict")
    end

    # The push was typed into the editor generation the rebuild replaced: in
    # flight when the peer's save arrived, or out of the 300 ms debounce before
    # the remount reached the browser.
    test "a rich-text push from before the rebuild is dropped", %{conn: conn} do
      page = rich_text_page(authed_user())
      [%Ash.Union{value: block}] = page.blocks
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)
      stale = editor_version(lv_a)

      render_hook(lv_b, "rich_text_body", %{
        "id" => block.id,
        "idx" => "0",
        "version" => editor_version(lv_b),
        "doc" => doc([para("written by B")])
      })

      send(lv_b.pid, :autosave)
      await(lv_a, fn _html -> editor_version(lv_a) != stale end)

      html =
        render_hook(lv_a, "rich_text_body", %{
          "id" => block.id,
          "idx" => "0",
          "version" => stale,
          "doc" => doc([para("typed by A before the rebuild")])
        })

      assert html =~ "while your last edit was on its way"
      refute html =~ "Unsaved changes"

      # A stale mirror carries only other peers' text, still in the shared
      # document: dropped without a word. A version of no known shape is not
      # one this editor rendered.
      for {event, version} <- [{"rich_text_mirror", stale}, {"rich_text_body", %{"v" => 1}}] do
        html =
          render_hook(lv_a, event, %{
            "id" => block.id,
            "idx" => "0",
            "version" => version,
            "doc" => doc([para("not applied")])
          })

        refute html =~ "Unsaved changes"
      end

      edit(lv_a, "seo_title", "From A")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      assert body_text(page, a) == "written by B"
      assert CMS.get_page!(page.id, actor: a).seo_title == "From A"
    end

    test "a rich-text push from the current editor lands", %{conn: conn} do
      page = rich_text_page(authed_user())
      [%Ash.Union{value: block}] = page.blocks
      %{a: a, lv_a: lv_a} = two_sessions(conn, page)

      html =
        render_hook(lv_a, "rich_text_body", %{
          "id" => block.id,
          "idx" => "0",
          "version" => editor_version(lv_a),
          "doc" => doc([para("typed by A")])
        })

      refute html =~ "while your last edit was on its way"

      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      assert body_text(page, a) == "typed by A"
    end
  end

  # #3877: the browser takes the new value into an idle focused input itself, so
  # only typing it has not sent yet can be lost, and only to a peer's change of
  # that very field.
  describe "unsent typing the browser reports, collaboration off" do
    @first_child "0192f5a0-0000-7000-8000-000000000001"
    @second_child "0192f5a0-0000-7000-8000-000000000002"

    setup %{conn: conn} do
      collab_off()

      page =
        CMS.create_page!(
          %{
            title: "Alpha",
            slug: slug(),
            blocks: [
              %{"_type" => "quote", "text" => "First", "citation" => "Someone"},
              %{
                "_type" => "columns",
                "columns" => [
                  %{
                    "blocks" => [
                      %{"_type" => "quote", "id" => @first_child, "text" => "One"},
                      %{"_type" => "quote", "id" => @second_child, "text" => "Two"}
                    ]
                  }
                ]
              }
            ]
          },
          actor: authed_user()
        )

      [_quote, %Ash.Union{value: columns}] = page.blocks
      Map.merge(two_sessions(conn, page), %{page: page, columns_id: columns.id})
    end

    defp edit_citation(lv, value) do
      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{"blocks" => %{"0" => %{"citation" => value}}},
        "_target" => ["form", "blocks", "0", "citation"]
      })
    end

    defp edit_child(lv, block_id, child_id, value) do
      render_hook(lv, "col_update_child", %{
        "id" => block_id,
        "child" => child_id,
        "field" => "text",
        "value" => value
      })
    end

    defp autosave(lv) do
      send(lv.pid, :autosave)
      await(lv, &(&1 =~ "Saved"))
    end

    test "a focused field with nothing unsent does not stop the rebuild", context do
      %{lv_a: lv_a, lv_b: lv_b} = context
      lv_a |> element(~s(input[name="form[title]"])) |> render_focus()
      report_unsent(lv_a, nil)

      edit(lv_b, "title", "From B")
      autosave(lv_b)

      await(lv_a, &(&1 =~ ~s(value="From B")))
      refute conflict?(lv_a)
    end

    test "a field the peer changed is held, and nothing is written over it", context do
      %{a: a, lv_a: lv_a, lv_b: lv_b, page: page} = context
      report_unsent(lv_a, "form[blocks][0][citation]")

      edit_citation(lv_b, "From B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))

      # The typing arrives after all. It stays, unsaved.
      edit_citation(lv_a, "Someone else")
      send(lv_a.pid, :autosave)
      assert render(lv_a) =~ ~s(value="Someone else")

      assert [%Ash.Union{value: %{citation: "From B"}} | _] =
               CMS.get_page!(page.id, actor: a).blocks
    end

    test "another field of the same block does not count", context do
      %{lv_a: lv_a, lv_b: lv_b} = context
      report_unsent(lv_a, "form[blocks][0][text]")

      edit_citation(lv_b, "From B")
      autosave(lv_b)

      await(lv_a, &(&1 =~ ~s(value="From B")))
      refute conflict?(lv_a)
    end

    test "a field inside a column is told from its neighbours", context do
      %{lv_a: lv_a, lv_b: lv_b, columns_id: columns_id} = context
      name = &"col_child[#{columns_id}][#{&1}][text]"
      assert has_element?(lv_a, ~s(input[name="#{name.(@first_child)}"][value="One"]))

      report_unsent(lv_a, name.(@first_child))
      edit_child(lv_b, columns_id, @second_child, "Two by B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(value="Two by B")))
      refute conflict?(lv_a)

      edit_child(lv_b, columns_id, @first_child, "One by B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
    end

    test "a field inside a column that the peer removed is held", context do
      %{lv_a: lv_a, lv_b: lv_b, columns_id: columns_id} = context
      report_unsent(lv_a, "col_child[#{columns_id}][#{@first_child}][text]")

      render_hook(lv_b, "col_remove_child", %{"id" => columns_id, "child" => @first_child})
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
    end

    # LiveView never patches a date's visible input, so the caret alone is
    # reported for it, under the name of the hidden input it fills.
    test "a date the peer changed is held while the caret is in it", context do
      %{lv_a: lv_a, lv_b: lv_b} = context
      name = "form[unpublish_at]"
      assert has_element?(lv_a, ~s(input[data-local-input][data-caret-field="#{name}"]))
      report_unsent(lv_a, name)

      edit(lv_b, "title", "From B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(value="From B")))
      refute conflict?(lv_a)

      edit(lv_b, "unpublish_at", "2099-05-01T10:00:00Z")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
    end

    test "a field compared on nothing of its own counts as moved by any change", context do
      %{lv_a: lv_a, lv_b: lv_b} = context
      report_unsent(lv_a, "form[access_password]")

      edit(lv_b, "title", "From B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
    end

    # The report and the rebuild crossed. This session is already on the peer's
    # lock version then, so nothing but the pause keeps the typing from being
    # saved over it.
    test "a report from before the rebuild holds only for a field that moved", context do
      %{a: a, lv_a: lv_a, lv_b: lv_b, page: page} = context
      stale = form_version(lv_a)
      report_unsent(lv_a, nil)

      edit(lv_b, "title", "From B")
      autosave(lv_b)
      await(lv_a, &(&1 =~ ~s(value="From B")))

      report_unsent(lv_a, "form[blocks][0][citation]", stale)
      refute conflict?(lv_a)

      report_unsent(lv_a, "form[title]", stale)
      assert conflict?(lv_a)

      edit(lv_a, "title", "Alphax")
      send(lv_a.pid, :autosave)
      render(lv_a)
      assert CMS.get_page!(page.id, actor: a).title == "From B"

      render_click(lv_a, "reload_conflict", %{})
      refute conflict?(lv_a)
    end

    # Another mount's form, or one from two rebuilds ago: what it showed is not
    # known any more.
    test "a report from a form no longer known holds", %{lv_a: lv_a} do
      report_unsent(lv_a, nil, "0123456789abcdef-0")
      refute conflict?(lv_a)

      report_unsent(lv_a, "form[title]", "0123456789abcdef-0")
      assert conflict?(lv_a)
    end

    test "a report takes no field lock and moves none", context do
      %{lv_a: lv_a, lv_b: lv_b, page: page} = context
      lv_b |> element(~s(input[name="form[title]"])) |> render_focus()
      topic = KilnCMSWeb.Presence.topic("page", page.id)
      locks = KilnCMS.Collab.FieldLock.locks(topic)
      assert map_size(locks) == 1

      # The peer's field, one nobody holds, and none.
      for field <- ["form[title]", "form[blocks][0][citation]", nil] do
        report_unsent(lv_a, field)
        assert KilnCMS.Collab.FieldLock.locks(topic) == locks
      end
    end

    # A card edits another record, which a save of this one leaves alone. Only
    # its row going, or coming to hold something else, takes the typing.
    test "typing in a related record's card is held only when its row moved", %{conn: conn} do
      admin = authed_user(:admin)

      [kept, gone] =
        for n <- 1..2, do: CMS.create_page!(%{title: "C#{n}", slug: slug()}, actor: admin)

      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "csr_cards",
          label: "Cards",
          field_type: :reference,
          target_type: "page",
          multiple: true,
          edit_inline: true
        },
        actor: admin
      )

      row = &%{"id" => &1.id, "type" => "page"}

      page =
        CMS.create_page!(
          %{
            title: "Host",
            slug: slug(),
            custom_fields: %{"csr_cards" => [row.(kept), row.(gone)]}
          },
          actor: admin
        )

      %{lv_a: lv_a} = two_sessions(conn, page, :admin)

      save = fn attrs ->
        CMS.update_page!(CMS.get_page!(page.id, actor: admin), attrs, actor: admin)
        send(lv_a.pid, {:record_saved, self()})
        render(lv_a)
      end

      lv_a |> element("#cf-ref-csr_cards-#{gone.id}-inline-toggle") |> render_click()
      name = "_kiln_inline[csr_cards][#{gone.id}][title]"
      assert has_element?(lv_a, ~s(input[name="#{name}"]))
      report_unsent(lv_a, name)

      assert save.(%{title: "From B"}) =~ ~s(value="From B")
      refute conflict?(lv_a)

      save.(%{custom_fields: %{"csr_cards" => [row.(kept)]}})
      assert conflict?(lv_a)
      assert has_element?(lv_a, ~s(input[name="#{name}"]))
    end

    test "a malformed report is ignored", %{lv_a: lv_a} do
      for params <- [
            %{},
            %{"field" => "form[title]"},
            %{"field" => %{"a" => "b"}, "stamp" => "x"},
            %{"field" => "form[title]", "stamp" => ["x"]},
            %{"field" => String.duplicate("x", 501), "stamp" => "x"}
          ] do
        render_hook(lv_a, "unsent_field", params)
        refute conflict?(lv_a)
      end

      assert :sys.get_state(lv_a.pid).socket.assigns.unsent_field == :unknown
    end
  end

  describe "the form's generation, collaboration off" do
    setup do
      collab_off()
      :ok
    end

    test "this session's own autosave and Save leave it alone", %{conn: conn} do
      page = rich_text_page(authed_user())
      %{a: a, lv_a: lv_a} = two_sessions(conn, page)
      generation = generation(lv_a)
      host = rich_host_id(lv_a)

      edit(lv_a, "title", "Autosaved")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))
      assert generation(lv_a) == generation

      lv_a |> form("#page-editor", form: %{seo_title: "Saved by A"}) |> render_submit()
      assert generation(lv_a) == generation
      assert rich_host_id(lv_a) == host

      # Typed while the save was on its way: posted under the same generation.
      post_change(lv_a, %{"_form_version" => form_version(lv_a)}, "title", %{
        "title" => "Typed on"
      })

      send(lv_a.pid, :autosave)
      render(lv_a)
      assert CMS.get_page!(page.id, actor: a).title == "Typed on"
    end

    # A rejoined or other page's inputs, a page rendered before the deploy that
    # brought the stamp, and a value no page rendered.
    test "a change under any other stamp is dropped", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{lv_a: lv_a} = two_sessions(conn, page)
      [nonce, version, saved] = lv_a |> form_version() |> String.split("-")

      for stamp <- [
            %{"_form_version" => "0123456789abcdef-#{version}"},
            %{"_form_version" => "0123456789abcdef-#{version}-"},
            %{"_form_version" => "0123456789abcdef-#{version}-#{saved}-0"},
            %{"_form_version" => "0123456789abcdef-#{version}-0123456789abcdef"},
            # Its own generations are told apart by their number alone.
            %{"_form_version" => "#{nonce}-7-#{saved}"},
            %{"_form_version" => version},
            %{"_form_version" => %{"v" => "1"}}
          ] do
        html = post_change(lv_a, stamp, "title", %{"title" => "Old"})
        assert html =~ "while your last edit was on its way"
        refute html =~ "Unsaved changes"
      end

      # `form/2` fills in the rendered stamp, which this page did not have.
      html =
        render_change(lv_a, "validate", %{
          "_editor_version" => "0",
          "form" => %{"title" => "Old"},
          "_target" => ["form", "title"]
        })

      assert html =~ "while your last edit was on its way"
      refute html =~ ~s(value="Old")
    end

    # After a short drop the page goes on posting under the old process's stamp
    # for as long as LiveView holds the form's patches back.
    test "a change from before a reconnect is taken when nothing was saved since",
         %{conn: conn} do
      actor = authed_user()
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: actor)
      %{lv_a: lv_a} = two_sessions(conn, page)
      stamp = from_another_process(form_version(lv_a))

      report_unsent(lv_a, "form[title]", stamp)
      refute conflict?(lv_a)

      html = post_change(lv_a, %{"_form_version" => stamp}, "title", %{"title" => "Typed"})
      refute html =~ "while your last edit was on its way"
      send(lv_a.pid, :autosave)
      await(lv_a, &(not (&1 =~ "Unsaved changes")))
      assert CMS.get_page!(page.id, actor: actor).title == "Typed"

      # Still under it, though this session has saved since.
      post_change(lv_a, %{"_form_version" => stamp}, "title", %{"title" => "Typed on"})
      report_unsent(lv_a, "form[title]", stamp)
      send(lv_a.pid, :autosave)
      await(lv_a, &(not (&1 =~ "Unsaved changes")))
      refute conflict?(lv_a)
      assert CMS.get_page!(page.id, actor: actor).title == "Typed on"
    end

    test "a change from before a reconnect is dropped when someone saved since",
         %{conn: conn} do
      actor = authed_user()
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: actor)
      old = session(conn, page, actor)
      stamp = from_another_process(form_version(old))
      # No `lock_version` on this one, which a comparison of those would miss.
      CMS.get_page!(page.id, actor: actor)
      |> Ecto.Changeset.change(title: "From B")
      |> KilnCMS.Repo.update!()

      lv_a = session(conn, page, actor)

      html = post_change(lv_a, %{"_form_version" => stamp}, "title", %{"title" => "Typed"})
      assert html =~ "while your last edit was on its way"
      refute html =~ "Unsaved changes"
      refute conflict?(lv_a)

      report_unsent(lv_a, "form[title]", stamp)
      assert conflict?(lv_a)
    end

    # Its form was rebuilt from the peer's save, which is what the next process
    # reads too, but its inputs still hold this person's text over it.
    test "a change from a page in conflict is dropped by the next process", %{conn: conn} do
      actor = authed_user()
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: actor)
      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)
      before = form_version(lv_a)

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From B")))
      rebuilt = form_version(lv_a)
      report_unsent(lv_a, "form[title]", before)
      assert conflict?(lv_a)
      stamp = from_another_process(form_version(lv_a))

      # LiveView's replay of the form, which reads as an upload. The mount that
      # follows takes the text off the page, and the banner went with the line.
      replay = fn lv, stamp ->
        render_change(lv, "validate", %{
          "_target" => ["body_images"],
          "_form_version" => stamp,
          "form" => %{"title" => "Mine"}
        })
      end

      notice = "while your last edit was on its way"
      refute replay.(session(conn, page, actor), from_another_process(rebuilt)) =~ notice
      refute replay.(lv_a, form_version(lv_a)) =~ notice
      assert replay.(session(conn, page, actor), stamp) =~ notice

      next = session(conn, page, actor)
      html = post_change(next, %{"_form_version" => stamp}, "title", %{"title" => "Mine"})
      assert html =~ notice
      refute html =~ "Unsaved changes"
      report_unsent(next, "form[title]", stamp)
      assert conflict?(next)

      # Under its own process it stays the form's generation, and Reload gives
      # the saved content back.
      assert post_change(lv_a, %{"_form_version" => form_version(lv_a)}, "title", %{
               "title" => "Mine"
             }) =~ ~s(value="Mine")

      render_click(lv_a, "reload_conflict", %{})

      assert List.last(String.split(form_version(lv_a), "-")) ==
               List.last(String.split(rebuilt, "-"))
    end

    # The page a session is left with after its own save is what the next one
    # reads, or every drop after a save would look like someone else's.
    test "the stamp after a save is the one a new session would give", %{conn: conn} do
      actor = authed_user(:admin)

      page =
        CMS.create_page!(
          %{
            title: "Alpha",
            slug: slug(),
            blocks: [
              %{"_type" => "quote", "text" => "Words", "citation" => "Them"},
              %{"_type" => "rich_text", "legacy_html" => "<p>Body</p>"}
            ]
          },
          actor: actor
        )

      same? = fn lv ->
        fresh = session(conn, page, actor)
        saved = &(&1 |> form_version() |> String.split("-") |> List.last())
        saved.(lv) == saved.(fresh)
      end

      lv_a = session(conn, page, actor)
      before = form_version(lv_a)
      edit(lv_a, "title", "Autosaved")
      send(lv_a.pid, :autosave)
      await(lv_a, &(not (&1 =~ "Unsaved changes")))
      refute form_version(lv_a) == before
      assert same?.(lv_a)

      lv_a
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"unpublish_at" => "2099-01-02T03:04:00Z"}})

      assert same?.(lv_a)

      # Live, then with a working copy.
      render_click(lv_a, "workflow", %{"action" => "publish"})
      assert same?.(lv_a)
      edit(lv_a, "title", "Held")
      send(lv_a.pid, :autosave)
      await(lv_a, &(not (&1 =~ "Unsaved changes")))
      assert CMS.get_page!(page.id, actor: actor).working_title == "Held"
      assert same?.(lv_a)
    end

    # The saved content can be the same on both sides of a rebuild, as after a
    # "Reload latest" that only dropped typing.
    test "a change from before a reconnect is not taken into a form rebuilt since",
         %{conn: conn} do
      actor = authed_user()
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: actor)
      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)
      stamp = from_another_process(form_version(lv_a))
      render_click(lv_a, "reload_conflict", %{})

      html = post_change(lv_a, %{"_form_version" => stamp}, "title", %{"title" => "Typed"})
      assert html =~ "while your last edit was on its way"

      # Rebuilt by a peer's save of another field, a report of typing under it
      # is judged by its own field, as one under this session's own stamp is.
      lv_a = session(conn, page, actor)
      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From B")))
      report_unsent(lv_a, "form[slug]", stamp)
      refute conflict?(lv_a)
      report_unsent(lv_a, "form[title]", stamp)
      assert conflict?(lv_a)
    end

    # LiveView replays the form after a reconnect, with its first named input as
    # the target. Those are inputs from before the reconnect.
    test "the replay after a reconnect stays ignored", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{lv_a: lv_a} = two_sessions(conn, page)

      html =
        render_change(lv_a, "validate", %{
          "_form_version" => "0123456789abcdef-0",
          "form" => %{"title" => "Old"},
          "_target" => ["body_images"]
        })

      refute html =~ ~s(value="Old")
      refute html =~ "while your last edit was on its way"
    end

    # A date being picked is the browser's alone until it is complete.
    test "a peer's text leaves the date inputs mounted; a new date remounts them",
         %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)
      host = date_host_id(lv_a)

      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From B")))
      assert date_host_id(lv_a) == host

      lv_b
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"scheduled_at" => "2099-01-02T03:04:00Z"}})

      await(lv_a, &(&1 =~ ~s(value="2099-01-02 03:04:00)))
      refute date_host_id(lv_a) == host
    end

    test "a new date leaves the other dates mounted", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)
      scheduled = date_host_id(lv_a)
      unpublish = date_host_id(lv_a, "unpublish-at")

      lv_b
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"unpublish_at" => "2099-01-02T03:04:00Z"}})

      await(lv_a, &(&1 =~ ~s(value="2099-01-02 03:04:00)))
      refute date_host_id(lv_a, "unpublish-at") == unpublish
      assert date_host_id(lv_a) == scheduled
    end

    # The record's date never moved, but the one on screen was typed over it.
    test "Reload latest puts back a date typed and not saved", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      %{lv_a: lv_a} = two_sessions(conn, page, :admin)
      edit(lv_a, "unpublish_at", "2099-05-05T05:05:00Z")
      host = date_host_id(lv_a, "unpublish-at")

      render_click(lv_a, "reload_conflict", %{})
      refute date_host_id(lv_a, "unpublish-at") == host
      refute render(lv_a) =~ "2099-05-05"
    end

    # The page reports half a date that a remount took, and tells Reload, which
    # had asked first, from the rest by the count on the form.
    test "a cleared half-typed date is said, and only Reload latest counts as asked", %{
      conn: conn
    } do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      %{lv_a: lv_a} = two_sessions(conn, page, :admin)

      render_click(lv_a, "workflow", %{"action" => "publish"})
      assert has_element?(lv_a, ~s(#page-editor[data-reloads="0"]))
      assert render_hook(lv_a, "date_cleared", %{}) =~ "only half typed was cleared"
      assert :sys.get_state(lv_a.pid).socket.assigns.save_state == :saved

      render_click(lv_a, "reload_conflict", %{})
      assert has_element?(lv_a, ~s(#page-editor[data-reloads="1"]))
    end

    # What the `UtcDatetimeInput` hook goes by after a reconnect, where the new
    # process may give the input the id the old one had.
    test "a date input says which session rendered it, from what saved date", %{conn: conn} do
      admin = authed_user(:admin)

      page =
        CMS.create_page!(
          %{title: "Alpha", slug: slug(), unpublish_at: ~U[2099-01-02 03:04:00Z]},
          actor: admin
        )

      %{lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)
      host = "#" <> date_host_id(lv_a, "unpublish-at")
      [nonce | _rest] = String.split(form_version(lv_a), "-")

      assert has_element?(lv_a, ~s(#{host}[data-form-nonce="#{nonce}"]))
      refute has_element?(lv_b, ~s([data-form-nonce="#{nonce}"]))
      assert has_element?(lv_a, ~s(#{host}[data-saved-value^="2099-01-02 03:04:00"]))

      # The saved date, not the one typed over it.
      edit(lv_a, "unpublish_at", "2099-05-05T05:05:00Z")
      assert has_element?(lv_a, ~s(#{host}[data-saved-value^="2099-01-02 03:04:00"]))
    end

    # Mark reviewed leaves the lock alone and re-reads the row, so it can bring
    # in a save this session was never told of (the API writes one).
    test "a re-read that brings in a peer's text moves it, and one that doesn't does not",
         %{conn: conn} do
      editor = authed_user()
      page = rich_text_page(editor)
      %{lv_a: lv_a} = two_sessions(conn, page)
      stamp = form_version(lv_a)
      host = rich_host_id(lv_a)

      render_click(lv_a, "mark_reviewed", %{})
      assert form_version(lv_a) == stamp
      assert rich_host_id(lv_a) == host

      CMS.update_page!(CMS.get_page!(page.id, actor: editor), %{title: "From the API"},
        actor: editor
      )

      assert render_click(lv_a, "mark_reviewed", %{}) =~ ~s(value="From the API")
      refute form_version(lv_a) == stamp
      refute rich_host_id(lv_a) == host
    end

    test "a re-read that brings in a peer's date only leaves the text mounted", %{conn: conn} do
      admin = authed_user(:admin)
      page = rich_text_page(admin)
      %{lv_a: lv_a} = two_sessions(conn, page, :admin)
      stamp = form_version(lv_a)
      rich = rich_host_id(lv_a)
      date = date_host_id(lv_a, "unpublish-at")

      CMS.update_page!(
        CMS.get_page!(page.id, actor: admin),
        %{unpublish_at: ~U[2099-01-02 03:04:00Z]},
        actor: admin
      )

      assert render_click(lv_a, "mark_reviewed", %{}) =~ ~s(value="2099-01-02 03:04:00)
      refute date_host_id(lv_a, "unpublish-at") == date
      # A change already on its way still posts the old date.
      refute form_version(lv_a) == stamp
      assert rich_host_id(lv_a) == rich
    end

    test "a workflow transition leaves it alone", %{conn: conn} do
      page = rich_text_page(authed_user())
      %{lv_a: lv_a} = two_sessions(conn, page)
      stamp = form_version(lv_a)

      render_click(lv_a, "workflow", %{"action" => "submit"})
      assert form_version(lv_a) == stamp
    end

    # Publishing answers a proposed date, and clears it.
    test "nor does a Publish that clears the proposed date", %{conn: conn} do
      admin = authed_user(:admin)
      page = rich_text_page(admin)

      page =
        CMS.update_page!(page, %{proposed_publish_at: ~U[2099-01-01 00:00:00Z]}, actor: admin)

      %{lv_a: lv_a} = two_sessions(conn, page, :admin)
      generation = generation(lv_a)
      host = rich_host_id(lv_a)

      render_click(lv_a, "workflow", %{"action" => "publish"})
      record = :sys.get_state(lv_a.pid).socket.assigns.record
      assert record.state == :published
      assert record.proposed_publish_at == nil
      assert generation(lv_a) == generation
      assert rich_host_id(lv_a) == host
    end

    # Unpublish folds the working copy into the row: its text, settings and
    # links are the ones this form already shows.
    test "nor does an Unpublish that folds in the working copy", %{conn: conn} do
      admin = authed_user(:admin)
      page = rich_text_page(admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      tag = CMS.create_tag!(%{name: "Held", slug: slug()}, actor: admin)
      related = CMS.create_page!(%{title: "Related", slug: slug()}, actor: admin)
      %{lv_a: lv_a} = two_sessions(conn, page, :admin)

      edit(lv_a, "title", "Beta")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      lv_a
      |> form("#page-editor")
      |> render_submit(%{
        "form" => %{
          "seo_title" => "Held",
          "tag_ids" => [tag.id],
          "related_page_ids" => [related.id]
        }
      })

      held = CMS.get_page!(page.id, actor: admin)
      assert WorkingCopy.held_ids(held, :tag_ids) == [to_string(tag.id)]
      assert WorkingCopy.held_ids(held, :related_page_ids) == [to_string(related.id)]
      stamp = form_version(lv_a)
      host = rich_host_id(lv_a)

      render_click(lv_a, "workflow", %{"action" => "unpublish"})
      saved = CMS.get_page!(page.id, actor: admin, load: [:tags, :related_pages])
      assert {saved.state, saved.title} == {:draft, "Beta"}
      assert [_] = saved.tags
      assert [_] = saved.related_pages
      assert form_version(lv_a) == stamp
      assert rich_host_id(lv_a) == host
    end
  end

  # The session re-reads the record after its own write. A peer's save landing
  # in between came in with it, lock version and all, as this session's own:
  # the browser's old inputs then wrote over it (#3877).
  describe "a peer's save between this session's write and its re-read" do
    setup do
      collab_off()
      :ok
    end

    defp save_from_the_api(page, attrs, actor) do
      CMS.update_page!(CMS.get_page!(page.id, actor: actor), attrs, actor: actor)
    end

    test "after an autosave, rebuilds the form under a new generation", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a} = two_sessions(conn, page)
      stale = form_version(lv_a)

      between_write_and_read(lv_a, :autosave, fn ->
        save_from_the_api(page, %{seo_title: "From the API"}, a)
      end)

      edit(lv_a, "title", "From A")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(value="From the API")))

      # The next keystroke of a person who kept typing: every old input with it.
      html =
        post_change(lv_a, %{"_form_version" => stale}, "title", %{
          "title" => "From A, typed on",
          "seo_title" => ""
        })

      assert html =~ "while your last edit was on its way"
      send(lv_a.pid, :autosave)
      render(lv_a)

      saved = CMS.get_page!(page.id, actor: a)
      assert saved.title == "From A"
      assert saved.seo_title == "From the API"
    end

    test "after a Save, rebuilds the form under a new generation", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a} = two_sessions(conn, page)
      stale = form_version(lv_a)

      between_write_and_read(lv_a, :save, fn ->
        save_from_the_api(page, %{seo_title: "From the API"}, a)
      end)

      html = lv_a |> form("#page-editor", form: %{title: "From A"}) |> render_submit()
      assert html =~ "Saved."
      assert html =~ ~s(value="From the API")
      refute html =~ "Unsaved changes"
      refute form_version(lv_a) == stale
      assert CMS.get_page!(page.id, actor: a).title == "From A"
    end

    # A live page's Save writes the waiting text first, then the settings the
    # browser posted, which are older than the peer's.
    test "stops a live page's Save before its old settings are written", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a} = two_sessions(conn, page, :admin)

      between_write_and_read(lv_a, :autosave, fn ->
        save_from_the_api(page, %{seo_title: "From the API"}, a)
      end)

      edit(lv_a, "title", "From A")
      html = lv_a |> form("#page-editor") |> render_submit()
      assert html =~ "while your last edit was on its way"
      assert html =~ ~s(value="From the API")

      view = page.id |> CMS.get_page!(actor: a) |> WorkingCopy.view()
      assert view.title == "From A"
      assert view.seo_title == "From the API"
    end

    # Unsaved Settings over a peer's settings are held, as they are when the
    # session is idle: put back on the rebuilt form they would revert them.
    test "holds unsaved Settings the peer's save touched", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a} = two_sessions(conn, page, :admin)

      between_write_and_read(lv_a, :autosave, fn ->
        save_from_the_api(page, %{seo_title: "From the API"}, a)
      end)

      edit(lv_a, "seo_description", "Typed by A")
      edit(lv_a, "title", "From A")
      send(lv_a.pid, :autosave)

      html = await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
      assert html =~ "Typed by A"
      assert (page.id |> CMS.get_page!(actor: a) |> WorkingCopy.view()).title == "From A"
    end
  end

  # Put back over a peer's settings, unsaved Settings would revert them at the
  # next Save — the browser posts every input, not only the changed ones — so
  # that session holds and is told instead of being rebuilt.
  describe "unsaved Settings, collaboration off" do
    setup do
      collab_off()
      :ok
    end

    test "a peer's settings Save is a conflict, not a silent revert", %{conn: conn} do
      admin = authed_user(:admin)
      category = CMS.create_category!(%{name: "B's pick", slug: slug()}, actor: admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)

      edit(lv_a, "seo_title", "Typed by A")

      lv_b |> form("#page-editor") |> render_submit(%{"form" => %{"category_id" => category.id}})

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
      assert has_element?(lv_a, ~s(input[name="form[seo_title]"][value="Typed by A"]))

      # A's Save is refused by the lock rather than reverting B's category.
      lv_a |> form("#page-editor") |> render_submit()

      view = page.id |> CMS.get_page!(actor: a) |> WorkingCopy.view()
      assert view.category_id == category.id
      assert view.seo_title == nil
    end

    # #3285: the passphrase is no `:update` accept, so a peer who only locked
    # the document used to count as a text-only write. The session rebuilt,
    # and its next Save would have posted the stale lock state over theirs.
    test "a peer's passphrase is a setting too", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)

      edit(lv_a, "seo_title", "Typed by A")

      lv_b
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"access_password" => "open sesame"}})

      assert CMS.get_page!(page.id, actor: a).password_fingerprint

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
      assert has_element?(lv_a, ~s(input[name="form[seo_title]"][value="Typed by A"]))
    end
  end

  describe "a session with unsaved text, collaboration off" do
    setup do
      collab_off()
      :ok
    end

    # Its next save would fail the lock anyway; the banner now comes at once,
    # rather than after more typing that cannot be saved. In review, so that
    # nothing autosaves: with a debounce timer running, the session's own
    # autosave would meet the lock and raise the banner either way.
    test "is told of a peer's save at once", %{conn: conn} do
      admin = authed_user(:admin)
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: admin)
      page = CMS.submit_page_for_review!(page, %{}, actor: admin)
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page, :admin)

      edit(lv_a, "title", "From A")
      assert render(lv_a) =~ "Unsaved changes"

      edit(lv_b, "title", "From B")
      lv_b |> form("#page-editor") |> render_submit()

      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))
      assert has_element?(lv_a, ~s(input[name="form[title]"][value="From A"]))
      assert CMS.get_page!(page.id, actor: a).title == "From B"
    end

    # Paused means paused: typing on schedules no autosave, the text stays, and
    # Reload latest starts it again (#3877).
    test "does not autosave until Reload latest", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{a: a, lv_a: lv_a, lv_b: lv_b} = two_sessions(conn, page)

      edit(lv_a, "title", "From A")
      edit(lv_b, "title", "From B")
      send(lv_b.pid, :autosave)
      await(lv_a, &(&1 =~ ~s(id="edit-conflict")))

      edit(lv_a, "title", "From A, typed on")
      assigns = :sys.get_state(lv_a.pid).socket.assigns
      assert assigns.save_state == :unsaved
      assert assigns.autosave_timer == nil
      assert has_element?(lv_a, ~s(input[name="form[title]"][value="From A, typed on"]))

      render_click(lv_a, "reload_conflict", %{})
      edit(lv_a, "seo_title", "After the reload")
      send(lv_a.pid, :autosave)
      await(lv_a, &(&1 =~ "Saved"))

      saved = CMS.get_page!(page.id, actor: a)
      assert saved.title == "From B"
      assert saved.seo_title == "After the reload"
    end
  end

  describe "collaboration on" do
    # The co-editor's explicit Save of a field outside the shared document
    # reaches the idle persister's form, without remounting its rich-text
    # editor (bound to the shared document, which the write did not change).
    # The bodies are the record's — what the co-editor saved — and the
    # persister's next autosave keeps both.
    test "the idle persister takes in a co-editor's Save", %{conn: conn} do
      page = rich_text_page(authed_user())
      [%Ash.Union{value: block}] = page.blocks
      %{low: low, persister: persister, co_editor: co_editor} = both_present(conn, page)
      host = rich_host_id(persister)

      render_hook(co_editor, "rich_text_body", %{
        "id" => block.id,
        "idx" => "0",
        "doc" => doc([para("saved by the co-editor")])
      })

      edit(co_editor, "seo_title", "Saved by the co-editor")
      co_editor |> form("#page-editor") |> render_submit()

      await(persister, &(&1 =~ ~s(value="Saved by the co-editor")))
      assert rich_host_id(persister) == host

      edit(persister, "title", "Beta")
      send(persister.pid, :autosave)
      await(persister, &(&1 =~ "Saved"))

      saved = CMS.get_page!(page.id, actor: low)
      assert saved.title == "Beta"
      assert saved.seo_title == "Saved by the co-editor"
      assert body_text(page, low) == "saved by the co-editor"
    end

    # The rebuild leaves TipTap alone, so `editor_version` does not move; the
    # form's other inputs were still rebuilt (#3877).
    test "a form change from before the rebuild is dropped, a rich-text push is not",
         %{conn: conn} do
      page = rich_text_page(authed_user())
      [%Ash.Union{value: block}] = page.blocks
      %{low: low, persister: persister, co_editor: co_editor} = both_present(conn, page)
      stale = form_version(persister)
      editor = editor_version(persister)
      host = rich_host_id(persister)

      edit(co_editor, "seo_title", "Saved by the co-editor")
      co_editor |> form("#page-editor") |> render_submit()
      await(persister, &(&1 =~ ~s(value="Saved by the co-editor")))

      html =
        post_change(persister, %{"_form_version" => stale}, "title", %{
          "title" => "Beta",
          "seo_title" => ""
        })

      assert html =~ "while your last edit was on its way"
      refute html =~ "Unsaved changes"

      assert rich_host_id(persister) == host

      render_hook(persister, "rich_text_body", %{
        "id" => block.id,
        "idx" => "0",
        "version" => editor,
        "doc" => doc([para("typed in the room")])
      })

      send(persister.pid, :autosave)
      render(persister)

      saved = CMS.get_page!(page.id, actor: low)
      assert saved.title == "Alpha"
      assert saved.seo_title == "Saved by the co-editor"
      assert body_text(page, low) == "typed in the room"
    end

    test "a co-editor's new date reaches the date input", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{persister: persister, co_editor: co_editor} = both_present(conn, page)
      host = date_host_id(persister, "unpublish-at")

      co_editor
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"unpublish_at" => "2099-01-02T03:04:00Z"}})

      await(persister, &(&1 =~ ~s(value="2099-01-02 03:04:00)))
      refute date_host_id(persister, "unpublish-at") == host
    end

    # The persister writes the shared text for everyone, so a session with text
    # in flight is not stopped by a banner: the collab path is as it was.
    test "a persister with text in flight gets no banner", %{conn: conn} do
      page = CMS.create_page!(%{title: "Alpha", slug: slug()}, actor: authed_user())
      %{persister: persister, co_editor: co_editor} = both_present(conn, page)

      edit(persister, "title", "Beta")
      before = version_rows(persister)

      edit(co_editor, "seo_title", "Saved by the co-editor")
      co_editor |> form("#page-editor") |> render_submit()

      await(persister, fn _html -> version_rows(persister) > before end)
      refute has_element?(persister, "#edit-conflict")
      assert has_element?(persister, ~s(input[name="form[title]"][value="Beta"]))
    end
  end
end
