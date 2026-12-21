defmodule KilnCMSWeb.InContextEditLiveTest do
  @moduledoc """
  In-context (front-end) editing on Kiln's own rendered site (#354): an editor
  flips a page into edit mode on its rendered URL, edits text regions in place,
  and the change is written through the same Ash actions the block editor uses.

  The in-app preview browser's LiveView socket doesn't reliably connect, so the
  JS `phx-hook`s that drive the contenteditable regions can't be exercised there
  — coverage runs through LiveViewTest, which mounts the real LiveView and lets
  `render_hook/3` stand in for what the hooks push.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "incontext-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "incontext-#{System.unique_integer([:positive])}"

  # A draft page carrying one of each inline-editable block plus a read-only
  # image, each with a stable id the test targets.
  defp page_with_blocks(actor) do
    ids = %{
      heading: Ash.UUID.generate(),
      rich: Ash.UUID.generate(),
      quote: Ash.UUID.generate(),
      image: Ash.UUID.generate()
    }

    page =
      CMS.create_page!(
        %{
          title: "In-context page",
          slug: slug(),
          blocks: [
            %{"_type" => "heading", "text" => "Original heading", "id" => ids.heading},
            %{
              "_type" => "rich_text",
              "legacy_html" => "<p>Original prose.</p>",
              "id" => ids.rich
            },
            %{"_type" => "quote", "text" => "Original quote", "id" => ids.quote},
            %{"_type" => "image", "url" => "/uploads/pic.png", "id" => ids.image}
          ]
        },
        actor: actor
      )

    {page, ids}
  end

  # The stored value of a block (by id) on the reloaded record.
  defp block_value(page_id, id, field) do
    CMS.get_page!(page_id, authorize?: false).blocks
    |> Enum.map(& &1.value)
    |> Enum.find(&(&1.id == id))
    |> Map.get(field)
  end

  # The stored block ids in order.
  defp block_order(page_id) do
    CMS.get_page!(page_id, authorize?: false).blocks |> Enum.map(& &1.value.id)
  end

  # #1159. `/editor/site/...` is in the editor-tier live_session, and that gate
  # is coarser than it looks: `Checks.ReadableContentType` lets an editor
  # restricted to other types read this one, so they could open the console and
  # find every region `contenteditable`, drag-reorder working and Save present —
  # learning only on Save that none of it could land.
  describe "a reader who may not write" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      {page, _ids} = page_with_blocks(admin)

      reader = authed_user(:editor)

      {:ok, reader} =
        KilnCMS.Accounts.manage_user_access(reader, %{editable_types: ["post"]}, actor: admin)

      # The premise: they really can read it. Without this the tests below would
      # pass for the wrong reason — a reader who cannot even fetch the record.
      assert KilnCMS.CMS.get_page!(page.id, actor: reader).id == page.id

      %{conn: log_in(conn, reader), page: page, reader: reader}
    end

    test "gets the read-only preview instead of an editor", %{conn: conn, page: page} do
      assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
               live(conn, ~p"/editor/site/page/#{page.slug}")

      assert to == "/editor/preview/page/#{page.id}"
      assert flash["info"] =~ "view this content but not edit it"
    end
  end

  # The second gate had zero coverage: deleting it left every test green,
  # because the mount refusal makes it unreachable through a browser. Now that
  # the decision is an assign, the state it defends can be built directly —
  # which is the state an ordinary refactor of the mount refusal would produce.
  describe "the write funnel when the mount decision says no" do
    test "a save is refused and says so, rather than sticking on Saving…", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Rewritten"})

      # Exactly what a mount refusal that rendered a panel instead of navigating
      # away would leave behind.
      :sys.replace_state(lv.pid, fn state ->
        put_in(state.socket.assigns.may_write?, false)
      end)

      html = render_click(lv, "save", %{})

      assert html =~ "Couldn&#39;t save."

      # And the write did not land.
      assert KilnCMS.CMS.get_page!(page.id, actor: editor).blocks
             |> Enum.find_value(fn
               %Ash.Union{type: :heading, value: v} -> v.text
               _ -> nil
             end) != "Rewritten"
    end
  end

  describe "mount and render" do
    test "renders each block with stable ids and inline-editable regions", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, _lv, html} =
        conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      # The edit-mode chrome and each editable region are present.
      assert html =~ "Editing in place"
      assert html =~ ~s(data-kiln-block-id="#{ids.heading}")
      assert html =~ ~s(data-kiln-block-id="#{ids.rich}")
      assert html =~ ~s(data-kiln-block-id="#{ids.quote}")

      # The heading and quote are plain contenteditable text; rich text mounts
      # the TipTap hook; the image stays read-only (no contenteditable, no id).
      assert html =~ ~r/<h2[^>]*contenteditable="true"[^>]*data-kiln-block-id="#{ids.heading}"/
      assert html =~ ~s(phx-hook="InlineText")
      assert html =~ ~s(phx-hook="InlineRichText")
      assert html =~ "/uploads/pic.png"
      refute html =~ ~s(data-kiln-block-id="#{ids.image}")
    end

    test "the page being edited wears the public-* theme hooks (#1682)", %{conn: conn} do
      editor = authed_user(:editor)
      {page, _ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      assert has_element?(lv, ".public-shell #in-context-article.public-article h1.public-title")
      # Deliberately not `public-body`: a preset may make that
      # `display: contents`, and the Sortable list needs a box of its own.
      refute has_element?(lv, "#in-context-blocks.public-body")
    end

    test "a columns block renders its nested children in place (#335)", %{conn: conn} do
      editor = authed_user(:editor)

      page =
        CMS.create_page!(
          %{
            title: "Columns page",
            slug: slug(),
            blocks: [
              %{
                "_type" => "columns",
                "layout" => "1-1",
                "columns" => [
                  %{"blocks" => [%{"_type" => "heading", "text" => "Nested left"}]},
                  %{"blocks" => [%{"_type" => "quote", "text" => "Nested right"}]}
                ]
              }
            ]
          },
          actor: editor
        )

      {:ok, _lv, html} =
        conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ "kiln-columns"
      assert html =~ "Nested left"
      assert html =~ "Nested right"
    end

    # #2767: a video block read-only showed an empty `<p>`, and a fragment
    # showed nothing of the content it embeds.
    test "a video block and a fragment render read-only, the fragment inlined",
         %{conn: conn} do
      editor = authed_user(:editor)
      [clip, video_id, fragment_id] = for _ <- 1..3, do: Ash.UUID.generate()

      shared =
        Ash.Seed.seed!(KilnCMS.CMS.Page, %{
          title: "Shared",
          slug: slug(),
          state: :published,
          blocks: [
            %{"_type" => "heading", "text" => "Shared call to action"},
            %{"_type" => "quote", "text" => "Shared quote"}
          ]
        })

      page =
        CMS.create_page!(
          %{
            title: "Media page",
            slug: slug(),
            blocks: [
              %{"_type" => "video", "media_id" => clip, "id" => video_id},
              %{
                "_type" => "fragment",
                "ref" => %{"type" => "page", "id" => shared.id},
                "id" => fragment_id
              }
            ]
          },
          actor: editor
        )

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ ~s(<figure class="kiln-video">)
      assert html =~ ~s(src="/media/#{clip}/stream")

      # The fragment's whole body sits in its one card, and none of it is
      # editable here.
      fragment = element(lv, "#block-wrap-#{fragment_id}") |> render()
      assert fragment =~ "Shared call to action"
      assert fragment =~ "Shared quote"
      refute fragment =~ "contenteditable"
      assert [_one] = Regex.scan(~r/title="Edit this block in the full editor"/, fragment)
    end

    # #2769: the editable region was a hard-coded h2. No whitespace may sit
    # inside it: the hook reads its text back, and an empty region has to be
    # `:empty` for the placeholder to show.
    test "an editable heading is its own level, holding only its text", %{conn: conn} do
      editor = authed_user(:editor)
      deep = Ash.UUID.generate()

      page =
        CMS.create_page!(
          %{
            title: "Outlined page",
            slug: slug(),
            blocks: [%{"_type" => "heading", "text" => "Subsection", "level" => 3, "id" => deep}]
          },
          actor: editor
        )

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ ~r/<h3[^>]*contenteditable="true"[^>]*data-kiln-block-id="#{deep}"/
      assert html =~ ~r/data-kiln-block-id="#{deep}"[^>]*>Subsection<\/h3>/
      refute html =~ "phx-no-format"

      # A new heading starts empty, at the default level.
      render_click(lv, "open_add", %{"at" => "end"})
      render_click(lv, "add_block", %{"type" => "heading", "at" => "end"})

      [_, new_id] = Regex.run(~r/<h2[^>]*data-kiln-block-id="([^"]+)"/, render(lv))
      assert render(lv) =~ ~r/data-kiln-block-id="#{new_id}"[^>]*><\/h2>/
    end

    test "unknown slug and unknown type redirect back to the editor", %{conn: conn} do
      editor = authed_user(:editor)

      assert {:error, {:live_redirect, %{to: "/editor"}}} =
               conn
               |> log_in(editor)
               |> live(~p"/editor/site/page/nope-#{System.unique_integer()}")

      page = elem(page_with_blocks(editor), 0)

      assert {:error, {:live_redirect, %{to: "/editor"}}} =
               conn |> log_in(editor) |> live(~p"/editor/site/bogustype/#{page.slug}")
    end

    test "a non-editor cannot reach the surface", %{conn: conn} do
      viewer = authed_user(:viewer)
      page = elem(page_with_blocks(authed_user(:editor)), 0)

      # The editor live_session gate bounces a non-editor to the site root.
      assert {:error, {:redirect, %{to: "/access-denied?needs=editor"}}} =
               conn |> log_in(viewer) |> live(~p"/editor/site/page/#{page.slug}")
    end
  end

  describe "inline edits" do
    test "editing a heading autosaves the draft through Ash", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Edited heading"})
      assert render(lv) =~ "Saving…"

      # Drive the debounced autosave deterministically (the JS debounce timer is
      # what schedules it in the browser).
      send(lv.pid, :autosave)
      assert render(lv) =~ "All changes saved"

      assert block_value(page.id, ids.heading, :text) == "Edited heading"
      # Other blocks and their ids are untouched.
      assert block_value(page.id, ids.quote, :text) == "Original quote"
    end

    test "editing rich text stores Portable Text from the pushed TipTap doc", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      import KilnCMS.TipTapFixtures

      tiptap = doc(para("Rewritten prose."))

      render_hook(lv, "update_block", %{"id" => ids.rich, "value" => tiptap})
      send(lv.pid, :autosave)
      render(lv)

      assert [%{"_type" => "block", "children" => [%{"text" => "Rewritten prose."}]}] =
               block_value(page.id, ids.rich, :body)

      assert block_value(page.id, ids.rich, :legacy_html) in [nil, ""]
    end

    test "a stale client pushing rich text as HTML still lands (legacy shim)", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.rich, "value" => "<p>Rewritten prose.</p>"})
      send(lv.pid, :autosave)
      render(lv)

      # As Portable Text, not in the deprecated `legacy_html` (#1537).
      assert KilnCMS.Blocks.PortableText.to_plain_text(block_value(page.id, ids.rich, :body)) =~
               "Rewritten prose."

      assert block_value(page.id, ids.rich, :legacy_html) in [nil, ""]
    end

    test "HTML the shim cannot carry into Portable Text faithfully still lands, as legacy_html",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      html = "<pre><code>keep <strong>this</strong></code></pre>"
      render_hook(lv, "update_block", %{"id" => ids.rich, "value" => html})
      send(lv.pid, :autosave)
      render(lv)

      assert block_value(page.id, ids.rich, :legacy_html) =~ "<strong>this</strong>"
    end

    test "an edit id that isn't an inline block is ignored", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      # The image block is read-only; targeting it is a no-op, not a crash.
      render_hook(lv, "update_block", %{"id" => ids.image, "value" => "nope"})
      refute render(lv) =~ "Saving…"

      # An entirely unknown id is likewise ignored.
      render_hook(lv, "update_block", %{"id" => Ash.UUID.generate(), "value" => "x"})
      assert Process.alive?(lv.pid)
    end

    test "the explicit Save button persists edits", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.quote, "value" => "Saved quote"})
      html = lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert html =~ "Saved."
      assert block_value(page.id, ids.quote, :text) == "Saved quote"
    end
  end

  describe "reordering" do
    test "the surface renders a sortable list with drag handles", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, _lv, html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ ~s(id="in-context-blocks")
      assert html =~ ~s(phx-hook="Sortable")
      assert html =~ ~s(data-sort-id="#{ids.heading}")
      assert html =~ "data-drag-handle"
    end

    test "a drag reorder autosaves the new block order", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      # Sortable pushes the new order of block ids after a drop.
      new_order = [ids.quote, ids.heading, ids.image, ids.rich]
      render_hook(lv, "reorder", %{"order" => Enum.map(new_order, &to_string/1)})
      send(lv.pid, :autosave)
      render(lv)

      assert block_order(page.id) == new_order
    end

    test "keyboard move down swaps a block with its neighbour", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      html = render_hook(lv, "move_block", %{"id" => ids.heading, "dir" => "down"})
      # The move is announced to screen readers.
      assert html =~ "Moved block to position 2 of 4"

      send(lv.pid, :autosave)
      render(lv)

      assert block_order(page.id) == [ids.rich, ids.heading, ids.quote, ids.image]
    end

    test "an order that isn't a permutation of the blocks is refused (no data loss)",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      original = block_order(page.id)

      # A short/garbled order (e.g. a null-id block's "" sort key) must not drop
      # blocks — it's ignored, leaving the order and every block intact.
      render_hook(lv, "reorder", %{"order" => [to_string(ids.heading), ""]})
      refute render(lv) =~ "Saving…"

      send(lv.pid, :autosave)
      render(lv)
      assert block_order(page.id) == original
    end
  end

  # #1801: a tester editing in place looked for a way to add a block and found
  # none. The inline-editable types can now be added where the author is looking,
  # through the same working set and save as every other in-place edit.
  describe "adding a block (#1801)" do
    defp stored_block(page_id, id) do
      CMS.get_page!(page_id, authorize?: false).blocks
      |> Enum.find(&(&1.value.id == id))
    end

    # The id of the block the add inserted: the one in the working set the page
    # did not start with.
    defp added_id(lv, before_ids) do
      :sys.get_state(lv.pid).socket.assigns.blocks
      |> Enum.map(&to_string(&1.id))
      |> Enum.reject(&(&1 in before_ids))
      |> then(fn [id] -> id end)
    end

    defp open_page(conn, editor, page) do
      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")
      {lv, html}
    end

    test "the page offers an Add a block control, and its menu lists the in-place types",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)
      {lv, html} = open_page(conn, editor, page)

      assert html =~ ~s(id="add-block-end")
      assert html =~ ~s(id="add-block-#{ids.quote}")

      menu = lv |> element("#add-block-end") |> render_click()
      assert menu =~ ~s(id="add-menu-end")
      assert menu =~ "Paragraph"
      assert menu =~ "Heading"
      assert menu =~ "Quote"
      # The other block types are one click away, in the full editor.
      assert menu =~ ~s(href="/editor/content/page/#{page.id}")

      closed = render_click(lv, "close_add", %{})
      refute closed =~ ~s(id="add-menu-end")
    end

    test "a heading added after a block is written, in place, once it has text",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)
      before_ids = Enum.map(block_order(page.id), &to_string/1)

      lv |> element("#add-block-#{ids.heading}") |> render_click()

      html =
        lv
        |> element("#add-menu-#{ids.heading} button", "Heading")
        |> render_click()

      assert html =~ "Added a heading"
      new_id = added_id(lv, before_ids)
      # Placed straight after the block it was added from.
      assert html =~ ~r/block-wrap-#{ids.heading}.*block-wrap-#{new_id}.*block-wrap-#{ids.rich}/s

      # Adding alone writes nothing: an empty heading is held back.
      refute html =~ "Saving…"
      assert stored_block(page.id, new_id) == nil

      render_hook(lv, "update_block", %{"id" => new_id, "value" => "A new section"})
      send(lv.pid, :autosave)
      assert render(lv) =~ "All changes saved"

      assert block_value(page.id, new_id, :text) == "A new section"

      assert block_order(page.id) ==
               [ids.heading, new_id, ids.rich, ids.quote, ids.image]
    end

    test "Save persists an added paragraph and quote on the page", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)
      before_ids = Enum.map(block_order(page.id), &to_string/1)

      render_click(lv, "add_block", %{"type" => "rich_text", "at" => "end"})
      para_id = added_id(lv, before_ids)
      render_click(lv, "add_block", %{"type" => "quote", "at" => "end"})
      quote_id = added_id(lv, [para_id | before_ids])

      import KilnCMS.TipTapFixtures
      render_hook(lv, "update_block", %{"id" => para_id, "value" => doc(para("Fresh prose."))})
      render_hook(lv, "update_block", %{"id" => quote_id, "value" => "Fresh quote"})

      html = lv |> element("#in-context-edit-bar button", "Save") |> render_click()
      assert html =~ "Saved."

      assert KilnCMS.Blocks.PortableText.to_plain_text(block_value(page.id, para_id, :body)) =~
               "Fresh prose."

      assert block_value(page.id, quote_id, :text) == "Fresh quote"

      assert block_order(page.id) ==
               [ids.heading, ids.rich, ids.quote, ids.image, para_id, quote_id]
    end

    test "an empty added block survives a save of another edit, and is not written",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)
      before_ids = Enum.map(block_order(page.id), &to_string/1)

      render_click(lv, "add_block", %{"type" => "heading", "at" => to_string(ids.rich)})
      new_id = added_id(lv, before_ids)

      # Another block is edited and saved while the new heading is still empty.
      # An empty heading is invalid, so writing it would have failed the save.
      render_hook(lv, "update_block", %{"id" => ids.quote, "value" => "Edited quote"})
      html = lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert html =~ "Saved."
      assert block_value(page.id, ids.quote, :text) == "Edited quote"
      assert stored_block(page.id, new_id) == nil

      # Still on the page, where it was, ready to be typed into.
      assert html =~ ~r/block-wrap-#{ids.rich}.*block-wrap-#{new_id}.*block-wrap-#{ids.quote}/s

      render_hook(lv, "update_block", %{"id" => new_id, "value" => "Late heading"})
      lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert block_order(page.id) == [ids.heading, ids.rich, new_id, ids.quote, ids.image]
    end

    test "a block added in this session can be removed; an existing one cannot",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)
      before_ids = Enum.map(block_order(page.id), &to_string/1)

      render_click(lv, "add_block", %{"type" => "quote", "at" => "end"})
      new_id = added_id(lv, before_ids)
      render_hook(lv, "update_block", %{"id" => new_id, "value" => "Short-lived"})
      send(lv.pid, :autosave)
      render(lv)
      assert block_value(page.id, new_id, :text) == "Short-lived"

      html = render(lv)
      assert html =~ ~s(phx-click="remove_block" phx-value-id="#{new_id}")
      refute html =~ ~s(phx-value-id="#{ids.heading}" aria-label="Remove this new block")

      # A pre-existing block is not removable from here, even by a crafted event.
      render_click(lv, "remove_block", %{"id" => to_string(ids.heading)})
      refute render(lv) =~ "Saving…"

      lv
      |> element(~s(button[phx-click="remove_block"][phx-value-id="#{new_id}"]))
      |> render_click()

      send(lv.pid, :autosave)
      render(lv)

      assert block_order(page.id) == [ids.heading, ids.rich, ids.quote, ids.image]
    end

    test "only inline-editable types, at a real position, can be added", %{conn: conn} do
      editor = authed_user(:editor)
      {page, _ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)

      render_click(lv, "add_block", %{"type" => "image", "at" => "end"})
      render_click(lv, "add_block", %{"type" => "heading", "at" => Ash.UUID.generate()})

      assert length(:sys.get_state(lv.pid).socket.assigns.blocks) == 4
    end

    test "an empty page invites adding a first block", %{conn: conn} do
      editor = authed_user(:editor)
      page = CMS.create_page!(%{title: "Blank", slug: slug(), blocks: []}, actor: editor)
      {lv, html} = open_page(conn, editor, page)

      assert html =~ "This page has no blocks yet."
      assert html =~ ~s(id="add-block-end")

      render_click(lv, "add_block", %{"type" => "heading", "at" => "end"})
      [%{id: new_id}] = :sys.get_state(lv.pid).socket.assigns.blocks
      render_hook(lv, "update_block", %{"id" => new_id, "value" => "First words"})
      send(lv.pid, :autosave)
      render(lv)

      assert block_value(page.id, new_id, :text) == "First words"
    end

    test "a viewer never reaches the add control", %{conn: conn} do
      viewer = authed_user(:viewer)
      page = elem(page_with_blocks(authed_user(:editor)), 0)

      assert {:error, {:redirect, %{to: "/access-denied?needs=editor"}}} =
               conn |> log_in(viewer) |> live(~p"/editor/site/page/#{page.slug}")
    end

    test "an editor who may not write this record gets no add control", %{conn: conn} do
      admin = authed_user(:admin)
      {page, _ids} = page_with_blocks(admin)
      reader = authed_user(:editor)

      {:ok, reader} =
        KilnCMS.Accounts.manage_user_access(reader, %{editable_types: ["post"]}, actor: admin)

      assert {:error, {:live_redirect, %{to: to}}} =
               conn |> log_in(reader) |> live(~p"/editor/site/page/#{page.slug}")

      {:ok, _lv, html} = conn |> log_in(reader) |> live(to)
      refute html =~ "add-block-end"
      refute html =~ "Add a block"
    end

    test "an add is refused when the write decision says no", %{conn: conn} do
      editor = authed_user(:editor)
      {page, _ids} = page_with_blocks(editor)
      {lv, _html} = open_page(conn, editor, page)

      :sys.replace_state(lv.pid, fn state ->
        put_in(state.socket.assigns.may_write?, false)
      end)

      render_click(lv, "add_block", %{"type" => "heading", "at" => "end"})
      assert length(:sys.get_state(lv.pid).socket.assigns.blocks) == 4
    end
  end

  describe "conflict handling" do
    test "a concurrent save surfaces a conflict banner and Reload recovers", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Mine"})

      # Someone else saves first, bumping lock_version out from under this editor.
      {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: editor)

      html = lv |> element("#in-context-edit-bar button", "Save") |> render_click()
      assert html =~ "Someone else saved changes"
      assert html =~ ~r/id="in-context-conflict"[^>]*role="alert"/

      reloaded = lv |> element("#in-context-conflict button", "Reload latest") |> render_click()
      refute reloaded =~ "Someone else saved changes"
    end
  end

  # #2332: a write from a page someone moved to the trash while it was open is
  # refused, and the bar says the content is gone rather than offering a
  # Reload that has nothing to load. Since #2529 the page hears the trash
  # itself; the write path is the fallback for a trash it never heard of.
  describe "the record is moved to the trash while open" do
    @gone "This content was moved to the trash or deleted"

    # Raw, so the trash's read filter does not hide the row.
    defp row(page) do
      %{rows: [row]} =
        KilnCMS.Repo.query!(
          "SELECT title, blocks, lock_version, updated_at, archived_at FROM pages WHERE id = $1",
          [Ecto.UUID.dump!(page.id)]
        )

      row
    end

    # Straight to the row, so no `{:content_lifecycle, :trashed, _}` reaches
    # the page (#2529): what the write tests pin is the write-time fallback.
    defp trash_unannounced!(page) do
      page.id
      |> CMS.get_page!(authorize?: false, tenant: page.org_id)
      |> Ash.Seed.update!(%{archived_at: DateTime.utc_now()})
    end

    # Through the code interface, as the bulk bar or the API would (#2529).
    defp trash!(page) do
      admin = authed_user(:admin)
      CMS.destroy_page!(CMS.get_page!(page.id, actor: admin), actor: admin)
    end

    defp restore!(page) do
      [trashed] = CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: page.id]])
      CMS.restore_page!(trashed, actor: authed_user(:admin))
    end

    defp assert_gone_bar(lv) do
      assert has_element?(lv, ~s(#in-context-conflict[role="alert"]), @gone)
      assert has_element?(lv, ~s(#in-context-conflict a[href="/editor"]), "Back to content")
      refute has_element?(lv, "#in-context-conflict button", "Reload latest")
      assert has_element?(lv, ~s(#in-context-edit-bar button[phx-click="save"][disabled]))
    end

    # Before the fix the autosave wrote the edit into the trashed row.
    test "an autosave is refused and the bar says the content is gone", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "After the trash"})
      trash_unannounced!(page)
      before = row(page)

      send(lv.pid, :autosave)
      render(lv)

      assert_gone_bar(lv)
      assert row(page) == before

      # Further edits schedule no autosave against a row that is not there.
      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Still typing"})
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer == nil
      assert row(page) == before
    end

    # Before the fix Reload raised on the trashed record and killed the page.
    test "Reload after the trash keeps the page and says the content is gone",
         %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Mine"})
      {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: editor)
      lv |> element("#in-context-edit-bar button", "Save") |> render_click()
      assert has_element?(lv, "#in-context-conflict button", "Reload latest")

      trash_unannounced!(page)

      html = lv |> element("#in-context-conflict button", "Reload latest") |> render_click()

      assert Process.alive?(lv.pid)
      assert_gone_bar(lv)
      refute html =~ "Reloaded the latest version."
    end

    test "a trash from anywhere shows the gone bar with no further event", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Typed"})
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer

      trash!(page)
      render(lv)

      assert_gone_bar(lv)
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer == nil
    end

    test "a restore turns the gone bar into a reload offer", %{conn: conn} do
      editor = authed_user(:editor)
      {page, ids} = page_with_blocks(editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/site/page/#{page.slug}")

      trash!(page)
      render(lv)
      assert_gone_bar(lv)
      before = row(page)

      restore!(page)
      render(lv)

      assert has_element?(
               lv,
               "#in-context-conflict #in-context-restored",
               "This content was restored from the trash"
             )

      refute has_element?(lv, "#in-context-conflict", @gone)
      # Nor does the gone state's error flash linger beside the restored one.
      refute render(lv) =~ @gone
      assert has_element?(lv, "#in-context-conflict button", "Reload latest")
      assert has_element?(lv, ~s(#in-context-edit-bar button[phx-click="save"][disabled]))
      # And says why (#3583).
      assert has_element?(
               lv,
               ~s(#in-context-edit-bar button[phx-click="save"][title="Reload to keep editing; saving is paused after a restore."])
             )

      # No autosave over what came back.
      render_hook(lv, "update_block", %{"id" => ids.heading, "value" => "Typed after"})
      assert :sys.get_state(lv.pid).socket.assigns.autosave_timer == nil

      lv |> element("#in-context-conflict button", "Reload latest") |> render_click()

      refute has_element?(lv, "#in-context-conflict")
      refute has_element?(lv, ~s(#in-context-edit-bar button[phx-click="save"][disabled]))
      refute has_element?(lv, ~s(#in-context-edit-bar button[phx-click="save"][title]))
      assert Enum.at(row(page), 0) == Enum.at(before, 0)
      assert Enum.at(row(page), 4) == nil
    end
  end

  describe "locale round-trip (#1104)" do
    test "opens the requested locale variant and writes only that record", %{conn: conn} do
      admin = authed_user(:admin)
      shared = "incontext-loc-#{System.unique_integer([:positive])}"
      heading_id = Ash.UUID.generate()

      en =
        CMS.create_page!(
          %{
            title: "English in-context",
            slug: shared,
            locale: "en",
            blocks: [
              %{"_type" => "heading", "text" => "EN heading", "id" => heading_id}
            ]
          },
          actor: admin
        )

      fr = KilnCMS.CMS.Translations.create_translation!(:page, en, "fr", actor: admin)
      fr = CMS.update_page!(fr, %{title: "French in-context"}, actor: admin)

      {:ok, lv, html} =
        conn |> log_in(admin) |> live(~p"/editor/site/page/#{shared}?locale=fr")

      assert html =~ "French in-context"
      refute html =~ "English in-context"

      render_hook(lv, "update_block", %{"id" => heading_id, "value" => "FR heading edited"})
      lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert block_value(fr.id, heading_id, :text) == "FR heading edited"
      assert block_value(en.id, heading_id, :text) == "EN heading"
    end
  end

  # #2758: both in-product links into this editor left the locale out, so the
  # `fr` variant's "Visual" button opened, and wrote to, the `en` record that
  # shares its slug.
  describe "links from a translation's editor (#2758)" do
    setup do
      admin = authed_user(:admin)
      shared = "incontext-link-#{System.unique_integer([:positive])}"
      heading_id = Ash.UUID.generate()

      en =
        CMS.create_page!(
          %{
            title: "English linked",
            slug: shared,
            locale: "en",
            blocks: [%{"_type" => "heading", "text" => "EN heading", "id" => heading_id}]
          },
          actor: admin
        )

      fr = KilnCMS.CMS.Translations.create_translation!(:page, en, "fr", actor: admin)
      fr = CMS.update_page!(fr, %{title: "French linked"}, actor: admin)

      %{admin: admin, en: en, fr: fr, heading_id: heading_id}
    end

    test "the Visual link opens and edits the fr record, not the en one", %{conn: conn} = ctx do
      conn = log_in(conn, ctx.admin)
      {:ok, editor, _html} = live(conn, ~p"/editor/content/page/#{ctx.fr.id}")

      href = link_href(editor, "a[title='Edit on the rendered page']")
      assert URI.decode_query(URI.parse(href).query) == %{"locale" => "fr"}

      {:ok, lv, html} = live(conn, href)
      assert html =~ "French linked"
      refute html =~ "English linked"

      render_hook(lv, "update_block", %{"id" => ctx.heading_id, "value" => "FR via Visual"})
      lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert block_value(ctx.fr.id, ctx.heading_id, :text) == "FR via Visual"
      assert block_value(ctx.en.id, ctx.heading_id, :text) == "EN heading"
    end

    test "a preview block's Edit link carries the fr locale", %{conn: conn} = ctx do
      {:ok, editor, _html} =
        conn |> log_in(ctx.admin) |> live(~p"/editor/content/page/#{ctx.fr.id}")

      href = link_href(editor, "a[title='Edit this block on the page']")

      assert URI.decode_query(URI.parse(href).query) == %{
               "locale" => "fr",
               "focus" => ctx.heading_id
             }
    end

    test "without a locale, a slug shared by two variants is refused, not guessed",
         %{conn: conn} = ctx do
      assert {:error, {:live_redirect, %{to: "/editor", flash: flash}}} =
               conn |> log_in(ctx.admin) |> live(~p"/editor/site/page/#{ctx.en.slug}")

      assert flash["error"] =~ "more than one language"
    end

    test "without a locale, a slug with only a default-locale variant still opens it",
         %{conn: conn} = ctx do
      page =
        CMS.create_page!(%{title: "English only", slug: slug(), locale: "en"}, actor: ctx.admin)

      {:ok, _lv, html} = conn |> log_in(ctx.admin) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ "English only"
    end

    # #3370: one variant is nothing to choose between, whatever its locale.
    test "without a locale, a slug with only a non-default variant opens and edits it",
         %{conn: conn} = ctx do
      heading_id = Ash.UUID.generate()

      page =
        CMS.create_page!(
          %{
            title: "French only",
            slug: slug(),
            locale: "fr",
            blocks: [%{"_type" => "heading", "text" => "FR heading", "id" => heading_id}]
          },
          actor: ctx.admin
        )

      {:ok, lv, html} = conn |> log_in(ctx.admin) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ "French only"
      assert lv |> element("#in-context-locale") |> render() =~ "fr"

      render_hook(lv, "update_block", %{"id" => heading_id, "value" => "FR edited"})
      lv |> element("#in-context-edit-bar button", "Save") |> render_click()

      assert block_value(page.id, heading_id, :text) == "FR edited"
    end

    # The variants the shared lookup counts are the actor's own (#3886).
    test "without a locale, only the variants the actor can read are counted",
         %{conn: conn} = ctx do
      CMS.publish_page!(ctx.fr, %{}, actor: ctx.admin)

      {:ok, reader} =
        KilnCMS.Accounts.manage_user_access(
          authed_user(:editor),
          %{editable_types: ["post"], readable_types: ["post"]},
          actor: ctx.admin
        )

      assert {:error, {:live_redirect, %{to: to}}} =
               conn |> log_in(reader) |> live(~p"/editor/site/page/#{ctx.en.slug}")

      assert to == "/editor/preview/page/#{ctx.fr.id}"
    end

    test "without a locale, another site's variant is not counted", %{conn: conn} = ctx do
      page =
        CMS.create_page!(%{title: "French here", slug: slug(), locale: "fr"}, actor: ctx.admin)

      CMS.create_page!(%{title: "English there", slug: page.slug, locale: "en"},
        actor: ctx.admin,
        tenant: KilnCMS.OrgFixtures.org("icvariant")
      )

      {:ok, _lv, html} = conn |> log_in(ctx.admin) |> live(~p"/editor/site/page/#{page.slug}")

      assert html =~ "French here"
    end

    test "a locale the slug has no variant in finds nothing", %{conn: conn} = ctx do
      assert {:error, {:live_redirect, %{to: "/editor", flash: flash}}} =
               conn |> log_in(ctx.admin) |> live(~p"/editor/site/page/#{ctx.en.slug}?locale=zz")

      assert flash["error"] =~ "No such content"
    end
  end

  defp link_href(lv, selector) do
    [_, href] = Regex.run(~r/href="([^"]+)"/, lv |> element(selector) |> render())
    String.replace(href, "&amp;", "&")
  end
end
