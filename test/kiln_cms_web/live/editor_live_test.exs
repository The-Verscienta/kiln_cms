defmodule KilnCMSWeb.EditorLiveTest do
  @moduledoc false
  use KilnCMSWeb.ConnCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Category
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Post
  alias KilnCMS.CMS.Tag
  alias KilnCMS.CMS.TagGroup

  @password "password123456"

  defp authed_user(role, attrs \\ %{}) do
    email = "editor-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )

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

  # A valid v4 UUID that sorts below any random one (see the takeover test).
  defp low_uuid do
    suffix =
      System.unique_integer([:positive]) |> Integer.to_string(16) |> String.pad_leading(12, "0")

    "00000000-0000-4000-8000-#{String.downcase(suffix)}"
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp draft_page(attrs \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(
        %{title: "A page", slug: "ed-#{System.unique_integer([:positive])}", state: :draft},
        attrs
      )
    )
  end

  defp draft_post(attrs \\ %{}) do
    Ash.Seed.seed!(
      Post,
      Map.merge(
        %{title: "A post", slug: "po-#{System.unique_integer([:positive])}", state: :draft},
        attrs
      )
    )
  end

  # Blocks are stored as the typed union (Kiln v2); read them back as legacy maps
  # (`%{type:, content:, data:}`) for assertions.
  defp blocks_legacy(record) do
    record.blocks
    |> KilnCMS.CMS.TypedBlocks.to_typed()
    |> KilnCMS.LegacyView.blocks()
  end

  defp typed_blocks(record), do: KilnCMS.CMS.TypedBlocks.to_typed(record.blocks)

  defp page_versions(page_id) do
    CMS.list_page_versions!(authorize?: false)
    |> Enum.filter(&(&1.version_source_id == page_id))
  end

  defp autosave_versions(page_id),
    do: Enum.filter(page_versions(page_id), &(&1.version_action_name == :autosave))

  describe "/editor (content list)" do
    test "viewers are redirected away", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/access-denied?needs=editor"}}} =
               conn |> log_in(authed_user(:viewer)) |> live(~p"/editor")
    end

    test "lists pages for an editor", %{conn: conn} do
      draft_page(%{title: "Findable Page"})
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ "Findable Page"
    end

    # #177: bulk-select row checkboxes are named with the item title.
    test "row checkboxes have accessible names", %{conn: conn} do
      draft_page(%{title: "CheckboxRow"})
      {:ok, _lv, html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")
      assert html =~ ~s(aria-label="Select CheckboxRow")
    end

    # #161: the filter and search fields are labeled for assistive tech.
    test "labels the filter and search fields", %{conn: conn} do
      draft_page(%{title: "Some content"})
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ ~s(aria-label="Filter by status")
      assert html =~ ~s(aria-label="Search by title")
      assert html =~ ~s(for="content-status-filter")
    end

    # #156: the editor links to the media library for discoverability.
    test "links to the media library", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ ~s(href="/media")
      assert html =~ "Media"
    end

    # #501: each row's "Assign" button deep-links into the editor's
    # Assignment panel (`?assign=1`), not a duplicate of "Edit".
    test "each row has an Assign entry point into the editor", %{conn: conn} do
      page = draft_page(%{title: "Assignable Row"})
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert html =~ ~s(href="/editor/content/page/#{page.id}?assign=1")
      assert html =~ "Assign"
    end

    # #155: workflow state labels are humanized and localized, not raw atoms.
    test "humanizes workflow state labels", %{conn: conn} do
      draft_page(%{title: "ReviewMe", state: :in_review})
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      # The badge and the status filter both show "In review", not "in_review".
      assert html =~ "In review"
      # The status filter shows humanized option labels.
      assert html =~ ~r/<option[^>]*>\s*Draft\s*</
    end

    test "filters the list by status", %{conn: conn} do
      draft_page(%{title: "AlphaDraft", state: :draft})
      draft_page(%{title: "BetaPub", state: :published})
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ "AlphaDraft"
      assert html =~ "BetaPub"

      filtered = lv |> form("form[phx-change=filter]", %{status: "published"}) |> render_change()
      assert filtered =~ "BetaPub"
      refute filtered =~ "AlphaDraft"
    end

    test "filters the list by content type", %{conn: conn} do
      draft_page(%{title: "APageOnly"})
      draft_post(%{title: "APostOnly"})
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ "APageOnly"
      assert html =~ "APostOnly"

      filtered = lv |> form("#content-filter", %{type: "post"}) |> render_change()
      assert filtered =~ "APostOnly"
      refute filtered =~ "APageOnly"
    end

    test "the type filter groups built-in and admin-defined types", %{conn: conn} do
      admin = authed_user(:admin)
      # The filter bar only renders once there's something to filter.
      draft_page()

      CMS.create_type_definition!(
        %{name: "recipe#{System.unique_integer([:positive])}", label: "Recipe"},
        actor: admin
      )

      {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor")

      assert html =~ ~s(aria-label="Filter by type")
      assert html =~ ~s(<optgroup label="Built-in">)
      assert html =~ ~s(<optgroup label="Custom">)
      assert html =~ "All types"
      # The human label, not the raw type name.
      assert html =~ ~r/<option[^>]*>\s*Recipe\s*</
    end

    test "the type filter narrows to a dynamic type's entries", %{conn: conn} do
      admin = authed_user(:admin)
      name = "recipe#{System.unique_integer([:positive])}"
      definition = CMS.create_type_definition!(%{name: name, label: "Recipe"}, actor: admin)

      ContentTypes.create!(
        ContentTypes.get_dynamic(name),
        %{title: "ARecipeEntry", slug: "recipe-entry-#{System.unique_integer([:positive])}"},
        actor: admin
      )

      draft_page(%{title: "APageOnly"})

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor")

      filtered = lv |> form("#content-filter", %{type: definition.name}) |> render_change()
      assert filtered =~ "ARecipeEntry"
      refute filtered =~ "APageOnly"
    end

    test "searches the list by title", %{conn: conn} do
      draft_page(%{title: "UniqueSearchable"})
      draft_page(%{title: "HiddenOne"})
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      searched = lv |> form("form[phx-change=search]", %{q: "Searchable"}) |> render_change()
      assert searched =~ "UniqueSearchable"
      refute searched =~ "HiddenOne"
    end

    test "New page creates a draft and navigates to the editor", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      lv |> element("button", "New page") |> render_click()

      assert {path, _flash} = assert_redirect(lv)
      assert path =~ ~r"^/editor/content/page/"
    end

    test "bulk publish confirms, then transitions the selected page and post (admin only)",
         %{conn: conn} do
      page = draft_page(%{title: "BulkPage", state: :draft})
      post = draft_post(%{title: "BulkPost", state: :draft})

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()
      lv |> element(~s(input[phx-value-key="post:#{post.id}"])) |> render_click()

      # First click opens the confirmation strip; nothing is published yet.
      confirm = lv |> element("button[phx-value-action='publish']") |> render_click()
      assert confirm =~ "go live on the site immediately"
      assert CMS.get_page!(page.id, authorize?: false).state == :draft

      lv |> element("button[phx-click='confirm_bulk']") |> render_click()

      assert CMS.get_page!(page.id, authorize?: false).state == :published
      assert CMS.get_post!(post.id, authorize?: false).state == :published
    end

    # A skipped row says why, once, whatever the cause (#2894): here the draft
    # can't be unpublished because it isn't live.
    test "a bulk run that skips a row says why rows are skipped", %{conn: conn} do
      admin = authed_user(:admin)

      live =
        %{title: "BulkLive", slug: "ed-#{System.unique_integer([:positive])}"}
        |> CMS.create_page!(actor: admin)
        |> CMS.publish_page!(%{}, actor: admin)

      draft = draft_page(%{title: "BulkDraft"})

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{live.id}"])) |> render_click()
      lv |> element(~s(input[phx-value-key="page:#{draft.id}"])) |> render_click()
      lv |> element("button[phx-value-action='unpublish']") |> render_click()
      html = lv |> element("button[phx-click='confirm_bulk']") |> render_click()

      assert html =~ "Unpublish: 1 updated, 1 skipped. A row is skipped when"

      assert html =~
               "A row is skipped when it can&#39;t take this step: it isn&#39;t in a state that allows it, you may not change it on this site, or something on it needs fixing first (open it to see what)."

      assert CMS.get_page!(live.id, authorize?: false).state == :draft
    end

    test "a bulk run with nothing skipped gives no reason line", %{conn: conn} do
      page = draft_page(%{title: "BulkAllFine"})

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()
      lv |> element("button[phx-value-action='archive']") |> render_click()
      html = lv |> element("button[phx-click='confirm_bulk']") |> render_click()

      assert html =~ "Archive: 1 updated"
      refute html =~ "skipped"
      refute html =~ "A row is skipped when"
    end

    test "the bulk Publish button is admin-only", %{conn: conn} do
      draft_page()

      # The bulk bar only appears once something is selected.
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      editor_html = lv |> element("input[phx-click='toggle_select_all']") |> render_click()
      refute editor_html =~ ~s(phx-value-action="publish")

      {:ok, lv, _html} = build_conn() |> log_in(authed_user(:admin)) |> live(~p"/editor")
      admin_html = lv |> element("input[phx-click='toggle_select_all']") |> render_click()
      assert admin_html =~ ~s(phx-value-action="publish")
    end

    test "editor submits a draft for review from the list", %{conn: conn} do
      page = draft_page(%{title: "SubmitMe"})

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      lv
      |> element("button[phx-click='submit'][phx-value-id='#{page.id}']")
      |> render_click()

      assert CMS.get_page!(page.id, authorize?: false).state == :in_review
    end

    test "admin approves in-review content from the list", %{conn: conn} do
      page = draft_page(%{title: "ApproveMe", state: :in_review})

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv
      |> element("button[phx-click='publish'][phx-value-id='#{page.id}']")
      |> render_click()

      published = CMS.get_page!(page.id, authorize?: false)
      assert published.state == :published
      assert published.published_version_id
    end

    # Audit U-H3: bulk archive used to fire on the first click with no way back.
    test "select-all then bulk archive confirms, archives, and is reversible", %{conn: conn} do
      page = draft_page(%{title: "ArchPage"})
      post = draft_post(%{title: "ArchPost"})

      # Archive takes the publish permission (#2134), so an admin runs it.
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv |> element("input[phx-click='toggle_select_all']") |> render_click()

      # Archive asks first.
      confirm = lv |> element("button[phx-value-action='archive']") |> render_click()
      assert confirm =~ "you can unarchive it later"
      assert CMS.get_page!(page.id, authorize?: false).state == :draft

      lv |> element("button[phx-click='confirm_bulk']") |> render_click()
      assert CMS.get_page!(page.id, authorize?: false).state == :archived
      assert CMS.get_post!(post.id, authorize?: false).state == :archived

      # And archive is no longer a one-way door: the row action reverses it.
      lv
      |> element("button[phx-click='unarchive'][phx-value-id='#{page.id}']")
      |> render_click()

      assert CMS.get_page!(page.id, authorize?: false).state == :draft
    end

    test "bulk unarchive returns archived items to draft", %{conn: conn} do
      page = draft_page(%{title: "UnarchPage", state: :archived})

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()
      lv |> element("button[phx-value-action='unarchive']") |> render_click()
      lv |> element("button[phx-click='confirm_bulk']") |> render_click()

      assert CMS.get_page!(page.id, authorize?: false).state == :draft
    end

    test "the bulk Delete button is admin-only", %{conn: conn} do
      draft_page()

      # The bulk bar only appears once something is selected.
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      editor_html = lv |> element("input[phx-click='toggle_select_all']") |> render_click()
      refute editor_html =~ ~s(phx-value-action="delete")

      {:ok, lv, _html} = build_conn() |> log_in(authed_user(:admin)) |> live(~p"/editor")
      admin_html = lv |> element("input[phx-click='toggle_select_all']") |> render_click()
      assert admin_html =~ ~s(phx-value-action="delete")
    end

    test "admin bulk delete asks for confirmation, then removes the items", %{conn: conn} do
      page = draft_page(%{title: "DeleteMe"})

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()

      # First click only opens the guard; nothing is deleted yet. The copy is
      # honest about soft-delete (audit U-M1): trash, restorable for the
      # configured retention, the same number the single-item prompts show.
      confirm_html = lv |> element("button[phx-value-action='delete']") |> render_click()

      assert confirm_html =~
               "Move 1 selected item(s) to trash? Admins can restore them from Trash for " <>
                 "#{KilnCMSWeb.ContentTrash.retention_days()} days."

      assert Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))

      # Confirming performs the delete.
      lv |> element("button[phx-click='confirm_bulk']") |> render_click()
      refute Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))
    end

    # Tests run with the default 30-day retention, so the sentence above cannot
    # tell an interpolated number from a hard-coded one. The catalog can: the
    # prompt's msgid carries %{days}, and the old fixed-30 msgid is gone (#2335).
    test "the bulk delete prompt's msgid interpolates the retention" do
      %Expo.Messages{messages: messages} = Expo.PO.parse_file!("priv/gettext/default.pot")

      msgids =
        for %Expo.Message.Singular{msgid: msgid} <- messages,
            into: MapSet.new(),
            do: IO.iodata_to_binary(msgid)

      assert MapSet.member?(
               msgids,
               "Move %{count} selected item(s) to trash? Admins can restore them from Trash for %{days} days."
             )

      refute MapSet.member?(
               msgids,
               "Move %{count} selected item(s) to trash? Admins can restore them from Trash for 30 days."
             )
    end

    test "cancelling the guard dismisses it without deleting", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()
      lv |> element("button[phx-value-action='delete']") |> render_click()
      cancelled = lv |> element("button[phx-click='cancel_bulk']") |> render_click()

      # The bulk guard's own copy, not a bare "to trash?": every row's Move to
      # trash menu item (#2137) carries a "… to trash?" confirm of its own.
      refute cancelled =~ "selected item(s) to trash?"
      refute has_element?(lv, "button[phx-click='confirm_bulk']")
      assert Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))
    end

    test "lists posts and New post opens the post editor", %{conn: conn} do
      draft_post(%{title: "FindablePost"})
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ "FindablePost"

      lv |> element("button", "New post") |> render_click()
      assert {path, _flash} = assert_redirect(lv)
      assert path =~ ~r"^/editor/content/post/"
    end
  end

  # Deprecated in 0.12, removed at 1.0 (#1543). No longer editor routes: a 301
  # to the generic route, for bookmarks and mail sent by older releases.
  describe "the removed /editor/pages|posts/:id aliases" do
    test "301 to /editor/content/:type/:id without mounting the editor", %{conn: conn} do
      id = Ash.UUID.generate()

      for {path, target} <- [
            {"/editor/pages/#{id}", "/editor/content/page/#{id}"},
            {"/editor/posts/#{id}", "/editor/content/post/#{id}"}
          ] do
        conn = get(conn, path)
        assert conn.status == 301
        assert redirected_to(conn, 301) == target
      end
    end

    test "are no longer LiveView routes" do
      live_paths =
        for %{plug: Phoenix.LiveView.Plug, path: path} <-
              Phoenix.Router.routes(KilnCMSWeb.Router),
            do: path

      refute "/editor/pages/:id" in live_paths
      refute "/editor/posts/:id" in live_paths
    end
  end

  describe "/editor/content/post/:id (post editor)" do
    test "saves an edited title and excerpt", %{conn: conn} do
      post = draft_post(%{title: "Old post"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      # The editor heading now shows the entry's own title (Theme A).
      assert html =~ "Old post"
      # Excerpt is a post-only field.
      assert html =~ "Excerpt"

      lv
      |> form("#post-editor", form: %{title: "New post", excerpt: "A lead-in."})
      |> render_submit()

      saved = CMS.get_post!(post.id, authorize?: false)
      assert saved.title == "New post"
      assert saved.excerpt == "A lead-in."
    end

    test "runs the publish workflow for a post (admin only)", %{conn: conn} do
      post = draft_post()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:admin)) |> live(~p"/editor/content/post/#{post.id}")

      lv |> element("button", "Publish now") |> render_click()

      assert CMS.get_post!(post.id, authorize?: false).state == :published
    end

    test "editor sees Submit for review, not Publish", %{conn: conn} do
      post = draft_post()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "Submit for review"
      refute html =~ ">Publish<"
    end
  end

  # Audit U-M3: filter/search state lives in the URL, so refresh/back/share
  # keep it and changing it patches the URL.
  describe "filter state in the URL" do
    test "mounting with query params restores the status and search filters", %{conn: conn} do
      draft_page(%{title: "OnlyDraft"})
      draft_page(%{title: "LivePage", state: :published})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor?status=published&q=live")

      assert html =~ "LivePage"
      refute html =~ "OnlyDraft"
      assert html =~ ~s(value="live")
    end

    test "changing the filter patches the URL", %{conn: conn} do
      draft_page()

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      lv |> form("#content-filter", %{status: "draft"}) |> render_change()
      assert_patch(lv, ~p"/editor?status=draft")
    end

    test "changing the type filter patches the URL and survives a remount", %{conn: conn} do
      draft_page(%{title: "OnlyPage"})
      draft_post(%{title: "OnlyPost"})
      conn = log_in(conn, authed_user(:editor))

      {:ok, lv, _html} = live(conn, ~p"/editor")

      lv |> form("#content-filter", %{type: "post"}) |> render_change()
      assert_patch(lv, ~p"/editor?type=post")

      # A shared link restores the filter, and the select shows it as selected.
      {:ok, _lv, html} = live(conn, ~p"/editor?type=post")
      assert html =~ "OnlyPost"
      refute html =~ "OnlyPage"
      assert html =~ ~s(<option value="post" selected)
    end

    test "the status and type filters compose", %{conn: conn} do
      draft_page(%{title: "DraftPage"})
      draft_post(%{title: "DraftPost"})
      draft_post(%{title: "LivePost", state: :published})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor?type=post&status=published")

      assert html =~ "LivePost"
      refute html =~ "DraftPost"
      refute html =~ "DraftPage"
    end

    test "an unknown type falls back to listing everything", %{conn: conn} do
      draft_page(%{title: "StillListed"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor?type=nope-not-a-type")

      assert html =~ "StillListed"
      assert html =~ ~s(<option value="all" selected)
    end
  end

  # Audit U-M4: a saved schedule was invisible after saving — the editor header
  # and content list now carry a "Scheduled" badge with a localized <time>.
  describe "scheduled publish visibility" do
    test "the list and the editor show a scheduled badge for a scheduled draft", %{conn: conn} do
      at = DateTime.add(DateTime.utc_now(), 3600, :second)
      page = draft_page(%{title: "SoonLive", scheduled_at: at})

      {:ok, _lv, list_html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert list_html =~ ~s(id="scheduled-page-#{page.id}")
      assert list_html =~ ~s(phx-hook="LocalTime")

      {:ok, _lv, editor_html} =
        build_conn() |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert editor_html =~ "Publishes"
      assert editor_html =~ ~s(id="scheduled-publish-badge")
      # The schedule input is the local/UTC hook pair, labelled with the tz.
      assert editor_html =~ ~s(phx-hook="UtcDatetimeInput")
      assert editor_html =~ "Shown in your local timezone; stored as UTC."
    end
  end

  # Audit U-H2: ApplyCustomFields errors land on :custom_fields and previously
  # rendered nowhere — the editor got a generic flash with nothing highlighted.
  describe "custom field validation errors" do
    test "an invalid custom-field value renders an inline error and flags the panel",
         %{conn: conn} do
      KilnCMS.CMS.create_field_definition!(
        %{content_type: :page, name: "el_level", label: "Level", field_type: :integer},
        actor: authed_user(:admin)
      )

      page = draft_page(%{title: "Has fields"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The input is labelled via for/id (previously a bare sibling label).
      assert html =~ ~s(for="custom-field-el_level")
      assert html =~ ~s(id="custom-field-el_level")

      invalid =
        lv
        |> form("#page-editor", form: %{custom_fields: %{el_level: "abc"}})
        |> render_submit()

      assert invalid =~ "Level (el_level) must be a whole number"
      assert invalid =~ ~s(id="custom-field-el_level-errors")
      assert invalid =~ ~s(aria-invalid="true")
      # The panel sits in the main column under the blocks, always visible, so
      # its own header flags the error — the Settings tab no longer raises a
      # dot for it.
      assert has_element?(lv, "#custom-fields #custom-field-el_level")
      assert has_element?(lv, "#custom-fields header", "Needs attention")
      refute invalid =~ "This panel has validation errors"
    end
  end

  describe "draft autosave" do
    test "a draft is autosaved after editing, without submitting", %{conn: conn} do
      page = draft_page(%{title: "Old"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Editing queues the debounced autosave (#136) — the save line flips to
      # `pending` (it keeps the last save's stamp: no request exists yet, so
      # it does not say "Saving…").
      changed = lv |> form("#page-editor", form: %{title: "Autosaved title"}) |> render_change()
      assert changed =~ ~s(data-state="pending")
      assert CMS.get_page!(page.id, authorize?: false).title == "Old"

      # Fire the debounce timer.
      send(lv.pid, :autosave)
      html = render(lv)

      assert CMS.get_page!(page.id, authorize?: false).title == "Autosaved title"
      # The indicator shows the saved state (the Save button's phx-disable-with
      # carries "Saving…" as an attribute regardless, so don't refute it broadly).
      assert html =~ "Saved"
      refute html =~ ~r/>\s*Saving…/
    end

    # #136: a failing autosave (invalid form) surfaces an error state, not silence.
    test "an autosave that fails validation shows an error state", %{conn: conn} do
      page = draft_page(%{title: "Has title"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Title is required — clearing it makes the autosave submit fail validation.
      lv |> form("#page-editor", form: %{title: ""}) |> render_change()
      send(lv.pid, :autosave)
      html = render(lv)

      assert html =~ "Couldn&#39;t autosave"
      # The invalid edit was not persisted.
      assert CMS.get_page!(page.id, authorize?: false).title == "Has title"
    end

    test "published content is not autosaved", %{conn: conn} do
      page = draft_page(%{title: "Live", state: :published})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # No autosave indicator for non-drafts.
      refute html =~ "Unsaved changes"

      lv |> form("#page-editor", form: %{title: "Sneaky edit"}) |> render_change()
      send(lv.pid, :autosave)
      render(lv)

      # The published record is only changed via the explicit Save button.
      assert CMS.get_page!(page.id, authorize?: false).title == "Live"
    end

    # Audit U-H1, as it reads with the working copy (docs/working-copy.md): a
    # live document's TEXT autosaves into its working copy, so a title edit is
    # dirty only until the debounce lands and never changes what readers get;
    # its SETTINGS still wait for an explicit Save — the form flips data-dirty
    # (read by the UnsavedGuard hook) and shows "Unsaved changes" until then.
    test "editing published content marks the form dirty until saved", %{conn: conn} do
      page = draft_page(%{title: "Live", state: :published})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(data-dirty="false")

      # The text: dirty while the debounce is pending, saved into the copy after.
      changed =
        lv
        |> form("#page-editor")
        |> render_change(%{"form" => %{"title" => "Edited live"}, "_target" => ["form", "title"]})

      assert changed =~ ~s(data-dirty="true")
      assert changed =~ "Saving…"

      send(lv.pid, :autosave)
      autosaved = render(lv)
      assert autosaved =~ ~s(data-dirty="false")
      assert autosaved =~ "Live · draft"
      assert CMS.get_page!(page.id, authorize?: false).title == "Live"
      assert CMS.get_page!(page.id, authorize?: false).working_title == "Edited live"

      # A setting: dirty until Save, then held with the text (#1815).
      changed =
        lv
        |> form("#page-editor")
        |> render_change(%{
          "form" => %{"seo_title" => "Edited SEO"},
          "_target" => ["form", "seo_title"]
        })

      assert changed =~ ~s(data-dirty="true")
      assert changed =~ "Unsaved changes"

      saved = lv |> form("#page-editor") |> render_submit()
      assert saved =~ ~s(data-dirty="false")
      refute saved =~ "Unsaved changes"
      saved_page = CMS.get_page!(page.id, authorize?: false)
      # Save moved nothing readers get: not the setting, not the text.
      assert saved_page.seo_title == nil
      assert saved_page.title == "Live"
      assert KilnCMS.CMS.WorkingCopy.view(saved_page).seo_title == "Edited SEO"
    end

    test "repeated autosaves coalesce into a single version (issue #32)", %{conn: conn} do
      page = draft_page(%{title: "Draft"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Several edit-then-autosave cycles, the way the debounce timer fires
      # between editor pauses.
      for title <- ~w(One Two Three Four) do
        lv |> form("#page-editor", form: %{title: title}) |> render_change()
        send(lv.pid, :autosave)
        render(lv)
      end

      # The live record always holds the latest edit...
      assert CMS.get_page!(page.id, authorize?: false).title == "Four"
      # ...but the four autosaves left exactly one version, not four.
      assert length(autosave_versions(page.id)) == 1
    end

    test "a manual save is versioned distinctly from coalesced autosaves", %{conn: conn} do
      page = draft_page(%{title: "Draft"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # A run of autosaves collapses to one version.
      lv |> form("#page-editor", form: %{title: "Autosaved"}) |> render_change()
      send(lv.pid, :autosave)
      render(lv)
      assert length(autosave_versions(page.id)) == 1

      # An explicit Save writes its own, separately-named version...
      lv |> form("#page-editor", form: %{title: "Saved"}) |> render_submit()
      assert Enum.any?(page_versions(page.id), &(&1.version_action_name == :update))

      # ...and a fresh autosave run after it starts a new coalesced version
      # rather than swallowing the manual one.
      lv |> form("#page-editor", form: %{title: "Autosaved again"}) |> render_change()
      send(lv.pid, :autosave)
      render(lv)

      assert length(autosave_versions(page.id)) == 2
      assert Enum.any?(page_versions(page.id), &(&1.version_action_name == :update))
    end
  end

  # Audit theme 4 + modernization B1: block events address blocks by stable id.
  # A garbled or unknown id must be a no-op that keeps the session alive, never a
  # crash and never a wrong-target mutation.
  describe "block id guards (audit theme 4 / modernization B1)" do
    test "an unknown move_block id is a no-op, not a crash", %{conn: conn} do
      page = draft_page(%{title: "Guarded"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Unknown / garbled id — the LV survives and stays rendered.
      render_hook(lv, "move_block", %{"bid" => "no-such-id", "dir" => "up"})
      render_hook(lv, "move_block", %{"bid" => "", "dir" => "down"})
      assert render(lv) =~ "Guarded"
    end

    test "an unknown remove_block id is a no-op, not a crash", %{conn: conn} do
      page =
        draft_page(%{
          title: "Bounds",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([%{type: :heading, content: "Keep", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "remove_block", %{"bid" => "no-such-id"})
      # The real block is untouched.
      assert render(lv) =~ "Bounds"
      assert [%{content: "Keep"}] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    test "an unknown open_picker id is a no-op, not a crash", %{conn: conn} do
      page = draft_page(%{title: "Picker"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "open_picker", %{"bid" => ""})
      assert render(lv) =~ "Picker"
    end

    test "block events with no bid at all hit the fallback clauses, not a crash",
         %{conn: conn} do
      page =
        draft_page(%{
          title: "NoBid",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([%{type: :heading, content: "Only", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Entirely missing params (a legacy block that reached the editor without a
      # stable id) — the catch-all no-op clauses keep the session alive.
      render_hook(lv, "move_block", %{})
      render_hook(lv, "remove_block", %{})
      render_hook(lv, "duplicate_block", %{})
      # And an unknown-id duplicate is a no-op too.
      render_hook(lv, "duplicate_block", %{"bid" => Ash.UUID.generate()})

      assert render(lv) =~ "Only"
      lv |> form("#page-editor") |> render_submit()
      assert [%{content: "Only"}] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end
  end

  # Modernization B1: blocks are addressed by their stable id, resolved to a live
  # position at action time — so a concurrent reorder can't redirect a delete or
  # an image pick to the wrong block (closes reliability residual T5.1/T5.2).
  describe "stable block id addressing (modernization B1)" do
    test "deleting by id removes the right block even after a reorder", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "Alpha", order: 0},
              %{type: :heading, content: "Bravo", order: 1}
            ])
        })

      [alpha, _bravo] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # A co-editor reorders (Bravo first now) — Alpha slides to position 1, but
      # its delete button still carries Alpha's stable id.
      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      render_hook(lv, "remove_block", %{"bid" => alpha.id})
      lv |> form("#page-editor") |> render_submit()

      # Positional addressing would have deleted whatever is at index 0 (Bravo);
      # id addressing deletes Alpha, as intended.
      assert [%{content: "Bravo"}] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    test "picking an image by id fills the right block even after a reorder", %{conn: conn} do
      media = Ash.Seed.seed!(MediaItem, %{filename: "pic.jpg", url: "/uploads/pic"})

      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :image, content: "", order: 0},
              %{type: :image, content: "", order: 1}
            ])
        })

      [img_a, img_b] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # A co-editor reorders (img_a slides to position 1), then fill img_a by its
      # stable id — positional addressing would have hit img_b.
      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      render_hook(lv, "open_picker", %{"bid" => img_a.id})

      render_hook(lv, "pick_image", %{
        "index" => "block",
        "bid" => img_a.id,
        "id" => media.id,
        "url" => "/uploads/pic"
      })

      lv |> form("#page-editor") |> render_submit()

      # The image landed on img_a (by id); both blocks keep their identities and
      # img_b is untouched — the full-set rebuild carries every block through.
      blocks = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.find(blocks, &(&1.id == img_a.id)).content == "/uploads/pic"
      assert Enum.find(blocks, &(&1.id == img_b.id)).content in [nil, ""]
    end

    test "a page with no blocks shows the empty state", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ "No blocks yet"
    end
  end

  # Modernization Theme A: the metadata that used to live in buried <details>
  # accordions now sits in a persistent tabbed right inspector (Settings /
  # Preview / History). The critical invariant: every panel stays mounted so
  # form fields survive submit even when their tab isn't the active one.
  describe "inspector rail (modernization theme A)" do
    test "renders the tab strip with Preview active by default", %{conn: conn} do
      page = draft_page(%{title: "Tabbed"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(role="tablist")
      # Preview is the default panel.
      assert html =~ ~s(phx-value-tab="preview")
      assert html =~ ~s(phx-value-tab="settings")
      assert html =~ ~s(phx-value-tab="history")
    end

    test "settings fields stay in the DOM while another tab is active (survive submit)",
         %{conn: conn} do
      page = draft_page(%{title: "Fields present"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Default tab is Preview, yet the Settings panel's inputs must still be
      # rendered (only CSS-hidden) — otherwise they'd drop from the form on save.
      assert html =~ ~s(name="form[seo_title]")
      assert html =~ ~s(name="form[category_id]")

      # Switching tabs is pure view state and never removes those inputs.
      switched = render_hook(lv, "switch_inspector_tab", %{"tab" => "settings"})
      assert switched =~ ~s(name="form[seo_title]")
    end

    test "switching to the Settings tab marks it selected", %{conn: conn} do
      page = draft_page(%{title: "Switch"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      html = render_hook(lv, "switch_inspector_tab", %{"tab" => "history"})
      assert html =~ ~s(aria-selected="true")
    end

    test "an unknown tab value is a no-op, not a crash", %{conn: conn} do
      page = draft_page(%{title: "Guarded tab"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "switch_inspector_tab", %{"tab" => "bogus"})
      assert render(lv) =~ "Guarded tab"
    end

    test "a settings (SEO) field still saves after tab switching", %{conn: conn} do
      page = draft_page(%{title: "SEO save"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "switch_inspector_tab", %{"tab" => "settings"})
      lv |> form("#page-editor", form: %{seo_title: "Findable"}) |> render_submit()

      assert CMS.get_page!(page.id, authorize?: false).seo_title == "Findable"
    end
  end

  # Theme D field chrome: required fields carry a marker, and key fields carry
  # help text under them (Contentful-style).
  describe "field chrome (modernization D)" do
    test "title and slug are marked required, and SEO fields have help text",
         %{conn: conn} do
      page = draft_page(%{title: "Chrome"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The required marker (an aria-hidden "*") carries a "Required" tooltip.
      assert html =~ ~s(title="Required")
      # The required attribute is on the title input itself.
      assert html =~ ~r/name="form\[title\]"[^>]*\srequired|\srequired[^>]*name="form\[title\]"/

      # Settings-tab fields (present in the DOM even under the Preview tab) carry
      # their help text.
      assert html =~ "The snippet shown under the title in search results"
      assert html =~ "The preferred URL"
    end

    test "a post's excerpt carries help text", %{conn: conn} do
      post = draft_post(%{title: "Excerpted"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "A short summary shown in listings"
    end
  end

  describe "/editor/trash" do
    test "editors are redirected away", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               conn |> log_in(authed_user(:editor)) |> live(~p"/editor/trash")
    end

    test "admin sees trashed content and restores it", %{conn: conn} do
      page = draft_page(%{title: "TrashedPage"})
      admin = authed_user(:admin)
      :ok = CMS.destroy_page(page, actor: admin)

      # Soft-deleted: hidden from the normal listing, visible in trash.
      refute Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/trash")
      assert html =~ "TrashedPage"

      lv |> element("button[phx-click='restore'][phx-value-id='#{page.id}']") |> render_click()

      # Gone from trash, back in the main listing.
      refute render(lv) =~ "TrashedPage"
      assert Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))
    end

    # #167: admins can permanently delete a single trashed item (not just empty all).
    test "admin permanently deletes a single trashed item", %{conn: conn} do
      page = draft_page(%{title: "PurgeOne"})
      admin = authed_user(:admin)
      :ok = CMS.destroy_page(page, actor: admin)

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/trash")
      assert html =~ "PurgeOne"
      assert html =~ "Delete permanently"

      lv |> element("button[phx-click='purge'][phx-value-id='#{page.id}']") |> render_click()

      # Hard-deleted: gone from trash AND not back in the listing (i.e. not just
      # restored).
      refute render(lv) =~ "PurgeOne"
      refute Enum.any?(CMS.list_pages!(authorize?: false), &(&1.id == page.id))
    end

    test "empty trash asks for confirmation, then permanently deletes everything", %{conn: conn} do
      page = draft_page(%{title: "PurgeMe"})
      admin = authed_user(:admin)
      :ok = CMS.destroy_page(page, actor: admin)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/trash")

      # First click only opens the guard; nothing is purged yet.
      confirm_html = lv |> element("button[phx-click='request_empty']") |> render_click()
      assert confirm_html =~ "This can&#39;t be undone"
      assert Enum.any?(CMS.list_trashed_pages!(authorize?: false), &(&1.id == page.id))

      # Confirming queues the job that backs up first (#2228): nothing is
      # deleted until the backup is held, and the page says so.
      html = lv |> element("button[phx-click='confirm_empty']") |> render_click()
      assert html =~ "Empty trash is waiting for a backup of the database."
      assert Enum.any?(CMS.list_trashed_pages!(authorize?: false), &(&1.id == page.id))

      assert_enqueued(
        worker: KilnCMS.Backups.Before.OperationWorker,
        args: %{"operation" => "empty_trash", "actor_id" => admin.id}
      )

      refute has_element?(lv, "button[phx-click='request_empty']")
    end

    # About ROLE-gating, so both users are on the Everything preset: a new
    # account starts on Essentials, which draws no configure items for anyone,
    # and the editor's refute would then pass whatever the role gate did. The
    # lookups are scoped to the sidebar.
    test "the trash link is shown to admins only", %{conn: conn} do
      everything = fn user ->
        {:ok, _} = KilnCMS.Accounts.set_nav_preset(user, :everything, actor: user)
        user
      end

      {:ok, editor_lv, _html} =
        conn |> log_in(everything.(authed_user(:editor))) |> live(~p"/editor")

      assert has_element?(editor_lv, "aside #nav-preset-switch", "Show essentials")
      refute has_element?(editor_lv, ~s(aside a.side-link[href="/editor/trash"]))

      {:ok, admin_lv, _html} =
        build_conn() |> log_in(everything.(authed_user(:admin))) |> live(~p"/editor")

      assert has_element?(admin_lv, ~s(aside a.side-link[href="/editor/trash"]))
    end
  end

  describe "who's editing (presence)" do
    test "a lone editor sees no presence roster", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      refute render(lv) =~ ~r"\d+ editing"
    end

    test "the roster shows a count and display names, not emails (#214)", %{conn: _conn} do
      page = draft_page()
      user_a = authed_user(:editor)
      user_b = authed_user(:editor)

      # Give user_b a display name; the roster must show it, not their email.
      Ash.update!(Ash.Changeset.for_update(user_b, :update_profile, %{name: "Bob Editor"}),
        authorize?: false
      )

      local_b = user_b.email |> to_string() |> String.split("@") |> hd()

      {:ok, lv_a, _html} =
        build_conn() |> log_in(user_a) |> live(~p"/editor/content/page/#{page.id}")

      refute render(lv_a) =~ ~r"\d+ editing"

      {:ok, _lv_b, _html} =
        build_conn() |> log_in(user_b) |> live(~p"/editor/content/page/#{page.id}")

      # lv_a receives the presence_diff and re-renders with both editors.
      html = render(lv_a)
      assert html =~ "2 editing"
      # user_b appears in their avatar's tooltip by display name…
      assert html =~ "Bob Editor"
      # …and never by their email local-part.
      refute html =~ local_b
    end
  end

  describe "image block picker" do
    # #154: the featured image uses the searchable media picker, not a <select>.
    test "selects the featured image via the media picker", %{conn: conn} do
      media = Ash.Seed.seed!(MediaItem, %{filename: "feat.jpg", url: "/uploads/feat"})
      page = draft_page(%{title: "FeatPage"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ "Choose from library"

      lv |> element("button[phx-click='open_featured_picker']") |> render_click()

      lv
      |> element("button[phx-click='pick_image'][phx-value-id='#{media.id}']")
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      assert CMS.get_page!(page.id, authorize?: false).featured_image_id == media.id
    end

    # The picker window holds only the 500 most recent images; a featured image
    # older than that still shows in Settings, with its Remove link.
    test "shows a featured image older than the picker window", %{conn: conn} do
      old =
        Ash.Seed.seed!(MediaItem, %{
          filename: "melissa.jpg",
          url: "/uploads/melissa",
          inserted_at: DateTime.add(DateTime.utc_now(), -365, :day)
        })

      Ash.Seed.seed!(
        MediaItem,
        for(i <- 1..500, do: %{filename: "recent-#{i}.jpg", url: "/uploads/recent-#{i}"})
      )

      page = draft_page(%{title: "OldFeat", featured_image_id: old.id})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ "melissa.jpg"
      assert has_element?(lv, "button[phx-click='clear_featured']")

      lv |> element("button[phx-click='clear_featured']") |> render_click()
      refute has_element?(lv, "button[phx-click='clear_featured']")
    end

    test "picking a library image sets the block's url and media_id", %{conn: conn} do
      media = Ash.Seed.seed!(MediaItem, %{filename: "x.jpg", url: "/uploads/x"})

      page =
        draft_page(%{
          blocks: KilnCMS.TypedFixtures.typed_blocks([%{type: :image, content: "", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Open the picker for the single image block (addressed by its stable id),
      # then pick the seeded image.
      lv |> element("button[phx-click='open_picker']") |> render_click()

      lv
      |> element("button[phx-click='pick_image'][phx-value-id='#{media.id}']")
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.content == "/uploads/x"
      assert block.data["media_id"] == media.id
    end

    # Regression for #169: the picker is a labeled modal dialog with a focus trap.
    test "the picker exposes dialog semantics and a focus trap", %{conn: conn} do
      page =
        draft_page(%{
          blocks: KilnCMS.TypedFixtures.typed_blocks([%{type: :image, content: "", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      picker =
        lv |> element("button[phx-click='open_picker']") |> render_click()

      assert picker =~ ~s(role="dialog")
      assert picker =~ ~s(aria-modal="true")
      assert picker =~ ~s(aria-labelledby="image-picker-dialog-title")
      assert picker =~ ~s(id="image-picker-dialog-title")
      assert picker =~ ~s(phx-hook="FocusTrap")
    end

    test "opens as a right-side drawer with a mode-aware title (Theme D)", %{conn: conn} do
      page =
        draft_page(%{
          blocks: KilnCMS.TypedFixtures.typed_blocks([%{type: :image, content: "", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Filling an existing image block → "Choose an image", anchored to the right.
      picker = lv |> element("button[phx-click='open_picker']") |> render_click()
      assert picker =~ "Choose an image"

      assert picker =~
               ~r/id="image-picker-dialog"[^>]*inset-y-0 right-0|inset-y-0 right-0[^>]*id="image-picker-dialog"/s

      # Chrome "Media library" opens the drawer to insert a new image block.
      inserting = lv |> element("button[phx-click='open_media_browser']") |> render_click()
      assert inserting =~ "Insert an image"
    end
  end

  describe "block inserter (slash menu)" do
    test "menu lists an option for every registered block type", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      html = render(lv)

      for type <- Map.keys(KilnCMS.Blocks.registry()) do
        assert has_element?(
                 lv,
                 "button[data-inserter-item][phx-value-type='#{type}']"
               ),
               "expected an inserter option for #{type}"
      end

      # Rendered as an accessible listbox the JS hook drives.
      assert html =~ ~s(role="listbox")
      assert html =~ ~s(phx-hook="BlockInserter")
    end

    test "selecting an option inserts a block sub-form into the editor", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      refute has_element?(lv, "button[phx-click='remove_block']")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='heading']")
      |> render_click()

      assert has_element?(lv, "button[phx-click='remove_block']")
    end

    test "an inserted block persists on save", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # `divider` has no required fields, so it round-trips through save unedited.
      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='divider']")
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert to_string(block.type) == "divider"
    end
  end

  # Modernization B2: blocks can be inserted inline (at a gap), not only appended.
  # The insert anchor is a stable block id, resolved to a live position at action
  # time, so a divider lands in the right gap even after a reorder.
  describe "inline block insertion (modernization B2)" do
    setup %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "A", order: 0},
              %{type: :heading, content: "B", order: 1}
            ])
        })

      [a, b] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      %{lv: lv, page: page, a: a, b: b}
    end

    defp block_types_after_save(page) do
      page.id
      |> then(&CMS.get_page!(&1, authorize?: false))
      |> blocks_legacy()
      |> Enum.map(&to_string(&1.type))
    end

    test "inserting after a block lands it in that gap", %{lv: lv, page: page, a: a} do
      render_hook(lv, "add_block", %{"type" => "divider", "after" => a.id})
      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["heading", "divider", "heading"]
    end

    test "inserting at the start prepends", %{lv: lv, page: page} do
      render_hook(lv, "add_block", %{"type" => "divider", "after" => "start"})
      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["divider", "heading", "heading"]
    end

    test "inserting after the last block appends", %{lv: lv, page: page, b: b} do
      render_hook(lv, "add_block", %{"type" => "divider", "after" => b.id})
      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["heading", "heading", "divider"]
    end

    test "with no anchor, appends (backward compatible)", %{lv: lv, page: page} do
      render_hook(lv, "add_block", %{"type" => "divider"})
      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["heading", "heading", "divider"]
    end

    test "insert-after-id lands correctly even after a reorder", %{lv: lv, page: page, a: a} do
      # A co-editor reorders to [B, A]; inserting after A (by id) must still land
      # right after A — now at index 1 — not at the stale position 0.
      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      render_hook(lv, "add_block", %{"type" => "divider", "after" => a.id})
      lv |> form("#page-editor") |> render_submit()

      blocks =
        CMS.get_page!(page.id, authorize?: false) |> blocks_legacy()

      assert Enum.map(blocks, &to_string(&1.type)) == ["heading", "heading", "divider"]
      assert Enum.map(blocks, & &1.content) == ["B", "A", nil]
    end

    test "an unknown anchor id falls back to appending, no crash", %{lv: lv, page: page} do
      render_hook(lv, "add_block", %{"type" => "divider", "after" => "no-such-id"})
      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["heading", "heading", "divider"]
    end

    test "each block renders an inline inserter anchored to its id", %{lv: lv, a: a, b: b} do
      # A compact inline inserter per block (anchor = that block's id) plus a
      # top "insert at start" inserter; only the main inserter owns the / shortcut.
      assert has_element?(lv, "##{"insert-after-#{a.id}"}")
      assert has_element?(lv, "##{"insert-after-#{b.id}"}")
      assert has_element?(lv, "#insert-start")

      html = render(lv)
      assert html =~ ~s(data-inserter-global="true")
      # The inline option carries the anchor so add_block inserts at that gap.
      assert has_element?(
               lv,
               "#insert-after-#{a.id} button[data-inserter-item][phx-value-after='#{a.id}']"
             )
    end

    test "clicking an inline inserter option inserts at that gap", %{lv: lv, page: page, a: a} do
      lv
      |> element("#insert-after-#{a.id} button[data-inserter-item][phx-value-type='divider']")
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      assert block_types_after_save(page) == ["heading", "divider", "heading"]
    end
  end

  # Modernization B: the hover block toolbar's Duplicate action copies a block's
  # content into a fresh block dropped right after it (by stable id, new ids).
  describe "duplicate block (modernization B)" do
    test "duplicating a block inserts a copy right after it with a new id",
         %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "A", order: 0},
              %{type: :heading, content: "B", order: 1}
            ])
        })

      [a, _b] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "duplicate_block", %{"bid" => a.id})
      lv |> form("#page-editor") |> render_submit()

      blocks = blocks_legacy(CMS.get_page!(page.id, authorize?: false))

      # The copy lands between A and B with the same content...
      assert Enum.map(blocks, & &1.content) == ["A", "A", "B"]
      # ...but is a distinct block (three unique ids, the original A preserved).
      ids = Enum.map(blocks, & &1.id)
      assert length(Enum.uniq(ids)) == 3
      assert a.id in ids
    end

    test "an unknown block id is a no-op", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([%{type: :heading, content: "Solo", order: 0}])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "duplicate_block", %{"bid" => "no-such-id"})
      lv |> form("#page-editor") |> render_submit()

      assert [%{content: "Solo"}] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    test "each block's chrome wires a Duplicate control", %{conn: conn} do
      page =
        draft_page(%{
          blocks: KilnCMS.TypedFixtures.typed_blocks([%{type: :heading, content: "X", order: 0}])
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(phx-click="duplicate_block")
    end
  end

  # Modernization C: the Preview tab is a launch point for visual editing — each
  # rendered block offers an "Edit" jump into the in-context editor focused on it.
  describe "click-to-edit preview (modernization C)" do
    test "each preview block deep-links into the in-context editor focused on it",
         %{conn: conn} do
      page =
        draft_page(%{
          slug: "click-me",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "Clickable", order: 0}
            ])
        })

      [block] = blocks_legacy(page)

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The block still renders in the preview, now with a per-block Edit link that
      # focuses that block in the visual (in-context) editor.
      assert html =~ "Clickable"
      assert html =~ ~s(href="/editor/site/page/click-me?focus=#{block.id}&amp;locale=en")
      assert html =~ "Hover a block and click Edit"
    end
  end

  # #1760: `form` and `fragment` fell through to the generic "Insert a block"
  # line, and nothing noticed. Every core type is held to a real description
  # here, so the next block added to `KilnCMS.Blocks` can't slip past either.
  # Plugin blocks are left out: `Kiln.Block` has no description to show.
  describe "block picker descriptions" do
    test "every core block type has its own description" do
      generic = KilnCMSWeb.ContentEditorLive.block_description("no-such-block")

      for type <- KilnCMS.Blocks.core_types() do
        description = KilnCMSWeb.ContentEditorLive.block_description(to_string(type))

        assert description != generic,
               "the #{type} block shows the generic #{inspect(generic)} in the picker"
      end
    end
  end

  describe "media library browser (editor chrome)" do
    test "opening from chrome and picking inserts a new image block", %{conn: conn} do
      media = Ash.Seed.seed!(MediaItem, %{filename: "hero.jpg", url: "/uploads/hero"})
      # Start with no blocks at all — the browser is reachable without one.
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Reachable from the editor chrome (not a per-block button).
      lv |> element("button[phx-click='open_media_browser']") |> render_click()

      lv
      |> element(
        "button[phx-click='pick_image'][phx-value-index='new'][phx-value-id='#{media.id}']"
      )
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert to_string(block.type) == "image"
      assert block.content == "/uploads/hero"
      assert block.data["media_id"] == media.id
    end

    # #1782: a library pick dropped the alt text the editor had already written
    # on the media item, and the publish gate then asked for it again.
    test "a library pick carries the item's alt text into the new block", %{conn: conn} do
      media =
        Ash.Seed.seed!(MediaItem, %{
          filename: "kiln.jpg",
          url: "/uploads/kiln",
          alt: "A loaded kiln at dawn"
        })

      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element("button[phx-click='open_media_browser']") |> render_click()

      lv
      |> element(
        "button[phx-click='pick_image'][phx-value-index='new'][phx-value-id='#{media.id}']"
      )
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      [block] = typed_blocks(CMS.get_page!(page.id, authorize?: false))
      assert block.alt == "A loaded kiln at dawn"
      assert block.media_id == media.id
    end

    test "filling an image block seeds a blank alt from the library", %{conn: conn} do
      media =
        Ash.Seed.seed!(MediaItem, %{filename: "k.jpg", url: "/uploads/k", alt: "Glaze tests"})

      page =
        draft_page(%{
          blocks: KilnCMS.TypedFixtures.typed_blocks([%{type: :image, content: "", order: 0}])
        })

      [img] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "open_picker", %{"bid" => img.id})

      render_hook(lv, "pick_image", %{
        "index" => "block",
        "bid" => img.id,
        "id" => media.id,
        "url" => "/uploads/k"
      })

      lv |> form("#page-editor") |> render_submit()

      [block] = typed_blocks(CMS.get_page!(page.id, authorize?: false))
      assert block.url == "/uploads/k"
      assert block.alt == "Glaze tests"
    end

    # The block's own alt is a per-placement description: the library's never
    # overwrites one the editor already typed.
    test "filling an image block keeps an alt the block already has", %{conn: conn} do
      media =
        Ash.Seed.seed!(MediaItem, %{filename: "k2.jpg", url: "/uploads/k2", alt: "Library alt"})

      block_id = Ash.UUID.generate()

      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{id: block_id, type: :image, content: "", data: %{"alt" => "My own"}, order: 0}
            ])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "open_picker", %{"bid" => block_id})

      render_hook(lv, "pick_image", %{
        "index" => "block",
        "bid" => block_id,
        "id" => media.id,
        "url" => "/uploads/k2"
      })

      lv |> form("#page-editor") |> render_submit()

      [block] = typed_blocks(CMS.get_page!(page.id, authorize?: false))
      assert block.url == "/uploads/k2"
      assert block.alt == "My own"
    end

    test "searching filters the browser grid", %{conn: conn} do
      keep = Ash.Seed.seed!(MediaItem, %{filename: "mountain.jpg", url: "/uploads/mountain"})
      drop = Ash.Seed.seed!(MediaItem, %{filename: "ocean.jpg", url: "/uploads/ocean"})
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element("button[phx-click='open_media_browser']") |> render_click()

      html =
        lv |> form("#media-browser-filter", %{q: "mountain"}) |> render_change()

      assert html =~ "phx-value-id=\"#{keep.id}\""
      refute html =~ "phx-value-id=\"#{drop.id}\""
    end
  end

  describe "field locks (collaborative field focus)" do
    alias KilnCMS.Collab.FieldLock
    alias KilnCMS.Test.FieldLockHolder
    alias KilnCMSWeb.Presence

    test "focusing a field takes its lock; leaving it lets go", %{conn: conn} do
      page = draft_page()
      topic = Presence.topic("page", page.id)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv_pid = lv.pid
      lv |> element(~s(input[name="form[title]"])) |> render_focus()
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^lv_pid}}}, 5_000

      lv |> element(~s(input[name="form[title]"])) |> render_blur()
      assert_receive {:field_locks, ^topic, locks} when not is_map_key(locks, "title"), 5_000
      assert FieldLock.locks(topic) == %{}
    end

    test "renders a badge for a field another session holds, and clears it", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      topic = Presence.topic("page", page.id)
      {holder, :ok} = FieldLockHolder.hold(topic, "title")

      # Scope to the badge's title — a bare "bob" also matches unrelated
      # markup (e.g. the inserter's `role="combobox"`).
      assert render(lv) =~ "bob is editing"

      FieldLockHolder.release(holder, "title")
      refute render(lv) =~ "bob is editing"
    end

    test "soft-locks a field (readonly + ring) while another session holds it", %{conn: conn} do
      page = draft_page()

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      refute html =~ "ring-warning"

      topic = Presence.topic("page", page.id)
      {holder, :ok} = FieldLockHolder.hold(topic, "title")
      locked = render(lv)
      assert locked =~ "ring-warning"
      assert locked =~ "readonly"

      # Releases automatically when they leave the field.
      FieldLockHolder.release(holder, "title")
      refute render(lv) =~ "ring-warning"
    end

    # #140: rich-text blocks participate in the same collaborative locking as the
    # title/slug/DSL inputs (the TipTap editor acquires on focus via its hook),
    # and the host carries `data-locked` so the hook makes the editor read-only.
    test "soft-locks a rich-text block while another session holds it", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>hi</p>", order: 0}
            ])
        })

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      refute html =~ "ring-warning"
      refute html =~ ~s(data-locked="true")

      [_, field] = Regex.run(~r/data-lock-field="([^"]+)"/, html)
      topic = Presence.topic("page", page.id)
      {holder, :ok} = FieldLockHolder.hold(topic, field)

      locked = render(lv)
      assert locked =~ "ring-warning"
      assert locked =~ "bob is editing"
      assert locked =~ ~s(data-locked="true")

      FieldLockHolder.release(holder, field)
      unlocked = render(lv)
      refute unlocked =~ "ring-warning"
      refute unlocked =~ ~s(data-locked="true")
    end

    test "first come, first served: a field this session holds is refused to a later one",
         %{conn: conn} do
      page = draft_page()
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element(~s(input[name="form[title]"])) |> render_focus()

      topic = Presence.topic("page", page.id)
      user_id = user.id
      assert {_holder, {:held, %{user_id: ^user_id}}} = FieldLockHolder.hold(topic, "title")

      # Still ours: no ring, no readonly for us.
      refute render(lv) =~ "ring-warning"
    end

    # What the page sends again after a reconnect is not the person typing.
    test "a change takes a lapsed lock again, one sent again by the page does not",
         %{conn: conn} do
      page = draft_page()
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/page/#{page.id}")
      lv |> element(~s(input[name="form[title]"])) |> render_focus()

      topic = Presence.topic("page", page.id)
      KilnCMS.Collab.FieldLock.release(topic, "title", lv.pid)
      change = %{"_target" => ["form", "title"], "form" => %{"title" => "Typed"}}
      held = fn -> Map.has_key?(:sys.get_state(lv.pid).socket.assigns.field_locks, "title") end

      KilnCMS.Test.Eventually.eventually(fn -> not held.() end)
      render_hook(lv, "validate", Map.put(change, "_resent", "true"))
      refute Map.has_key?(KilnCMS.Collab.FieldLock.locks(topic), "title")

      render_hook(lv, "validate", change)
      KilnCMS.Test.Eventually.eventually(held)
    end

    test "clicking a locked field opens the takeover dialog with the activity line",
         %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      topic = Presence.topic("page", page.id)
      {_holder, :ok} = FieldLockHolder.hold(topic, "title")
      refute render(lv) =~ "takeover-dialog"

      # The wrapper around the readonly input carries the click.
      html =
        lv
        |> element(~s(div[phx-click="ask_takeover"][phx-value-field="title"]))
        |> render_click()

      assert html =~ "takeover-dialog"
      assert html =~ "Take over “Title” from bob?"
      # The holder just acquired: that counts as a keystroke.
      assert html =~ "bob is typing right now."
      assert html =~ "what they had typed is saved first"

      # Cancel closes it.
      refute render_click(lv, "cancel_takeover", %{}) =~ "takeover-dialog"

      # The badge is the keyboard route to the same dialog.
      html =
        lv
        |> element(~s(button[phx-click="ask_takeover"][phx-value-field="title"]))
        |> render_click()

      assert html =~ "takeover-dialog"
    end

    test "a click on a free field is just a click", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      refute render_click(lv, "ask_takeover", %{"field" => "title"}) =~ "takeover-dialog"
    end

    test "a takeover of a holder that never answers goes through after the flush timeout",
         %{conn: conn} do
      page = draft_page()
      topic = Presence.topic("page", page.id)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv_pid = lv.pid
      {holder, :ok} = FieldLockHolder.hold(topic, "title")
      assert render(lv) =~ "readonly"

      lv
      |> element(~s(button[phx-click="ask_takeover"][phx-value-field="title"]))
      |> render_click()

      # Every wait below is on a message, never on the clock (#2798): a
      # generous bound costs nothing once the message is there, and a loaded
      # suite only ever makes the transfer later.
      flush_ms = Application.fetch_env!(:kiln_cms, FieldLock)[:flush_ms]
      asked_at = System.monotonic_time(:millisecond)
      refute render_click(lv, "confirm_takeover", %{}) =~ "takeover-dialog"

      # The holder was asked to flush — and ignores it.
      assert_receive {:holder, ^holder, {:lock_flush, ^topic, "title"}}, 5_000

      # The lock stops waiting on its own, and not before the flush timeout
      # ran out. (Asserting the holder still has the field at some moment in
      # between would race that timeout on a loaded scheduler.)
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^lv_pid}}}, flush_ms + 5_000
      assert System.monotonic_time(:millisecond) - asked_at >= flush_ms
      assert_receive {:holder, ^holder, {:lock_taken, ^topic, "title", _by}}, 5_000

      # The lock sent `lock_granted` to the LiveView before it broadcast the
      # lock map just received, so it is in the LiveView's mailbox: `render/1`
      # returns only after the LiveView has handled it (and its reload of the
      # record) and the push has reached this process.
      render(lv)
      assert_push_event(lv, "lock_granted", %{field: "title"}, 0)

      unlocked = render(lv)
      refute unlocked =~ "ring-warning"
      refute unlocked =~ ~s(name="form[title]"[^>]*readonly)
    end

    test "a takeover between two editors flushes the holder's pending draft edit first",
         %{conn: conn} do
      page = draft_page(%{title: "Original"})
      topic = Presence.topic("page", page.id)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)

      # The collab prototype is on in test config, and with two editors present
      # only the lowest user id autosaves — so Alice's id sorts first, making
      # her the persister whose pending edit the flush has to land.
      alice = authed_user(:editor, %{name: "Alice", id: low_uuid()})
      bob = authed_user(:editor, %{name: "Bob"})

      {:ok, holder, _html} = conn |> log_in(alice) |> live(~p"/editor/content/page/#{page.id}")
      {:ok, taker, _html} = conn |> log_in(bob) |> live(~p"/editor/content/page/#{page.id}")
      holder_pid = holder.pid
      taker_pid = taker.pid

      # Alice is in the title with an edit queued for autosave (2 s debounce —
      # it has not persisted yet).
      holder |> element(~s(input[name="form[title]"])) |> render_focus()
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^holder_pid}}}, 5_000
      holder |> form("#page-editor", form: %{title: "Flushed by takeover"}) |> render_change()
      assert Ash.get!(Page, page.id, authorize?: false).title == "Original"

      assert render(taker) =~ "Alice is editing"

      taker
      |> element(~s(button[phx-click="ask_takeover"][phx-value-field="title"]))
      |> render_click()

      render_click(taker, "confirm_takeover", %{})

      # Alice's client is asked for whatever sits in its debounce… The lock
      # sent her `lock_flush` before it answered Bob's takeover, so it is in
      # her mailbox: `render/1` returns once she has handled it and the push
      # has reached this process (#3620).
      render(holder)
      assert_push_event(holder, "flush_body", %{field: "title"}, 0)
      # …and answers. The pending autosave persists before the lock moves.
      render_hook(holder, "body_flushed", %{"field" => "title"})
      assert Ash.get!(Page, page.id, authorize?: false).title == "Flushed by takeover"

      # `lock_granted` went to Bob before the lock map below was broadcast, so
      # it waits in his mailbox and `render/1` drains it (#3620).
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^taker_pid}}}, 5_000
      render(taker)
      assert_push_event(taker, "lock_granted", %{field: "title"}, 0)

      # Bob had nothing in flight, so he edits the flushed text, unlocked.
      taken = render(taker)
      refute taken =~ "ring-warning"
      assert taken =~ ~s(value="Flushed by takeover")

      # Alice's title is read-only now, and she is told who has it and that
      # her text is safe.
      displaced = render(holder)
      assert displaced =~ "ring-warning"
      assert displaced =~ "Bob is editing"
      assert displaced =~ "Bob took over “Title”. Your changes are saved."
    end

    # A live document autosaves into its working copy, so a takeover flushes
    # it there as a draft's flushes into its row. Gated on the draft state, the
    # flush left the holder's edit queued, the taker kept the text from mount,
    # and the next save of either met the optimistic lock (#2786).
    test "a takeover on published content flushes the holder's edit into the working copy",
         %{conn: conn} do
      page = draft_page(%{title: "Live", state: :published, published_at: DateTime.utc_now()})
      topic = Presence.topic("page", page.id)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)

      # Alice's id sorts first, so she is the collab persister whose pending
      # autosave the flush has to land (see the draft test above).
      alice = authed_user(:editor, %{name: "Alice", id: low_uuid()})
      {:ok, holder, _html} = conn |> log_in(alice) |> live(~p"/editor/content/page/#{page.id}")

      {:ok, taker, _html} =
        conn
        |> log_in(authed_user(:editor, %{name: "Bob"}))
        |> live(~p"/editor/content/page/#{page.id}")

      holder_pid = holder.pid
      holder |> element(~s(input[name="form[title]"])) |> render_focus()
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^holder_pid}}}, 5_000
      holder |> form("#page-editor", form: %{title: "Flushed live"}) |> render_change()
      assert CMS.get_page!(page.id, authorize?: false).working_title == nil

      taker
      |> element(~s(button[phx-click="ask_takeover"][phx-value-field="title"]))
      |> render_click()

      assert render(taker) =~ "Nothing is lost"
      render_click(taker, "confirm_takeover", %{})
      # Each push is already on its way, as in the draft test above (#3620).
      render(holder)
      assert_push_event(holder, "flush_body", %{field: "title"}, 0)
      render_hook(holder, "body_flushed", %{"field" => "title"})

      taker_pid = taker.pid
      assert_receive {:field_locks, ^topic, %{"title" => %{pid: ^taker_pid}}}, 5_000
      render(taker)
      assert_push_event(taker, "lock_granted", %{field: "title"}, 0)

      # The edit is in the working copy; readers still get the live title.
      saved = CMS.get_page!(page.id, authorize?: false)
      assert saved.working_title == "Flushed live"
      assert saved.title == "Live"

      # Bob had nothing in flight, so he edits the flushed text.
      assert render(taker) =~ ~s(value="Flushed live")

      displaced = render(holder)
      assert displaced =~ "Bob took over “Title”. Your changes are saved."
    end

    # #4025: not only a block's primary field. Every text and number input of a
    # block outside a column, each under its own form name.
    test "every block text input shows who holds it, and frees up", %{conn: conn} do
      blocks = [
        {%{"_type" => "quote", "text" => "Words", "citation" => "Someone"},
         ~w([text] [citation])},
        {%{"_type" => "heading", "text" => "Head"}, ~w([text] [level])},
        {%{"_type" => "image", "url" => "/i.png"}, ~w([url] [alt] [caption])},
        {%{"_type" => "video", "captions_media_id" => Ash.UUID.generate()},
         ~w([url] [title] [caption] [captions_label] [captions_lang])},
        {%{"_type" => "audio"}, ~w([url] [title] [caption])},
        {%{"_type" => "file"}, ~w([title] [description])},
        {%{"_type" => "fragment", "ref" => %{"type" => "page", "id" => Ash.UUID.generate()}},
         ~w([label])},
        {%{
           "_type" => "faq",
           "items" => [
             %{"question" => "Q1", "answer" => "A1"},
             %{"question" => "Q2", "answer" => "A2"}
           ]
         }, ~w([items][0][question] [items][0][answer] [items][1][question] [items][1][answer])},
        {%{"_type" => "gallery", "images" => [%{"url" => "/g.png"}]},
         ~w([title] [images][0][alt] [images][0][caption])}
      ]

      page = draft_page(%{blocks: Enum.map(blocks, &elem(&1, 0))})
      topic = Presence.topic("page", page.id)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      for {{_block, paths}, index} <- Enum.with_index(blocks), path <- paths do
        name = "form[blocks][#{index}]#{path}"
        input = ~s([name="#{name}"][phx-focus="field_focus"][phx-value-field="#{name}"])
        assert has_element?(lv, input), "no lock on #{name}"
        refute has_element?(lv, input <> "[readonly]"), "#{name} is readonly while free"

        {holder, :ok} = FieldLockHolder.hold(topic, name)
        wrapper = ~s(div.relative.ring-2[phx-click="ask_takeover"][phx-value-field="#{name}"])
        assert has_element?(lv, "#{wrapper} #{input}[readonly]"), "#{name} is not held"
        assert has_element?(lv, "#{wrapper} > div > button", "bob"), "no name on #{name}"

        # That input alone, and nothing else to click inside its ring.
        html = LazyHTML.from_fragment(render(lv))
        assert Enum.count(LazyHTML.query(html, ".ring-warning\\/50")) == 1
        assert Enum.count(LazyHTML.query(html, "#{wrapper} button")) == 1

        FieldLockHolder.release(holder, name)
        refute has_element?(lv, input <> "[readonly]"), "#{name} did not free up"
        refute has_element?(lv, wrapper)
      end

      # A checkbox and a select take none.
      assert has_element?(lv, ~s([name="form[blocks][3][loop]"]))
      refute has_element?(lv, ~s([name="form[blocks][3][loop]"][phx-focus]))
      refute has_element?(lv, ~s([name="form[blocks][8][layout]"][phx-focus]))
    end

    test "a citation's focus takes its lock, its blur frees it, a colleague takes it over",
         %{conn: conn} do
      page = draft_page(%{blocks: [%{"_type" => "quote", "text" => "Words"}]})
      topic = Presence.topic("page", page.id)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)
      field = "form[blocks][0][citation]"
      citation = ~s(input[name="#{field}"])

      # Alice's id sorts first: the persister, as in the title's test above.
      alice = authed_user(:editor, %{name: "Alice", id: low_uuid()})
      bob = authed_user(:editor, %{name: "Bob"})
      {:ok, holder, _html} = conn |> log_in(alice) |> live(~p"/editor/content/page/#{page.id}")
      {:ok, taker, _html} = conn |> log_in(bob) |> live(~p"/editor/content/page/#{page.id}")
      holder_pid = holder.pid
      taker_pid = taker.pid

      holder |> element(citation) |> render_focus()
      assert_receive {:field_locks, ^topic, %{^field => %{pid: ^holder_pid}}}, 5_000
      holder |> element(citation) |> render_blur()
      assert_receive {:field_locks, ^topic, locks} when locks == %{}, 5_000

      holder |> element(citation) |> render_focus()
      assert_receive {:field_locks, ^topic, %{^field => %{pid: ^holder_pid}}}, 5_000

      holder
      |> form("#page-editor", form: %{blocks: %{"0" => %{citation: "By Alice"}}})
      |> render_change()

      html =
        taker
        |> element(~s(div[phx-click="ask_takeover"][phx-value-field="#{field}"]))
        |> render_click()

      assert html =~ "Take over “Citation” from Alice?"
      render_click(taker, "confirm_takeover", %{})
      render(holder)
      assert_push_event(holder, "flush_body", %{field: ^field}, 0)
      render_hook(holder, "body_flushed", %{"field" => field})

      assert_receive {:field_locks, ^topic, %{^field => %{pid: ^taker_pid}}}, 5_000
      render(taker)
      assert_push_event(taker, "lock_granted", %{field: ^field}, 0)
      assert has_element?(taker, citation <> ~s{[value="By Alice"]:not([readonly])})
      assert has_element?(holder, citation <> "[readonly]")
      assert render(holder) =~ "Bob took over “Citation”. Your changes are saved."
    end

    # `field_attrs/1` on these would replace the blur that stores their text.
    test "an input inside a column takes no lock and its blur stores the text", %{conn: conn} do
      child = Ash.UUID.generate()

      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "columns",
              "columns" => [
                %{"blocks" => [%{"_type" => "quote", "id" => child, "text" => "Words"}]}
              ]
            }
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      citation = ~s(input[name^="col_child["][name$="[#{child}][citation]"])
      assert has_element?(lv, citation <> ~s([phx-value-field="citation"]))
      refute has_element?(lv, citation <> "[phx-focus]")
      lv |> element(citation) |> render_blur(%{"value" => "Stored"})
      lv |> form("#page-editor") |> render_submit()

      assert [%Ash.Union{value: %{columns: [%{"blocks" => [%{"citation" => "Stored"}]}]}}] =
               CMS.get_page!(page.id, authorize?: false).blocks
    end

    test "a field is named by the last part of its form name" do
      import KilnCMSWeb.ContentEditor.Shared, only: [field_label: 1]

      assert field_label("form[blocks][0][items][1][question]") == "Question"
      assert field_label("form[blocks][0][body]") == "Text block"
      # Whatever a plugin calls the keys of its rows.
      assert field_label("form[blocks][0][rows][1][line2]") == "Line2"
      assert field_label("form[blocks][0][rows][1][unit-price]") == "Unit-price"
    end

    test "the activity line says how active the holder is" do
      import KilnCMSWeb.ContentEditor.Shared, only: [activity_line: 3]

      now = ~U[2026-09-11 12:00:00Z]

      holder = %{
        acquired_at: ~U[2026-09-11 11:48:00Z],
        last_keystroke_at: ~U[2026-09-11 11:59:50Z]
      }

      assert activity_line("Alice", holder, now) == "Alice is typing right now."

      holder = %{holder | last_keystroke_at: ~U[2026-09-11 11:55:00Z]}

      assert activity_line("Alice", holder, now) ==
               "Alice has had this open for 12 minutes but hasn't typed for 5 minutes."

      holder = %{
        acquired_at: ~U[2026-09-11 11:59:20Z],
        last_keystroke_at: ~U[2026-09-11 11:59:20Z]
      }

      assert activity_line("Alice", holder, now) ==
               "Alice has had this open for under a minute but hasn't typed for under a minute."

      holder = %{
        acquired_at: ~U[2026-09-11 09:30:00Z],
        last_keystroke_at: ~U[2026-09-11 11:58:30Z]
      }

      assert activity_line("Alice", holder, now) ==
               "Alice has had this open for 2 hours but hasn't typed for a minute."
    end
  end

  describe "decoupled preview (PubSub)" do
    alias KilnCMSWeb.PreviewLive

    test "renders the current content", %{conn: conn} do
      page =
        draft_page(%{
          title: "PreviewTitle",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "PreviewHeading", order: 0}
            ])
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/preview/page/#{page.id}")

      assert html =~ "PreviewTitle"
      assert html =~ "PreviewHeading"
    end

    test "updates live when a preview event is broadcast", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/preview/page/#{page.id}")

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        PreviewLive.topic("page", page.id),
        {:preview_update,
         %{title: "LiveTitle", blocks: [%{type: "heading", content: "LiveBlock"}]}}
      )

      html = render(lv)
      assert html =~ "LiveTitle"
      assert html =~ "LiveBlock"
    end

    test "the editor broadcasts preview updates on change while a window is open", %{conn: conn} do
      page = draft_page()
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic("page", page.id))
      # Simulate an open pop-out window (PreviewLive tracks itself like this).
      KilnCMSWeb.Presence.track_preview(self(), "page", page.id)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> form("#page-editor", form: %{title: "Broadcasted"}) |> render_change()

      assert_receive {:preview_update, %{title: "Broadcasted"}}, 2_000
    end

    # Audit P-M2: without an open preview window there's nobody to receive the
    # payload, so the editor skips building/broadcasting it per keystroke.
    test "no preview broadcast is built when no window is open", %{conn: conn} do
      page = draft_page()
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic("page", page.id))

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> form("#page-editor", form: %{title: "Unheard"}) |> render_change()

      refute_receive {:preview_update, _}, 100
    end

    # Regression for #134: the broadcast payload for a rich-text block must carry
    # the rendered HTML (legacy_html), not the empty Portable Text `body` that a
    # primary-field lookup would pick — otherwise the pop-out preview is blank.
    test "broadcast payload carries rich-text HTML, not empty body", %{conn: conn} do
      page =
        draft_page(%{
          title: "RTPage",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>Pop-out RichText</p>", order: 0}
            ])
        })

      Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic("page", page.id))
      KilnCMSWeb.Presence.track_preview(self(), "page", page.id)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> form("#page-editor", form: %{title: "RTPage edited"}) |> render_change()

      assert_receive {:preview_update, %{blocks: blocks}}, 2_000
      assert Enum.any?(blocks, &(&1.type == "rich_text" and &1.content =~ "Pop-out RichText"))
    end

    # #2767: the pop-out payload is rebuilt on every change, so a fragment it
    # does not inline re-blanks in every open pop-out and guest preview.
    test "broadcast payload inlines fragments and carries the video player", %{conn: conn} do
      shared =
        Ash.Seed.seed!(Page, %{
          title: "Shared",
          slug: "ed-shared-#{System.unique_integer([:positive])}",
          state: :published,
          blocks: [%{"_type" => "heading", "text" => "Shared call to action"}]
        })

      page =
        draft_page(%{
          blocks: [
            %{"_type" => "video", "media_id" => Ash.UUID.generate()},
            %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => shared.id}}
          ]
        })

      Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic("page", page.id))
      KilnCMSWeb.Presence.track_preview(self(), "page", page.id)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> form("#page-editor", form: %{title: "Edited"}) |> render_change()

      assert_receive {:preview_update, %{blocks: blocks}}, 2_000
      assert [%{type: "video"}, %{type: "heading", content: "Shared call to action"}] = blocks
    end

    test "renders with public-site fidelity (public shell + prose article)", %{conn: conn} do
      page = draft_page()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/preview/page/#{page.id}")

      # The public layout chrome and prose typography wrap the content, so the
      # preview matches the live site rather than rendering bare blocks.
      assert html =~ "prose"
      assert html =~ "Powered by KilnCMS."
      assert html =~ "Draft preview"
    end

    test "a post preview shows the excerpt", %{conn: conn} do
      post = draft_post(%{title: "PostTitle", excerpt: "A teaser line"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/preview/post/#{post.id}")

      assert html =~ "A teaser line"

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        PreviewLive.topic("post", post.id),
        {:preview_update, %{title: "PostTitle", excerpt: "Updated teaser", blocks: []}}
      )

      assert render(lv) =~ "Updated teaser"
    end
  end

  describe "/editor/content/page/:id (block editor)" do
    test "saves an edited title", %{conn: conn} do
      page = draft_page(%{title: "Old title"})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> form("#page-editor", form: %{title: "New title"}) |> render_submit()

      assert CMS.get_page!(page.id, authorize?: false).title == "New title"
    end

    test "adds a block and persists its content", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element("button[phx-value-type='heading']") |> render_click()

      # Native union member field for a heading is `text` (not legacy `content`).
      lv
      |> form("#page-editor", form: %{blocks: %{"0" => %{text: "A nice heading"}}})
      |> render_submit()

      assert [%{type: :heading, content: "A nice heading"}] =
               blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    test "reorders blocks via the sortable hook and persists the new order", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "A", order: 0},
              %{type: :rich_text, content: "B", order: 1}
            ])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Simulate the Sortable hook pushing the new order (B before A).
      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      lv |> form("#page-editor") |> render_submit()

      assert [%{content: "B"}, %{content: "A"}] =
               blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    # The rich-text host is keyed by the block's stable id (so a reorder keeps the
    # mounted TipTap editor — cursor + undo — alive). Content is pushed via the
    # id-keyed `rich_text_body` event and re-injected on save matched by id, so it
    # follows the block to its new position rather than the stale index.
    test "an edited rich-text block's body follows it through a reorder on save",
         %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "Head", order: 0},
              %{type: :rich_text, content: "<p>seed</p>", order: 1}
            ])
        })

      [_head, rich] = blocks_legacy(page)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # TipTap pushes its document keyed by the block's stable id (the RichText
      # hook does this on every edit) — the rich_text block is at index 1 here.
      render_hook(lv, "rich_text_body", %{
        "id" => rich.id,
        "idx" => "1",
        "doc" => %{
          "type" => "doc",
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "typed here"}]}
          ]
        }
      })

      # Move the rich_text block above the heading, then save.
      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      lv |> form("#page-editor") |> render_submit()

      # The pushed body lands on the rich_text block (now first), matched by id —
      # not by the stale index — and the heading is untouched.
      assert [%{type: :rich_text, content: content}, %{type: :heading, content: "Head"}] =
               blocks_legacy(CMS.get_page!(page.id, authorize?: false))

      assert content =~ "typed here"
    end

    # Guards the decision to keep the legacy_html fallback <input> OUTSIDE the
    # phx-update="ignore" editor host. Its param name is index-based; with the
    # host keyed by stable id, an ignored (frozen) name would swap the two blocks'
    # content on a form submit after a reorder. Outside the ignore host the name
    # re-renders to the live index, so the content follows the blocks correctly.
    test "reordering rich-text blocks doesn't swap their legacy_html on save",
         %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>AAA</p>", order: 0},
              %{type: :rich_text, content: "<p>BBB</p>", order: 1}
            ])
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "reorder", %{"order" => ["1", "0"]})
      lv |> form("#page-editor") |> render_submit()

      assert [%{content: first}, %{content: second}] =
               blocks_legacy(CMS.get_page!(page.id, authorize?: false))

      assert first =~ "BBB"
      assert second =~ "AAA"
    end

    test "a rich_text block's HTML content round-trips through save", %{conn: conn} do
      # TipTap mirrors its HTML into a hidden input (server-rendered value); a
      # save round-trips it. (The live editing itself is browser-verified.)
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>Hi <strong>there</strong></p>", order: 0}
            ])
        })

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The rich_text block renders the TipTap mount + hidden input, not a textarea.
      assert html =~ ~s(phx-hook="RichText")

      lv |> form("#page-editor") |> render_submit()

      assert [%{type: :rich_text, content: "<p>Hi <strong>there</strong></p>"}] =
               blocks_legacy(CMS.get_page!(page.id, authorize?: false))
    end

    # Modernization B3: the in-prose "/" menu is now one coherent command that can
    # both format text and insert a block below. The block-insert path needs the
    # editor host to carry the block's stable id (so the JS can anchor add_block),
    # and the hint reflects the single "/". (The menu behaviour itself is JS and
    # browser-verified; here we assert the server-rendered wiring it depends on.)
    test "the rich_text host carries its block id and the unified slash hint",
         %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>hi</p>", order: 0}
            ])
        })

      [block] = blocks_legacy(page)

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(data-block-id="#{block.id}")
      assert html =~ "Type / to format this text or insert a block below."
    end

    test "the live preview reflects block content and updates on change", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "Original Heading", order: 0}
            ])
        })

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Preview renders the heading block through the typed serializers — i.e.
      # exactly what firing/delivery produces (Kiln v2 preview parity).
      assert html =~ "<h2>Original Heading</h2>"

      html2 =
        lv
        |> form("#page-editor", form: %{blocks: %{"0" => %{text: "Updated Heading"}}})
        |> render_change()

      assert html2 =~ "<h2>Updated Heading</h2>"
    end

    test "the block palette is driven by the typed block registry", %{conn: conn} do
      page = draft_page()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Every registered typed block type is offered (incl. ones never in the old
      # hardcoded palette, e.g. `custom`).
      for type <- ~w(rich_text heading quote image embed divider custom) do
        assert html =~ ~s(phx-value-type="#{type}")
      end
    end

    test "renders DSL-declared fields per block, gated by field-level policy", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :quote, content: "Q", data: %{"citation" => "me"}, order: 0}
            ])
        })

      # An editor sees the quote's text + citation, but NOT the admin-only featured flag.
      {:ok, _lv, editor_html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Native union member fields: form[blocks][0][citation], etc.
      assert editor_html =~ "[citation]"
      refute editor_html =~ "[featured]"

      # An admin additionally sees the featured field.
      {:ok, _lv, admin_html} =
        build_conn() |> log_in(authed_user(:admin)) |> live(~p"/editor/content/page/#{page.id}")

      assert admin_html =~ "[citation]"
      assert admin_html =~ "[featured]"
    end

    test "saves SEO & scheduling fields", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> form("#page-editor",
        form: %{
          seo_title: "Meta Title",
          seo_description: "Meta description",
          canonical_url: "https://example.com/p"
        }
      )
      |> render_submit()

      saved = CMS.get_page!(page.id, authorize?: false)
      assert saved.seo_title == "Meta Title"
      assert saved.seo_description == "Meta description"
      assert saved.canonical_url == "https://example.com/p"
    end

    test "version history lists versions and restore reverts content", %{conn: conn} do
      editor = authed_user(:editor)
      # Create + update through the actions so PaperTrail records versions.
      page =
        CMS.create_page!(%{title: "Original", slug: "hist-#{System.unique_integer([:positive])}"},
          actor: editor
        )

      CMS.update_page!(page, %{title: "Changed"}, actor: editor)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")
      assert html =~ "Version history"

      [create_version | _] =
        CMS.list_page_versions!(actor: editor)
        |> Enum.filter(&(&1.version_source_id == page.id))
        |> Enum.sort_by(& &1.version_inserted_at, DateTime)

      # Scoped to the restore control: each row also carries a compare-picker
      # toggle bound to the same version id (#467).
      lv
      |> element("button[phx-click='restore'][phx-value-version_id='#{create_version.id}']")
      |> render_click()

      # Restore previews first; only the confirm step writes.
      assert CMS.get_page!(page.id, authorize?: false).title == "Changed"
      render_click(lv, "confirm_restore", %{"version_id" => create_version.id})

      assert CMS.get_page!(page.id, authorize?: false).title == "Original"
    end

    test "runs the publish workflow (admin only)", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:admin)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element("button", "Publish now") |> render_click()

      published = CMS.get_page!(page.id, authorize?: false)
      assert published.state == :published
      assert published.published_version_id
    end

    test "editor submits a page for review from the editor", %{conn: conn} do
      page = draft_page()

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv |> element("button", "Submit for review") |> render_click()

      assert CMS.get_page!(page.id, authorize?: false).state == :in_review
    end
  end

  describe "relationship pickers" do
    defp uniq, do: System.unique_integer([:positive])

    test "the editor renders the organization & relationships section", %{conn: conn} do
      post = draft_post()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "Organization &amp; relationships"
      assert html =~ "Category"
      assert html =~ "Tags"
      assert html =~ "Featured image"
      assert html =~ "Related posts"
    end

    test "assigns a category and tags on save", %{conn: conn} do
      post = draft_post()
      cat = Ash.Seed.seed!(Category, %{name: "News", slug: "c-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "elixir", slug: "t-#{uniq()}"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      # The seeded taxonomy appears as options (the featured image is chosen
      # through the media picker modal rather than a <select> — see #154).
      assert html =~ "News"
      assert html =~ "elixir"

      lv
      |> form("#post-editor", form: %{category_id: cat.id, tag_ids: [tag.id]})
      |> render_submit()

      saved = CMS.get_post!(post.id, authorize?: false, load: [:tags])
      assert saved.category_id == cat.id
      assert [%{id: tag_id}] = saved.tags
      assert tag_id == tag.id
    end

    test "an existing tag link is pre-selected in the picker", %{conn: conn} do
      tag = Ash.Seed.seed!(Tag, %{name: "preselected", slug: "t-#{uniq()}"})
      editor = authed_user(:editor)

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      {:ok, _lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # The tag's checkbox is pre-checked even before the user touches the field
      # (so an untouched save won't wipe the link) — #153 replaced the <select>.
      assert html =~
               ~r/<input[^>]*value="#{tag.id}"[^>]*checked|checked[^>]*value="#{tag.id}"/
    end

    test "tags are sectioned by their group, and out-of-scope groups are hidden",
         %{conn: conn} do
      post = draft_post()

      posty =
        Ash.Seed.seed!(TagGroup, %{
          name: "PostThemes",
          slug: "g-#{uniq()}",
          content_types: ["post"]
        })

      pagey =
        Ash.Seed.seed!(TagGroup, %{
          name: "PageThemes",
          slug: "g-#{uniq()}",
          content_types: ["page"]
        })

      Ash.Seed.seed!(Tag, %{name: "postonly", slug: "t-#{uniq()}", tag_group_id: posty.id})
      Ash.Seed.seed!(Tag, %{name: "pageonly", slug: "t-#{uniq()}", tag_group_id: pagey.id})
      Ash.Seed.seed!(Tag, %{name: "loosetag", slug: "t-#{uniq()}"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "PostThemes"
      assert html =~ "postonly"
      assert html =~ "Ungrouped"
      assert html =~ "loosetag"

      # A group scoped to pages has no business on a post.
      refute html =~ "PageThemes"
      refute html =~ "pageonly"
    end

    # Regression guard for the picker's sharpest edge: tags save through
    # `manage_relationship(..., type: :append_and_remove)`, so a checkbox the
    # picker declines to render is a checkbox that isn't submitted — and the
    # link is silently dropped. Narrowing a group's content types must never
    # detach it from content that already carries it.
    test "a tag from a now-out-of-scope group stays attached across a save", %{conn: conn} do
      editor = authed_user(:editor)

      group =
        Ash.Seed.seed!(TagGroup, %{
          name: "WasEverywhere",
          slug: "g-#{uniq()}",
          content_types: []
        })

      tag =
        Ash.Seed.seed!(Tag, %{name: "stickytag", slug: "t-#{uniq()}", tag_group_id: group.id})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      # An admin later narrows the group to pages only.
      CMS.update_tag_group!(group, %{content_types: ["page"]}, authorize?: false)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # Still rendered, still checked — under the "Also attached" fallback.
      assert html =~ "Also attached"

      assert html =~
               ~r/<input[^>]*value="#{tag.id}"[^>]*checked|checked[^>]*value="#{tag.id}"/

      # A save that never touches the tag field must leave the link intact.
      lv |> form("#post-editor", form: %{title: "Retitled"}) |> render_submit()

      saved = CMS.get_post!(post.id, authorize?: false, load: [:tags])
      assert [%{id: kept}] = saved.tags
      assert kept == tag.id
    end

    # `@tags` is loaded once at mount; `record.tags` is refreshed on every
    # autosave. A tag attached AFTER mount (a collaborator, a second tab) is in
    # the record but not `@tags`, so the picker used to render no checkbox for
    # it — and the next save submitted `tag_ids` without it, detaching it
    # (#522). The union of the two must always give an attached tag a control.
    test "a tag attached after mount is not detached on the next save", %{conn: conn} do
      editor = authed_user(:editor)
      post = CMS.create_post!(%{title: "T", slug: "p-#{uniq()}"}, actor: editor)

      # Mount before any tag exists, so the mount-time `@tags` is empty and the
      # picker renders no `tag_ids` field at all.
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # A collaborator attaches a newly-created tag after this mount. Seed the
      # join row directly rather than through `add_tag_ids`: that would bump the
      # post's optimistic `lock_version`, so the editor's autosave below would
      # hit a stale-conflict and never re-fetch — masking the very split the bug
      # needs (fresh `record.tags`, stale `@tags`).
      latecomer = Ash.Seed.seed!(Tag, %{name: "latecomer", slug: "t-#{uniq()}"})

      Ash.Seed.seed!(KilnCMS.CMS.Tagging, %{
        org_id: post.org_id,
        subject_id: post.id,
        tag_id: latecomer.id
      })

      # An edit + autosave re-fetches `record.tags` (now the latecomer) while
      # `@tags` stays the empty mount-time list. The autosave submits no
      # `tag_ids` (the field wasn't rendered), so it leaves the link alone.
      lv |> form("#post-editor", form: %{title: "Edited"}) |> render_change()
      send(lv.pid, :autosave)
      html = render(lv)

      # The latecomer now renders, checked — before the fix, `@tags == []` hid
      # the whole picker body and the tag had no control.
      assert html =~
               ~r/<input[^>]*value="#{latecomer.id}"[^>]*checked|checked[^>]*value="#{latecomer.id}"/

      # A save that never touches the tag field must keep the link.
      lv |> form("#post-editor", form: %{title: "Final"}) |> render_submit()

      saved = CMS.get_post!(post.id, authorize?: false, load: [:tags])
      assert [%{id: kept}] = saved.tags
      assert kept == latecomer.id
    end

    # The rescue section is keyed on the record's PERSISTED tags, not on the
    # live checkbox state. Keying it on the latter meant unchecking a tag there
    # emptied the section, which the empty-section reject then deleted from the
    # DOM — no control left to tick it back on, and the autosave committed the
    # detach.
    test "unchecking an out-of-scope attached tag leaves its checkbox in place",
         %{conn: conn} do
      editor = authed_user(:editor)

      group =
        Ash.Seed.seed!(TagGroup, %{
          name: "PagesOnly",
          slug: "g-#{uniq()}",
          content_types: ["page"]
        })

      orphan =
        Ash.Seed.seed!(Tag, %{name: "orphantag", slug: "t-#{uniq()}", tag_group_id: group.id})

      # A second, in-scope tag so the submitted tag_ids stays a non-nil list.
      keeper = Ash.Seed.seed!(Tag, %{name: "keepertag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [orphan.id, keeper.id]},
          actor: editor
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # Untick the orphan, keeping the other tag ticked.
      html =
        lv
        |> form("#post-editor", form: %{tag_ids: [keeper.id]})
        |> render_change()

      # Still rendered — and now unchecked, so the editor can undo.
      assert html =~ "Also attached"
      assert html =~ ~s(value="#{orphan.id}")

      refute html =~
               ~r/<input[^>]*value="#{orphan.id}"[^>]*checked|checked[^>]*value="#{orphan.id}"/
    end

    # #638. The property the merge verbs buy, and the one `tag_ids` could not
    # express: **removal is bounded by what the picker rendered**.
    #
    # Deliberately constructed so the rescue machinery cannot save it. The tag
    # is attached out of band and this page never re-fetches before saving, so
    # the picker has no control for it — which is exactly the state
    # `append_and_remove` read as "detach me". The sibling test above ("a tag
    # attached after mount…") covers the case where an autosave DOES re-fetch
    # and the union puts a checkbox back; this one covers the gap that was left.
    #
    # The join row is seeded directly rather than through `add_tag_ids` for the
    # reason documented there: the action bumps `lock_version` and the save
    # below would hit a stale-conflict instead of exercising the tag path.
    test "a tag the picker never rendered survives a save (#638)", %{conn: conn} do
      editor = authed_user(:editor)
      keeper = Ash.Seed.seed!(Tag, %{name: "keepertag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [keeper.id]}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      latecomer = Ash.Seed.seed!(Tag, %{name: "latecomertag", slug: "t-#{uniq()}"})

      Ash.Seed.seed!(KilnCMS.CMS.Tagging, %{
        org_id: post.org_id,
        subject_id: post.id,
        tag_id: latecomer.id
      })

      # Straight to Save with no intervening autosave, so nothing re-fetches
      # `record.tags` and the latecomer never gets a checkbox.
      lv |> form("#post-editor", form: %{tag_ids: [keeper.id]}) |> render_submit()

      assert tag_names(post.id) == ["keepertag", "latecomertag"]
    end

    test "an unticked tag that IS rendered is still removed (#638)", %{conn: conn} do
      # The other half: the diff must not become "never remove anything". A tag
      # the picker rendered and the editor unticked has to come off, or the fix
      # for the detach bug is just a different bug.
      editor = authed_user(:editor)
      drop = Ash.Seed.seed!(Tag, %{name: "droptag", slug: "t-#{uniq()}"})
      keeper = Ash.Seed.seed!(Tag, %{name: "keepertag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [drop.id, keeper.id]},
          actor: editor
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      lv |> form("#post-editor", form: %{tag_ids: [keeper.id]}) |> render_submit()

      assert tag_names(post.id) == ["keepertag"]
    end

    test "the picker renders no empty-string sentinel any more (#638)", %{conn: conn} do
      post = draft_post()
      Ash.Seed.seed!(Tag, %{name: "sometag", slug: "t-#{uniq()}"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "sometag"
      refute html =~ ~s(name="form[tag_ids][]" value="")
    end

    test "a page cached across the deploy can still post the old sentinel (#638)",
         %{conn: conn} do
      # Nothing renders `""` now, but a browser holding the previous release's
      # page will submit one. It has to read as "nothing ticked", not as an id —
      # a uuid cast error on save is not something an editor can act on.
      editor = authed_user(:editor)
      tag = Ash.Seed.seed!(Tag, %{name: "staletag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # Not through `form/3`: LiveViewTest validates values against the rendered
      # inputs, and it now REFUSES `""` because no such input exists any more —
      # which is itself the proof the sentinel is gone. The raw event is what a
      # stale browser actually sends.
      render_submit(lv, "save", %{
        "form" => %{"title" => "T", "slug" => post.slug, "tag_ids" => [""]}
      })

      assert tag_names(post.id) == []
    end

    test "a crafted payload cannot smuggle in its own merge verbs (#638)", %{conn: conn} do
      # The rewrite is what bounds a save to the tags this server put on the
      # page, so it must not be skippable by posting the verbs directly. An
      # earlier version passed such params straight through on the theory that
      # they were "already merged".
      editor = authed_user(:editor)
      keeper = Ash.Seed.seed!(Tag, %{name: "keepertag", slug: "t-#{uniq()}"})
      smuggled = Ash.Seed.seed!(Tag, %{name: "smuggledtag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [keeper.id]}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      render_submit(lv, "save", %{
        "form" => %{
          "title" => "T",
          "slug" => post.slug,
          "tag_ids" => [keeper.id],
          "add_tag_ids" => [smuggled.id]
        }
      })

      # The ticks decide, not the smuggled argument.
      assert tag_names(post.id) == ["keepertag"]
    end

    defp tag_names(post_id) do
      post_id
      |> CMS.get_post!(load: [:tags], authorize?: false)
      |> Map.fetch!(:tags)
      |> Enum.map(& &1.name)
      |> Enum.sort()
    end

    # `tags.tag_group_id` is a plain FK with no org component, so a tag can be
    # pointed at a group in another tenant. That group never appears in this
    # org's loaded list, and a tag the picker doesn't render is a tag
    # append_and_remove detaches on the next save — so it has to fall back to
    # Ungrouped rather than vanish.
    test "a tag pointing at another org's group falls back to Ungrouped", %{conn: conn} do
      post = draft_post()

      other_org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "otherorg",
          slug: "otherorg-#{uniq()}",
          status: :active
        })

      foreign_group =
        Ash.Seed.seed!(TagGroup, %{
          name: "ForeignGroup",
          slug: "g-#{uniq()}",
          org_id: other_org.id
        })

      stray =
        Ash.Seed.seed!(Tag, %{
          name: "straytag",
          slug: "t-#{uniq()}",
          tag_group_id: foreign_group.id
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "Ungrouped"
      assert html =~ "straytag"
      assert html =~ ~s(value="#{stray.id}")
    end

    # A section's `open` used to be re-derived per render as `selected_count >
    # 0`. `app.js` only preserves the editor's own <details> toggle while the
    # *server-rendered* value is unchanged, so unticking a group's last tag
    # moved it true→false and the section folded shut under the cursor, hiding
    # the siblings they were about to click (#523). The open set is decided once
    # at mount and must not move for the rest of the session.
    test "a section stays open after its last tag is unticked", %{conn: conn} do
      editor = authed_user(:editor)

      group = Ash.Seed.seed!(TagGroup, %{name: "OpenThemes", slug: "g-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "opentag", slug: "t-#{uniq()}", tag_group_id: group.id})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # The section holds the selection, so it mounts expanded.
      assert tag_section(html, "OpenThemes") =~ ~r/\sopen=/

      # Untick it: the section's contents must still be on screen.
      html = lv |> form("#post-editor", form: %{tag_ids: []}) |> render_change()

      assert tag_section(html, "OpenThemes") =~ ~r/\sopen=/
      assert html =~ "opentag"
    end

    # The mirror image: a section that mounted collapsed must not spring open
    # when a tag inside it is ticked, for the same reason — any server-side flip
    # of `open` overwrites whatever the editor has toggled by hand.
    test "a section stays closed after a tag inside it is ticked", %{conn: conn} do
      editor = authed_user(:editor)

      group = Ash.Seed.seed!(TagGroup, %{name: "ShutThemes", slug: "g-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "shuttag", slug: "t-#{uniq()}", tag_group_id: group.id})

      post = CMS.create_post!(%{title: "T", slug: "p-#{uniq()}"}, actor: editor)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      refute tag_section(html, "ShutThemes") =~ ~r/\sopen=/

      html = lv |> form("#post-editor", form: %{tag_ids: [tag.id]}) |> render_change()

      refute tag_section(html, "ShutThemes") =~ ~r/\sopen=/

      # ...and the tick itself still registers.
      assert html =~ ~r/<input[^>]*value="#{tag.id}"[^>]*checked|checked[^>]*value="#{tag.id}"/
    end

    # The same rule in the opening direction, and the one a save can break: a
    # section already on screen must not be re-judged when the tick it holds
    # becomes persisted. `app.js`'s preservation is skipped on exactly the patch
    # where the server value moves, so a false→true flip would spring open a
    # section the editor had deliberately collapsed.
    test "a section already on screen stays closed once its tag is saved", %{conn: conn} do
      editor = authed_user(:editor)

      group = Ash.Seed.seed!(TagGroup, %{name: "SavedThemes", slug: "g-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "savedtag", slug: "t-#{uniq()}", tag_group_id: group.id})

      post = CMS.create_post!(%{title: "T", slug: "p-#{uniq()}"}, actor: editor)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")
      refute tag_section(html, "SavedThemes") =~ ~r/\sopen=/

      # Tick it and let the autosave persist it — `assign_record/2` reloads the
      # record, so the section now genuinely holds an attached tag.
      lv |> form("#post-editor", form: %{tag_ids: [tag.id]}) |> render_change()
      send(lv.pid, :autosave)
      html = render(lv)

      # The save really landed — otherwise the assertion below proves nothing.
      assert [%{id: saved}] = CMS.get_post!(post.id, authorize?: false, load: [:tags]).tags
      assert saved == tag.id

      refute tag_section(html, "SavedThemes") =~ ~r/\sopen=/
    end

    # The counterweight to the freeze: `@sections` is rebuilt from the reloaded
    # record, so a section can appear mid-session that mount never saw. "Also
    # attached" is the one that matters — it exists so a tag a collaborator hung
    # off an out-of-scope group is visible and undoable before the next
    # append_and_remove save (#522), which a collapsed section undercuts. Growing
    # the open set is safe; only shrinking it is what #523 forbids.
    test "a section that first appears mid-session arrives expanded", %{conn: conn} do
      editor = authed_user(:editor)

      group =
        Ash.Seed.seed!(TagGroup, %{
          name: "PagesOnly",
          slug: "g-#{uniq()}",
          content_types: ["page"]
        })

      post = CMS.create_post!(%{title: "T", slug: "p-#{uniq()}"}, actor: editor)

      # Mount with nothing attached, so no "Also attached" section exists yet.
      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")
      refute html =~ "Also attached"

      # A collaborator attaches a tag from that page-only group. Seeded directly
      # so the post's lock_version doesn't move and the autosave below re-fetches
      # rather than hitting a stale-record conflict.
      late = Ash.Seed.seed!(Tag, %{name: "latetag", slug: "t-#{uniq()}", tag_group_id: group.id})

      Ash.Seed.seed!(KilnCMS.CMS.Tagging, %{
        org_id: post.org_id,
        subject_id: post.id,
        tag_id: late.id
      })

      lv |> form("#post-editor", form: %{title: "Edited"}) |> render_change()
      send(lv.pid, :autosave)
      html = render(lv)

      assert tag_section(html, "Also attached") =~ ~r/\sopen=/
      assert html =~ "latetag"
    end

    # `pickable` and `@sections` are narrowed independently, so "there are tags"
    # and "there is something to show" are two different questions. When every
    # group is scoped to other content types and the record carries none of
    # their tags, the picker used to render a legend and a filter box over
    # nothing — no explanation, and the client-side filter then announced "No
    # tags match that filter." under an untouched box (#524).
    test "an org whose every tag is out of scope gets an explanation, not a blank box",
         %{conn: conn} do
      post = draft_post()

      group =
        Ash.Seed.seed!(TagGroup, %{
          name: "PagesOnly",
          slug: "g-#{uniq()}",
          content_types: ["page"]
        })

      Ash.Seed.seed!(Tag, %{name: "pagetag", slug: "t-#{uniq()}", tag_group_id: group.id})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "No tags are available on this content type"
      refute html =~ "No tags yet."

      # Nothing to filter — but an editor may add a tag from the box (#1805),
      # so it stays, and nothing claims the (empty) filter matched nothing.
      assert html =~ "data-tag-filter-input"
      assert html =~ "Or type a name below to add one."
      refute html =~ "No tags match that filter."
      refute html =~ "data-tag-section"

      # And no sentinel: an empty `tag_ids` with no boxes to tick would read as
      # "detach everything" rather than "the editor cleared the field".
      refute html =~ ~s(name="form[tag_ids][]")
    end

    # The capped mount window (#1149) is exercised by
    # `KilnCMSWeb.EditorTagWindowTest`, which is `async: false` because setting
    # the cap means writing VM-global application env — see its moduledoc.

    # The state is also reachable mid-session, and this is the route most
    # editors take into it: the record's only tag came from a group later scoped
    # to other types, so it renders under "Also attached" — and detaching it
    # empties the last section there is. The picker has to explain itself on that
    # patch too, not just at mount.
    test "detaching the last out-of-scope tag leaves the explanation, not a blank box",
         %{conn: conn} do
      editor = authed_user(:editor)

      group = Ash.Seed.seed!(TagGroup, %{name: "WasEverywhere", slug: "g-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "onlytag", slug: "t-#{uniq()}", tag_group_id: group.id})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      # Narrowed after the fact — the tag is now on the record but its group no
      # longer applies, so it lands in the rescue section.
      CMS.update_tag_group!(group, %{content_types: ["page"]}, authorize?: false)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")
      assert html =~ "Also attached"
      refute html =~ "No tags are available on this content type"

      # Untick and save: with nothing attached, the out-of-scope group
      # contributes nothing, and there is no other section to fall back to.
      lv |> form("#post-editor", form: %{tag_ids: []}) |> render_submit()
      html = render(lv)

      assert CMS.get_post!(post.id, authorize?: false, load: [:tags]).tags == []
      assert html =~ "No tags are available on this content type"
      refute html =~ "Also attached"
      # The box stays for adding a tag (#1805), with no sections under it.
      assert html =~ "data-tag-filter-input"
      refute html =~ "data-tag-section"
    end

    test "an org with no tags at all still says so", %{conn: conn} do
      post = draft_post()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      assert html =~ "No tags yet."
      refute html =~ "No tags are available on this content type"
    end

    # The opening `<details …>` tag of the picker section whose *summary* reads
    # `label` — `open` lives there. Scoped by label rather than by position so
    # another section appearing in the picker can't silently retarget an
    # assertion, and matched only against the summary so a tag sharing a name
    # with a group can't either.
    defp tag_section(html, label) do
      html
      |> String.split("<details")
      |> Enum.find_value(fn chunk ->
        [summary | _] = String.split(chunk, "</summary>", parts: 2)
        [attrs | _] = String.split(summary, ">", parts: 2)

        if attrs =~ "data-tag-section" and String.contains?(summary, label),
          do: "<details" <> attrs
      end)
      |> case do
        nil -> flunk(~s(no tag-picker section whose summary reads "#{label}"))
        tag -> tag
      end
    end

    # The `<summary>` of the picker section with this label — where the
    # "N of M" tick count lives.
    defp tag_section_summary(html, label) do
      html
      |> String.split("<details")
      |> Enum.find_value(fn chunk ->
        [summary | _] = String.split(chunk, "</summary>", parts: 2)
        if summary =~ "data-tag-section" and String.contains?(summary, label), do: summary
      end)
      |> case do
        nil -> flunk(~s(no tag-picker section whose summary reads "#{label}"))
        summary -> summary
      end
    end

    # #528 moved the section skeleton off the render path — it is rebuilt only
    # when the record changes, and only the per-section tick counts follow the
    # live form. This pins the half that could regress silently: a count that
    # stopped following the form would still render a plausible number.
    # (The other half — a tag appearing mid-session still getting a checkbox —
    # is already pinned by the #522 test above.)
    test "a section's tick count follows the checkbox, not the saved record", %{conn: conn} do
      editor = authed_user(:editor)
      tag = Ash.Seed.seed!(Tag, %{name: "counted", slug: "t-#{uniq()}"})
      post = CMS.create_post!(%{title: "T", slug: "p-#{uniq()}"}, actor: editor)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")
      assert tag_section_summary(html, "Ungrouped") =~ "0 of 1"

      # Ticked but NOT saved: the count comes from the form, so it moves now.
      html = lv |> form("#post-editor", form: %{tag_ids: [tag.id]}) |> render_change()

      assert tag_section_summary(html, "Ungrouped") =~ "1 of 1"
    end

    test "unchecking the last tag actually detaches it", %{conn: conn} do
      editor = authed_user(:editor)
      tag = Ash.Seed.seed!(Tag, %{name: "onlytag", slug: "t-#{uniq()}"})

      post =
        CMS.create_post!(%{title: "T", slug: "p-#{uniq()}", tag_ids: [tag.id]}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/post/#{post.id}")

      # Unticking every box submits no `tag_ids` key at all. Since #638 that is
      # read against what the picker RENDERED, so it detaches — where before it
      # needed a hidden sentinel to be distinguishable from "never touched".
      lv |> form("#post-editor", form: %{tag_ids: []}) |> render_submit()

      assert CMS.get_post!(post.id, authorize?: false, load: [:tags]).tags == []
    end

    test "links a related post on save", %{conn: conn} do
      post = draft_post(%{title: "Main"})
      other = draft_post(%{title: "SiblingPost"})

      # Picked through the related-content picker since #2025
      # (`RelatedContentPickerTest`); its hidden inputs post the same param.
      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      lv
      |> form("#post-editor")
      |> render_submit(%{form: %{related_post_ids: [other.id]}})

      saved = CMS.get_post!(post.id, authorize?: false, load: [:related_posts])
      assert [%{id: rel_id}] = saved.related_posts
      assert rel_id == other.id
    end
  end

  describe "generic content route (content-type registry)" do
    test "the content list offers a New button per discovered content type", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")
      assert html =~ "New page"
      assert html =~ "New post"
    end

    test "many content types collapse the New buttons into one dropdown", %{conn: conn} do
      admin = authed_user(:admin)

      for label <- ~w(Recipe Review) do
        CMS.create_type_definition!(
          %{name: "#{String.downcase(label)}#{System.unique_integer([:positive])}", label: label},
          actor: admin
        )
      end

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor")

      # page + post + 2 dynamic types crosses the inline threshold: one
      # disclosure trigger, with the per-type buttons inside the menu still
      # wired to "new".
      assert html =~ "New recipe"

      # #2145: the trigger is a real <button> announcing its collapsed state and
      # the panel it controls, not a styled <summary>.
      doc = LazyHTML.from_fragment(html)
      assert [toggle] = doc |> LazyHTML.query("#content-new-menu > button") |> Enum.to_list()
      assert LazyHTML.attribute(toggle, "id") == ["content-new-menu-toggle"]
      assert LazyHTML.attribute(toggle, "type") == ["button"]
      assert LazyHTML.attribute(toggle, "aria-expanded") == ["false"]
      assert LazyHTML.attribute(toggle, "aria-controls") == ["content-new-menu-list"]

      panel = LazyHTML.query(doc, "#content-new-menu > #content-new-menu-list")
      assert LazyHTML.attribute(panel, "hidden") == [""]

      assert doc
             |> LazyHTML.query("#content-new-menu details, #content-new-menu summary")
             |> Enum.empty?()

      assert doc |> LazyHTML.query("details#content-new-menu") |> Enum.empty?()

      assert {:error, {:live_redirect, %{to: "/editor/content/page/new"}}} =
               lv
               |> element(~s(#content-new-menu button[phx-value-kind="page"]))
               |> render_click()
    end

    test "edits a page via the generic /editor/content/:type/:id route", %{conn: conn} do
      page = draft_page(%{title: "Generic old"})

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The editor heading shows the entry's own title now (Theme A).
      assert html =~ "Generic old"

      lv |> form("#page-editor", form: %{title: "Generic new"}) |> render_submit()
      assert CMS.get_page!(page.id, authorize?: false).title == "Generic new"
    end

    test "edits a post (excerpt field shown) via the generic route", %{conn: conn} do
      post = draft_post()

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/post/#{post.id}")

      # The editor heading shows the entry's own title now (Theme A).
      assert html =~ "A post"
      assert html =~ "Excerpt"
    end

    test "an unknown content type redirects to the content list", %{conn: conn} do
      id = Ecto.UUID.generate()

      assert {:error, {:live_redirect, %{to: "/editor"}}} =
               conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/widget/#{id}")
    end
  end

  # Regression for #133: every authoring LiveView must pass current_user to the
  # layout so the console shell shows the authenticated nav (Sign out + sidebar
  # sections like Media / Your settings) instead of Sign in while the editor
  # works. The per-user screen was relabelled from "Settings" in #1319, so this
  # asks for the link rather than the word.
  describe "header navigation (current_user in layout)" do
    test "content list shows authenticated nav for a signed-in editor", %{conn: conn} do
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert html =~ "Sign out"
      refute html =~ ~r/>\s*Sign in\s*</
      assert html =~ "Media"
      assert has_element?(lv, ~s(aside a.side-link[href="/editor/settings"]), "Your settings")
      # #166: the icon-only theme toggle buttons are labeled.
      assert html =~ ~s(aria-label="Use dark theme")
      assert html =~ ~s(aria-label="Use light theme")
    end

    # The sidebar redesign: the theme switch and the account menu moved into the
    # sidebar, and both rail toggles render (CSS shows one, app.js flips them).
    test "the sidebar carries the rail toggles, theme switch and account menu", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      # Each toggle is on screen only in the state it names, so its static
      # `aria-expanded` is the truth whenever a reader can reach it, and both
      # name the panel they fold.
      assert has_element?(
               lv,
               ~s(aside [data-sidebar-toggle][aria-label="Collapse sidebar"][aria-expanded="true"][aria-controls="console-sidebar"])
             )

      assert has_element?(
               lv,
               ~s(aside [data-sidebar-toggle][aria-label="Expand sidebar"][aria-expanded="false"][aria-controls="console-sidebar"])
             )

      # The id those two point at, and the one the drawer's hamburger already
      # named: a dangling IDREF is worse than no attribute.
      assert has_element?(lv, ~s(aside#console-sidebar))

      assert has_element?(lv, ~s(aside .side-theme button[data-phx-theme="dark"]))
      refute has_element?(lv, ~s(header [data-phx-theme]))
      assert has_element?(lv, ~s(#side-account a[href="/account"]), "Account")
      assert has_element?(lv, ~s(#side-account a[href="/sign-out"]), "Sign out")
      # Each nav link names itself for the rail's tooltip.
      assert has_element?(lv, ~s(aside a.side-link[data-side-tip="Media"]))
    end

    # #1842: two bare "GraphQL" / "JSON:API" links read like open endpoints.
    # One way into the API docs, and the keys page for whoever can mint keys.
    test "the account menu offers the API docs, and API keys only to an admin", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               ~s(#side-account a#account-menu-developers[href="/developers"]),
               "Developers / API docs"
             )

      refute has_element?(lv, ~s(#side-account a[href^="/developers#"]))
      refute has_element?(lv, "#account-menu-api-keys")

      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor")

      assert has_element?(
               lv,
               ~s(#side-account a#account-menu-api-keys[href="/editor/api-keys"]),
               "API keys"
             )
    end

    # #1839: ⌘K hinted at shortcuts and nothing listed them.
    test "the account menu opens a keyboard shortcut list", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               ~s(#side-account button#account-menu-shortcuts[type="button"][popovertarget="keyboard-shortcuts"]),
               "Keyboard shortcuts"
             )

      dialog =
        ~s(#keyboard-shortcuts[popover][role="dialog"][aria-labelledby="keyboard-shortcuts-title"])

      assert has_element?(lv, dialog)
      assert has_element?(lv, "#keyboard-shortcuts-title", "Keyboard shortcuts")

      for action <- ["Open search", "Show this list of shortcuts", "Add a block", "Bold"] do
        assert has_element?(lv, "#keyboard-shortcuts dt", action)
      end

      assert has_element?(lv, "#keyboard-shortcuts kbd", "Ctrl+K")
      assert has_element?(lv, ~s(#keyboard-shortcuts a[href$="docs/editor-shortcuts.md"]))

      assert has_element?(
               lv,
               ~s(#keyboard-shortcuts-close[popovertarget="keyboard-shortcuts"][popovertargetaction="hide"])
             )
    end

    # The mobile drawer's control is a <label> over a checkbox, so nothing about
    # it is implicit: the role, what it controls and its state are all written
    # out (app.js keeps `aria-expanded` current), and the checkbox itself leaves
    # the tab order it was sitting in while announcing nothing.
    test "the drawer's hamburger is a named, stateful control", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               ~s(#kiln-nav-button[role="button"][aria-controls="console-sidebar"][aria-expanded="false"][tabindex="0"])
             )

      assert has_element?(lv, ~s(#kiln-nav-toggle[tabindex="-1"][aria-hidden="true"]))
      assert has_element?(lv, ~s(aside#console-sidebar))
    end

    # #139: ⌘K targets a LiveView `navigate` link (data-phx-link="redirect"), so
    # the jump to search is a client-side navigation, not a full page reload.
    test "renders a client-side navigate target for the search shortcut", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert html =~ ~s(id="cmdk-search-link")
      assert html =~ ~s(data-phx-link="redirect")
      assert html =~ ~s(href="/editor/search")
    end

    test "content editor shows authenticated nav for a signed-in editor", %{conn: conn} do
      page = draft_page(%{title: "NavPage"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ "Sign out"
      refute html =~ ~r/>\s*Sign in\s*</
    end
  end

  # Regression for #170: rich-text blocks must be labeled in the accessibility
  # tree — a named editor surface and a labeled formatting toolbar. (The TipTap
  # contenteditable's own aria-label is applied client-side from data-editor-label.)
  describe "rich-text block accessibility (#170)" do
    test "rich-text block renders group + toolbar semantics and an editor label", %{conn: conn} do
      page =
        draft_page(%{
          title: "A11yPage",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>hi</p>", order: 0}
            ])
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(role="group")
      assert html =~ ~s(aria-label="Rich text block")
      assert html =~ ~s(role="toolbar")
      assert html =~ ~s(aria-label="Text formatting")
      assert html =~ ~s(data-editor-label="Rich text editor")
    end

    # #150 / B3: one coherent "/" — the in-prose hint reflects that it both formats
    # text and inserts a block below, alongside the canvas "Add block" inserter.
    test "the rich-text slash hint reflects the unified / command", %{conn: conn} do
      page =
        draft_page(%{
          title: "SlashPage",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>x</p>", order: 0}
            ])
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ "Type / to format this text or insert a block below."
      assert html =~ "Add block"
    end

    # Regression for #135: a server-driven form replacement (conflict reload)
    # remounts rich-text blocks (new element id) so TipTap reloads from the latest
    # content instead of keeping its phx-update="ignore" editor. The host id is now
    # keyed by the block's stable id + the editor version (a reorder keeps the id
    # so the editor survives; a version bump changes it so it remounts).
    test "rich-text editors remount after a conflict reload", %{conn: conn} do
      editor = authed_user(:editor)

      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :rich_text, content: "<p>hi</p>", order: 0}
            ])
        })

      [block] = blocks_legacy(page)

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")
      assert html =~ "rt-#{block.id}-v0"

      # Someone else saves first → this editor's save is stale → conflict.
      {:ok, _} = CMS.update_page(page, %{title: "Changed elsewhere"}, actor: editor)
      lv |> form("#page-editor") |> render_submit()

      # Reloading bumps the editor version so the rich-text block remounts.
      reloaded = lv |> element("#edit-conflict button", "Reload latest") |> render_click()
      assert reloaded =~ "rt-#{block.id}-v1"
      refute reloaded =~ ~s(id="rt-#{block.id}-v0")
    end

    # Regression for #171: blocks are reorderable without a pointer device.
    test "blocks can be reordered with keyboard move buttons", %{conn: conn} do
      page =
        draft_page(%{
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "First", order: 0},
              %{type: :heading, content: "Second", order: 1}
            ])
        })

      {:ok, lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Move-up on the first block is disabled; move-down is available. Blocks are
      # addressed by their stable id now, so target the first block's card by its
      # stable DOM id rather than a positional phx-value.
      assert html =~ ~r/<button[^>]*phx-value-dir="up"[^>]*disabled/

      moved =
        lv
        |> element(~s(#block-0 button[phx-click="move_block"][phx-value-dir="down"]))
        |> render_click()

      # The new position is announced to screen readers.
      assert moved =~ "Moved block to position 2 of 2"

      # Saving persists the swapped order.
      lv |> form("#page-editor") |> render_submit()
      blocks = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.map(blocks, & &1.content) == ["Second", "First"]
    end

    # Regression for #174: the editor page must have exactly one h1 (the
    # "Edit <kind>" header); the preview-pane title is an h2.
    test "renders a single h1", %{conn: conn} do
      page = draft_page(%{title: "H1Page"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      h1_count = (html |> String.split("<h1") |> length()) - 1
      assert h1_count == 1, "expected exactly one <h1>, found #{h1_count}"
    end

    # #181: the Preview link opens in a new tab safely and warns assistive tech.
    test "the new-tab Preview link is safe and labeled", %{conn: conn} do
      page = draft_page(%{title: "NewTabPage"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~r/target="_blank"[^>]*rel="noopener noreferrer"/
      assert html =~ "(opens in a new tab)"
    end

    # #151: Save and workflow buttons show a loading state while the event runs.
    test "the Save and workflow buttons have loading states", %{conn: conn} do
      page = draft_page(%{title: "LoadingPage"})

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert html =~ ~s(phx-disable-with="Saving…")
      assert html =~ ~s(phx-disable-with="Submitting…")
    end

    # The live preview now lives in the right inspector's Preview tab, which is
    # the default panel (Theme A supersedes the #138 mobile-disclosure layout).
    test "the preview renders in the default Preview inspector tab", %{conn: conn} do
      page =
        draft_page(%{
          title: "PrevPage",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "PrevBlock", order: 0}
            ])
        })

      {:ok, _lv, html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # The Preview tab exists and is selected by default, and the block renders.
      assert html =~ ~s(role="tablist")
      assert html =~ ~s(phx-value-tab="preview")
      assert html =~ "PrevBlock"
      # #152: removing a block asks for confirmation first.
      assert html =~
               ~r/phx-click="remove_block"[^>]*data-confirm|data-confirm[^>]*phx-click="remove_block"/
    end
  end

  describe "status marks in words (the default)" do
    # #1323: the list says in words what the state badge does not — a slug
    # group missing a locale, and the date a pending publish or unpublish
    # happens, with the verb on screen rather than only in a tooltip. No
    # trigram and no pinyin name by default.
    test "a bare draft is marked as missing translations, with no glyph", %{conn: conn} do
      page = draft_page(%{title: "Bare draft"})

      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               ~s(#page-#{page.id} [data-status-mark="untranslated"]),
               "Missing translations"
             )

      refute has_element?(lv, "#page-#{page.id} svg[role=img]")
      refute html =~ "kun · earth"
    end

    test "a scheduled draft says when it publishes", %{conn: conn} do
      page = draft_page(%{scheduled_at: DateTime.add(DateTime.utc_now(), 3, :day)})

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               "#page-#{page.id} span:has(> #scheduled-page-#{page.id})",
               "Publishes"
             )
    end

    test "a fully translated page due to unpublish says so, and nothing is missing",
         %{conn: conn} do
      slug = "wd-#{System.unique_integer([:positive])}"
      horizon = DateTime.add(DateTime.utc_now(), 3, :day)

      [page | _] =
        for locale <- ["en", "fr", "es"] do
          draft_page(%{slug: slug, locale: locale, state: :published, unpublish_at: horizon})
        end

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor")

      assert has_element?(
               lv,
               "#page-#{page.id} span:has(> #unpublish-page-#{page.id})",
               "Unpublishes"
             )

      refute has_element?(lv, "#page-#{page.id} [data-status-mark]")
    end
  end

  describe "status trigram glyphs (opt-in)" do
    # The opt-in composite status glyph (`User.status_marks == :trigrams`) is a
    # trigram: published (bottom line), a variant in every configured locale
    # (middle), a pending scheduled transition (top). The trigram's name is in
    # the accessible label, followed by each bit in words.
    defp trigram_user do
      user = authed_user(:editor)
      {:ok, _} = KilnCMS.Accounts.set_status_marks(user, :trigrams, actor: user)
      user
    end

    test "a bare draft renders as kun (all yin)", %{conn: conn} do
      page = draft_page(%{title: "Bare draft"})

      {:ok, lv, html} = conn |> log_in(trigram_user()) |> live(~p"/editor")

      assert html =~ "kun · earth · not published · translation gaps · no schedule"
      # One or the other, never both.
      refute has_element?(lv, "#page-#{page.id} [data-status-mark]")
    end

    test "published, fully translated and scheduled renders as qian (all yang)", %{conn: conn} do
      slug = "qi-#{System.unique_integer([:positive])}"
      horizon = DateTime.add(DateTime.utc_now(), 3, :day)

      for locale <- ["en", "fr", "es"] do
        draft_page(%{slug: slug, locale: locale, state: :published, unpublish_at: horizon})
      end

      {:ok, _lv, html} = conn |> log_in(trigram_user()) |> live(~p"/editor")

      assert html =~ "qian · heaven · published · translated · scheduled"
    end

    test "published but untranslated and unscheduled renders as zhen", %{conn: conn} do
      draft_page(%{title: "Solo published", state: :published})

      {:ok, _lv, html} = conn |> log_in(trigram_user()) |> live(~p"/editor")

      assert html =~ "zhen · thunder · published · translation gaps · no schedule"
    end
  end

  # Nested-layout container editing (#335): add a columns block, nest child blocks
  # inside its columns, and persist the tree through save.
  describe "columns (nested-layout) block editor" do
    defp add_columns_block(lv) do
      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='columns']")
      |> render_click()
    end

    # The stable id of the (single) columns block currently in the editor DOM.
    defp columns_block_id(lv) do
      [_, id] = Regex.run(~r/data-block-id="([^"]+)"/, render(lv))
      id
    end

    test "columns is offered in the block inserter", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      assert has_element?(lv, "button[data-inserter-item][phx-value-type='columns']")
    end

    test "adding a columns block renders a two-column nested editor", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)

      id = columns_block_id(lv)
      # Two columns, each with an "add block" palette entry per child type.
      assert has_element?(
               lv,
               "button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']"
             )

      assert has_element?(
               lv,
               "button[phx-click='col_add_child'][phx-value-col='1'][phx-value-type='heading']"
             )

      assert has_element?(lv, "button[phx-click='col_add_column'][phx-value-id='#{id}']")
    end

    test "an empty columns block persists on save", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :columns
      assert length(block.data["columns"]) == 2
    end

    test "a nested child block persists with its edited text", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      # Add a heading child to the first column.
      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      # The child now has a stable id; edit its text through the socket-side event.
      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "text",
        "value" => "Nested heading"
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :columns
      assert [%{"blocks" => [child]}, %{"blocks" => []}] = block.data["columns"]
      assert child["_type"] == "heading"
      assert child["text"] == "Nested heading"
    end

    # Reloading a saved page mounts a form whose `blocks` subforms have not been
    # through a `validate` yet: `AshPhoenix.Form.params/1` returned `"blocks" => nil`
    # there, and `inject_children/2` left it, so the next `validate/2` crashed in
    # `AshPhoenix.Form.condense/2`. Every `apply_children/2` caller shares it.
    test "nested child events work on a freshly loaded page, before any form change", %{
      conn: conn
    } do
      page = draft_page(%{blocks: []})
      authed = conn |> log_in(authed_user(:editor))

      {:ok, lv, _html} = live(authed, ~p"/editor/content/page/#{page.id}")
      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "text",
        "value" => "Saved"
      })

      lv |> form("#page-editor") |> render_submit()

      # Fresh mount: no phx-change has happened.
      {:ok, lv, _html} = live(authed, ~p"/editor/content/page/#{page.id}")
      id = columns_block_id(lv)
      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "text",
        "value" => "Edited"
      })

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='1'][phx-value-type='heading']")
      |> render_click()

      # A new child's required `text` starts blank; fill it or the save refuses.
      [new_child_id] =
        Regex.scan(~r/data-child-id="([^"]+)"/, render(lv), capture: :all_but_first)
        |> List.flatten()
        |> Enum.reject(&(&1 == child_id))

      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => new_child_id,
        "field" => "text",
        "value" => "Added"
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))

      assert [%{"blocks" => [%{"text" => "Edited"}]}, %{"blocks" => [%{"text" => "Added"}]}] =
               block.data["columns"]
    end

    # #893. Changing a nested heading's level did nothing: the `<select>` had no
    # `name`, and a form-associated `phx-change` routes through LiveView's
    # `pushInput`, which serializes the form filtered to the changed input's name
    # and scrapes `phx-value-*` off the form rather than the element. With an
    # empty name, neither the chosen level nor the three identifiers arrived.
    #
    # Asserted on the MARKUP, not only through the handler: `render_hook/3` and a
    # hand-built `render_change/2` payload both supply params directly, so they
    # pass just as happily against the nameless select that shipped. The `name`
    # is the thing that makes the browser send anything at all.
    test "the nested heading level select carries its identifiers in its name",
         %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      assert has_element?(
               lv,
               ~s(select[name="col_child[#{id}][#{child_id}][level]"][phx-change="col_update_child"])
             )
    end

    test "changing a nested heading's level persists it", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      # A freshly-added nested heading starts with `text: ""`, and `text` is
      # `required: true` — an empty string casts to `nil` on write
      # (`Ash.Type.String`'s default `allow_empty?: false`), which the nested
      # cast now refuses same as a top-level block always did (#935). Fill it
      # in the way the editor's own nested-child input does, or the submit
      # below fails and this test would be asserting on an unsaved page.
      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "text",
        "value" => "Nested heading"
      })

      # A heading child starts at level 2, so 3 is a real change.
      lv
      |> element(~s(select[name="col_child[#{id}][#{child_id}][level]"]))
      |> render_change(%{"col_child" => %{id => %{child_id => %{"level" => "3"}}}})

      # Reflected in the control, so a reload does not silently revert it.
      assert has_element?(
               lv,
               ~s(select[name="col_child[#{id}][#{child_id}][level]"] option[value="3"][selected])
             )

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert [%{"blocks" => [child]}, %{"blocks" => []}] = block.data["columns"]
      assert child["level"] == 3
    end

    # The select is named outside the `form[...]` namespace so it stays out of
    # the content changeset, the way its sibling inputs are. If it ever lands
    # inside it, the level would be cast as a content attribute.
    test "the level select does not enter the content form's params", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      refute render(lv) =~ ~s(name="form[col_child)
    end

    # `field` arrives from a client event and used to reach a bare `Map.put/3`,
    # so a payload could name a *structural* key. `_type` rewrites the union
    # discriminator: the next save fails its typed cast, and on the autosave
    # path that surfaces as an error with no field to point at, leaving the
    # document unsaveable until the block is deleted.
    test "a field the child's editor does not render is ignored", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      # See the #935 note in "changing a nested heading's level persists it":
      # a freshly-added heading's `text` starts `""`, which now refuses the
      # save (`required: true`), so fill it before exercising the tamper.
      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "text",
        "value" => "Nested heading"
      })

      for bad <- ["_type", "id"] do
        render_hook(lv, "col_update_child", %{
          "id" => id,
          "child" => child_id,
          "field" => bad,
          "value" => "tampered"
        })
      end

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert [%{"blocks" => [child]}, %{"blocks" => []}] = block.data["columns"]
      assert child["_type"] == "heading"
      assert child["id"] == child_id
    end

    # A child with no stored level showed H1 in the select while delivery renders
    # h2 (`Blocks.Heading.clamp/1`'s default). Harmless while the control was
    # inert; a lie once it works, and an editor "confirming" H1 would get h2.
    test "a heading with no usable level shows the level it will publish at",
         %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      # `to_int("")` is 0 — the same value a legacy child with no `level` key
      # produces, and the one that used to leave no option selected so the
      # browser displayed H1 while delivery rendered h2.
      lv
      |> element(~s(select[name="col_child[#{id}][#{child_id}][level]"]))
      |> render_change(%{"col_child" => %{id => %{child_id => %{"level" => ""}}}})

      selector =
        ~s(select[name="col_child[#{id}][#{child_id}][level]"] option[value="2"][selected])

      assert has_element?(lv, selector)

      refute has_element?(
               lv,
               ~s(select[name="col_child[#{id}][#{child_id}][level]"] option[value="1"][selected])
             )
    end

    test "the nested block renders in the live preview", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      add_columns_block(lv)
      id = columns_block_id(lv)

      lv
      |> element("button[phx-click='col_add_child'][phx-value-col='0'][phx-value-type='heading']")
      |> render_click()

      [_, child_id] = Regex.run(~r/data-child-id="([^"]+)"/, render(lv))

      html =
        render_hook(lv, "col_update_child", %{
          "id" => id,
          "child" => child_id,
          "field" => "text",
          "value" => "PreviewNested"
        })

      # The inline preview renders through the typed serializers (columns → grid).
      assert html =~ "PreviewNested"
      assert html =~ "kiln-columns"
    end
  end

  # GEO blocks (#357): faq/how_to item rows are bound inputs normalized from
  # indexed maps; claim edits ride the generic DSL field editor.
  describe "GEO block editing" do
    test "faq, how_to and claim are offered in the block inserter", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      for type <- ~w(faq how_to claim) do
        assert has_element?(lv, "button[data-inserter-item][phx-value-type='#{type}']")
      end
    end

    test "faq rows add, edit and persist through save", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='faq']")
      |> render_click()

      # Add one Q&A row, then type into its bound inputs.
      lv
      |> element("button[phx-click='item_row_add'][phx-value-index='0']")
      |> render_click()

      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{
          "blocks" => %{
            "0" => %{
              "title" => "FAQ",
              "items" => %{"0" => %{"question" => "What?", "answer" => "This."}}
            }
          }
        }
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :faq
      assert block.content == "FAQ"
      assert block.data["items"] == [%{"question" => "What?", "answer" => "This."}]
    end

    test "removing the last faq row clears the stored list", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='faq']")
      |> render_click()

      lv
      |> element("button[phx-click='item_row_add'][phx-value-index='0']")
      |> render_click()

      lv
      |> element("button[phx-click='item_row_remove'][phx-value-index='0'][phx-value-item='0']")
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :faq
      assert block.data["items"] == []
    end

    # #482: the accordion rides the same row editor as faq/how_to, so what needs
    # pinning is that it was actually wired into it (`@row_editor_types` and
    # `@row_fields` are two lists that have to agree) rather than that repeating
    # rows work at all.
    test "accordion panels add, edit and persist through save", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='accordion']")
      |> render_click()

      lv
      |> element("button[phx-click='item_row_add'][phx-value-index='0']")
      |> render_click()

      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{
          "blocks" => %{
            "0" => %{
              "title" => "Specifications",
              "panels" => %{"0" => %{"title" => "Size", "content" => "Large"}}
            }
          }
        }
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :accordion
      assert block.content == "Specifications"
      assert block.data["panels"] == [%{"title" => "Size", "content" => "Large"}]
    end

    test "gallery images are picked, reordered and removed", %{conn: conn} do
      page = draft_page(%{blocks: []})
      [a, b] = for n <- 1..2, do: gallery_media(n)

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='gallery']")
      |> render_click()

      bid = gallery_block_id(lv)

      # Multi-select: two images chosen in one visit to the drawer, and the
      # order they were clicked is the order they land in.
      lv
      |> element("button[phx-click='open_gallery_picker'][phx-value-bid='#{bid}']")
      |> render_click()

      for item <- [b, a], do: lv |> element("button[phx-value-id='#{item.id}']") |> render_click()
      lv |> element("button[phx-click='add_picked_images']") |> render_click()

      lv |> form("#page-editor") |> render_submit()
      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.map(block.data["images"], & &1["media_id"]) == [b.id, a.id]
    end

    test "moving an image down swaps it with the next one", %{conn: conn} do
      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "gallery",
              "id" => Ash.UUID.generate(),
              "images" => [
                %{"url" => "/one.jpg", "alt" => "One"},
                %{"url" => "/two.jpg", "alt" => "Two"}
              ]
            }
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      bid = gallery_block_id(lv)

      lv
      |> element(
        "button[phx-click='gallery_move'][phx-value-bid='#{bid}'][phx-value-item='0'][phx-value-dir='down']"
      )
      |> render_click()

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.map(block.data["images"], & &1["alt"]) == ["Two", "One"]
    end

    # The drag hook reports the new order as previous row indices. A stale or
    # partial order must not delete rows — it is a reorder, not a replace.
    test "a partial drag order appends the rows it did not mention", %{conn: conn} do
      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "gallery",
              "id" => Ash.UUID.generate(),
              "images" => [
                %{"url" => "/one.jpg", "alt" => "One"},
                %{"url" => "/two.jpg", "alt" => "Two"},
                %{"url" => "/three.jpg", "alt" => "Three"}
              ]
            }
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      render_hook(lv, "gallery_reorder", %{"bid" => gallery_block_id(lv), "order" => ["2", "0"]})
      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.map(block.data["images"], & &1["alt"]) == ["Three", "One", "Two"]
    end

    defp gallery_media(n) do
      unique = System.unique_integer([:positive])

      Ash.Seed.seed!(MediaItem, %{
        filename: "g#{n}-#{unique}.jpg",
        url: "/uploads/g#{n}-#{unique}"
      })
    end

    # The gallery editor keys its controls on the block's stable id, which is
    # generated on insert — read it back out of the rendered markup rather than
    # assuming an index.
    defp gallery_block_id(lv) do
      [_, bid] =
        Regex.run(~r/phx-click="open_gallery_picker" phx-value-bid="([^"]+)"/, render(lv))

      bid
    end

    # The one that mattered most: `AshPhoenix.Form.params/1` is only_touched?, so
    # on a form loaded from a saved record a partial `blocks` write deletes every
    # block it does not mention. `pick_image` already guarded against this;
    # the row/gallery buttons did not, and populating a gallery goes through them.
    test "editing one block's rows does not delete the document's other blocks", %{conn: conn} do
      media = gallery_media(1)

      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "heading",
              "id" => Ash.UUID.generate(),
              "text" => "Keep me",
              "level" => 2
            },
            %{"_type" => "gallery", "id" => Ash.UUID.generate(), "images" => []}
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      bid = gallery_block_id(lv)

      lv
      |> element("button[phx-click='open_gallery_picker'][phx-value-bid='#{bid}']")
      |> render_click()

      lv |> element("button[phx-value-id='#{media.id}']") |> render_click()
      lv |> element("button[phx-click='add_picked_images']") |> render_click()
      lv |> form("#page-editor") |> render_submit()

      blocks = blocks_legacy(CMS.get_page!(page.id, authorize?: false))

      assert Enum.map(blocks, & &1.type) == [:heading, :gallery]
      assert Enum.find(blocks, &(&1.type == :heading)).content == "Keep me"
    end

    test "reordering a gallery holding the same image twice keeps both", %{conn: conn} do
      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "gallery",
              "id" => Ash.UUID.generate(),
              "images" => [
                %{"url" => "/same.jpg", "alt" => ""},
                %{"url" => "/same.jpg", "alt" => ""},
                %{"url" => "/other.jpg", "alt" => "Other"}
              ]
            }
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      # Two of these rows are identical maps. Deduping the *rows* rather than the
      # *indices* collapses them into one and then drops both from the tail, so a
      # drag — including a drop in place, which Sortable also reports — silently
      # deletes an image.
      render_hook(lv, "gallery_reorder", %{
        "bid" => gallery_block_id(lv),
        "order" => ["2", "1", "0"]
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert length(block.data["images"]) == 3

      assert Enum.map(block.data["images"], & &1["url"]) == [
               "/other.jpg",
               "/same.jpg",
               "/same.jpg"
             ]
    end

    test "an out-of-range move index is a no-op, not a nil row", %{conn: conn} do
      page =
        draft_page(%{
          blocks: [
            %{
              "_type" => "gallery",
              "id" => Ash.UUID.generate(),
              "images" => [%{"url" => "/one.jpg", "alt" => "One"}]
            }
          ]
        })

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      bid = gallery_block_id(lv)

      # `to_int/1` accepts a negative, and `Enum.at(list, -1)` is the LAST row
      # rather than an error — so an unchecked `from` moves the wrong image, and
      # one past the end writes a `nil` into an `{:array, :map}` the resource
      # refuses to save, wedging the block.
      for {item, dir} <- [{"-1", "down"}, {"5", "up"}] do
        render_click(lv, "gallery_move", %{"bid" => bid, "item" => item, "dir" => dir})
      end

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert Enum.map(block.data["images"], & &1["alt"]) == ["One"]
    end

    test "a claim block persists its citation fields via the DSL editor", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='claim']")
      |> render_click()

      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{
          "blocks" => %{
            "0" => %{
              "text" => "Water is wet.",
              "source_title" => "Src",
              "source_url" => "https://s.example",
              "rating" => ""
            }
          }
        }
      })

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :claim
      assert block.content == "Water is wet."
      assert block.data["source_title"] == "Src"
      assert block.data["source_url"] == "https://s.example"
    end

    test "a newsletter sign-up block persists its fields via the DSL editor (#1870)",
         %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='newsletter_signup']")
      |> render_click()

      # A boolean field's description shows, once, and names its checkbox (#4022).
      [described_by] =
        lv
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("input[type=checkbox][name$='[collect_name]']")
        |> LazyHTML.attribute("aria-describedby")

      assert has_element?(lv, "p##{described_by}", "Also ask for a name.")
      assert length(String.split(render(lv), "Also ask for a name.")) == 2

      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{
          "blocks" => %{
            "0" => %{
              "heading" => "Get the release notes",
              "intro" => "One email per release.",
              "button_label" => "Sign me up",
              "collect_name" => "true"
            }
          }
        }
      })

      lv |> form("#page-editor") |> render_submit()

      assert [%Ash.Union{type: :newsletter_signup, value: block}] =
               CMS.get_page!(page.id, authorize?: false).blocks

      assert block.heading == "Get the release notes"
      assert block.intro == "One email per release."
      assert block.button_label == "Sign me up"
      assert block.collect_name == true
    end

    test "how_to steps persist and render in the preview", %{conn: conn} do
      page = draft_page(%{blocks: []})

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:editor)) |> live(~p"/editor/content/page/#{page.id}")

      lv
      |> element("#block-inserter button[data-inserter-item][phx-value-type='how_to']")
      |> render_click()

      lv
      |> element("button[phx-click='item_row_add'][phx-value-index='0']")
      |> render_click()

      html =
        lv
        |> form("#page-editor")
        |> render_change(%{
          "form" => %{
            "blocks" => %{
              "0" => %{
                "name" => "Brew tea",
                "steps" => %{"0" => %{"name" => "Boil", "text" => "Boil water."}}
              }
            }
          }
        })

      assert html =~ "kiln-howto"

      lv |> form("#page-editor") |> render_submit()

      assert [block] = blocks_legacy(CMS.get_page!(page.id, authorize?: false))
      assert block.type == :how_to
      assert block.content == "Brew tea"
      assert block.data["steps"] == [%{"name" => "Boil", "text" => "Boil water."}]
    end
  end
end
