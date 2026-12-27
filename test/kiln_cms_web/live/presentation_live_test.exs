defmodule KilnCMSWeb.PresentationLiveTest do
  @moduledoc """
  Presentation console (#355): editor gating, click-to-edit panel (driven by the
  bridge's postMessage payload), and Save writing through the shared engine +
  broadcasting to the /ws/bridge preview topic.
  """
  # async: false — sets the global :presentation_preview_url config.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.CMS
  alias KilnCMSWeb.PreviewLive

  @password "password123456"

  setup do
    Application.put_env(
      :kiln_cms,
      :presentation_preview_url,
      "https://front.test{path}?kilnPreview=1"
    )

    on_exit(fn -> Application.delete_env(:kiln_cms, :presentation_preview_url) end)
    :ok
  end

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "pl-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp log_in(conn, user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => user.email,
          "password" => @password
        },
        []
      )

    token = signed_in.__metadata__.token

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
  end

  defp post_with_heading(admin) do
    CMS.create_post!(
      %{
        title: "Live post",
        slug: "pl-#{System.unique_integer([:positive])}",
        block_tree:
          KilnCMS.TypedFixtures.typed_blocks([
            %{"type" => "heading", "content" => "Original heading", "order" => 1}
          ])
      },
      actor: admin
    )
  end

  defp heading_block_id(post) do
    post.blocks |> hd() |> Map.get(:value) |> Map.get(:id)
  end

  test "redirects a non-editor away", %{conn: conn} do
    admin = user(:admin)
    post = post_with_heading(admin)
    viewer = user(:viewer)

    assert {:error, {:redirect, %{to: to}}} =
             conn |> log_in(viewer) |> live(~p"/editor/presentation/post/#{post.slug}")

    assert to == KilnCMSWeb.AccessDenied.path(:editor)
  end

  test "renders the framed front end at the configured preview URL", %{conn: conn} do
    admin = user(:admin)
    post = post_with_heading(admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    assert html =~ "presentation-frame"
    assert html =~ "https://front.test"
    assert html =~ "data-frontend-origin=\"https://front.test\""
    # Cross-origin template → cookies allowed in the frame (#1059).
    assert html =~ ~s(sandbox="allow-scripts allow-same-origin")
    refute html =~ "sandboxed without cookies"
    assert html =~ "Click a highlighted region"
  end

  test "same-origin preview URL gets a restrictive sandbox and a banner (#1059)", %{conn: conn} do
    # LiveViewTest's disconnected mount vouch-rewrites host_uri from the
    # endpoint's struct_url with the conn host — http://www.example.com:4000
    # under the shipped test Endpoint config.
    Application.put_env(
      :kiln_cms,
      :presentation_preview_url,
      "http://www.example.com:4000{path}?kilnPreview=1"
    )

    admin = user(:admin)
    post = post_with_heading(admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    assert html =~ ~s(sandbox="allow-scripts")
    refute html =~ "allow-same-origin"
    assert html =~ ~s(data-opaque-origin="true")
    assert html =~ "sandboxed without cookies"
  end

  test "shows a setup hint when no preview URL is configured", %{conn: conn} do
    Application.delete_env(:kiln_cms, :presentation_preview_url)
    admin = user(:admin)
    post = post_with_heading(admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")
    assert html =~ "No preview URL configured"
    refute html =~ "id=\"presentation-frame\""
  end

  test "edit_field opens the clicked block, and Save persists + broadcasts", %{conn: conn} do
    admin = user(:admin)
    post = post_with_heading(admin)
    block_id = heading_block_id(post)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    # The bridge relays a click as an edit_field with the stega payload.
    html =
      lv
      |> render_hook("edit_field", %{
        "type" => "post",
        "id" => post.id,
        "block" => block_id,
        "field" => "text"
      })

    # The edit panel opened for the heading block (its value + a Save button).
    assert html =~ "Original heading"
    assert html =~ ~s(data-kiln-block-id="#{block_id}")
    assert html =~ ~s(phx-click="save")

    # Subscribe to the preview topic the /ws/bridge socket listens on.
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic(:post, post.id))

    # Edit the region and save.
    render_hook(lv, "update_block", %{"id" => block_id, "value" => "Edited via console"})
    render_hook(lv, "save", %{})

    # Persisted…
    updated = CMS.get_post!(post.id, actor: admin)
    assert updated.blocks |> hd() |> Map.get(:value) |> Map.get(:text) == "Edited via console"

    # …and broadcast so the iframe refreshes.
    assert_receive {:preview_update, %{title: "Live post"}}, 2_000
  end

  # Writes sanitize a rich-text block's `legacy_html`, but a row stored before
  # that (or by any path that skipped it) still holds whatever was written. The
  # inline editor region renders it through the same sanitizer delivery uses.
  test "a rich-text region renders stored HTML sanitized", %{conn: conn} do
    admin = user(:admin)

    post =
      CMS.create_post!(
        %{
          title: "Rich post",
          slug: "pl-#{System.unique_integer([:positive])}",
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "rich_text", "content" => "<p>Placeholder</p>", "order" => 1}
            ])
        },
        actor: admin
      )

    block_id = heading_block_id(post)
    table = AshPostgres.DataLayer.Info.table(KilnCMS.CMS.Post)

    KilnCMS.Repo.query!(
      "UPDATE #{table} SET blocks[1] = " <>
        "jsonb_set(blocks[1], '{value,legacy_html}', to_jsonb($1::text)) WHERE id = $2",
      [
        ~s|<p>Kept text</p><img src="x" onerror="alert(1)"><script>bad()</script>|,
        Ecto.UUID.dump!(post.id)
      ]
    )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    html =
      render_hook(lv, "edit_field", %{
        "type" => "post",
        "id" => post.id,
        "block" => block_id,
        "field" => "body"
      })

    region = html |> LazyHTML.from_fragment() |> LazyHTML.query(~s([data-kiln-block-mode="html"]))
    region_html = LazyHTML.to_html(region)

    assert region_html =~ "Kept text"
    refute region_html =~ "<script"
    refute region_html =~ "<img"
  end

  # #2767: the broadcast is what the pop-out and guest previews re-render
  # from, so a fragment it leaves unexpanded blanks there after every save.
  test "the save broadcast inlines the post's fragments", %{conn: conn} do
    admin = user(:admin)

    shared =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Shared",
        slug: "pl-shared-#{System.unique_integer([:positive])}",
        state: :published,
        blocks: [%{"_type" => "heading", "text" => "Shared call to action"}]
      })

    post =
      CMS.create_post!(
        %{
          title: "Live post",
          slug: "pl-#{System.unique_integer([:positive])}",
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "heading", "content" => "Original heading", "order" => 1}
            ]) ++
              [%{"_type" => "fragment", "ref" => %{"type" => "page", "id" => shared.id}}]
        },
        actor: admin
      )

    block_id = heading_block_id(post)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    render_hook(lv, "edit_field", %{
      "type" => "post",
      "id" => post.id,
      "block" => block_id,
      "field" => "text"
    })

    Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic(:post, post.id))
    render_hook(lv, "update_block", %{"id" => block_id, "value" => "Edited via console"})
    render_hook(lv, "save", %{})

    assert_receive {:preview_update, %{blocks: blocks}}, 2_000

    assert [
             %{type: "heading", content: "Edited via console"},
             %{type: "heading", content: "Shared call to action"}
           ] = blocks
  end

  test "clicking the document title opens a scalar editor and Save persists it", %{conn: conn} do
    admin = user(:admin)
    post = post_with_heading(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    # A title click has no `block` in the payload.
    html = render_hook(lv, "edit_field", %{"type" => "post", "id" => post.id, "field" => "title"})
    assert html =~ ~s(name="value")
    assert html =~ "Live post"

    render_hook(lv, "update_scalar", %{"field" => "title", "value" => "Retitled via console"})
    render_hook(lv, "save", %{})

    assert CMS.get_post!(post.id, actor: admin).title == "Retitled via console"
  end

  # #2759: Save remounts the region (new id, `phx-update="ignore"`), and the
  # InlineText hook pushes whatever text that remount drew. Drawn from the
  # pre-save pane, it pushed the old text back on the next keystroke.
  describe "editing on after a Save" do
    test "the remounted region holds the saved text, so the next keystroke extends it",
         %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)
      block_id = heading_block_id(post)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      render_hook(lv, "edit_field", %{
        "type" => "post",
        "id" => post.id,
        "block" => block_id,
        "field" => "text"
      })

      render_hook(lv, "update_block", %{"id" => block_id, "value" => "Saved heading"})
      render_hook(lv, "save", %{})

      # The pane stays open on the remounted region, which is what the hook
      # reads its next push from.
      region_text = region_text(lv, block_id)
      assert region_text == "Saved heading"

      render_hook(lv, "update_block", %{"id" => block_id, "value" => region_text <> "!"})
      render_hook(lv, "save", %{})

      updated = CMS.get_post!(post.id, actor: admin)
      assert updated.blocks |> hd() |> Map.get(:value) |> Map.get(:text) == "Saved heading!"
    end

    test "the title input shows the saved title after a Save", %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      render_hook(lv, "edit_field", %{"type" => "post", "id" => post.id, "field" => "title"})
      render_hook(lv, "update_scalar", %{"field" => "title", "value" => "Saved title"})
      render_hook(lv, "save", %{})

      assert lv |> element(~s(#scalar-edit-form input[name="value"])) |> render() =~
               ~s(value="Saved title")

      render_hook(lv, "update_scalar", %{"field" => "title", "value" => "Saved title!"})
      render_hook(lv, "save", %{})

      assert CMS.get_post!(post.id, actor: admin).title == "Saved title!"
    end
  end

  # #3376: an unsaved edit lives in the working set, not the record. Reopening
  # its block drew the region from the record, and the hook's next push (the
  # record's text plus the keystroke) overwrote the edit.
  describe "reopening a block with an unsaved edit" do
    defp post_with_blocks(admin) do
      CMS.create_post!(
        %{
          title: "Live post",
          slug: "pl-#{System.unique_integer([:positive])}",
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "heading", "content" => "First heading", "order" => 1},
              %{"type" => "heading", "content" => "Second heading", "order" => 2},
              %{"type" => "rich_text", "content" => "<p>Original prose</p>", "order" => 3}
            ])
        },
        actor: admin
      )
    end

    defp block_ids(post), do: Enum.map(post.blocks, & &1.value.id)

    defp open_block(lv, post, block_id, field) do
      render_hook(lv, "edit_field", %{
        "type" => "post",
        "id" => post.id,
        "block" => block_id,
        "field" => field
      })
    end

    test "the region shows the pending text, so the next keystroke extends it",
         %{conn: conn} do
      admin = user(:admin)
      post = post_with_blocks(admin)
      [first, second, _prose] = block_ids(post)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      open_block(lv, post, first, "text")
      render_hook(lv, "update_block", %{"id" => first, "value" => "Unsaved heading"})

      open_block(lv, post, second, "text")
      assert region_text(lv, second) == "Second heading"

      open_block(lv, post, first, "text")
      region_text = region_text(lv, first)
      assert region_text == "Unsaved heading"

      render_hook(lv, "update_block", %{"id" => first, "value" => region_text <> "!"})
      render_hook(lv, "save", %{})

      [heading | _] = CMS.get_post!(post.id, actor: admin).blocks
      assert heading.value.text == "Unsaved heading!"
    end

    test "a rich-text region shows the pending edit as HTML", %{conn: conn} do
      admin = user(:admin)
      post = post_with_blocks(admin)
      [first, _second, prose] = block_ids(post)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      open_block(lv, post, prose, "body")

      render_hook(lv, "update_block", %{
        "id" => prose,
        "value" => %{
          "type" => "doc",
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "Edited prose"}]}
          ]
        }
      })

      open_block(lv, post, first, "text")
      open_block(lv, post, prose, "body")

      region = lv |> element(~s([data-kiln-block-id="#{prose}"])) |> render()
      assert region =~ "Edited prose"
      refute region =~ "Original prose"
    end

    test "a block without a pending edit still opens on the record's text", %{conn: conn} do
      admin = user(:admin)
      post = post_with_blocks(admin)
      [first, second, _prose] = block_ids(post)

      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      open_block(lv, post, first, "text")
      render_hook(lv, "update_block", %{"id" => first, "value" => "Unsaved heading"})
      open_block(lv, post, second, "text")

      assert region_text(lv, second) == "Second heading"
    end
  end

  defp region_text(lv, block_id) do
    lv
    |> element(~s([data-kiln-block-id="#{block_id}"]))
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  # #2332: a post someone moved to the trash while the console had it open.
  # Since #2529 the console hears the trash itself; the write tests trash
  # straight to the row, so they pin the fallback for a trash it never heard of.
  describe "the record is moved to the trash while open" do
    @gone "This content was moved to the trash or deleted"

    # Raw, so the trash's read filter does not hide the row.
    defp row(post) do
      %{rows: [row]} =
        KilnCMS.Repo.query!(
          "SELECT title, lock_version, updated_at, archived_at FROM posts WHERE id = $1",
          [Ecto.UUID.dump!(post.id)]
        )

      row
    end

    # Straight to the row: no `{:content_lifecycle, :trashed, _}` (#2529).
    defp trash_unannounced!(post) do
      post.id
      |> CMS.get_post!(authorize?: false, tenant: post.org_id)
      |> Ash.Seed.update!(%{archived_at: DateTime.utc_now()})
    end

    defp in_trash(post) do
      [trashed] = CMS.list_trashed_posts!(authorize?: false, query: [filter: [id: post.id]])
      trashed
    end

    defp open_title(conn, admin, post) do
      {:ok, lv, _html} =
        conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

      render_hook(lv, "edit_field", %{"type" => "post", "id" => post.id, "field" => "title"})
      render_hook(lv, "update_scalar", %{"field" => "title", "value" => "After the trash"})
      lv
    end

    defp assert_gone_pane(lv) do
      assert has_element?(lv, ~s(#presentation-gone[role="alert"]), @gone)
      assert has_element?(lv, ~s(#presentation-gone a[href="/editor"]), "Back to content")
      refute has_element?(lv, ~s(button[phx-click="reload"]))
      assert has_element?(lv, ~s(button[phx-click="save"][disabled]))
    end

    # Before the fix the Save wrote the title into the trashed row.
    test "a Save is refused and the pane says the content is gone", %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)
      lv = open_title(conn, admin, post)

      trash_unannounced!(post)
      before = row(post)

      render_hook(lv, "save", %{})

      assert_gone_pane(lv)
      assert row(post) == before
    end

    # Before the fix Reload raised on the trashed record and killed the console.
    test "Reload after the trash keeps the console", %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)
      lv = open_title(conn, admin, post)

      {:ok, _} = CMS.update_post(post, %{title: "Changed elsewhere"}, actor: admin)
      render_hook(lv, "save", %{})
      assert has_element?(lv, ~s(button[phx-click="reload"]))

      trash_unannounced!(post)

      lv |> element(~s(button[phx-click="reload"])) |> render_click()

      assert Process.alive?(lv.pid)
      assert_gone_pane(lv)
    end

    test "a trash from anywhere shows the gone pane with no further event", %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)
      lv = open_title(conn, admin, post)

      CMS.destroy_post!(post, actor: admin)
      render(lv)

      assert_gone_pane(lv)
    end

    test "a restore turns the gone pane into a reload offer", %{conn: conn} do
      admin = user(:admin)
      post = post_with_heading(admin)
      lv = open_title(conn, admin, post)

      CMS.destroy_post!(post, actor: admin)
      render(lv)
      assert_gone_pane(lv)

      CMS.restore_post!(in_trash(post), actor: admin)
      render(lv)

      assert has_element?(
               lv,
               "#presentation-restored",
               "This content was restored from the trash"
             )

      refute has_element?(lv, "#presentation-gone")
      # Nor does the gone state's error flash linger beside the restored one.
      refute render(lv) =~ @gone
      assert has_element?(lv, ~s(button[phx-click="reload"]))
      # Save stays off until the reload: the pane's edit would overwrite what
      # came back.
      assert has_element?(lv, ~s(button[phx-click="save"][disabled]))
      # And says why (#3583).
      assert has_element?(
               lv,
               ~s(button[phx-click="save"][title="Reload to keep editing; saving is paused after a restore."])
             )

      lv |> element(~s(button[phx-click="reload"])) |> render_click()

      refute has_element?(lv, "#presentation-restored")
      refute has_element?(lv, ~s(button[phx-click="save"][title]))
      refute has_element?(lv, ~s(button[phx-click="reload"]))
      assert [title, _, _, nil] = row(post)
      assert title == post.title
    end
  end

  test "an unknown scalar field still offers the full editor", %{conn: conn} do
    admin = user(:admin)
    post = post_with_heading(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    html =
      render_hook(lv, "edit_field", %{"type" => "post", "id" => post.id, "field" => "seo_image"})

    assert html =~ "inline-editable"
    assert html =~ "Open the full editor"
  end

  test "excerpt is editable on a type that has one (Post)", %{conn: conn} do
    admin = user(:admin)

    post =
      CMS.create_post!(
        %{title: "T", slug: "pl-#{System.unique_integer([:positive])}", excerpt: "Old excerpt"},
        actor: admin
      )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/post/#{post.slug}")

    html =
      render_hook(lv, "edit_field", %{"type" => "post", "id" => post.id, "field" => "excerpt"})

    assert html =~ ~s(name="value")
    assert html =~ "Old excerpt"

    render_hook(lv, "update_scalar", %{"field" => "excerpt", "value" => "New excerpt"})
    render_hook(lv, "save", %{})

    assert CMS.get_post!(post.id, actor: admin).excerpt == "New excerpt"
  end

  # #1159. The editor-tier live_session is coarser than it looks:
  # `Checks.ReadableContentType` lets an editor restricted to other types read
  # this one, so they could open the Presentation console on a page they may not
  # author and find every inline field editable — learning only on Save.
  test "a reader who may not write gets the read-only preview, not an editor", %{conn: conn} do
    admin = user(:admin)

    page =
      CMS.create_page!(%{title: "Off limits", slug: "pl-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    reader = user(:editor)

    {:ok, reader} =
      KilnCMS.Accounts.manage_user_access(reader, %{editable_types: ["post"]}, actor: admin)

    # The premise: they really can read it, so the redirect below is about
    # WRITE access and not about a record they could never fetch.
    assert CMS.get_page!(page.id, actor: reader).id == page.id

    assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
             conn |> log_in(reader) |> live(~p"/editor/presentation/page/#{page.slug}")

    assert to == "/editor/preview/page/#{page.id}"
    assert flash["info"] =~ "view this content but not edit it"
  end

  test "excerpt on a type WITHOUT one (Page) offers the full editor, not a broken panel", %{
    conn: conn
  } do
    admin = user(:admin)

    page =
      CMS.create_page!(%{title: "P", slug: "pl-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/presentation/page/#{page.slug}")

    html =
      render_hook(lv, "edit_field", %{"type" => "page", "id" => page.id, "field" => "excerpt"})

    assert html =~ "inline-editable"
    refute html =~ ~s(name="value")
  end

  test "a document in another org is not reachable on the default host (#336)", %{conn: conn} do
    org =
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Org PL",
        slug: "pl-org-#{System.unique_integer([:positive])}",
        status: :active
      })

    admin = user(:admin)

    post =
      CMS.create_post!(
        %{title: "Other-site post", slug: "pl-t-#{System.unique_integer([:positive])}"},
        actor: admin,
        tenant: org
      )

    conn = log_in(conn, admin)

    assert {:error, {:live_redirect, %{to: "/editor"}}} =
             live(conn, ~p"/editor/presentation/post/#{post.slug}")
  end

  test "locale query opens that variant; a French payload cannot write English (#1104)", %{
    conn: conn
  } do
    admin = user(:admin)
    shared = "pl-loc-#{System.unique_integer([:positive])}"

    en =
      CMS.create_page!(
        %{
          title: "English page",
          slug: shared,
          locale: "en",
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "heading", "content" => "EN heading", "order" => 1}
            ])
        },
        actor: admin
      )

    fr = KilnCMS.CMS.Translations.create_translation!(:page, en, "fr", actor: admin)
    fr = CMS.update_page!(fr, %{title: "French page"}, actor: admin)
    block_id = en.blocks |> hd() |> Map.get(:value) |> Map.get(:id)

    # Shared block ids across the pair (#502) — the bug #1104 closed.
    assert block_id == fr.blocks |> hd() |> Map.get(:value) |> Map.get(:id)

    {:ok, lv_fr, html_fr} =
      conn
      |> log_in(admin)
      |> live(~p"/editor/presentation/page/#{shared}?locale=fr")

    assert html_fr =~ "French page"
    refute html_fr =~ "English page"

    # Editing the French console writes French, not English.
    render_hook(lv_fr, "edit_field", %{
      "type" => "page",
      "id" => fr.id,
      "slug" => shared,
      "locale" => "fr",
      "block" => block_id,
      "field" => "text"
    })

    render_hook(lv_fr, "update_block", %{"id" => block_id, "value" => "FR heading edited"})
    render_hook(lv_fr, "save", %{})

    assert CMS.get_page!(fr.id, actor: admin).blocks
           |> hd()
           |> Map.get(:value)
           |> Map.get(:text) == "FR heading edited"

    assert CMS.get_page!(en.id, actor: admin).blocks
           |> hd()
           |> Map.get(:value)
           |> Map.get(:text) == "EN heading"

    {:ok, lv_en, html_en} =
      conn |> log_in(admin) |> live(~p"/editor/presentation/page/#{shared}?locale=en")

    assert html_en =~ "English page"

    # A payload naming the French record while English is loaded is refused —
    # shared block ids must not open the English pane for a French click.
    html =
      render_hook(lv_en, "edit_field", %{
        "type" => "page",
        "id" => fr.id,
        "slug" => shared,
        "locale" => "fr",
        "block" => block_id,
        "field" => "text"
      })

    refute html =~ ~s(data-kiln-block-id="#{block_id}")
    assert html =~ "Open the full editor"
  end

  # #3886: the in-context editor's rule (`KilnCMSWeb.VariantLookup`), here too.
  describe "without a locale (#3886)" do
    setup do
      %{admin: user(:admin), slug: "pl-var-#{System.unique_integer([:positive])}"}
    end

    defp variant(ctx, locale) do
      CMS.create_page!(
        %{
          title: "Page in #{locale}",
          slug: ctx.slug,
          locale: locale,
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "heading", "content" => "Heading in #{locale}", "order" => 1}
            ])
        },
        actor: ctx.admin
      )
    end

    defp open(ctx, user, query \\ ""),
      do: ctx.conn |> log_in(user) |> live("/editor/presentation/page/#{ctx.slug}#{query}")

    # An editor of posts only: other types read as a signed-in consumer reads
    # them, published and no more.
    defp posts_only_editor(admin) do
      {:ok, editor} =
        KilnCMS.Accounts.manage_user_access(
          user(:editor),
          %{editable_types: ["post"], readable_types: ["post"]},
          actor: admin
        )

      editor
    end

    test "a slug with only a non-default variant opens it, and Save lands on it", ctx do
      fr = variant(ctx, "fr")
      block_id = heading_block_id(fr)

      {:ok, lv, html} = open(ctx, ctx.admin)
      assert html =~ "Page in fr"

      render_hook(lv, "edit_field", %{
        "type" => "page",
        "id" => fr.id,
        "block" => block_id,
        "field" => "text"
      })

      render_hook(lv, "update_block", %{"id" => block_id, "value" => "Titre"})
      render_hook(lv, "save", %{})

      saved = CMS.get_page!(fr.id, actor: ctx.admin)
      assert saved.locale == "fr"
      assert hd(saved.blocks).value.text == "Titre"
    end

    test "a slug with only a default variant still opens it", ctx do
      variant(ctx, "en")

      assert {:ok, _lv, html} = open(ctx, ctx.admin)
      assert html =~ "Page in en"
    end

    test "several variants are refused, naming them and what to add", ctx do
      variant(ctx, "en")
      variant(ctx, "fr")

      assert {:error, {:live_redirect, %{to: "/editor", flash: flash}}} = open(ctx, ctx.admin)
      assert flash["error"] =~ "more than one language (en, fr)"
      assert flash["error"] =~ "?locale=fr"

      # A bracketed locale names none.
      assert {:error, {:live_redirect, %{to: "/editor", flash: ^flash}}} =
               open(ctx, ctx.admin, "?locale[]=fr")
    end

    test "a locale the slug has no variant in finds nothing", ctx do
      variant(ctx, "en")

      assert {:error, {:live_redirect, %{to: "/editor", flash: flash}}} =
               open(ctx, ctx.admin, "?locale=zz")

      assert flash["error"] =~ "No such content"
    end

    test "a sole variant the actor may read but not write gets the read-only preview", ctx do
      fr = variant(ctx, "fr")

      {:ok, reader} =
        KilnCMS.Accounts.manage_user_access(user(:editor), %{editable_types: ["post"]},
          actor: ctx.admin
        )

      assert {:error, {:live_redirect, %{to: to}}} = open(ctx, reader)
      assert to == "/editor/preview/page/#{fr.id}"
    end

    test "only the variants the actor can read are counted", ctx do
      fr = ctx |> variant("fr") |> CMS.publish_page!(%{}, actor: ctx.admin)
      variant(ctx, "en")

      # Opens `fr`, which for this actor is the read-only preview: ambiguous
      # would have told them an unpublished `en` exists.
      assert {:error, {:live_redirect, %{to: to}}} = open(ctx, posts_only_editor(ctx.admin))
      assert to == "/editor/preview/page/#{fr.id}"
    end

    test "another site's variants are not counted", ctx do
      variant(ctx, "fr")

      CMS.create_page!(%{title: "Theirs", slug: ctx.slug, locale: "en"},
        actor: ctx.admin,
        tenant: KilnCMS.OrgFixtures.org("plvariant")
      )

      assert {:ok, _lv, html} = open(ctx, ctx.admin)
      assert html =~ "Page in fr"
    end

    @tag :console_host_declared
    test "a site's own dynamic type opens on that site's host", ctx do
      org = KilnCMS.OrgFixtures.org("pldynamic")
      name = "recipe_#{System.unique_integer([:positive])}"

      definition =
        CMS.create_type_definition!(%{name: name, label: "Recipe"},
          actor: ctx.admin,
          tenant: org
        )

      CMS.create_entry!(
        %{title: "Second site's recipe", slug: ctx.slug, type_definition_id: definition.id},
        actor: ctx.admin,
        tenant: org
      )

      conn = log_in(ctx.conn, ctx.admin)
      path = "/editor/presentation/#{name}/#{ctx.slug}"

      assert {:ok, _lv, html} =
               live(%{conn | host: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"}, path)

      assert html =~ "Second site&#39;s recipe"

      # The default site has no such type.
      assert {:error, {:live_redirect, %{to: "/editor"}}} = live(conn, path)
    end
  end
end
