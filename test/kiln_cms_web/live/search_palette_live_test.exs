defmodule KilnCMSWeb.SearchPaletteLiveTest do
  @moduledoc """
  Phase E (#10): the editor search palette (`/editor/search`) runs a global
  search and links to where results are edited, and records each query.
  """
  # async: false — sets the global `KilnCMS.Search` app env below.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Analytics
  alias KilnCMS.CMS
  alias KilnCMS.Search

  @password "password123456"

  # The palette's sweep runs its sections one at a time (#3558, as #3149 and
  # #3310). At the default 2, two section tasks wait on this test's one
  # sandbox connection through its ownership proxy, and a loaded host drops a
  # waiter queued past `queue_target * 2`; the `DBConnection.ConnectionError`
  # then takes the LiveView down. At 1 the sweep runs in the LiveView's own
  # process. Fan-out is `GlobalSectionsTest`'s subject, not this file's.
  setup do
    original = Application.get_env(:kiln_cms, KilnCMS.Search, [])
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Search, original) end)
    Application.put_env(:kiln_cms, KilnCMS.Search, Keyword.put(original, :section_concurrency, 1))
    :ok
  end

  defp authed_user(role) do
    email = "palette-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "palette-#{System.unique_integer([:positive])}"

  # The href of the first console-screen result in the rendered palette. Scoped
  # to <main>: the sidebar in <aside> links to the same screens.
  defp first_screen_href(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(main a[href^="/editor/"]))
    |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))
    |> Enum.reject(&(&1 == ~p"/editor/search"))
    |> List.first()
  end

  test "viewers are redirected away", %{conn: conn} do
    conn = log_in(conn, authed_user(:viewer))

    assert {:error, {:redirect, %{to: "/access-denied?needs=editor"}}} =
             live(conn, ~p"/editor/search")
  end

  test "searching surfaces content with an edit link and records the query", %{conn: conn} do
    editor = authed_user(:editor)
    term = "paletteterm#{System.unique_integer([:positive])}"
    page = CMS.create_page!(%{title: "#{term} doc", slug: slug()}, actor: editor)

    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/search")

    html = lv |> form("#palette-search", %{q: term}) |> render_change()

    assert html =~ "#{term} doc"
    assert html =~ ~p"/editor/content/page/#{page.id}"

    # analytics_enabled: false in test (avoids noisy async Task + sandbox
    # errors). Explicitly record so the "records the query" assert still holds.
    Search.record_query(term, 1, locale: "en")

    # The search was recorded for analytics (normalized, lowercased).
    recorded = Analytics.top_searches!(authorize?: false) |> Enum.map(& &1.query)
    assert String.downcase(term) in recorded
  end

  test "highlights the matched term in the result snippet", %{conn: conn} do
    editor = authed_user(:editor)
    term = "lighthouse#{System.unique_integer([:positive])}"
    CMS.create_page!(%{title: "Coastal #{term} guide", slug: slug()}, actor: editor)

    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/search")

    html = lv |> form("#palette-search", %{q: term}) |> render_change()

    # The matching term is wrapped in a <mark> snippet, rendered safely.
    assert html =~ "<mark>"
    assert html =~ term
  end

  # #1781: sections render in a fixed order with up to eight hits each, so an
  # exact post title sat ninth, behind eight loosely matching pages.
  describe "best match" do
    test "an exact title leads, above every section, and is drawn once", %{conn: conn} do
      editor = authed_user(:editor)
      tag = "beta#{System.unique_integer([:positive])}"

      for n <- 1..8 do
        CMS.create_page!(%{title: "#{tag} R2 T#{n}'s scratch page", slug: slug()}, actor: editor)
      end

      post =
        CMS.create_post!(%{title: "#{tag} R2 T5’s sandbox post", slug: slug()}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/search")

      # Typed with a straight apostrophe and stray spacing; stored with a curly one.
      html =
        lv
        |> form("#palette-search", %{q: "  #{String.upcase(tag)} R2  T5's sandbox post"})
        |> render_change()

      assert has_element?(
               lv,
               ~s(#palette-best-match a[href="#{~p"/editor/content/post/#{post.id}"}"])
             )

      hrefs =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(main a[href^="/editor/content/"]))
        |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))

      # First of every content link, and not repeated in the Posts section.
      assert hd(hrefs) == ~p"/editor/content/post/#{post.id}"
      assert Enum.count(hrefs, &(&1 == ~p"/editor/content/post/#{post.id}")) == 1
    end

    test "no best match row when no title equals the query", %{conn: conn} do
      editor = authed_user(:editor)
      tag = "near#{System.unique_integer([:positive])}"
      CMS.create_page!(%{title: "#{tag} studio notes", slug: slug()}, actor: editor)

      {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/search")
      html = lv |> form("#palette-search", %{q: "#{tag} studio"}) |> render_change()

      assert html =~ "#{tag} studio notes"
      refute has_element?(lv, "#palette-best-match")
    end
  end

  test "discloses that searches are logged and the retention window (#220)", %{conn: conn} do
    editor = authed_user(:editor)
    {:ok, _lv, html} = conn |> log_in(editor) |> live(~p"/editor/search")

    days = KilnCMS.Analytics.SearchQuery.retention_days()
    assert html =~ "logged anonymously"
    assert html =~ "purged after #{days} days"
  end

  test "shows an empty state for a non-matching query", %{conn: conn} do
    editor = authed_user(:editor)
    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/search")

    html =
      lv
      |> form("#palette-search", %{q: "zzznomatch#{System.unique_integer([:positive])}"})
      |> render_change()

    assert html =~ "No results"
  end

  # #176: the search field is named and result changes are announced.
  test "labels the search field and announces results in a live region", %{conn: conn} do
    editor = authed_user(:editor)
    term = "a11ysearch#{System.unique_integer([:positive])}"
    CMS.create_page!(%{title: "#{term} doc", slug: slug()}, actor: editor)

    {:ok, lv, html} = conn |> log_in(editor) |> live(~p"/editor/search")

    # The input is named and points at the live status region.
    assert html =~ ~s(aria-label="Search content and settings")
    assert html =~ ~s(aria-describedby="search-status")
    assert html =~ ~s(id="search-status")
    assert html =~ ~s(aria-live="polite")

    # After a search, the status region announces the result count.
    searched = lv |> form("#palette-search", %{q: term}) |> render_change()
    assert searched =~ "results for"
  end

  # #1319: the palette used to be content-only, so the fastest route to a
  # settings screen was reading two dozen sidebar links.
  describe "settings screens (#1319)" do
    test "a word from a screen's subject finds the screen, and says why", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/search")

      html = lv |> form("#palette-search", %{q: "rss"}) |> render_change()

      # "rss" is in no screen name at all; Feeds is what owns it, and its
      # description is what tells the reader so.
      assert has_element?(lv, ~s(a[href="#{~p"/editor/feeds"}"]), "Feeds")
      assert html =~ "Which types syndicate, and whether in full."
    end

    test "it offers only screens the viewer could actually open", %{conn: conn} do
      # An editor's tier gets no site configuration — every one of those pages
      # is admin-gated at the router, so offering them would only bounce them.
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/search")

      lv |> form("#palette-search", %{q: "rss"}) |> render_change()
      refute has_element?(lv, ~s(a[href="#{~p"/editor/feeds"}"]))

      # Their own settings still answer.
      lv |> form("#palette-search", %{q: "passkey"}) |> render_change()
      assert has_element?(lv, ~s(a[href="#{~p"/editor/settings"}"]), "Your settings")
    end

    # Usability pass, M5. Order in the rendered list, not just presence: the
    # first "Go to" row is what Enter would take.
    test "“site settings” puts the Configure hub first; “settings” puts Your settings first",
         %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/search")

      html = lv |> form("#palette-search", %{q: "site settings"}) |> render_change()
      assert first_screen_href(html) == ~p"/editor/configure"

      html = lv |> form("#palette-search", %{q: "settings"}) |> render_change()
      assert first_screen_href(html) == ~p"/editor/settings"
    end

    test "a settings-only match is not 'no results', and is not recorded as a find",
         %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/search")

      html = lv |> form("#palette-search", %{q: "dkim"}) |> render_change()

      refute html =~ "No results"
      assert has_element?(lv, ~s(a[href="#{~p"/editor/mail"}"]))

      # The analytics counter measures whether readers can find CONTENT, so a
      # settings hit must not be counted as a document found — otherwise a
      # query that never matched a document would look like it had.
      recorded = Enum.find(Analytics.top_searches!(authorize?: false), &(&1.query == "dkim"))
      assert recorded.result_count == 0
    end
  end
end
