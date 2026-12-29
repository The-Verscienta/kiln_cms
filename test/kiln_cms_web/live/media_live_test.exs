defmodule KilnCMSWeb.MediaLiveTest do
  @moduledoc false
  # async: false — the upload test points Storage.Local at a temp dir via the
  # global app env.
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Test.HookedStorage

  # A minimal valid 1x1 PNG.
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8,
         6, 0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 250, 207, 0, 0,
         0, 7, 0, 1, 2, 254, 165, 53, 230, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>

  @password "password123456"

  # Seed a user and sign in so the returned struct carries the token metadata
  # that `store_in_session/2` needs (token presence is required).
  defp authed_user(role) do
    email = "media-#{System.unique_integer([:positive])}@example.com"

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

  # Uploads are ingested in a `start_async` task (#1803): submit, then wait for
  # the batch to finish and return the page as it is afterwards.
  defp submit_upload(lv) do
    lv |> element("#upload-form") |> render_submit()
    render_async(lv, 5_000)
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  # Points Storage.Local at a fresh temp dir for this test (global app env,
  # hence the module's `async: false`) and returns it.
  defp local_storage(prefix) do
    root = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

    on_exit(fn ->
      File.rm_rf!(root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    root
  end

  # `local_storage/1` with a private root of its own as well, for items whose
  # original is in private storage. Returns both roots.
  defp local_storage_with_private(prefix) do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "#{prefix}_#{n}")
    private_root = Path.join(System.tmp_dir!(), "#{prefix}_priv_#{n}")
    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    {root, private_root}
  end

  # Stores a few bytes in PRIVATE storage and returns the key.
  defp store_private_file(prefix, ext) do
    src = Path.join(System.tmp_dir!(), "#{prefix}-src-#{System.unique_integer([:positive])}")
    File.write!(src, "private bytes")
    key = "#{prefix}-orig-#{System.unique_integer([:positive])}#{ext}"
    {:ok, ^key} = KilnCMS.Storage.store_private(key, src)
    File.rm(src)
    key
  end

  defp seed_trashable(key, filename, content_type, attrs) do
    Ash.Seed.seed!(
      KilnCMS.CMS.MediaItem,
      Map.merge(
        %{
          filename: filename,
          url: "/uploads/#{key}",
          storage_key: key,
          content_type: content_type
        },
        attrs
      )
    )
  end

  # Stores a small PNG through `KilnCMS.Storage` and returns its key.
  defp store_png(prefix) do
    src = Path.join(System.tmp_dir!(), "#{prefix}-src-#{System.unique_integer([:positive])}.png")
    {:ok, image} = Image.new(60, 40, color: :green)
    {:ok, _} = Image.write(image, src)
    key = "#{prefix}-orig-#{System.unique_integer([:positive])}.png"
    {:ok, ^key} = KilnCMS.Storage.store(key, src)
    File.rm(src)
    key
  end

  defp trashed_media(filename, admin) do
    item = seed_media(filename)
    :ok = CMS.destroy_media_item(item, actor: admin)
    item
  end

  defp open_trash(conn, actor) do
    {:ok, lv, _html} = conn |> log_in(actor) |> live(~p"/media")
    lv |> element("button", "Trash") |> render_click()
    lv
  end

  defp trash_button(event, item),
    do: ~s(button[phx-value-id="#{item.id}"][phx-click="#{event}"])

  defp click_trash_button(lv, event, item),
    do: lv |> element(trash_button(event, item)) |> render_click()

  describe "authorization" do
    test "anonymous users are redirected to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/media")
    end

    test "viewers are redirected away", %{conn: conn} do
      conn = log_in(conn, authed_user(:viewer))
      assert {:error, {:redirect, %{to: "/access-denied?needs=editor"}}} = live(conn, ~p"/media")
    end

    test "editors can load the media library", %{conn: conn} do
      conn = log_in(conn, authed_user(:editor))
      {:ok, _lv, html} = live(conn, ~p"/media")
      assert html =~ "Media library"
    end
  end

  describe "library filter" do
    # Only this suite's own dispatch targets (#1354): both media workers share
    # the KilnCMS.Media. prefix, so the AV-vs-Variant claims stay exact while
    # jobs from other suites sharing the sandbox stay out of the assertion.
    defp media_jobs do
      Oban.Job
      |> KilnCMS.Repo.all()
      |> Enum.filter(&String.starts_with?(&1.worker, "KilnCMS.Media."))
    end

    defp seed_media(filename) do
      Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
        filename: filename,
        url: "/uploads/#{System.unique_integer([:positive])}"
      })
    end

    test "filters the library by filename", %{conn: conn} do
      seed_media("sunset.png")
      seed_media("logo.svg")
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      # Match the filename text node (the navbar also references logo.svg).
      assert html =~ ">sunset.png<"
      assert html =~ ">logo.svg<"

      filtered = lv |> form("#media-filter", %{q: "sunset"}) |> render_change()

      assert filtered =~ ">sunset.png<"
      refute filtered =~ ">logo.svg<"
    end

    # The heading reports the true library size, not just the loaded page —
    # "Library (<page size> of N)" until Load more exhausts it (then "Library
    # (N)"). Seeds relative to whatever's already there (the shared sandbox
    # can carry rows from other async: false tests — see
    # [[test-suite-shared-sandbox-flakiness]]) rather than assuming zero, so
    # the total lands exactly one item past the (private) page size of 60
    # regardless of what else is in the library.
    test "the heading shows loaded vs total across pages", %{conn: conn} do
      editor = authed_user(:editor)
      existing = length(CMS.list_media_items!(actor: editor))
      for i <- 1..(61 - existing), do: seed_media("bulk-#{i}.png")

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/media")
      assert html =~ "Library (60 of 61)"

      html = lv |> element(~s(button[phx-click="load_more"])) |> render_click()
      assert html =~ "Library (61)"
      refute html =~ "61 of"
    end

    test "the heading counts filter matches while filtering", %{conn: conn} do
      seed_media("sunset.png")
      seed_media("logo.svg")
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      filtered = lv |> form("#media-filter", %{q: "sunset"}) |> render_change()
      assert filtered =~ "Library (1)"
    end

    # #160: the delete button isn't hover-only — visible on touch and on focus.
    test "the delete button is visible without hover", %{conn: conn} do
      seed_media("touchable.png")
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      [_, delete_class] =
        Regex.run(~r/phx-click="delete"[^>]*class="([^"]+)"/s, html) ||
          Regex.run(~r/class="([^"]+)"[^>]*phx-click="delete"/s, html)

      assert delete_class =~ "opacity-100"
      assert delete_class =~ "focus:opacity-100"
    end
  end

  describe "filter chips (#1316)" do
    defp typed_media(filename, content_type) do
      Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
        filename: filename,
        content_type: content_type,
        url: "/uploads/#{System.unique_integer([:positive])}"
      })
    end

    defp make_tag(actor, name) do
      CMS.create_tag!(%{name: name, slug: "#{name}-#{System.unique_integer([:positive])}"},
        actor: actor
      )
    end

    test "the kind chip narrows the grid, clicking it again clears", %{conn: conn} do
      typed_media("photo.png", "image/png")
      typed_media("report.pdf", "application/pdf")

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      html =
        lv
        |> element(~s(button[phx-click="set_kind"][phx-value-kind="image"]))
        |> render_click()

      assert html =~ ">photo.png<"
      refute html =~ ">report.pdf<"

      html =
        lv
        |> element(~s(button[phx-click="set_kind"][phx-value-kind="image"]))
        |> render_click()

      assert html =~ ">photo.png<"
      assert html =~ ">report.pdf<"
    end

    test "the tag select filters to items carrying the tag", %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "banner")

      tagged = typed_media("tagged.png", "image/png")
      CMS.update_media_item!(tagged, %{tag_ids: [tag.id]}, actor: editor)
      typed_media("plain.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      html = lv |> form("#media-filter", %{tag: tag.id}) |> render_change()
      assert html =~ ">tagged.png<"
      refute html =~ ">plain.png<"
    end

    test "the uploader select filters to one uploader's items", %{conn: conn} do
      editor = authed_user(:editor)
      other = authed_user(:editor)

      CMS.create_media_item!(%{filename: "mine.png", url: "/uploads/mine-up"}, actor: editor)
      CMS.create_media_item!(%{filename: "theirs.png", url: "/uploads/theirs-up"}, actor: other)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      html = lv |> form("#media-filter", %{uploader: editor.id}) |> render_change()
      assert html =~ ">mine.png<"
      refute html =~ ">theirs.png<"
    end

    test "the unused chip hides items a published document references", %{conn: conn} do
      used = typed_media("used.png", "image/png")
      typed_media("idle.png", "image/png")

      Ash.Seed.seed!(KilnCMS.Firing.ReferenceEdge, %{
        from_type: :page,
        from_id: Ash.UUID.generate(),
        to_type: :media,
        to_id: used.id
      })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      html = lv |> element(~s(button[phx-click="toggle_unused"])) |> render_click()
      assert html =~ ">idle.png<"
      refute html =~ ">used.png<"
    end

    test "filters land in the URL, so the view is bookmarkable", %{conn: conn} do
      typed_media("photo.png", "image/png")
      typed_media("report.pdf", "application/pdf")

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/media?kind=document")

      assert html =~ ">report.pdf<"
      refute html =~ ">photo.png<"
    end

    # A control the form doesn't render can't be allowed to erase a
    # bookmarked filter (review of #1316): here the uploader select only
    # exists because the active filter itself is kept in the options — the
    # uploader's every item is trashed — and a keystroke in the search box
    # must round-trip the uploader filter, not silently widen the grid.
    test "a bookmarked uploader filter survives a search keystroke", %{conn: conn} do
      editor = authed_user(:editor)
      admin = authed_user(:admin)

      mine = CMS.create_media_item!(%{filename: "gone.png", url: "/uploads/gone"}, actor: editor)
      CMS.destroy_media_item!(mine, actor: admin)
      typed_media("other.png", "image/png")

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/media?uploader=#{editor.id}")

      # Scoped: the other upload is filtered out even though the uploader has
      # no live items left — and the select can represent the filter.
      refute html =~ ">other.png<"
      assert lv |> element("#media-filter-uploader") |> render() =~ editor.id

      lv |> form("#media-filter", %{q: "g"}) |> render_change()

      # The patched URL still carries the uploader — not silently widened.
      path = assert_patch(lv)
      assert path =~ "uploader=#{editor.id}"
    end

    # The representability guard must track LIVE PATCHES, not just the first
    # load: options are computed once per mount, so a back-button/bookmark
    # patch to a filter absent from them must still render an option the
    # select can round-trip (review of #1316, second pass).
    test "a live-patched uploader filter stays representable", %{conn: conn} do
      editor = authed_user(:editor)
      admin = authed_user(:admin)

      mine = CMS.create_media_item!(%{filename: "late.png", url: "/uploads/late"}, actor: editor)
      CMS.destroy_media_item!(mine, actor: admin)
      typed_media("other-late.png", "image/png")

      # Mount unfiltered: options are computed without the trashed-out editor.
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/media")

      render_patch(lv, "/media?uploader=#{editor.id}")

      assert lv |> element("#media-filter-uploader") |> render() =~ editor.id

      lv |> form("#media-filter", %{q: "l"}) |> render_change()
      assert assert_patch(lv) =~ "uploader=#{editor.id}"
    end

    # The same guard covers the tag axis: a filter naming a since-deleted tag
    # renders a placeholder option instead of "Any tag", so a keystroke can't
    # silently widen the grid.
    test "a tag filter for a deleted tag stays representable", %{conn: conn} do
      editor = authed_user(:editor)
      admin = authed_user(:admin)
      tag = make_tag(editor, "doomed")
      typed_media("survivor.png", "image/png")
      CMS.destroy_tag!(tag, actor: admin)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?tag=#{tag.id}")

      assert lv |> element("#media-filter-tag") |> render() =~ tag.id

      lv |> form("#media-filter", %{q: "s"}) |> render_change()
      assert assert_patch(lv) =~ "tag=#{tag.id}"
    end

    # #764's crash class, third surface: a crafted hook can push a non-map
    # payload (crash risk) or a map-shaped value (must read as absent, like
    # `q` does — never as "clear the filter").
    test "malformed filter_change payloads neither crash nor clear filters", %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "sturdy")
      item = typed_media("sturdy.png", "image/png")
      CMS.update_media_item!(item, %{tag_ids: [tag.id]}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?tag=#{tag.id}")

      # Map-shaped value: absent, not cleared.
      render_hook(lv, "filter_change", %{"tag" => %{"a" => "1"}})
      assert assert_patch(lv) =~ "tag=#{tag.id}"

      # Non-map top-level payload: tolerated, filter kept.
      render_hook(lv, "filter_change", [])
      assert assert_patch(lv) =~ "tag=#{tag.id}"
      assert lv |> render() =~ ">sturdy.png<"
    end
  end

  describe "bulk operations (#1316)" do
    test "bulk tagging applies one tag across the selection", %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "bulk")
      a = typed_media("bulk-a.png", "image/png")
      b = typed_media("bulk-b.png", "image/png")
      untouched = typed_media("bulk-c.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()

      for id <- [a.id, b.id] do
        lv
        |> element(~s(#media-#{id} button[phx-click="toggle_selected"]))
        |> render_click()
      end

      html =
        lv
        |> form("#bulk-tag-form", %{tag_id: tag.id})
        |> render_submit(%{op: "add"})

      assert html =~ "Tagged 2 items."

      for item <- [a, b] do
        loaded = CMS.get_media_item!(item.id, actor: editor, load: [:tags])
        assert Enum.map(loaded.tags, & &1.id) == [tag.id]
      end

      loaded = CMS.get_media_item!(untouched.id, actor: editor, load: [:tags])
      assert loaded.tags == []
    end

    test "bulk delete trashes the selection (admin)", %{conn: conn} do
      admin = authed_user(:admin)
      a = typed_media("trash-a.png", "image/png")
      keep = typed_media("keep.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/media")

      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()

      lv
      |> element(~s(#media-#{a.id} button[phx-click="toggle_selected"]))
      |> render_click()

      html = lv |> element(~s(button[phx-click="bulk_delete"])) |> render_click()

      assert html =~ "Moved 1 item to trash."
      assert {:error, _} = CMS.get_media_item(a.id, actor: admin)
      assert {:ok, _} = CMS.get_media_item(keep.id, actor: admin)
    end

    # Review of #1316: the badge/confirm must count what the action would
    # actually touch — ids the current filter no longer shows are pruned.
    test "changing a filter prunes selected items that leave the grid", %{conn: conn} do
      a = typed_media("sel-a.png", "image/png")
      b = typed_media("sel-b.pdf", "application/pdf")

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/media")

      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()

      for id <- [a.id, b.id] do
        lv
        |> element(~s(#media-#{id} button[phx-click="toggle_selected"]))
        |> render_click()
      end

      html =
        lv
        |> element(~s(button[phx-click="set_kind"][phx-value-kind="image"]))
        |> render_click()

      # The PDF left the grid, so it left the selection: badge and confirm
      # both say 1, matching what bulk delete would trash.
      assert html =~ "1 selected"
      refute html =~ "2 selected"
      assert html =~ "Move 1 selected item to trash?"
    end

    test "the bulk delete confirmation warns about published usage", %{conn: conn} do
      admin = authed_user(:admin)
      used = typed_media("used-hero.png", "image/png")
      typed_media("idle-sel.png", "image/png")

      # A real referring page: `usage_counts/3` drops edges whose referrer no
      # longer exists (#1405's live_referrers), so a random from_id would be
      # filtered out and the warning would never render.
      page =
        CMS.create_page!(
          %{title: "Uses the hero", slug: "uses-hero-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      Ash.Seed.seed!(KilnCMS.Firing.ReferenceEdge, %{
        from_type: :page,
        from_id: page.id,
        to_type: :media,
        to_id: used.id
      })

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/media")

      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()
      html = lv |> element(~s(button[phx-click="select_all"])) |> render_click()

      assert html =~ "1 of them is used by published documents."
    end

    # #1804: Chrome flags a form field with neither id nor name, and the label
    # wasn't tied to the field.
    test "the drawer's URL field has an id and name, and its label points at it", %{
      conn: conn
    } do
      item = typed_media("url-field.png", "image/png")
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      assert has_element?(lv, ~s(input#media-item-url[name="media_item_url"][readonly]))
      assert has_element?(lv, ~s(label[for="media-item-url"]))
    end

    test "an open drawer refreshes after a bulk tag pass", %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "drawer-bulk")
      item = typed_media("drawer-bulk.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?id=#{item.id}")

      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()

      lv
      |> element(~s(#media-#{item.id} button[phx-click="toggle_selected"]))
      |> render_click()

      html =
        lv
        |> form("#bulk-tag-form", %{tag_id: tag.id})
        |> render_submit(%{op: "add"})

      # The drawer's tag chip (with its remove button) shows the new tag
      # without close/reopen — the stale pre-bulk struct would render none.
      assert html =~ "Tagged 1 item."

      assert has_element?(
               lv,
               ~s(button[phx-click="item_tag"][phx-value-op="remove"][phx-value-tag_id="#{tag.id}"])
             )
    end

    test "an item someone trashed meanwhile is reported, not tagged, and leaves the grid (#3900)",
         %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "bulk-raced")
      kept = typed_media("kept.png", "image/png")
      trashed = typed_media("raced.png", "image/png")

      # With the raced item's drawer open, which must close with it.
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?id=#{trashed.id}")
      lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()

      for item <- [kept, trashed] do
        lv
        |> element(~s(#media-#{item.id} button[phx-click="toggle_selected"]))
        |> render_click()
      end

      :ok = CMS.destroy_media_item!(trashed, actor: authed_user(:admin))

      html =
        lv
        |> form("#bulk-tag-form", %{tag_id: tag.id})
        |> render_submit(%{op: "add"})

      assert html =~ "Tagged 1; 1 couldn&#39;t be updated."
      assert_patch(lv, ~p"/media")
      html = render(lv)
      assert html =~ "kept.png"
      refute html =~ "raced.png"
    end

    test "editors don't get the bulk delete button", %{conn: conn} do
      typed_media("nodelete.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      html = lv |> element(~s(button[phx-click="toggle_selecting"])) |> render_click()
      refute html =~ ~s(phx-click="bulk_delete")
    end
  end

  describe "detail panel tags (#1316)" do
    test "adds and removes a tag from the drawer", %{conn: conn} do
      editor = authed_user(:editor)
      tag = make_tag(editor, "drawer")
      item = typed_media("drawer.png", "image/png")

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?id=#{item.id}")

      # Saved on change, so a reconnect must not replay it (#2782).
      assert has_element?(lv, ~s(#media-detail-tag-form[phx-auto-recover="ignore"]))

      html =
        lv
        |> form("#media-detail-tag-form", %{tag_id: tag.id})
        |> render_change()

      assert html =~ "drawer"

      loaded = CMS.get_media_item!(item.id, actor: editor, load: [:tags])
      assert Enum.map(loaded.tags, & &1.id) == [tag.id]

      lv
      |> element(
        ~s(button[phx-click="item_tag"][phx-value-op="remove"][phx-value-tag_id="#{tag.id}"])
      )
      |> render_click()

      loaded = CMS.get_media_item!(item.id, actor: editor, load: [:tags])
      assert loaded.tags == []
    end
  end

  # #2891: a drawer opened before someone trashed the item saved into the
  # trashed row, said "Saved details.", and re-fired every published document
  # using it. `:update` now refuses a trashed row.
  describe "a drawer whose item someone trashed meanwhile (#2891)" do
    setup %{conn: conn} do
      editor = authed_user(:editor)
      item = typed_media("held-#{System.unique_integer([:positive])}.png", "image/png")
      # Before mount: the drawer's tag picker offers the tags loaded then.
      tag = make_tag(editor, "held")
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media?id=#{item.id}")

      admin = authed_user(:admin)
      assert :ok = CMS.destroy_media_item!(item, actor: admin)
      %{lv: lv, item: item, tag: tag, admin: admin}
    end

    test "save says it was trashed, writes nothing and closes the drawer", ctx do
      html =
        ctx.lv
        |> form("form[phx-submit=save_meta]", %{alt: "Into the trash", caption: "Nope"})
        |> render_submit()

      assert html =~ "This item was moved to the trash or deleted."
      refute html =~ "Saved details."
      assert_patch(ctx.lv, ~p"/media")

      assert [%{alt: nil, caption: nil}] =
               ctx.admin
               |> then(&CMS.list_trashed_media_items!(actor: &1))
               |> Enum.filter(&(&1.id == ctx.item.id))
    end

    test "tagging says it was trashed and tags nothing", ctx do
      html =
        ctx.lv
        |> form("#media-detail-tag-form", %{tag_id: ctx.tag.id})
        |> render_change()

      assert html =~ "This item was moved to the trash or deleted."
      refute html =~ "Couldn&#39;t update the tags."
      assert_patch(ctx.lv, ~p"/media")

      assert [%{tags: []}] =
               ctx.admin
               |> then(&CMS.list_trashed_media_items!(actor: &1, load: [:tags]))
               |> Enum.filter(&(&1.id == ctx.item.id))
    end

    test "moving the focal point says it was trashed and moves nothing", ctx do
      html = render_hook(ctx.lv, "set_focal", %{"x" => 0.1, "y" => 0.9})

      assert html =~ "This item was moved to the trash or deleted."
      refute html =~ "Couldn&#39;t set the focal point."
      assert_patch(ctx.lv, ~p"/media")

      assert [%{focal_x: 0.5, focal_y: 0.5}] =
               ctx.admin
               |> then(&CMS.list_trashed_media_items!(actor: &1))
               |> Enum.filter(&(&1.id == ctx.item.id))
    end

    # A real stored image: the edit is made and stored before the write is
    # refused, and an unreadable original would fail with the other message.
    test "rotating says it was trashed, changes nothing and leaves no file", ctx do
      root = local_storage("kiln_held_rotate")
      key = store_png("held-rotate")

      item =
        seed_trashable(key, "held-rotate.png", "image/png", %{width: 60, height: 40})

      {:ok, lv, _html} =
        ctx.conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      :ok = CMS.destroy_media_item!(item, actor: ctx.admin)

      html = render_hook(lv, "transform", %{"op" => "rotate_right"})

      assert html =~ "This item was moved to the trash or deleted."
      refute html =~ "Couldn&#39;t edit that image."
      refute html =~ "Image updated"
      assert_patch(lv, ~p"/media")

      assert [%{storage_key: ^key, width: 60, height: 40}] =
               ctx.admin
               |> then(&CMS.list_trashed_media_items!(actor: &1))
               |> Enum.filter(&(&1.id == item.id))

      assert File.ls!(root) == [key]
    end
  end

  describe "detail panel" do
    test "opens a panel with metadata and saves alt text + caption", %{conn: conn} do
      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "photo.png",
          url: "/uploads/photo",
          content_type: "image/png",
          byte_size: 2048,
          width: 1200,
          height: 800,
          variants: %{
            "thumb" => %{"key" => "k", "url" => "/uploads/thumb", "width" => 400, "height" => 267}
          }
        })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      assert panel =~ "Alt text"
      assert panel =~ "2.0 KB"
      assert panel =~ "image/png"
      # Dimensions + responsive variants are surfaced.
      assert panel =~ "1200"
      assert panel =~ "Responsive variants"
      assert panel =~ "thumb"

      # Variants preview inline. They must not be links: media blobs carry
      # `content-disposition: attachment` on both storage adapters, so navigating
      # to one downloads a UUID-named file rather than opening it.
      assert panel =~ ~s(src="/uploads/thumb")
      refute panel =~ ~s(href="/uploads/thumb")

      lv
      |> form("form[phx-submit=save_meta]", %{alt: "A nice photo", caption: "At dusk"})
      |> render_submit()

      saved = CMS.get_media_item!(item.id, authorize?: false)
      assert saved.alt == "A nice photo"
      assert saved.caption == "At dusk"
    end

    # The usage reads run as the signed-in editor (#1309) rather than bypassing
    # authorization — `ReferenceEdge`'s read policy admits editors-and-up, so
    # the "used by" answer an editor gets before deleting must be unchanged.
    test "an editor sees where an item is used", %{conn: conn} do
      editor = authed_user(:editor)
      item = seed_media("hero-#{System.unique_integer([:positive])}.png")

      page =
        CMS.create_page!(
          %{title: "Landing hero page", slug: "hero-#{System.unique_integer([:positive])}"},
          actor: editor
        )

      # Edges are system bookkeeping written by the fire path; seed one directly
      # rather than running a whole publish + fire through Oban.
      Ash.Seed.seed!(KilnCMS.Firing.ReferenceEdge, %{
        from_type: :page,
        from_id: page.id,
        to_type: :media,
        to_id: item.id
      })

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/media")

      # The grid's delete confirmation carries the usage count.
      assert html =~ "used by 1 published document"

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      assert panel =~ "Used by"
      assert panel =~ "Landing hero page"
    end

    # #822 hid the alt field on non-images. The first cut hid it without
    # touching the handler, whose only clause required an "alt" key — so the
    # form for a PDF or an MP4 submitted caption alone, matched nothing, and
    # "Save details" became a button that did nothing, forever, with no error.
    # A narrowing that breaks the surface it narrows is worse than the noise it
    # removed.
    test "a non-image can still have its caption saved", %{conn: conn} do
      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "report.pdf",
          url: "/uploads/report",
          content_type: "application/pdf"
        })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      # The premise: no alt field is offered for a PDF with nothing set.
      refute panel =~ ~s(name="alt")

      lv
      |> form("form[phx-submit=save_meta]", %{caption: "Q3 numbers"})
      |> render_submit()

      saved = CMS.get_media_item!(item.id, authorize?: false)
      assert saved.caption == "Q3 numbers"
    end

    # The other half: absent must mean *unchanged*, not empty. A non-image that
    # already carries alt/decorative — settable before #822, and still settable
    # over the JSON API, where `alt` is public and accepted — keeps them, and
    # keeps a way to see and clear them. Otherwise the value stays in the search
    # tsvector and on the public API with no UI left to reach it.
    test "a non-image with a stored alt keeps the field, and saving preserves decorative", %{
      conn: conn
    } do
      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "legacy.pdf",
          url: "/uploads/legacy",
          content_type: "application/pdf",
          alt: "left over from before #822",
          decorative: true
        })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      assert panel =~ "left over from before #822"
      assert panel =~ "nothing reads this out"

      lv
      |> form("form[phx-submit=save_meta]", %{alt: "", caption: "cleared"})
      |> render_submit()

      saved = CMS.get_media_item!(item.id, authorize?: false)
      # Cleared (Ash casts the empty string to nil) — the point is that there
      # WAS a way to reach it. And the decorative flag rode along untouched.
      assert saved.alt == nil
      assert saved.caption == "cleared"
      assert saved.decorative == true
    end

    test "clicking the preview sets the focal point (clamped) and re-queues variants", %{
      conn: conn
    } do
      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "focal.png",
          url: "/uploads/focal",
          content_type: "image/png",
          width: 1200,
          height: 800
        })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      # The focal editor renders with the marker at the default center, and is
      # keyboard-operable (focusable button + current point as data attrs the
      # arrow-key handler reads).
      assert panel =~ "focal-editor-#{item.id}"
      assert panel =~ "left: 50.0%"
      assert panel =~ ~s(role="button")
      assert panel =~ ~s(tabindex="0")
      assert panel =~ ~s(data-focal-x="0.5")

      # The FocalPoint hook pushes fractional coordinates (click or keyboard
      # nudge both arrive as this event).
      render_hook(lv, "set_focal", %{"x" => 0.25, "y" => 0.75})

      saved = CMS.get_media_item!(item.id, authorize?: false)
      assert saved.focal_x == 0.25
      assert saved.focal_y == 0.75

      # After a move, the data attributes reflect the new point so the next
      # keyboard nudge starts from the right place.
      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      assert panel =~ ~s(data-focal-x="0.25")
      assert panel =~ ~s(data-focal-y="0.75")
    end

    test "the rotate button edits the image and reports regeneration", %{conn: conn} do
      root = Path.join(System.tmp_dir!(), "kiln_ui_edit_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end)

      src = Path.join(System.tmp_dir!(), "ui-src-#{System.unique_integer([:positive])}.png")
      {:ok, image} = Image.new(600, 400, color: :green)
      {:ok, _} = Image.write(image, src)
      key = "ui-orig-#{System.unique_integer([:positive])}.png"
      {:ok, ^key} = KilnCMS.Storage.store(key, src)
      File.rm(src)

      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "rotate.png",
          url: "/uploads/#{key}",
          storage_key: key,
          content_type: "image/png",
          width: 600,
          height: 400
        })

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")
      lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      html =
        lv
        |> element(~s(button[phx-click="transform"][phx-value-op="rotate_right"]))
        |> render_click()

      assert html =~ "variants are regenerating"

      saved = CMS.get_media_item!(item.id, authorize?: false)
      assert saved.width == 400
      assert saved.height == 600
      refute saved.storage_key == key
    end

    # Regression for #169: the drawer is a labeled modal dialog with a focus trap.
    test "the detail drawer exposes dialog semantics and a focus trap", %{conn: conn} do
      item = Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{filename: "dlg.png", url: "/uploads/dlg"})

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      panel =
        lv |> element(~s(button[phx-click="select"][phx-value-id="#{item.id}"])) |> render_click()

      assert panel =~ ~s(role="dialog")
      assert panel =~ ~s(aria-modal="true")
      assert panel =~ ~s(aria-labelledby="media-detail-dialog-title")
      assert panel =~ ~s(id="media-detail-dialog-title")
      assert panel =~ ~s(phx-hook="FocusTrap")
    end
  end

  describe "trash" do
    test "admin can soft-delete from the library, then restore from trash", %{conn: conn} do
      item = seed_media("doomed.png")
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/media")

      # Soft-delete: the item leaves the library but the row survives.
      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="delete"])) |> render_click()
      refute render(lv) =~ ">doomed.png<"
      assert CMS.list_trashed_media_items!(authorize?: false) |> Enum.any?(&(&1.id == item.id))

      # Trash view lists it; restoring returns it to the library.
      trash = lv |> element("button", "Trash") |> render_click()
      assert trash =~ ">doomed.png<"

      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="restore"])) |> render_click()
      assert CMS.get_media_item!(item.id, authorize?: false)
      refute CMS.list_trashed_media_items!(authorize?: false) |> Enum.any?(&(&1.id == item.id))
    end

    test "purge permanently removes a trashed item", %{conn: conn} do
      item = seed_media("gone.png")
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/media")

      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="delete"])) |> render_click()
      lv |> element("button", "Trash") |> render_click()
      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="purge"])) |> render_click()

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
    end

    test "purge also deletes the item's cached on-the-fly transforms", %{conn: conn} do
      root = Path.join(System.tmp_dir!(), "kiln_ui_purge_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end)

      src = Path.join(System.tmp_dir!(), "purge-src-#{System.unique_integer([:positive])}.png")
      {:ok, image} = Image.new(600, 400, color: :green)
      {:ok, _} = Image.write(image, src)
      key = "purge-orig-#{System.unique_integer([:positive])}.png"
      {:ok, ^key} = KilnCMS.Storage.store(key, src)
      File.rm(src)

      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "cached.png",
          url: "/uploads/#{key}",
          storage_key: key,
          content_type: "image/png",
          width: 600,
          height: 400
        })

      {:ok, params} = KilnCMS.Media.ImageTransform.parse("w_256")
      {:ok, plan} = KilnCMS.Media.ImageTransform.plan(item, params)
      {:ok, _} = KilnCMS.Media.Derivatives.render(item, plan)
      derivative = Path.join(root, KilnCMS.Media.Derivatives.storage_key(plan))
      assert File.exists?(derivative)

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/media")
      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="delete"])) |> render_click()
      lv |> element("button", "Trash") |> render_click()
      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="purge"])) |> render_click()

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      refute File.exists?(derivative)
    end

    test "purge deletes the files the row names, not the ones the trash listed", %{conn: conn} do
      root = Path.join(System.tmp_dir!(), "kiln_ui_named_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end)

      admin = authed_user(:admin)
      item = trashed_media("late.mp4", admin)
      lv = open_trash(conn, admin)

      # The job that was running when the item was trashed writes back.
      src = Path.join(root, "src")
      File.write!(src, "a still frame")
      key = KilnCMS.Storage.generate_key("poster.jpg")
      {:ok, ^key} = KilnCMS.Storage.store(key, src)

      CMS.record_media_processing!(item, %{variants: %{"poster" => %{"key" => key}}},
        actor: KilnCMS.Media.system(),
        tenant: item.org_id
      )

      click_trash_button(lv, "purge", item)

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      refute File.exists?(Path.join(root, key))
    end

    test "purge logs each public file its store would not delete", %{conn: conn} do
      admin = authed_user(:admin)
      item = seed_media("kept.mp4")
      n = System.unique_integer([:positive])

      item =
        Ash.Seed.update!(item, %{
          storage_key: "orig-#{n}.mp4",
          variants: %{"poster" => %{"key" => "poster-#{n}.jpg"}}
        })

      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)
      KilnCMS.Test.HookedStorage.install(%{delete: {:error, :eio}})

      log = ExUnit.CaptureLog.capture_log(fn -> click_trash_button(lv, "purge", item) end)

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)

      assert log =~
               "Media #{item.id}: the file orig-#{n}.mp4 in the operator's store, public copy"

      assert log =~
               "Media #{item.id}: the file poster-#{n}.jpg in the operator's store, public copy"
    end

    # #2531: the trash list was rendered before someone else restored the
    # item. The purge is refused, so the live item and its blob both stay.
    test "purge of an item someone restored meanwhile keeps the item and its file",
         %{conn: conn} do
      root = Path.join(System.tmp_dir!(), "kiln_ui_stale_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end)

      src = Path.join(System.tmp_dir!(), "stale-src-#{System.unique_integer([:positive])}.png")
      {:ok, image} = Image.new(60, 40, color: :green)
      {:ok, _} = Image.write(image, src)
      key = "stale-orig-#{System.unique_integer([:positive])}.png"
      {:ok, ^key} = KilnCMS.Storage.store(key, src)
      File.rm(src)

      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "kept.png",
          url: "/uploads/#{key}",
          storage_key: key,
          content_type: "image/png"
        })

      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/media")
      lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="delete"])) |> render_click()
      lv |> element("button", "Trash") |> render_click()

      [held] = CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])
      {:ok, _} = CMS.restore_media_item(held, actor: admin)

      html =
        lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="purge"])) |> render_click()

      assert html =~ "Someone else already restored that item."
      refute html =~ "permission to delete media"
      assert CMS.get_media_item!(item.id, actor: admin).id == item.id
      assert File.exists?(Path.join(root, key))
    end

    # #2611: Restore of an item someone else restored or purged after this
    # page rendered said "You don't have permission to restore media.", or
    # "Restored" for a second restore.
    test "restore of an item someone restored meanwhile says so, and the row leaves the trash",
         %{conn: conn} do
      admin = authed_user(:admin)
      item = trashed_media("again.png", admin)
      lv = open_trash(conn, admin)

      [held] = CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])
      {:ok, _} = CMS.restore_media_item(held, actor: admin)

      html = click_trash_button(lv, "restore", item)

      assert html =~ "Someone else already restored that item."
      refute html =~ "Restored again.png"
      refute has_element?(lv, trash_button("restore", item))
      assert CMS.get_media_item!(item.id, actor: admin).id == item.id
    end

    test "restore of an item someone purged meanwhile says it was permanently deleted",
         %{conn: conn} do
      admin = authed_user(:admin)
      item = trashed_media("purged.png", admin)
      lv = open_trash(conn, admin)

      [held] = CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])
      :ok = CMS.purge_media_item(held, actor: admin)

      html = click_trash_button(lv, "restore", item)

      assert html =~ "That item is no longer in the trash — someone permanently deleted it."
      refute has_element?(lv, trash_button("restore", item))
    end

    # The refused actor (#2611): an admin by membership opens the trash, then
    # loses the admin tier. The refusal is not mistaken for a stale item, and
    # nothing is restored.
    test "a refused restore keeps the permission message and the item in the trash",
         %{conn: conn} do
      actor = authed_user(:editor)

      {:ok, membership} =
        KilnCMS.Accounts.create_org_membership(
          %{user_id: actor.id, organization_id: KilnCMS.Accounts.default_org_id(), role: :admin},
          authorize?: false
        )

      item = trashed_media("kept.png", actor)
      lv = open_trash(conn, actor)

      {:ok, _} =
        KilnCMS.Accounts.update_org_membership(membership, %{role: :viewer}, authorize?: false)

      html = click_trash_button(lv, "restore", item)

      assert html =~ "You don&#39;t have permission to restore media."
      refute html =~ "already restored"
      refute html =~ "permanently deleted it"

      assert CMS.list_trashed_media_items!(authorize?: false, query: [filter: [id: item.id]]) !=
               []
    end

    # #2610: an item trashed while still quarantined, then restored by
    # someone else. `:purge` used to take any quarantined row (the pipeline's
    # branch), so the stale click hard-deleted a live item and its file.
    test "purge of a quarantined item someone restored meanwhile keeps the item and its file",
         %{conn: conn} do
      root = local_storage("kiln_ui_stale_q")
      key = store_png("stale-q")

      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "held.mp4",
          url: "/uploads/#{key}",
          storage_key: key,
          content_type: "video/mp4",
          quarantined: true
        })

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/media")
      lv |> element("button", "Trash") |> render_click()

      [held] = CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])
      {:ok, _} = CMS.restore_media_item(held, actor: admin)

      html =
        lv |> element(~s(button[phx-value-id="#{item.id}"][phx-click="purge"])) |> render_click()

      assert html =~ "Someone else already restored that item."
      refute html =~ "Permanently deleted"
      refute html =~ "permission to delete media"
      assert CMS.get_media_item!(item.id, actor: admin).id == item.id
      assert File.exists?(Path.join(root, key))
    end

    # #3067: a gated or quarantined item's original is in private storage,
    # and "Delete permanently" has to remove it there too.
    test "purge of a gated document also deletes its private original", %{conn: conn} do
      {_root, private_root} = local_storage_with_private("kiln_ui_purge_gated")
      key = store_private_file("purge-gated", ".pdf")
      item = seed_trashable(key, "members.pdf", "application/pdf", %{audience: :member})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      html = click_trash_button(lv, "purge", item)

      assert html =~ "Permanently deleted members.pdf."
      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      refute File.exists?(Path.join(private_root, key))
    end

    test "purge of a trashed quarantined upload also deletes its private original",
         %{conn: conn} do
      {_root, private_root} = local_storage_with_private("kiln_ui_purge_q")
      key = store_private_file("purge-q", ".mp4")
      item = seed_trashable(key, "held.mp4", "video/mp4", %{quarantined: true})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      click_trash_button(lv, "purge", item)

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      refute File.exists?(Path.join(private_root, key))
    end

    test "purge of a public item deletes its public original and asks nothing of private storage",
         %{conn: conn} do
      {root, _private_root} = local_storage_with_private("kiln_ui_purge_public")
      key = store_png("purge-public")
      item = seed_trashable(key, "open.png", "image/png", %{})
      test = self()
      HookedStorage.install(%{delete_private: fn key -> send(test, {:delete_private, key}) end})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      click_trash_button(lv, "purge", item)

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      refute File.exists?(Path.join(root, key))
      refute_received {:delete_private, _key}
    end

    # #2531's rule holds for the private blob too: a refused purge deletes
    # nothing.
    test "purge of a gated document someone restored meanwhile keeps its private original",
         %{conn: conn} do
      {_root, private_root} = local_storage_with_private("kiln_ui_purge_gated_stale")
      key = store_private_file("purge-gated-stale", ".pdf")
      item = seed_trashable(key, "kept.pdf", "application/pdf", %{audience: :member})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      [held] = CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])
      {:ok, _} = CMS.restore_media_item(held, actor: admin)

      html = click_trash_button(lv, "purge", item)

      assert html =~ "Someone else already restored that item."
      assert CMS.get_media_item!(item.id, actor: admin).id == item.id
      assert File.exists?(Path.join(private_root, key))
    end

    test "a private original that can't be deleted after the purge is logged with its key",
         %{conn: conn} do
      local_storage_with_private("kiln_ui_purge_gated_fail")
      key = store_private_file("purge-gated-fail", ".pdf")
      item = seed_trashable(key, "stuck.pdf", "application/pdf", %{audience: :member})
      # The log names the status, not the store's answer.
      HookedStorage.install(%{delete_private: {:error, {:http_error, 403, %{body: "S3NTINEL"}}}})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          html = click_trash_button(lv, "purge", item)
          # The row is gone, which is what the admin asked for.
          assert html =~ "Permanently deleted stuck.pdf."
        end)

      assert log =~
               "Purged media #{item.id} left its private blob #{key} behind in " <>
                 "the operator's store, private copy: {:http_error, 403}"

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
    end

    test "non-admins don't see the trash toggle", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")
      refute html =~ ~s(phx-click="show_trash")
    end
  end

  describe "a restricted item whose earlier public copy is left" do
    defp still_public_item(attrs \\ %{}) do
      n = System.unique_integer([:positive])

      Ash.Seed.seed!(
        KilnCMS.CMS.MediaItem,
        Map.merge(
          %{
            filename: "members-#{n}.pdf",
            content_type: "application/pdf",
            storage_key: "private-#{n}.pdf",
            audience: :member,
            leftover_public_keys: ["earlier-#{n}.pdf"]
          },
          attrs
        )
      )
    end

    defp removal_jobs do
      import Ecto.Query, only: [from: 2]

      KilnCMS.Repo.all(from(j in Oban.Job, where: j.worker == "KilnCMS.Media.PublicCopyRemoval"))
    end

    test "the library and the drawer say so, with the old address", %{conn: conn} do
      local_storage("kiln_ui_still_public")
      item = still_public_item()
      [key] = item.leftover_public_keys

      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      assert html =~ "Still public"
      assert has_element?(lv, "#media-still-public[role=alert]", "is still reachable")
      assert has_element?(lv, "#media-still-public li", "/uploads/#{key}")
    end

    test "an item with nothing left says nothing", %{conn: conn} do
      item = still_public_item(%{leftover_public_keys: nil})

      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      refute html =~ "Still public"
      refute has_element?(lv, "#media-still-public")
    end

    test "\"Try again\" queues another round of deletes", %{conn: conn} do
      local_storage("kiln_ui_still_public_retry")
      item = still_public_item()
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      html = lv |> element(~s(button[phx-click="retry_public_copy_removal"])) |> render_click()

      assert html =~ "Trying again to delete the earlier public copy"
      assert [job] = removal_jobs()
      assert job.args["media_item_id"] == item.id
      assert job.args["keys"] == item.leftover_public_keys
    end

    # The handler decides on the row as it is now, not on the drawer's copy.
    test "\"Try again\" is refused for an item trashed since the drawer opened", %{conn: conn} do
      local_storage("kiln_ui_still_public_trashed")
      item = still_public_item()
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      :ok = CMS.destroy_media_item(item, actor: authed_user(:admin))

      html = render_click(lv, "retry_public_copy_removal", %{})

      assert html =~ "Couldn&#39;t try again."
      assert removal_jobs() == []
    end

    test "\"Try again\" with no drawer open queues nothing", %{conn: conn} do
      still_public_item()
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      assert render_click(lv, "retry_public_copy_removal", %{}) =~ "Couldn&#39;t try again."
      assert removal_jobs() == []
    end

    # The wording holds for an item made public again while the copy is left.
    test "an item made public again since is not called restricted", %{conn: conn} do
      local_storage("kiln_ui_still_public_again")
      item = still_public_item(%{audience: :public})

      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      assert has_element?(lv, "#media-still-public", "before it was restricted to an audience")
      refute html =~ "It is restricted"
    end

    # The address list is resolved when the drawer opens, and follows the item.
    test "the addresses are those of the item in the drawer", %{conn: conn} do
      local_storage("kiln_ui_still_public_switch")
      first = still_public_item()
      second = still_public_item()
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{first.id}")

      html = render_patch(lv, ~p"/media?id=#{second.id}")

      assert html =~ "/uploads/#{hd(second.leftover_public_keys)}"
      refute html =~ "/uploads/#{hd(first.leftover_public_keys)}"

      refute render_patch(lv, ~p"/media") =~ "/uploads/#{hd(second.leftover_public_keys)}"
    end

    # The job runs as the media pipeline, so the click is where the person's
    # own rights are checked, as they are now.
    test "\"Try again\" is refused for someone who may no longer edit media", %{conn: conn} do
      local_storage("kiln_ui_still_public_demoted")
      item = still_public_item()
      actor = authed_user(:editor)

      {:ok, membership} =
        KilnCMS.Accounts.create_org_membership(
          %{user_id: actor.id, organization_id: KilnCMS.Accounts.default_org_id(), role: :editor},
          authorize?: false
        )

      {:ok, lv, _html} = conn |> log_in(actor) |> live(~p"/media?id=#{item.id}")

      {:ok, _} =
        KilnCMS.Accounts.update_org_membership(membership, %{role: :viewer}, authorize?: false)

      html = lv |> element(~s(button[phx-click="retry_public_copy_removal"])) |> render_click()

      assert html =~ "Couldn&#39;t try again."
      assert removal_jobs() == []
    end

    test "purging the item from the trash queues the deletes with it", %{conn: conn} do
      local_storage_with_private("kiln_ui_still_public_purge")
      key = store_private_file("still-public-purge", ".pdf")
      item = still_public_item(%{storage_key: key})

      admin = authed_user(:admin)
      :ok = CMS.destroy_media_item(item, actor: admin)
      lv = open_trash(conn, admin)

      click_trash_button(lv, "purge", item)

      assert {:error, _} = CMS.get_media_item(item.id, authorize?: false)
      assert [job] = removal_jobs()
      assert job.args["keys"] == item.leftover_public_keys
    end
  end

  describe "a trashed item whose earlier public copy is left" do
    test "says so in the trash, and \"Try again\" queues another round", %{conn: conn} do
      local_storage("kiln_ui_trash_still_public")
      admin = authed_user(:admin)
      item = still_public_item()
      quiet = still_public_item(%{leftover_public_keys: nil})
      :ok = CMS.destroy_media_item(item, actor: admin)
      :ok = CMS.destroy_media_item(quiet, actor: admin)

      lv = open_trash(conn, admin)

      assert has_element?(lv, "#trash-#{item.id}", "Still public")
      refute has_element?(lv, "#trash-#{quiet.id}", "Still public")
      refute has_element?(lv, trash_button("retry_public_copy_removal", quiet))

      html = click_trash_button(lv, "retry_public_copy_removal", item)

      assert html =~ "Trying again to delete the earlier public copy"
      assert [job] = removal_jobs()
      assert job.args["media_item_id"] == item.id
      assert job.args["keys"] == item.leftover_public_keys
    end

    # The trash is the admin's: an editor can't reach a trashed item's retry
    # by naming it, and an admin who lost the tier since can't either.
    test "\"Try again\" on a trashed item is refused for anyone but an admin", %{conn: conn} do
      local_storage("kiln_ui_trash_still_public_refused")
      item = still_public_item()
      :ok = CMS.destroy_media_item(item, actor: authed_user(:admin))

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      assert render_click(lv, "retry_public_copy_removal", %{"id" => item.id}) =~
               "Couldn&#39;t try again."

      assert render_click(lv, "retry_public_copy_removal", %{"id" => "not-an-id"}) =~
               "Couldn&#39;t try again."

      assert removal_jobs() == []
    end

    test "\"Try again\" on a trashed item is refused for an admin demoted since", %{conn: conn} do
      local_storage("kiln_ui_trash_still_public_demoted")
      actor = authed_user(:editor)

      {:ok, membership} =
        KilnCMS.Accounts.create_org_membership(
          %{user_id: actor.id, organization_id: KilnCMS.Accounts.default_org_id(), role: :admin},
          authorize?: false
        )

      item = still_public_item()
      :ok = CMS.destroy_media_item(item, actor: authed_user(:admin))
      lv = open_trash(conn, actor)

      {:ok, _} =
        KilnCMS.Accounts.update_org_membership(membership, %{role: :viewer}, authorize?: false)

      assert click_trash_button(lv, "retry_public_copy_removal", item) =~
               "Couldn&#39;t try again."

      assert removal_jobs() == []
    end

    # Where a notice about the item links to.
    test "a link to the item opens the trash for an admin", %{conn: conn} do
      local_storage("kiln_ui_trash_still_public_link")
      admin = authed_user(:admin)
      item = still_public_item()
      :ok = CMS.destroy_media_item(item, actor: admin)

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/media?id=#{item.id}")

      assert html =~ "That item is in the trash."
      refute html =~ "That item no longer exists."
      assert has_element?(lv, "#trash-#{item.id}", "Still public")
      assert has_element?(lv, trash_button("retry_public_copy_removal", item))
    end

    test "a link to the item tells an editor nothing about the trash", %{conn: conn} do
      item = still_public_item()
      :ok = CMS.destroy_media_item(item, actor: authed_user(:admin))

      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")

      assert html =~ "That item no longer exists."
      refute html =~ "in the trash"
      refute has_element?(lv, "#trash-#{item.id}")
    end
  end

  describe "live refresh" do
    test "the library refreshes when a variant job broadcasts completion", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      # An item created after mount isn't shown until a refresh.
      item = seed_media("late-arrival.png")
      refute render(lv) =~ ">late-arrival.png<"

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        KilnCMS.Media.VariantWorker.topic(),
        {:media_processed, item.id}
      )

      # Broadcast bursts are coalesced behind a short timer; fire it directly
      # rather than sleeping through the debounce.
      send(lv.pid, :refresh_media)
      assert render(lv) =~ ">late-arrival.png<"
    end

    # #1314: the drawer is opened straight after an upload, before the variant
    # worker has measured it. Its item must follow the same broadcast, or the
    # focal-point editor (gated on `width`) never appears until it is closed
    # and reopened — the grid behind it having refreshed long since.
    test "an open drawer picks up the dimensions the worker wrote", %{conn: conn} do
      item = seed_unmeasured("fresh-upload.png")

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{item.id}")
      refute render(lv) =~ "focal-editor-#{item.id}"

      Ash.Seed.update!(item, %{width: 640, height: 480})

      # A broadcast about SOME OTHER item refreshes the grid but leaves the
      # drawer alone — re-reading it costs the reference-graph fan-out, which
      # a bulk regeneration must not charge every open drawer for.
      send(lv.pid, {:media_processed, Ash.UUID.generate()})
      send(lv.pid, :refresh_media)
      refute render(lv) =~ "focal-editor-#{item.id}"

      send(lv.pid, {:media_processed, item.id})
      send(lv.pid, :refresh_media)
      assert render(lv) =~ "focal-editor-#{item.id}"
    end

    # The staleness flag is a claim about the item currently in the drawer, so
    # closing the drawer has to drop it. It used to survive: a broadcast about
    # the item being closed left the flag set, and the next `:refresh_media`
    # spent it re-reading whichever OTHER item the editor had opened since —
    # charging that drawer the reference-graph fan-out the flag exists to avoid.
    test "closing the drawer drops a pending staleness flag", %{conn: conn} do
      closed = seed_unmeasured("closed-drawer.png")
      opened = seed_unmeasured("opened-next.png")

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media?id=#{closed.id}")

      # A broadcast about the OPEN item, with no refresh yet to consume it.
      send(lv.pid, {:media_processed, closed.id})

      # Close the drawer, then open a different item.
      render_patch(lv, ~p"/media")
      render_patch(lv, ~p"/media?id=#{opened.id}")

      # Measure the second item behind the LiveView's back. A broadcast about
      # neither of them must not pull it in: if the flag leaked, this refresh
      # re-reads `opened` and its focal editor appears.
      Ash.Seed.update!(opened, %{width: 640, height: 480})
      send(lv.pid, {:media_processed, Ash.UUID.generate()})
      send(lv.pid, :refresh_media)
      refute render(lv) =~ "focal-editor-#{opened.id}"

      # And a broadcast that IS about it still works.
      send(lv.pid, {:media_processed, opened.id})
      send(lv.pid, :refresh_media)
      assert render(lv) =~ "focal-editor-#{opened.id}"
    end
  end

  # A raster image the variant worker has not measured yet: no `width`, so no
  # focal-point editor until one is written.
  defp seed_unmeasured(filename) do
    Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
      filename: filename,
      url: "/uploads/#{filename}",
      content_type: "image/png"
    })
  end

  describe "upload" do
    setup do
      root = Path.join(System.tmp_dir!(), "kiln_media_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end)

      %{root: root}
    end

    test "rejects a file whose content is not a real image", %{conn: conn, root: root} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "fake.png", content: "not-a-png", type: "image/png"}
        ])

      assert render_upload(input, "fake.png")

      html = submit_upload(lv)
      # The flash names the file and the reason, not just a count (audit U-M5).
      # "unsupported file format", not "...image format" (#481): the content
      # fails BOTH ImageProcessor and DocumentProcessor now, and the reason
      # returned is the latter's (type-neutral wording either way).
      assert html =~ "Upload failed"
      assert html =~ "fake.png"
      assert html =~ "unsupported file format"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
      refute File.exists?(Path.join(root, "fake.png"))
    end

    # #1802: the batch limit is stated before anyone trips over it.
    test "the drop zone states how many files fit in one upload", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      assert lv |> element("#upload-batch-limit") |> render() =~ "Up to 10 files at a time"
    end

    # #1802: picking too many says how many were picked, how many fit, and
    # what to do — and the Upload button can't be pressed until it's fixed.
    test "picking more files than fit names both numbers and blocks the upload", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      files =
        for i <- 1..14, do: %{name: "photo-#{i}.png", content: @png, type: "image/png"}

      input = file_input(lv, "#upload-form", :media, files)
      assert {:error, _} = render_upload(input, "photo-1.png")

      error = lv |> element("#upload-error") |> render()
      assert error =~ "You picked 14 files, but you can upload up to 10 at a time."
      assert has_element?(lv, "#upload-submit[disabled]")
    end

    # #1803: after the bytes arrive the files are still being processed; the
    # page says so (in a polite live region) and the button can't re-submit.
    test "a submitted batch shows a processing state until it is ingested", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "one.png", content: @png, type: "image/png"},
          %{name: "two.png", content: @png, type: "image/png"}
        ])

      assert render_upload(input, "one.png")
      assert render_upload(input, "two.png")
      assert has_element?(lv, ~s(#upload-submit[phx-disable-with="Uploading…"]))

      # The event's own reply renders before the ingest task can report back.
      lv |> element("#upload-form") |> render_submit()
      status = lv |> element("#upload-status") |> render()
      assert status =~ ~s(aria-live="polite")
      assert status =~ "Processing 2 files… This can take a moment."
      assert has_element?(lv, "#upload-submit[disabled]")
      refute has_element?(lv, ~s(button[phx-click="cancel"]))

      html = render_async(lv, 5_000)
      assert html =~ "Uploaded 2 files."
      refute lv |> element("#upload-status") |> render() =~ "Processing"

      assert CMS.list_media_items!(actor: editor) |> Enum.map(& &1.filename) |> Enum.sort() ==
               ["one.png", "two.png"]
    end

    # #1803: files are ingested a few at a time now; each one's refusal still
    # reaches the flash by name, next to the count of the ones that landed.
    test "a mixed batch reports each failed file and counts the rest", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      files =
        [%{name: "bad.png", content: "not-a-png", type: "image/png"}] ++
          for i <- 1..5, do: %{name: "good-#{i}.png", content: @png, type: "image/png"}

      input = file_input(lv, "#upload-form", :media, files)
      for %{name: name} <- files, do: assert(render_upload(input, name))

      html = submit_upload(lv)
      assert html =~ "Uploaded 5. Failed: bad.png (unsupported file format)"
      assert length(CMS.list_media_items!(actor: editor)) == 5
    end

    # #178: the upload progress bar exposes progressbar semantics.
    test "the upload progress bar has progressbar semantics", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "pixel.png", content: @png, type: "image/png"}
        ])

      html = render_upload(input, "pixel.png", 40)

      assert html =~ ~s(role="progressbar")
      assert html =~ ~s(aria-valuenow="40")
      assert html =~ ~s(aria-valuemax="100")
    end

    test "uploading an image stores it and adds it to the library", %{conn: conn, root: root} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "pixel.png", content: @png, type: "image/png"}
        ])

      assert render_upload(input, "pixel.png")

      html = submit_upload(lv)
      assert html =~ "pixel.png"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.filename == "pixel.png"
      assert item.content_type == "image/png"
      assert File.exists?(Path.join(root, item.storage_key))

      # Dimensions are filled in asynchronously by the variant worker (the 1x1
      # pixel is too small for any responsive variant, so none are produced).
      KilnCMS.DataCase.drain_oban()
      processed = CMS.get_media_item!(item.id, actor: editor)
      assert processed.width == 1
      assert processed.height == 1
    end

    @tag :qpdf
    test "uploading a PDF stores it as a document, not an image (#481)", %{
      conn: conn,
      root: root
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      # A REAL PDF, not just the magic bytes: since #807 an upload is rewritten
      # by qpdf before storage, so a file no parser can read is refused rather
      # than stored. That refusal is the feature; this test is about the
      # document/image discriminator, so it needs a document that survives it.
      pdf = KilnCMS.PdfFixtures.pdf()

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "brochure.pdf", content: pdf, type: "application/pdf"}
        ])

      assert render_upload(input, "brochure.pdf")

      html = submit_upload(lv)
      assert html =~ "brochure.pdf"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.filename == "brochure.pdf"
      assert item.content_type == "application/pdf"
      assert item.width == nil
      assert item.audience == :public
      assert File.exists?(Path.join(root, item.storage_key))
    end

    test "a file with a .pdf name but non-PDF bytes is rejected, not silently accepted", %{
      conn: conn
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "fake.pdf", content: "just some text, not a real pdf", type: "application/pdf"}
        ])

      assert render_upload(input, "fake.pdf")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      assert html =~ "fake.pdf"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end

    test "uploading a docx stores it as a document, unstripped (#808)", %{
      conn: conn,
      root: root
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      {:ok, {_name, docx}} =
        :zip.create(
          ~c"in_memory.docx",
          [
            {~c"[Content_Types].xml", "<Types/>"},
            {~c"word/document.xml", "<document>hello</document>"}
          ],
          [:memory]
        )

      input =
        file_input(lv, "#upload-form", :media, [
          %{
            name: "report.docx",
            content: docx,
            type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
          }
        ])

      assert render_upload(input, "report.docx")

      html = submit_upload(lv)
      assert html =~ "report.docx"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.filename == "report.docx"

      assert item.content_type ==
               "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

      assert item.width == nil
      assert File.exists?(Path.join(root, item.storage_key))
    end

    test "a zip whose central directory declares an absurd uncompressed size is rejected (#808)",
         %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      name = "bomb.bin"
      data = "AAAA"
      compressed_size = byte_size(data)
      declared_uncompressed = 4_000_000_000

      local_header =
        <<0x50, 0x4B, 0x03, 0x04>> <>
          <<20::little-16, 0::little-16, 0::little-16>> <>
          <<0::little-16, 0::little-16>> <>
          <<0::little-32>> <>
          <<compressed_size::little-32, declared_uncompressed::little-32>> <>
          <<byte_size(name)::little-16, 0::little-16>> <>
          name

      local_entry = local_header <> data

      central_header =
        <<0x50, 0x4B, 0x01, 0x02>> <>
          <<20::little-16, 20::little-16, 0::little-16, 0::little-16>> <>
          <<0::little-16, 0::little-16>> <>
          <<0::little-32>> <>
          <<compressed_size::little-32, declared_uncompressed::little-32>> <>
          <<byte_size(name)::little-16, 0::little-16, 0::little-16>> <>
          <<0::little-16, 0::little-16, 0::little-32>> <>
          <<0::little-32>> <>
          name

      eocd =
        <<0x50, 0x4B, 0x05, 0x06>> <>
          <<0::little-16, 0::little-16, 1::little-16, 1::little-16>> <>
          <<byte_size(central_header)::little-32, byte_size(local_entry)::little-32>> <>
          <<0::little-16>>

      bomb = local_entry <> central_header <> eocd

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "bomb.zip", content: bomb, type: "application/zip"}
        ])

      assert render_upload(input, "bomb.zip")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      assert html =~ "bomb.zip"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end

    @tag :qpdf
    test "a document under the document cap but over the (smaller) image cap still uploads", %{
      conn: conn
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      # 11MB: over the 10MB image cap, under the 25MB document cap — proves
      # the per-type size cap is real, not the tighter image cap applied to
      # everything (#481).
      # Padded with a PDF COMMENT rather than NUL bytes: qpdf now parses this
      # on the way in (#807), and 11 MB of nulls after the header is not a
      # document. `%` runs to end-of-line, so this is bulk qpdf must accept.
      big_pdf =
        KilnCMS.PdfFixtures.pdf() <> "%" <> :binary.copy("p", 11_000_000) <> "\n"

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "big.pdf", content: big_pdf, type: "application/pdf"}
        ])

      assert render_upload(input, "big.pdf")

      html = submit_upload(lv)
      assert html =~ "big.pdf"
      refute html =~ "Upload failed"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.filename == "big.pdf"
    end

    test "an oversized image is rejected under the (smaller) image cap, not waved through under the document ceiling",
         %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      # A structurally-valid 1x1 PNG padded past 10MB with a private ancillary
      # tEXt chunk (safe for any PNG decoder, libvips included, to skip) —
      # over the 10MB image cap, under the 25MB Phoenix-level ceiling
      # `@max_file_size` sets for the upload socket itself. Proves the image
      # cap is actually enforced, not just the looser document one (#481).
      big_png = @png |> insert_padding_chunk(11_000_000 - byte_size(@png))

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "big.png", content: big_png, type: "image/png"}
        ])

      assert render_upload(input, "big.png")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      assert html =~ "big.png"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end

    # A minimal ISO-BMFF head — enough for `AVProcessor` to byte-sniff. There
    # is no real video here and none is needed: the upload path never decodes
    # the file (ffprobe runs in `Media.AVWorker`, off the request).
    defp mp4_bytes, do: <<0, 0, 0, 0x20>> <> "ftypisom" <> :binary.copy(<<0>>, 64)

    test "uploading an MP4 stores it as video, not as a document (#494)", %{
      conn: conn,
      root: root
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "clip.mp4", content: mp4_bytes(), type: "video/mp4"}
        ])

      assert render_upload(input, "clip.mp4")

      html = submit_upload(lv)
      assert html =~ "clip.mp4"
      refute html =~ "Upload failed"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.content_type == "video/mp4"
      assert File.exists?(Path.join(root, item.storage_key))

      # A/V goes to AVWorker, NOT the image VariantWorker — the whole point of
      # `enqueue_processing/1`'s dispatch, and invisible without this. Scoped
      # to the media workers (#1354): this module is async: false, so the
      # shared sandbox can carry another suite's unrelated jobs, and a
      # whole-table match would break on them rather than on this claim.
      assert [%Oban.Job{worker: "KilnCMS.Media.AVWorker", args: args}] = media_jobs()

      assert args["media_item_id"] == item.id
    end

    test "uploading an image still goes to the image VariantWorker", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "pixel.png", content: @png, type: "image/png"}
        ])

      assert render_upload(input, "pixel.png")
      submit_upload(lv)

      assert [%Oban.Job{worker: "KilnCMS.Media.VariantWorker"}] = media_jobs()
    end

    test "a caption track enqueues no job at all — there is nothing to derive", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "captions.vtt", content: "WEBVTT\n\nhello", type: "text/vtt"}
        ])

      assert render_upload(input, "captions.vtt")
      submit_upload(lv)

      # "No job" means no MEDIA job (#1354) — global emptiness is a claim
      # about every other test's leftovers, not about this upload.
      assert [] = media_jobs()
    end

    test "byte_size records the STORED file, not the client's declared size", %{
      conn: conn,
      root: root
    } do
      # The two differ for every image: what gets stored is the
      # metadata-stripped copy, not the uploaded bytes. The recorded size
      # should describe what a reader will actually download.
      #
      # (The stronger property — that a *lying* `client_size` can't slip past a
      # per-kind cap — is what moving `check_size/2` onto `File.stat` buys, but
      # `Phoenix.LiveViewTest` refuses to build an entry whose declared size
      # disagrees with its content, so the lie itself isn't reachable from here.
      # The oversized-`.vtt` test above covers the cap with honest bytes.)
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "pixel.png", content: @png, type: "image/png"}
        ])

      assert render_upload(input, "pixel.png")
      submit_upload(lv)

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.byte_size == File.stat!(Path.join(root, item.storage_key)).size
    end

    test "uploading an MP3 stores it as audio", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      mp3 = "ID3" <> <<3, 0, 0, 0, 0, 0, 0>> <> :binary.copy(<<0>>, 64)

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "episode.mp3", content: mp3, type: "audio/mpeg"}
        ])

      assert render_upload(input, "episode.mp3")

      html = submit_upload(lv)
      refute html =~ "Upload failed"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.content_type == "audio/mpeg"
    end

    test "uploading a WebVTT caption track is accepted as its own kind", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:04.000\nHello.\n"

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "captions.vtt", content: vtt, type: "text/vtt"}
        ])

      assert render_upload(input, "captions.vtt")

      html = submit_upload(lv)
      refute html =~ "Upload failed"

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.content_type == "text/vtt"
    end

    test "a .mp4-named file with non-video bytes is rejected, not silently accepted", %{
      conn: conn
    } do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "fake.mp4", content: "not a video at all", type: "video/mp4"}
        ])

      assert render_upload(input, "fake.mp4")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      assert html =~ "fake.mp4"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end

    test "QuickTime bytes are rejected even under an .mp4 name — nothing transcodes them", %{
      conn: conn
    } do
      # The `.mov` extension never reaches the server (`allow_upload`'s accept
      # list stops it in the browser), so the case worth covering is the one
      # that gets past that: a renamed file whose ftyp brand is `qt  `.
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      mov = <<0, 0, 0, 0x20>> <> "ftypqt  " <> :binary.copy(<<0>>, 64)

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "master.mp4", content: mov, type: "video/mp4"}
        ])

      assert render_upload(input, "master.mp4")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end

    test "an oversized caption track is rejected under the (tiny) captions cap", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      # 3MB of "captions": well under the video cap, well over the 2MB one
      # that actually applies. Proves the per-kind A/V caps are real.
      vtt = "WEBVTT\n" <> :binary.copy("x", 3_000_000)

      input =
        file_input(lv, "#upload-form", :media, [
          %{name: "huge.vtt", content: vtt, type: "text/vtt"}
        ])

      assert render_upload(input, "huge.vtt")

      html = submit_upload(lv)
      assert html =~ "Upload failed"
      refute Enum.any?(CMS.list_media_items!(actor: editor))
    end
  end

  # Splices a private `teXt` ancillary chunk (safe for any PNG decoder to
  # skip) of `pad_bytes` of content into a valid PNG, right after IHDR —
  # inflates the file size without touching pixel data.
  defp insert_padding_chunk(png, pad_bytes) do
    ihdr_end = 8 + 4 + 4 + 13 + 4
    <<head::binary-size(^ihdr_end), tail::binary>> = png
    data = :binary.copy(<<0>>, pad_bytes)
    type = "teXt"
    crc = :erlang.crc32(type <> data)
    chunk = <<byte_size(data)::32, type::binary, data::binary, crc::32>>
    head <> chunk <> tail
  end

  describe "unsplash" do
    setup do
      root = Path.join(System.tmp_dir!(), "kiln_unsplash_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

      previous = Application.get_env(:kiln_cms, :unsplash, [])
      Application.put_env(:kiln_cms, :unsplash, Keyword.put(previous, :access_key, "test-key"))

      on_exit(fn ->
        File.rm_rf!(root)
        Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
        Application.put_env(:kiln_cms, :unsplash, previous)
      end)

      %{root: root}
    end

    defp stub_unsplash(png) do
      Req.Test.stub(KilnCMS.Unsplash, fn conn ->
        case conn.request_path do
          "/search/photos" ->
            Req.Test.json(conn, %{
              "total_pages" => 1,
              "results" => [
                %{
                  "id" => "abc123",
                  "width" => 4000,
                  "height" => 3000,
                  "alt_description" => "running shoes on a table",
                  "urls" => %{"small" => "https://images.unsplash.com/photo-abc123?w=400"},
                  "links" => %{
                    "html" => "https://unsplash.com/photos/abc123",
                    "download_location" => "https://api.unsplash.com/photos/abc123/download"
                  },
                  "user" => %{
                    "name" => "Jane Lens",
                    "links" => %{"html" => "https://unsplash.com/@janelens"}
                  }
                }
              ]
            })

          "/photos/abc123/download" ->
            Req.Test.json(conn, %{"url" => "https://images.unsplash.com/file-abc123"})

          "/file-abc123" ->
            conn
            |> Plug.Conn.put_resp_content_type("image/png")
            |> Plug.Conn.send_resp(200, png)
        end
      end)
    end

    test "the tab is hidden while no access key is configured", %{conn: conn} do
      previous = Application.get_env(:kiln_cms, :unsplash, [])
      Application.put_env(:kiln_cms, :unsplash, Keyword.delete(previous, :access_key))
      on_exit(fn -> Application.put_env(:kiln_cms, :unsplash, previous) end)

      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")
      refute html =~ "show_unsplash"
    end

    test "searching lists photos with photographer attribution", %{conn: conn} do
      stub_unsplash(@png)
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      assert html =~ "show_unsplash"
      lv |> element(~s(button[phx-click="show_unsplash"])) |> render_click()
      lv |> form("#unsplash-search", %{q: "shoes"}) |> render_submit()

      html = render_async(lv, 2_000)
      assert html =~ "unsplash-abc123"
      assert html =~ "running shoes on a table"
      assert html =~ "Jane Lens"
      assert html =~ "utm_source=kiln_cms"
    end

    test "importing a photo stores it in the library with attribution", %{conn: conn, root: root} do
      stub_unsplash(@png)
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/media")

      lv |> element(~s(button[phx-click="show_unsplash"])) |> render_click()
      lv |> form("#unsplash-search", %{q: "shoes"}) |> render_submit()
      render_async(lv, 2_000)

      lv
      |> element(~s(button[phx-click="unsplash_import"][phx-value-id="abc123"]))
      |> render_click()

      html = render_async(lv, 5000)
      assert html =~ "Imported unsplash-abc123.png into the library."

      assert [item] = CMS.list_media_items!(actor: editor)
      assert item.filename == "unsplash-abc123.png"
      assert item.content_type == "image/png"
      assert item.alt == "running shoes on a table"
      assert item.caption == "Photo by Jane Lens on Unsplash"
      assert File.exists?(Path.join(root, item.storage_key))
    end

    test "a failed download surfaces an error flash", %{conn: conn} do
      Req.Test.stub(KilnCMS.Unsplash, fn conn ->
        case conn.request_path do
          "/search/photos" ->
            Req.Test.json(conn, %{
              "total_pages" => 1,
              "results" => [
                %{
                  "id" => "abc123",
                  "urls" => %{"small" => "https://images.unsplash.com/photo-abc123?w=400"},
                  "links" => %{
                    "download_location" => "https://api.unsplash.com/photos/abc123/download"
                  },
                  "user" => %{"name" => "Jane Lens"}
                }
              ]
            })

          _ ->
            Plug.Conn.send_resp(conn, 500, "boom")
        end
      end)

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/media")

      lv |> element(~s(button[phx-click="show_unsplash"])) |> render_click()
      lv |> form("#unsplash-search", %{q: "shoes"}) |> render_submit()
      render_async(lv, 2_000)

      lv
      |> element(~s(button[phx-click="unsplash_import"][phx-value-id="abc123"]))
      |> render_click()

      html = render_async(lv, 5000)
      assert html =~ "Couldn&#39;t import that photo from Unsplash."
      assert CMS.list_media_items!(authorize?: false) == []
    end
  end
end
