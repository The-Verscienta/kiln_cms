defmodule KilnCMSWeb.EditorLiveViewsTest do
  @moduledoc """
  The content list's facets, sort and saved views (#1593): each facet narrows
  the list from the URL, the URL round-trips through the form and the chips,
  paging stays exact under every sort, and saved views can be saved, renamed
  and deleted by the people the policy allows.
  """
  use KilnCMSWeb.ConnCase, async: true
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Category
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Post
  alias KilnCMS.CMS.Tag

  @password "password123456"

  defp authed_user(role) do
    email = "views-#{System.unique_integer([:positive])}@example.com"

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

  defp uniq, do: System.unique_integer([:positive])

  defp a_consent(content, kind, org_id \\ Accounts.default_org_id()) do
    Ash.Seed.seed!(KilnCMS.CMS.Consent, %{
      org_id: org_id,
      content_type: "post",
      content_id: content.id,
      kind: kind,
      grantor: "reviewer",
      granted_at: DateTime.utc_now()
    })
  end

  # Every title carries `prefix` so a test can scope the list with `q=` and
  # ignore whatever else the shared sandbox holds.
  defp a_post(prefix, attrs \\ %{}) do
    Ash.Seed.seed!(
      Post,
      Map.merge(%{title: "#{prefix} post #{uniq()}", slug: "vp-#{uniq()}", state: :draft}, attrs)
    )
  end

  defp a_page(prefix, attrs) do
    Ash.Seed.seed!(
      Page,
      Map.merge(%{title: "#{prefix} page #{uniq()}", slug: "vg-#{uniq()}", state: :draft}, attrs)
    )
  end

  defp prefix, do: "vw#{uniq()}"

  # The saved-view bar's Delete button, shown while `view` is the one on screen.
  defp view_bar(view), do: "button[phx-click=delete_view][phx-value-id='#{view.id}']"

  defp visible_ids(html) do
    ~r/id="(?:post|page)-([0-9a-f-]{36})"/
    |> Regex.scan(html)
    |> Enum.map(fn [_, id] -> id end)
  end

  describe "facets" do
    test "author=me lists only the actor's content", %{conn: conn} do
      editor = authed_user(:editor)
      other = authed_user(:editor)
      p = prefix()
      mine = a_post(p, %{author_id: editor.id})
      theirs = a_post(p, %{author_id: other.id})

      {:ok, _lv, html} = conn |> log_in(editor) |> live(~p"/editor?q=#{p}&author=me")

      assert html =~ mine.title
      refute html =~ theirs.title
      assert html =~ "Author: me"
      assert html =~ "1 item"
    end

    test "a named author, a category and a tag each narrow the list", %{conn: conn} do
      editor = authed_user(:editor)
      other = authed_user(:editor)
      p = prefix()
      cat = Ash.Seed.seed!(Category, %{name: "Field notes", slug: "c-#{uniq()}"})
      tag = Ash.Seed.seed!(Tag, %{name: "elixir", slug: "t-#{uniq()}"})

      by_other = a_post(p, %{author_id: other.id})
      in_cat = a_post(p, %{category_id: cat.id})
      tagged = a_post(p)

      Ash.Seed.seed!(KilnCMS.CMS.Tagging, %{
        org_id: tagged.org_id,
        subject_id: tagged.id,
        tag_id: tag.id
      })

      conn = log_in(conn, editor)

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&author=#{other.id}")
      assert visible_ids(html) == [by_other.id]

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&category=#{cat.id}")
      assert visible_ids(html) == [in_cat.id]
      assert html =~ "Category: Field notes"

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&tag=#{tag.id}")
      assert visible_ids(html) == [tagged.id]
      assert html =~ "Tag: elixir"
    end

    test "locale, update-date range, schedule and review health narrow the list",
         %{conn: conn} do
      editor = authed_user(:editor)
      p = prefix()
      now = DateTime.utc_now()

      french = a_post(p, %{locale: "fr"})
      old = a_post(p, %{updated_at: ~U[2024-03-10 12:00:00.000000Z]})
      scheduled = a_post(p, %{scheduled_at: DateTime.add(now, 3, :day)})

      due =
        a_post(p, %{
          state: :published,
          published_at: DateTime.add(now, -40, :day),
          review_after_days: 30
        })

      conn = log_in(conn, editor)

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&locale=fr")
      assert visible_ids(html) == [french.id]

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&from=2024-03-01&to=2024-03-10")
      assert visible_ids(html) == [old.id]

      # `to` is inclusive of its whole day; the day before excludes the row.
      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&from=2024-03-01&to=2024-03-09")
      assert visible_ids(html) == []

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&scheduled=1")
      assert visible_ids(html) == [scheduled.id]

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&health=due")
      assert visible_ids(html) == [due.id]
    end

    test "unpublished changes lists live content whose working copy runs ahead, of every type",
         %{conn: conn} do
      editor = authed_user(:editor)
      p = prefix()
      now = DateTime.utc_now()
      live_row = %{state: :published, published_at: now}

      post = a_post(p, live_row)
      page = a_page(p, live_row)

      CMS.save_post_working_copy!(post, %{title: "#{p} held"}, authorize?: false)
      CMS.save_page_working_copy!(page, %{title: "#{p} held"}, authorize?: false)

      # Live with nothing held, and a draft: neither has changes waiting. Nor
      # does a row that is not published, whatever its stamp says.
      a_post(p, live_row)
      a_post(p)
      a_post(p, %{state: :archived, working_copy_at: now})

      conn = log_in(conn, editor)
      {:ok, lv, html} = live(conn, ~p"/editor?q=#{p}&unpublished_changes=1")
      assert Enum.sort(visible_ids(html)) == Enum.sort([post.id, page.id])

      lv
      |> element("button[aria-label='Remove filter: Published with unpublished changes']")
      |> render_click()

      assert assert_patch(lv) == ~p"/editor?q=#{p}"

      # Publishing the changes takes the row off the list.
      post.id
      |> CMS.get_post!(authorize?: false)
      |> CMS.publish_post_changes!(%{}, authorize?: false)

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&unpublished_changes=1")
      assert visible_ids(html) == [page.id]
    end

    test "the unpublished-changes checkbox patches the URL both ways", %{conn: conn} do
      editor = authed_user(:editor)
      a_post("uc")
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")

      lv |> element("#toggle-filters") |> render_click()
      lv |> form("#content-filter", %{unpublished_changes: "1"}) |> render_change()
      assert assert_patch(lv) == ~p"/editor?unpublished_changes=1"
      assert has_element?(lv, "#content-unpublished-changes-filter[checked]")
      assert has_element?(lv, "#view-unpublished-changes[aria-current=page]")

      lv |> form("#content-filter", %{unpublished_changes: ""}) |> render_change()
      assert assert_patch(lv) == ~p"/editor"
    end

    test "never reviewed and missing consent narrow the list", %{conn: conn} do
      editor = authed_user(:editor)
      p = prefix()

      reviewed = a_post(p, %{last_reviewed_at: DateTime.utc_now()})
      signed_off = a_post(p)
      other_kind = a_post(p)

      a_consent(signed_off, :reviewer_signoff)
      a_consent(other_kind, :licensing)

      # Another site's consent naming this post's id does not clear it here:
      # the consent lookup is tenant-scoped like the list it narrows.
      other_org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "elsewhere",
          slug: "elsewhere-#{uniq()}",
          status: :active
        })

      a_consent(reviewed, :reviewer_signoff, other_org.id)

      conn = log_in(conn, editor)

      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&reviewed=never")
      assert Enum.sort(visible_ids(html)) == Enum.sort([signed_off.id, other_kind.id])
      assert html =~ "Never reviewed"

      # A consent of another kind does not count; the reviewed post has none.
      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&consent_missing=reviewer_signoff")
      assert Enum.sort(visible_ids(html)) == Enum.sort([reviewed.id, other_kind.id])
      assert html =~ "No Reviewer signoff consent"

      # The two combine: never reviewed AND no sign-off.
      {:ok, _lv, html} =
        live(conn, ~p"/editor?q=#{p}&reviewed=never&consent_missing=reviewer_signoff")

      assert visible_ids(html) == [other_kind.id]

      # An unconfigured kind reads as absent rather than listing nothing.
      {:ok, _lv, html} = live(conn, ~p"/editor?q=#{p}&consent_missing=nope&reviewed=sometimes")
      assert length(visible_ids(html)) == 3
    end

    test "values that cannot be valid read as absent", %{conn: conn} do
      editor = authed_user(:editor)
      p = prefix()
      row = a_post(p)

      {:ok, _lv, html} =
        conn
        |> log_in(editor)
        |> live(
          ~p"/editor?q=#{p}&author=nobody&category=x&tag[]=1&locale=xx&from=soon&health=bad&sort=random&scheduled=yes&unpublished_changes=yes"
        )

      assert visible_ids(html) == [row.id]
      refute html =~ "Remove filter: Author"
    end
  end

  describe "the URL round trip" do
    test "the facet panel patches the URL, and a remount restores it", %{conn: conn} do
      editor = authed_user(:editor)
      p = prefix()
      mine = a_post(p, %{author_id: editor.id})
      a_post(p)
      conn = log_in(conn, editor)

      {:ok, lv, _html} = live(conn, ~p"/editor?q=#{p}")

      lv |> element("#toggle-filters") |> render_click()
      assert has_element?(lv, "#toggle-filters[aria-expanded=true]")

      lv |> form("#content-filter", %{author: "me", sort: "title"}) |> render_change()
      path = assert_patch(lv)
      assert path =~ "author=me"
      assert path =~ "sort=title"
      assert path =~ "q=#{p}"

      {:ok, _lv, html} = live(conn, path)
      assert visible_ids(html) == [mine.id]
      assert html =~ ~s(value="title" selected)
    end

    test "a chip removes its facet and keeps the others", %{conn: conn} do
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor?status=draft&author=me")

      lv |> element("button[aria-label='Remove filter: Author: me']") |> render_click()
      assert assert_patch(lv) == ~p"/editor?status=draft"
    end

    test "clearing filters returns to the bare list", %{conn: conn} do
      editor = authed_user(:editor)
      a_post("clr")
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor?status=draft&sort=title")

      lv |> element("button", "Clear filters") |> render_click()
      assert assert_patch(lv) == ~p"/editor"
    end
  end

  describe "paging" do
    # 60 rows across two types: Load more must show each exactly once, in the
    # sort's order, whatever the sort.
    for sort <- ~w(updated published title) do
      test "Load more is exact across types when sorted by #{sort}", %{conn: conn} do
        editor = authed_user(:editor)
        p = prefix()
        base = ~U[2025-01-01 00:00:00.000000Z]

        rows =
          for i <- 1..60 do
            attrs = %{
              title: "#{p} #{String.pad_leading(to_string(rem(i * 37, 61)), 3, "0")}",
              updated_at: DateTime.add(base, i, :minute),
              # Every third row was never published — the nulls sort last.
              published_at: if(rem(i, 3) == 0, do: nil, else: DateTime.add(base, -i, :hour))
            }

            if rem(i, 2) == 0, do: a_post(p, attrs), else: a_page(p, attrs)
          end

        {:ok, lv, html} =
          conn |> log_in(editor) |> live(~p"/editor?q=#{p}&sort=#{unquote(sort)}")

        assert length(visible_ids(html)) == 50
        assert html =~ "60 items"

        html = lv |> element("button", "Load more") |> render_click()
        ids = visible_ids(html)

        assert length(ids) == 60
        assert Enum.uniq(ids) == ids
        refute has_element?(lv, "button", "Load more")

        expected =
          case unquote(sort) do
            "updated" ->
              Enum.sort_by(rows, & &1.updated_at, {:desc, DateTime})

            "title" ->
              Enum.sort_by(rows, & &1.title)

            "published" ->
              {dated, undated} = Enum.split_with(rows, & &1.published_at)

              Enum.sort_by(dated, & &1.published_at, {:desc, DateTime}) ++
                Enum.sort_by(undated, & &1.id, :desc)
          end

        assert ids == Enum.map(expected, & &1.id)
      end
    end
  end

  describe "built-in views" do
    test "are listed, and the one on screen is marked current", %{conn: conn} do
      editor = authed_user(:editor)
      a_post("dv")
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor?status=draft&author=me")

      for name <- [
            "All content",
            "My drafts",
            "Needs review",
            "Scheduled",
            "Unpublished changes",
            "Review due"
          ] do
        assert has_element?(lv, "#content-views a", name)
      end

      assert has_element?(lv, "#view-my-drafts[aria-current=page]")
      refute has_element?(lv, "#view-all[aria-current=page]")
      # A built-in view is already saved: no Save button for it.
      refute has_element?(lv, "#save-view")

      lv |> element("#view-needs-review") |> render_click()
      assert assert_patch(lv) == ~p"/editor?status=in_review"
      assert has_element?(lv, "#view-needs-review[aria-current=page]")
    end
  end

  describe "saved views" do
    test "an editor saves, renames and deletes a private view", %{conn: conn} do
      editor = authed_user(:editor)
      a_post("sv")
      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor?status=published&sort=title")

      # Editors are not offered the share box.
      lv |> element("#save-view") |> render_click()
      refute has_element?(lv, "#save-view-form input[name=shared]")

      lv |> form("#save-view-form", %{name: "Live, A to Z"}) |> render_submit()
      assert render(lv) =~ "Saved the view “Live, A to Z”."

      [view] = CMS.list_saved_views!(actor: editor, tenant: Accounts.default_org_id())
      assert view.params == %{"status" => "published", "sort" => "title"}
      assert has_element?(lv, "#view-#{view.id}[aria-current=page]", "Live, A to Z")
      refute has_element?(lv, "#save-view")

      lv |> element("button", "Rename") |> render_click()
      lv |> form("#rename-view-form", %{name: "Published"}) |> render_submit()
      assert has_element?(lv, "#view-#{view.id}", "Published")

      lv |> element("button", "Delete view") |> render_click()
      assert has_element?(lv, "#delete-view-confirm")
      lv |> element("#delete-view-confirm button", "Delete view") |> render_click()

      refute has_element?(lv, "#view-#{view.id}")
      assert CMS.list_saved_views!(actor: editor, tenant: Accounts.default_org_id()) == []
    end

    test "an admin shares a view; other editors see it but cannot change it", %{conn: conn} do
      admin = authed_user(:admin)
      editor = authed_user(:editor)
      a_post("sh")

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor?status=draft&sort=title")
      lv |> element("#save-view") |> render_click()
      lv |> form("#save-view-form", %{name: "Team drafts", shared: "true"}) |> render_submit()

      [view] = CMS.list_saved_views!(actor: admin, tenant: Accounts.default_org_id())
      assert view.shared

      {:ok, lv, _html} =
        build_conn() |> log_in(editor) |> live(~p"/editor?status=draft&sort=title")

      assert has_element?(lv, "#view-#{view.id}[aria-current=page]", "Team drafts")
      refute has_element?(lv, "button", "Rename")
      refute has_element?(lv, "button", "Delete view")

      # A crafted event is refused by the policy, not just hidden.
      render_hook(lv, "confirm_delete_view", %{"id" => view.id})

      assert [_still_there] =
               CMS.list_saved_views!(actor: admin, tenant: Accounts.default_org_id())
    end

    test "another editor's private view is not listed", %{conn: conn} do
      owner = authed_user(:editor)
      other = authed_user(:editor)
      a_post("pv")

      CMS.create_saved_view!(%{name: "Owner only", params: %{"status" => "draft"}},
        actor: owner,
        tenant: Accounts.default_org_id()
      )

      {:ok, _lv, html} = conn |> log_in(other) |> live(~p"/editor")
      refute html =~ "Owner only"
    end

    test "a view whose category is gone links to what it would still show", %{conn: conn} do
      editor = authed_user(:editor)
      a_post("st")

      view =
        CMS.create_saved_view!(
          %{name: "Stale", params: %{"status" => "draft", "category" => Ecto.UUID.generate()}},
          actor: editor,
          tenant: Accounts.default_org_id()
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")

      assert lv |> element("#view-#{view.id}") |> render() =~ ~s(href="/editor?category=)

      lv |> element("#view-#{view.id}") |> render_click()
      assert_patch(lv)
      assert render(lv) =~ "Category: a deleted category"
    end
  end

  # #2785: a view that loses nothing on a re-read is still recognized by what
  # it applies, wherever the URL came from; one that lost something only by
  # its own URL.
  describe "which saved view is on screen" do
    test "a view with no field conditions matches a hand-typed URL, as before", %{conn: conn} do
      editor = authed_user(:editor)

      view =
        CMS.create_saved_view!(%{name: "Drafts", params: %{"status" => "draft"}},
          actor: editor,
          tenant: Accounts.default_org_id()
        )

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor?status=draft")
      assert has_element?(lv, "#view-#{view.id}[aria-current=page]")
      assert has_element?(lv, view_bar(view))
      refute has_element?(lv, "#view-stale-#{view.id}")
      refute html =~ "named a field"
      refute html =~ "named something"
      # It is already saved: no Save view while it is on screen.
      refute has_element?(lv, "#save-view")
    end

    test "a view saved with no params is the plain list", %{conn: conn} do
      editor = authed_user(:editor)

      view =
        CMS.create_saved_view!(%{name: "Everything", params: %{}},
          actor: editor,
          tenant: Accounts.default_org_id()
        )

      {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor")
      assert has_element?(lv, view_bar(view))
      refute has_element?(lv, "#view-stale-#{view.id}")
      refute html =~ "named a field"
    end

    test "a view whose locale is gone is not the plain list, but opens as itself", %{conn: conn} do
      editor = authed_user(:editor)

      view =
        CMS.create_saved_view!(%{name: "Zed", params: %{"locale" => "zz"}},
          actor: editor,
          tenant: Accounts.default_org_id()
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")
      refute has_element?(lv, "#view-#{view.id}[aria-current=page]")
      refute has_element?(lv, view_bar(view))
      assert has_element?(lv, "#view-all[aria-current=page]")

      lv |> element("#view-#{view.id}") |> render_click()
      assert assert_patch(lv) == ~p"/editor?locale=zz"
      assert has_element?(lv, "#view-#{view.id}[aria-current=page]")
      refute has_element?(lv, "#view-all[aria-current=page]")
      assert has_element?(lv, view_bar(view))
      # Not a field, but still a loss (#3278): marked, and said.
      assert has_element?(lv, "#view-stale-#{view.id}")
      refute render(lv) =~ "named a field"
      assert render(lv) =~ "The view “Zed” named something that no longer exists"
      # Nothing is left of it to save.
      refute has_element?(lv, "#save-view")
    end

    test "a lossy view opened by its URL is current even when another view sorts first", %{
      conn: conn
    } do
      editor = authed_user(:editor)
      opts = [actor: editor, tenant: Accounts.default_org_id()]

      # "Drafts" sorts before "Zed" and its params equal what is left of Zed
      # once its gone locale drops out.
      drafts = CMS.create_saved_view!(%{name: "Drafts", params: %{"status" => "draft"}}, opts)

      zed =
        CMS.create_saved_view!(
          %{name: "Zed", params: %{"status" => "draft", "locale" => "zz"}},
          opts
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")
      lv |> element("#view-#{zed.id}") |> render_click()
      assert_patch(lv)

      assert has_element?(lv, "#view-#{zed.id}[aria-current=page]")
      refute has_element?(lv, "#view-#{drafts.id}[aria-current=page]")
      assert has_element?(lv, view_bar(zed))
      refute has_element?(lv, view_bar(drafts))
    end
  end

  # #3278: a view that lost something other than a field says so when it is
  # opened, and what is left of it can be saved as a new view.
  describe "a view that lost something other than a field" do
    @non_field_losses [
      {"locale", %{"locale" => "zz"}},
      {"content type", %{"type" => "gone"}},
      {"sort", %{"sort" => "nonsense"}},
      {"consent kind", %{"consent_missing" => "nope"}}
    ]

    for {loss, lost} <- @non_field_losses do
      test "a lost #{loss} is marked, said when opened, and offers Save view", %{conn: conn} do
        editor = authed_user(:editor)
        params = Map.put(unquote(Macro.escape(lost)), "status", "draft")

        view =
          CMS.create_saved_view!(%{name: "Lossy", params: params},
            actor: editor,
            tenant: Accounts.default_org_id()
          )

        {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor")
        # Marked on its pill wherever the list is, said only when opened.
        assert has_element?(
                 lv,
                 "#view-stale-#{view.id}[title='This view names something that no longer exists.']"
               )

        refute html =~ "named something"

        lv |> element("#view-#{view.id}") |> render_click()
        assert_patch(lv)

        html = render(lv)

        assert html =~
                 "The view “Lossy” named something that no longer exists, so it was left out."

        refute html =~ "named a field"
        assert has_element?(lv, "#view-#{view.id}[aria-current=page]")

        assert has_element?(
                 lv,
                 "#save-view[title='Save the corrected filters as a new view']",
                 "Save view"
               )
      end
    end

    test "Save view keeps what is left as a new view and leaves the lossy one", %{conn: conn} do
      editor = authed_user(:editor)
      opts = [actor: editor, tenant: Accounts.default_org_id()]
      stored = %{"status" => "draft", "locale" => "zz", "sort" => "title"}
      lossy = CMS.create_saved_view!(%{name: "Lossy", params: stored}, opts)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")
      lv |> element("#view-#{lossy.id}") |> render_click()
      assert_patch(lv)

      lv |> element("#save-view") |> render_click()
      lv |> form("#save-view-form", %{name: "Corrected"}) |> render_submit()

      assert assert_patch(lv) == ~p"/editor?sort=title&status=draft"
      assert render(lv) =~ "Saved the view “Corrected”."

      [copy] = CMS.list_saved_views!(opts) |> Enum.reject(&(&1.id == lossy.id))
      assert copy.name == "Corrected"
      assert copy.params == %{"status" => "draft", "sort" => "title"}
      # The lossy view is unchanged, and no longer the one on screen.
      assert CMS.get_saved_view!(lossy.id, opts).params == stored

      assert has_element?(lv, "#view-#{copy.id}[aria-current=page]")
      refute has_element?(lv, "#view-#{lossy.id}[aria-current=page]")
      refute has_element?(lv, "#view-stale-#{copy.id}")
      refute has_element?(lv, "#save-view")
    end

    test "a view that lost a field and something else says both in one message", %{conn: conn} do
      editor = authed_user(:editor)

      view =
        CMS.create_saved_view!(
          %{
            name: "Both",
            params: %{"status" => "draft", "type" => "gone", "cf" => "ghost:eq:1"}
          },
          actor: editor,
          tenant: Accounts.default_org_id()
        )

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor")

      assert has_element?(
               lv,
               "#view-stale-#{view.id}[title='This view names a field that no longer applies.']"
             )

      lv |> element("#view-#{view.id}") |> render_click()
      assert_patch(lv)

      assert render(lv) =~
               "The view “Both” named a field that no longer applies and something else that no longer exists, so both were left out."
    end
  end
end
