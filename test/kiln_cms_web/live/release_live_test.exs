defmodule KilnCMSWeb.ReleaseLiveTest do
  @moduledoc """
  The release console (`/editor/releases`, #500): composing a release, the
  editor/admin split on the controls that actually ship content, "Add to
  release" from the content list, and the shared preview link.
  """
  use KilnCMSWeb.ConnCase, async: false
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "releaselive-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "releaselive-#{System.unique_integer([:positive])}"

  defp release(actor, name \\ "Spring campaign") do
    CMS.create_release!(%{name: name}, actor: actor)
  end

  defp add_page!(rel, page, actor) do
    CMS.add_release_item!(
      %{release_id: rel.id, content_type: "page", content_id: page.id, action: :publish},
      actor: actor
    )
  end

  test "an editor creates a release and lands on it", %{conn: conn} do
    editor = authed_user(:editor)
    {:ok, view, _html} = conn |> log_in(editor) |> live(~p"/editor/releases")

    view
    |> form("#new-release-form",
      release: %{name: "Autumn launch", description: "Homepage + posts"}
    )
    |> render_submit()

    assert_redirect(view)
    assert [%{name: "Autumn launch"}] = CMS.list_releases!(actor: editor)
  end

  test "the show page lists items with their content resolved", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Landing page", slug: slug()}, actor: admin)

    {:ok, _item} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    assert html =~ "Landing page"
    assert html =~ "Publish now"
  end

  test "an editor sees no shipping controls on a release", %{conn: conn} do
    editor = authed_user(:editor)
    rel = release(editor)

    {:ok, _view, html} = conn |> log_in(editor) |> live(~p"/editor/releases/#{rel.id}")

    refute html =~ "Publish now"
    assert html =~ "need admin access"
  end

  test "an admin publishes a release from the console", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Ship me", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    render_click(view, "publish_now", %{})
    KilnCMS.DataCase.drain_oban()

    assert CMS.get_release!(rel.id, authorize?: false).state == :published
    assert CMS.get_page!(page.id, authorize?: false).state == :published
  end

  test "the readiness panel flags an item that cannot publish", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Archived thing", slug: slug()}, actor: admin)
    {:ok, archived} = CMS.archive_page(page, %{}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: archived.id},
        actor: admin
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    assert html =~ "cannot be published from archived"
  end

  # #1815: a tester edited a live page, saved, and the release said "already in
  # that state" — which read as the release ignoring the edit. The note now
  # says whether a live item ships saved changes or has none to ship.
  test "a live item's note says whether it has changes to publish", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Live page", slug: slug()}, actor: admin)
    page = CMS.publish_page!(page, %{}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id, action: :publish},
        actor: admin
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert html =~ "Live, no unpublished changes — nothing to publish"
    refute html =~ "already in that state"

    {:ok, _} =
      CMS.save_page_working_copy(page, %{fields: %{"seo_title" => "Launch"}},
        actor: admin,
        tenant: page.org_id
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert html =~ "Live — publishes the saved changes"
    refute html =~ "nothing to publish"
  end

  test "a live item whose page changed since the draft blocks the release", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Live page", slug: slug()}, actor: admin)
    page = CMS.publish_page!(page, %{}, actor: admin)

    {:ok, page} =
      CMS.save_page_working_copy(page, %{fields: %{"seo_title" => "Draft SEO"}},
        actor: admin,
        tenant: page.org_id
      )

    CMS.update_page!(page, %{seo_title: "Edited live"}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id, action: :publish},
        actor: admin
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert html =~ "Live page changed since the draft — review before releasing"
  end

  test "an unpublish of something not live says it will be skipped", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Draft page", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id, action: :unpublish},
        actor: admin
      )

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert html =~ "Already unpublished — will be skipped"
  end

  test "the preview link is minted on request and opens the release preview", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Preview me")
    page = CMS.create_page!(%{title: "Previewed page", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    refute html =~ "/preview/release/"

    html = render_click(view, "share_preview", %{})
    assert [_, token] = Regex.run(~r{/preview/release/([A-Za-z0-9_.\-]+)}, html)

    {:ok, _preview, preview_html} = live(build_conn(), ~p"/preview/release/#{token}")
    assert preview_html =~ "Preview me"
    assert preview_html =~ "Previewed page"
  end

  # #2767: the release preview drew an empty `<p>` for a video block and for
  # a fragment, which it never expanded.
  test "the release preview shows a draft's video player and inlined fragment" do
    admin = authed_user(:admin)
    rel = release(admin, "Media release")
    clip = Ash.UUID.generate()

    shared =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Shared",
        slug: slug(),
        state: :published,
        blocks: [%{"_type" => "heading", "text" => "Shared call to action"}]
      })

    page =
      CMS.create_page!(
        %{
          title: "Launch page",
          slug: slug(),
          blocks: [
            %{"_type" => "video", "media_id" => clip},
            %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => shared.id}}
          ]
        },
        actor: admin
      )

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    token = KilnCMS.CMS.ReleasePreview.sign(%{id: rel.id, org_id: rel.org_id})
    {:ok, _view, html} = live(build_conn(), ~p"/preview/release/#{token}")

    assert html =~ ~s(<figure class="kiln-video">)
    assert html =~ ~s(src="/media/#{clip}/stream")
    assert html =~ "Shared call to action"
  end

  # #3289: a fragment whose target is in the same release previewed as the
  # target is published now — its old body, or nothing when it goes live for
  # the first time — not as the release leaves it.
  test "the release preview inlines a fragment target as the release ships it" do
    admin = authed_user(:admin)
    rel = release(admin, "Fragment release")

    # Live, with a pending working copy: the copy is what the release ships.
    published =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Banner",
        slug: slug(),
        state: :published,
        blocks: [%{"_type" => "heading", "text" => "Old banner"}],
        working_title: "Banner",
        working_blocks: [%{"_type" => "heading", "text" => "New banner"}],
        working_copy_at: DateTime.utc_now()
      })

    first_time =
      CMS.create_page!(
        %{
          title: "Footer",
          slug: slug(),
          blocks: [%{"_type" => "heading", "text" => "Brand-new footer"}]
        },
        actor: admin
      )

    going =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Notice",
        slug: slug(),
        state: :published,
        blocks: [%{"_type" => "heading", "text" => "Retired notice"}]
      })

    page =
      CMS.create_page!(
        %{
          title: "Launch page",
          slug: slug(),
          blocks:
            for target <- [published, first_time, going] do
              %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => target.id}}
            end
        },
        actor: admin
      )

    for target <- [page, published, first_time], do: add_page!(rel, target, admin)

    CMS.add_release_item!(
      %{release_id: rel.id, content_type: "page", content_id: going.id, action: :unpublish},
      actor: admin
    )

    token = KilnCMS.CMS.ReleasePreview.sign(%{id: rel.id, org_id: rel.org_id})
    {:ok, view, _html} = live(build_conn(), ~p"/preview/release/#{token}")

    [host_item] =
      rel.id
      |> CMS.list_release_items_with_status!(:pending, authorize?: false)
      |> Enum.filter(&(&1.content_id == page.id))

    host = view |> element("#release-item-#{host_item.id}") |> render()

    assert host =~ "New banner"
    refute host =~ "Old banner"
    assert host =~ "Brand-new footer"
    refute host =~ "Retired notice"
  end

  # #2769: the release preview rendered every heading block as an h2.
  test "the release preview renders a heading at its own level" do
    admin = authed_user(:admin)
    rel = release(admin, "Outline release")

    page =
      CMS.create_page!(
        %{
          title: "Outlined page",
          slug: slug(),
          blocks: [%{"_type" => "heading", "text" => "Subsection", "level" => 3}]
        },
        actor: admin
      )

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    token = KilnCMS.CMS.ReleasePreview.sign(%{id: rel.id, org_id: rel.org_id})
    {:ok, _view, html} = live(build_conn(), ~p"/preview/release/#{token}")

    assert html =~ "<h3>Subsection</h3>"
  end

  test "an expired or forged release preview token shows a dead link, never content" do
    assert {:ok, _view, html} = live(build_conn(), ~p"/preview/release/not-a-real-token")
    assert html =~ "expired"
  end

  test "a preview token for another site is refused, not rendered under this one's branding" do
    admin = authed_user(:admin)
    rel = release(admin, "Other tenant")
    page = CMS.create_page!(%{title: "Secret draft", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    # A validly-signed token whose org is not the one serving the request.
    token = KilnCMS.CMS.ReleasePreview.sign(%{id: rel.id, org_id: Ecto.UUID.generate()})

    {:ok, _view, html} = live(build_conn(), ~p"/preview/release/#{token}")
    assert html =~ "expired"
    refute html =~ "Secret draft"
  end

  test "the console shows the outcome once the worker finishes, not the claim state",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Watch me")
    page = CMS.create_page!(%{title: "Live soon", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    # The claim commits microseconds before the worker does any work, so the
    # page necessarily renders the claim state first.
    assert render_click(view, "publish_now", %{}) =~ "Publishing"

    # ...and must not still be saying that once the worker has committed.
    KilnCMS.DataCase.drain_oban()

    # Assert on controls, not on copy: the flash still reads "Publishing the
    # release…", so a substring check would pass on a page stuck at the claim.
    html = render(view)
    assert html =~ "Roll back"
    refute html =~ "Release a stuck claim"
  end

  test "a failed release offers Reopen, not controls whose transition doesn't exist",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Broken")
    page = CMS.create_page!(%{title: "Archived", slug: slug()}, actor: admin)
    {:ok, archived} = CMS.archive_page(page, %{}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: archived.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    # Claimed directly rather than through the console: "Publish now" now
    # refuses a release it can see will abort, so the way to reach `:failed`
    # with a known-bad item is the way production does — the minute cron, which
    # claims a scheduled release without consulting readiness.
    {:ok, _} = CMS.start_release(rel, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    html = render(view)
    assert CMS.get_release!(rel.id, authorize?: false).state == :failed
    assert html =~ "did not ship"
    assert html =~ "Reopen for editing"
    # `:start` and `:schedule` transition from :open/:scheduled only — offering
    # them here could produce nothing but "that didn't work".
    refute html =~ "Publish now"
    refute html =~ "Go live at"
  end

  # #4083. A failed rollback returns the release to published, so the state
  # alone would not say that it was tried.
  test "a rollback that was refused says so, and why", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Held", slug: slug()}, actor: admin)
    item = add_page!(rel, page, admin)
    CMS.start_release!(rel, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    refute has_element?(view, "#release-rollback-failed")

    KilnCMS.NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state")
    CMS.start_release_rollback!(CMS.get_release!(rel.id, actor: admin), %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert has_element?(view, "#release-rollback-failed", KilnCMS.NewerReleaseRows.unknown())
    assert has_element?(view, "#release-rollback-failed", "Held:")
    refute render(view) =~ "did not ship"

    # A retry whose worker dies says nothing about that document. Started from
    # a struct read before the failure, as a page left open would.
    stale = %{CMS.get_release!(rel.id, actor: admin) | failure_reason: nil, failed_item_id: nil}
    claimed = CMS.start_release_rollback!(stale, %{}, actor: admin)
    CMS.abandon_release!(claimed, %{}, actor: admin)

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert has_element?(view, "#release-rollback-failed", "Abandoned: the rollback worker")
    refute has_element?(view, "#release-rollback-failed", "Held")
  end

  test "add to release from the content list", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Bulk target")
    page = CMS.create_page!(%{title: "Bulk added", slug: slug()}, actor: admin)

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor")

    render_click(view, "toggle_select", %{"key" => "page:#{page.id}"})
    render_click(view, "open_release_panel", %{})

    html =
      view
      |> form("#add-to-release", %{"release_id" => rel.id, "release_action" => "publish"})
      |> render_submit()

    assert html =~ "Added 1 item"

    assert [%{content_id: content_id, action: :publish}] =
             CMS.list_release_items_for!(rel.id, authorize?: false)

    assert content_id == page.id
  end

  describe "add to release from the content list, past the size cap (#3299)" do
    # The module is async: false, which this needs: the cap is lowered with
    # `Application.put_env/3`, which every concurrently running test would see.
    setup do
      previous = Application.get_env(:kiln_cms, KilnCMS.CMS.Releases, [])

      Application.put_env(
        :kiln_cms,
        KilnCMS.CMS.Releases,
        Keyword.put(previous, :max_items, 3)
      )

      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.CMS.Releases, previous) end)
      :ok
    end

    defp bulk_add(conn, admin, rel, pages) do
      {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor")

      for page <- pages, do: render_click(view, "toggle_select", %{"key" => "page:#{page.id}"})
      render_click(view, "open_release_panel", %{})

      view
      |> form("#add-to-release", %{"release_id" => rel.id, "release_action" => "publish"})
      |> render_submit()
    end

    defp pending_ids(rel) do
      rel.id
      |> CMS.list_release_items_with_status!(:pending, authorize?: false)
      |> MapSet.new(& &1.content_id)
    end

    defp pages(admin, count) do
      for n <- 1..count,
          do: CMS.create_page!(%{title: "Bulk #{n}", slug: slug()}, actor: admin)
    end

    test "says the release is full and how many it did not add", %{conn: conn} do
      admin = authed_user(:admin)
      rel = release(admin, "Nearly full")
      already = CMS.create_page!(%{title: "Already in", slug: slug()}, actor: admin)
      add_page!(rel, already, admin)
      pages = pages(admin, 4)

      html = bulk_add(conn, admin, rel, pages)

      # Two slots were left: two added, the other two refused as full.
      assert html =~ "Added 2 item(s). Release is full: 2 not added."
      refute html =~ "skipped"

      added = pending_ids(rel)
      assert MapSet.size(added) == 3
      assert MapSet.member?(added, already.id)
      assert Enum.count(pages, &MapSet.member?(added, &1.id)) == 2
    end

    test "counts other refusals apart from the full release", %{conn: conn} do
      admin = authed_user(:admin)
      rel = release(admin, "Target")

      # Reserved by another open release: refused, but not because the target
      # is full.
      elsewhere = CMS.create_page!(%{title: "Elsewhere", slug: slug()}, actor: admin)
      add_page!(release(admin, "Elsewhere"), elsewhere, admin)

      html = bulk_add(conn, admin, rel, [elsewhere | pages(admin, 5)])

      # Six selected, three fit. Whether the run reached the reserved page
      # before the release filled depends on selection order, so the counts
      # are read back and checked to add up to the six selected.
      [_, added, full] =
        Regex.run(~r/Added (\d+) item\(s\)\. Release is full: (\d+) not added\./, html)

      skipped =
        case Regex.run(~r/(\d+) skipped — already in another open release/, html) do
          [_, n] -> String.to_integer(n)
          nil -> 0
        end

      assert added == "3"
      assert skipped in [0, 1]
      assert 3 + String.to_integer(full) + skipped == 6

      assert MapSet.size(pending_ids(rel)) == 3
      refute MapSet.member?(pending_ids(rel), elsewhere.id)
    end
  end

  test "the ship controls total the blockers instead of only badging them", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    ok = CMS.create_page!(%{title: "Fine", slug: slug()}, actor: admin)
    doomed = CMS.create_page!(%{title: "Archived thing", slug: slug()}, actor: admin)
    {:ok, archived} = CMS.archive_page(doomed, %{}, actor: admin)

    for record <- [ok, archived] do
      {:ok, _} =
        CMS.add_release_item(
          %{release_id: rel.id, content_type: "page", content_id: record.id},
          actor: admin
        )
    end

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    # The aggregate, not just the per-item badge: one blocked item means the
    # whole release fails, which a badge in a long list does not convey.
    assert html =~ "1 item can&#39;t ship as it stands"
    # And the button that could only ever abort is not offered.
    refute html =~ "Publish now"
    # Scheduling still is — the blocker may well be fixed before it fires — but
    # it warns rather than going through in silence.
    assert html =~ "Go live at"
    assert html =~ "Schedule anyway?"
  end

  test "publish_now is refused server-side even from a stale page", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)
    page = CMS.create_page!(%{title: "Fine for now", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    assert html =~ "Publish now"

    # The page was rendered when the release could ship; the record is archived
    # out from under it afterwards. The button is still on screen.
    {:ok, _} = CMS.archive_page(page, %{}, actor: admin)

    assert render_click(view, "publish_now", %{}) =~ "can&#39;t ship as it stands"
    KilnCMS.DataCase.drain_oban()

    # Never claimed, so no go-live ran and the release is still composing.
    assert CMS.get_release!(rel.id, authorize?: false).state == :open
  end

  test "a transition from a stale page is refused, reloads and says why (#2745)",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Moved underneath")
    page = CMS.create_page!(%{title: "Claimed meanwhile", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    at = DateTime.add(DateTime.utc_now(), 3600)
    {:ok, scheduled} = CMS.schedule_release(rel, %{scheduled_at: at}, actor: admin)

    {:ok, view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    # The cron claims it after the page was drawn. A claim broadcasts nothing,
    # so the page still holds the `:scheduled` release.
    {:ok, _} = CMS.start_release(scheduled, %{}, actor: admin)

    html = render_click(view, "unschedule", %{})
    assert html =~ "This release changed since you opened it. It&#39;s been reloaded."
    # Reloaded: the page now shows the claim, not the schedule it was drawn with.
    assert html =~ "Publishing"
    refute html =~ "That didn&#39;t work"

    KilnCMS.DataCase.drain_oban()
    assert CMS.get_release!(rel.id, authorize?: false).state == :published
  end

  test "deleting from a stale page cannot take a claimed release's items (#2745)",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Claimed meanwhile")
    page = CMS.create_page!(%{title: "About to go live", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    # Claimed by another tab after this page was drawn: the page's release
    # still says `:open`, which `ReleaseDeletable` would let through.
    {:ok, _} = CMS.start_release(rel, %{}, actor: admin)

    html = render_click(view, "delete", %{})
    assert html =~ "This release changed since you opened it."
    assert CMS.get_release!(rel.id, authorize?: false).state == :publishing

    KilnCMS.DataCase.drain_oban()
    assert CMS.get_release!(rel.id, authorize?: false).state == :published
  end

  test "removing an item from a release claimed meanwhile is refused and reloads (#2740)",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Claimed under the editor")
    page = CMS.create_page!(%{title: "Stays in", slug: slug()}, actor: admin)

    {:ok, item} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    {:ok, _} = CMS.start_release(rel, %{}, actor: admin)

    html = render_click(view, "remove_item", %{"id" => item.id})
    assert html =~ "This release changed since you opened it."
    assert CMS.get_release_item!(item.id, authorize?: false).status == :pending

    KilnCMS.DataCase.drain_oban()
    assert CMS.get_release_item!(item.id, authorize?: false).status == :applied
  end

  test "a refusal that isn't about the release keeps its own message, even if it moved",
       %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Moved, but not why")
    page = CMS.create_page!(%{title: "Still here", slug: slug()}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id},
        actor: admin
      )

    {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")
    {:ok, _} = CMS.start_release(rel, %{}, actor: admin)

    # An item that doesn't exist is refused as not found, which is not the
    # release changing, whatever the release has done meanwhile.
    html = render_click(view, "remove_item", %{"id" => Ash.UUID.generate()})
    assert html =~ "Couldn&#39;t remove that item."
    refute html =~ "This release changed since you opened it."

    KilnCMS.DataCase.drain_oban()
  end

  test "an empty release is not offered a go-live that would ship nothing", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin)

    {:ok, view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    refute html =~ "Publish now"
    assert html =~ "nothing to publish"

    assert render_click(view, "publish_now", %{}) =~ "nothing to publish"
    assert CMS.get_release!(rel.id, authorize?: false).state == :open
  end

  test "an item's change can be flipped from the release page", %{conn: conn} do
    editor = authed_user(:editor)
    rel = release(editor)
    page = CMS.create_page!(%{title: "Flip me", slug: slug()}, actor: editor)

    {:ok, item} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: page.id, action: :publish},
        actor: editor
      )

    {:ok, view, _html} = conn |> log_in(editor) |> live(~p"/editor/releases/#{rel.id}")

    render_click(view, "set_item_action", %{"id" => item.id, "action" => "unpublish"})

    assert CMS.get_release_item!(item.id, authorize?: false).action == :unpublish
    # In place: the reservation was never dropped and re-taken.
    assert CMS.get_release_item!(item.id, authorize?: false).status == :pending
  end

  test "a failed release stays on the calendar it was planned on", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Doomed launch")
    page = CMS.create_page!(%{title: "Archived thing", slug: slug()}, actor: admin)
    {:ok, archived} = CMS.archive_page(page, %{}, actor: admin)

    {:ok, _} =
      CMS.add_release_item(
        %{release_id: rel.id, content_type: "page", content_id: archived.id},
        actor: admin
      )

    at = DateTime.add(DateTime.utc_now(), 60 * 60)
    {:ok, scheduled} = CMS.schedule_release(rel, %{scheduled_at: at}, actor: admin)
    {:ok, _} = CMS.start_release(scheduled, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    assert CMS.get_release!(rel.id, authorize?: false).state == :failed

    month = Calendar.strftime(at, "%Y-%m")
    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/calendar?month=#{month}")

    # It keeps the day it was planned for, rather than vanishing from the one
    # grid an editor checks the next morning.
    assert html =~ "Doomed launch"
    assert html =~ "Release failed"
  end

  test "a scheduled release shows up on the editorial calendar", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Calendar release")
    at = DateTime.add(DateTime.utc_now(), 60 * 60)
    {:ok, _} = CMS.schedule_release(rel, %{scheduled_at: at}, actor: admin)

    month = Calendar.strftime(at, "%Y-%m")
    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/calendar?month=#{month}")

    assert html =~ "Calendar release"
    assert html =~ "Release go-live"
  end

  # #2764: the go-live time is stored and printed in UTC, beside a form that
  # takes local time, and it carried no zone.
  test "the go-live time is labeled UTC", %{conn: conn} do
    admin = authed_user(:admin)
    rel = release(admin, "Zoned release")
    at = DateTime.add(DateTime.utc_now(), 60 * 60)
    {:ok, _} = CMS.schedule_release(rel, %{scheduled_at: at}, actor: admin)

    {:ok, _view, html} = conn |> log_in(admin) |> live(~p"/editor/releases/#{rel.id}")

    assert html =~ Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  end
end
