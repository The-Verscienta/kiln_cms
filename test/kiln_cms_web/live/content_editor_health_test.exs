defmodule KilnCMSWeb.ContentEditorHealthTest do
  @moduledoc """
  The freshness axis in the content editor's header
  (`docs/content-lifecycles.md`): a health pill next to the workflow state
  badge, and a **Mark reviewed** button that appears only when the health is
  actually asking for one.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "health-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "health-#{System.unique_integer([:positive])}"

  defp published_page(admin, attrs) do
    CMS.create_page!(Map.merge(%{title: "Guide", slug: slug()}, attrs), actor: admin)
    |> CMS.publish_page!(%{}, actor: admin)
  end

  defp backdate!(record, days) do
    record
    |> Ash.Changeset.for_update(:backdate_published_at, %{
      published_at: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    })
    |> Ash.update!(authorize?: false)
  end

  test "fresh content shows no pill and no button", %{conn: conn} do
    admin = authed_user(:admin)
    page = published_page(admin, %{review_after_days: 365})

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    refute html =~ "Mark reviewed"
    refute html =~ "Overdue"
  end

  test "overdue content shows the pill and the button", %{conn: conn} do
    admin = authed_user(:admin)
    page = published_page(admin, %{review_after_days: 5}) |> backdate!(40)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    assert html =~ "Overdue"
    assert html =~ "Mark reviewed"
  end

  test "marking reviewed stamps the attestation and clears the pill", %{conn: conn} do
    admin = authed_user(:admin)
    page = published_page(admin, %{review_after_days: 5}) |> backdate!(40)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    html = lv |> element("button[phx-click='mark_reviewed']") |> render_click()

    assert CMS.get_page!(page.id, actor: admin).last_reviewed_at
    # The header re-renders from a re-fetched record, so the calculations moved
    # with it — a stale assign would have left the pill up.
    refute html =~ "Overdue"
    refute html =~ "Mark reviewed"
  end

  # #3285: Mark reviewed used to tell nobody, so another open editor kept the
  # Overdue pill (and its version list) until its own next save.
  test "Mark reviewed refreshes another open editor of the document", %{conn: conn} do
    admin = authed_user(:admin)
    page = published_page(admin, %{review_after_days: 5}) |> backdate!(40)
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMSWeb.Presence.topic("page", page.id))

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    {:ok, other, other_html} =
      build_conn() |> log_in(authed_user(:admin)) |> live(~p"/editor/content/page/#{page.id}")

    assert other_html =~ "Overdue"

    lv |> element("button[phx-click='mark_reviewed']") |> render_click()

    pid = lv.pid
    assert_receive {:record_saved, {^pid, _nonce}}

    KilnCMS.Test.Eventually.eventually(fn -> not (render(other) =~ "Overdue") end,
      message: fn -> "the other editor kept the Overdue pill" end
    )
  end

  # #2777: the form is rebuilt from the re-fetched record, so unsaved Settings
  # on a live page stop the attestation rather than vanishing with the form.
  test "Mark reviewed asks for a Save while Settings are unsaved", %{conn: conn} do
    admin = authed_user(:admin)
    page = published_page(admin, %{review_after_days: 5}) |> backdate!(40)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    lv
    |> form("#page-editor")
    |> render_change(%{
      "form" => %{"seo_title" => "Not saved yet"},
      "_target" => ["form", "seo_title"]
    })

    html = lv |> element("button[phx-click='mark_reviewed']") |> render_click()

    assert html =~ "Save your changes first."
    assert is_nil(CMS.get_page!(page.id, actor: admin).last_reviewed_at)
    assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Not saved yet"]))
  end

  # A draft's edit still waiting for the autosave debounce is saved first,
  # as a transition saves it, instead of being wiped by the rebuild.
  test "Mark reviewed saves a draft's pending edit first", %{conn: conn} do
    admin = authed_user(:admin)
    page = CMS.create_page!(%{title: "Before", slug: slug()}, actor: admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    lv |> form("#page-editor") |> render_change(%{"form" => %{"title" => "After"}})
    render_click(lv, "mark_reviewed", %{})

    reviewed = CMS.get_page!(page.id, actor: admin)
    assert reviewed.title == "After"
    assert reviewed.last_reviewed_at
    assert has_element?(lv, ~s(input[name="form[title]"][value="After"]))
  end

  test "an expired flagged record reads expired, not overdue", %{conn: conn} do
    admin = authed_user(:admin)

    page =
      published_page(admin, %{expiry_action: :flag})
      |> CMS.update_page!(
        %{unpublish_at: DateTime.add(DateTime.utc_now(), -86_400, :second)},
        actor: admin
      )

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")

    assert html =~ "Expired"
    assert html =~ "Mark reviewed"
  end
end
