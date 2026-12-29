defmodule KilnCMSWeb.SeoBulkLiveTest do
  @moduledoc """
  `/editor/seo` (#2259): the types offered are the ones the editor may author,
  edits save per row through the editor's own writes, a conflicting save keeps
  the typed values and says so, granted-away fields are read-only, paging
  survives a save, and an AI suggestion is only ever a proposal.

  `async: false` because the suggestion tests swap `KilnCMS.Seo`'s global app
  env for the stub generator (`KilnCMS.StubSeoGenerator`).
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"
  @good_title "A search title of a perfectly good length"

  defp authed_user(role, extra \\ %{}) do
    email = "seo-bulk-lv-#{role}-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp page!(admin, attrs \\ %{}) do
    CMS.create_page!(
      Map.merge(%{title: "Bulk page #{System.unique_integer([:positive])}"}, attrs),
      actor: admin
    )
  end

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp edit(lv, id, fields) do
    lv |> form("#seo-bulk-form", %{"rows" => %{id => fields}}) |> render_change()
  end

  defp save(lv), do: lv |> form("#seo-bulk-form") |> render_submit()

  test "signed-out visitors and viewers are turned away", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/seo")

    assert {:error, {:redirect, _}} =
             conn |> log_in(authed_user(:viewer)) |> live(~p"/editor/seo")
  end

  test "a draft's edit saves through :update and reports per row", %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin)

    {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")
    assert html =~ page.title

    html = edit(lv, page.id, %{"seo_title" => @good_title})
    assert html =~ "One document has unsaved changes."

    html = save(lv)
    assert html =~ "Changes saved."
    assert reload(page).seo_title == @good_title
    assert has_element?(lv, "#seo-row-#{page.id}", "Saved.")
  end

  test "a published page's edit goes to its working copy", %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin, %{seo_title: @good_title})
    CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")
    edit(lv, page.id, %{"seo_title" => "Held title that is long enough to pass"})
    save(lv)

    assert reload(page).seo_title == @good_title
    assert has_element?(lv, "#seo-row-#{page.id}", "Saved to the working copy")
    assert has_element?(lv, "#seo-row-#{page.id}", "edited since publishing")
  end

  test "an editor scoped to posts is never shown pages", %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin)

    post =
      CMS.create_post!(%{title: "Bulk post #{System.unique_integer([:positive])}"}, actor: admin)

    posts_only = authed_user(:editor, %{editable_types: ["post"]})

    {:ok, lv, html} = conn |> log_in(posts_only) |> live(~p"/editor/seo?type=page")

    assert html =~ post.title
    refute html =~ page.title
    refute has_element?(lv, ~s{#seo-bulk-type option[value="page"]})
    assert has_element?(lv, ~s{#seo-bulk-type option[value="post"]})
  end

  test "a field the editor's grant leaves out is read-only", %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin)
    granted = authed_user(:editor, %{field_grants: %{"page" => ["seo_title"]}})

    {:ok, lv, _html} = conn |> log_in(granted) |> live(~p"/editor/seo?type=page")

    assert has_element?(lv, "#seo-#{page.id}-seo_title:not([disabled])")
    assert has_element?(lv, "#seo-#{page.id}-seo_description[disabled]")

    # A forged description in the change event is dropped, never saved.
    render_change(lv, "edit", %{
      "rows" => %{page.id => %{"seo_title" => @good_title, "seo_description" => "Forged"}}
    })

    save(lv)
    row = reload(page)
    assert row.seo_title == @good_title
    assert row.seo_description == nil
  end

  test "a save over someone else's newer edit is refused and keeps the typed value",
       %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")
    CMS.update_page!(page, %{seo_description: "Someone else's description."}, actor: admin)

    edit(lv, page.id, %{"seo_title" => @good_title})
    html = save(lv)

    assert html =~ "Someone else changed this document"
    assert reload(page).seo_title == nil
    # The fresh row shows their change and still holds the typed title, unsaved.
    assert has_element?(lv, "#seo-#{page.id}-seo_title[value='#{@good_title}']")
    assert html =~ "Someone else&#39;s description."
    assert html =~ "One document has unsaved changes."

    save(lv)
    assert reload(page).seo_title == @good_title
  end

  test "the issue filter narrows the rows", %{conn: conn} do
    admin = authed_user(:admin)
    long = page!(admin, %{seo_title: String.duplicate("x", KilnCMS.Seo.title_max() + 5)})
    fine = page!(admin, %{seo_title: @good_title})

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page&issue=title_long")

    assert has_element?(lv, "#seo-row-#{long.id}")
    refute has_element?(lv, "#seo-row-#{fine.id}")
  end

  test "Next after a save shows the next page, not the first again", %{conn: conn} do
    admin = authed_user(:admin)
    for _n <- 1..55, do: page!(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")

    first_ids = lv |> render() |> row_ids()
    assert length(first_ids) == 50

    last = List.last(first_ids)
    edit(lv, last, %{"seo_title" => @good_title})
    save(lv)

    lv |> element(~s{button[phx-value-to="next"]}) |> render_click()
    second_ids = lv |> render() |> row_ids()

    assert length(second_ids) == 5
    assert MapSet.disjoint?(MapSet.new(first_ids), MapSet.new(second_ids))

    # A new process would show the first page, so what is typed here goes with
    # this one, and the browser says so (`assets/js/held_typing.js`).
    refute has_element?(lv, "#seo-bulk-form[data-drafts=true]")
    edit(lv, hd(second_ids), %{"seo_title" => @good_title})
    assert has_element?(lv, "#seo-bulk-form[data-drafts=true]")
  end

  test "Previous back to the first page still offers Next", %{conn: conn} do
    admin = authed_user(:admin)
    for _n <- 1..55, do: page!(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")
    first_ids = lv |> render() |> row_ids()

    lv |> element(~s{button[phx-value-to="next"]}) |> render_click()
    lv |> element(~s{button[phx-value-to="prev"]}) |> render_click()
    assert lv |> render() |> row_ids() == first_ids

    assert has_element?(lv, ~s{button[phx-value-to="next"]:not([disabled])})
    lv |> element(~s{button[phx-value-to="next"]}) |> render_click()
    assert length(lv |> render() |> row_ids()) == 5
  end

  test "the same row saves twice in a row", %{conn: conn} do
    admin = authed_user(:admin)
    page = page!(admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")

    edit(lv, page.id, %{"seo_title" => @good_title})
    save(lv)
    edit(lv, page.id, %{"seo_title" => "A second title that is also long enough"})
    html = save(lv)

    assert html =~ "Changes saved."
    assert reload(page).seo_title == "A second title that is also long enough"
  end

  defp row_ids(html) do
    ~r/id="seo-row-([0-9a-f-]{36})"/ |> Regex.scan(html) |> Enum.map(&List.last/1)
  end

  describe "Suggest with AI" do
    setup do
      previous = Application.get_env(:kiln_cms, KilnCMS.Seo, [])

      Application.put_env(
        :kiln_cms,
        KilnCMS.Seo,
        Keyword.merge(previous,
          generator: KilnCMS.StubSeoGenerator,
          model: "stub:stub",
          min_words: 1
        )
      )

      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Seo, previous) end)
    end

    test "fills the inputs on Use and saves nothing by itself", %{conn: conn} do
      admin = authed_user(:admin)

      page =
        page!(admin, %{blocks: [%{"_type" => "heading", "text" => "Some words to draft from."}]})

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/seo?type=page")

      lv |> element(~s{#seo-row-#{page.id} button[phx-click="suggest"]}) |> render_click()
      html = render_async(lv, 2_000)
      assert html =~ "SEO: #{page.title}"
      assert reload(page).seo_title == nil

      lv |> element(~s{#seo-row-#{page.id} button[phx-click="use_suggestion"]}) |> render_click()
      assert has_element?(lv, "#seo-#{page.id}-seo_title[value='SEO: #{page.title}']")
      assert reload(page).seo_title == nil

      save(lv)
      assert reload(page).seo_title == "SEO: #{page.title}"
    end

    test "an editor granted only the image gets no suggestion, even forged", %{conn: conn} do
      admin = authed_user(:admin)
      page = page!(admin, %{blocks: [%{"_type" => "heading", "text" => "Some words."}]})
      image_only = authed_user(:editor, %{field_grants: %{"page" => ["seo_image"]}})

      {:ok, lv, _html} = conn |> log_in(image_only) |> live(~p"/editor/seo?type=page")

      refute has_element?(lv, ~s{#seo-row-#{page.id} button[phx-click="suggest"]})
      render_click(lv, "suggest", %{"id" => page.id})
      refute render(lv) =~ "SEO: #{page.title}"
      refute has_element?(lv, ~s{#seo-row-#{page.id} button[phx-click="use_suggestion"]})
    end
  end
end
