defmodule KilnCMSWeb.EditorLivePublishChangesTest do
  @moduledoc """
  The content list's bulk **Publish changes**: when it is offered and to whom,
  the question it asks, and what it says it published, skipped and refused.
  """
  # `async: false`: the safety-field list is one cached row per organization.
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.EditorialSettings
  alias KilnCMS.CMS.WorkingCopy

  @password "password123456"
  @button ~s(#bulk-actions button[phx-value-action="publish_changes"])

  defp authed_user(role, extra \\ %{}) do
    email = "elpc-#{System.unique_integer([:positive])}@example.com"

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

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp open(conn, user, path \\ "/editor") do
    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      |> live(path)

    lv
  end

  defp allow_editors!(admin, value) do
    {:ok, _} =
      EditorialSettings.save(%{editors_can_publish: value},
        actor: admin,
        tenant: Accounts.default_org_id()
      )
  end

  defp live!(admin, title) do
    page =
      CMS.create_page!(
        %{title: title, slug: "elpc-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    CMS.publish_page!(page, %{}, actor: admin)
    page
  end

  defp hold!(page, fields, admin) do
    {:ok, _} = CMS.save_page_working_copy(stored(page), %{fields: fields}, actor: admin)
    page
  end

  defp pending!(admin, title),
    do: admin |> live!(title) |> hold!(%{"seo_title" => "Held"}, admin)

  defp stored(page), do: CMS.get_page!(page.id, authorize?: false)

  defp tick(lv, page),
    do: lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()

  defp click(lv, selector), do: lv |> element(selector) |> render_click()
  defp confirm(lv), do: click(lv, ~s(button[phx-click="confirm_bulk"]))

  setup do
    %{admin: authed_user(:admin)}
  end

  test "is offered once a ticked row is live with unpublished changes", ctx do
    plain = live!(ctx.admin, "Plain")
    pending = pending!(ctx.admin, "Pending")
    lv = open(ctx.conn, ctx.admin)

    tick(lv, plain)
    refute has_element?(lv, @button)
    tick(lv, pending)
    assert has_element?(lv, @button, "Publish changes")
    tick(lv, pending)
    refute has_element?(lv, @button)
  end

  test "asks with the count, publishes, and says what it skipped", ctx do
    plain = live!(ctx.admin, "Plain")
    pages = for n <- 1..2, do: pending!(ctx.admin, "Pending #{n}")
    gone = pending!(ctx.admin, "Gone")
    lv = open(ctx.conn, ctx.admin)
    Enum.each([plain, gone | pages], &tick(lv, &1))

    click(lv, @button)
    assert has_element?(lv, "#bulk-confirm-prompt", "unpublished changes of 3 items")
    assert has_element?(lv, "#bulk-confirm-rest", "1 other selected item")
    assert stored(hd(pages)).seo_title == nil

    CMS.destroy_page!(stored(gone), actor: ctx.admin)
    html = confirm(lv)

    assert html =~ "Published the changes of 2 items."
    assert html =~ "1 item skipped: it has no unpublished changes."
    assert html =~ "1 item no longer exists."
    refute has_element?(lv, "#publish-changes-report")
    refute has_element?(lv, "#bulk-actions")
    for page <- pages, do: assert(stored(page).seo_title == "Held")

    # The list is read again, so the rows lose their marker.
    refute has_element?(lv, "#page-#{hd(pages).id}", "edited since publishing")
  end

  test "lists what it refused with the reason and a link, until closed", ctx do
    safety = pending!(ctx.admin, "Dosage")
    stale = ctx.admin |> live!("Stale") |> hold!(%{"seo_description" => "One"}, ctx.admin)

    save =
      &CMS.save_site_safety_fields!(%{fields: &1},
        actor: ctx.admin,
        tenant: Accounts.default_org_id()
      )

    save.(%{"page" => ["seo_title"]})
    on_exit(fn -> save.(%{}) end)

    lv = open(ctx.conn, ctx.admin)
    Enum.each([safety, stale], &tick(lv, &1))
    click(lv, @button)
    hold!(stale, %{"seo_description" => "Two"}, ctx.admin)
    html = confirm(lv)

    assert html =~ "Published the changes of 0 items."
    assert html =~ "2 items refused"
    assert has_element?(lv, "#publish-changes-refused-#{safety.id}", "touches a safety field")
    assert has_element?(lv, "#publish-changes-refused-#{stale.id}", "changed after you chose")

    assert has_element?(
             lv,
             ~s(#publish-changes-refused-#{safety.id} a[href="/editor/content/page/#{safety.id}"]),
             "Dosage"
           )

    assert WorkingCopy.pending?(stored(safety))
    assert stored(stale).seo_description == nil

    click(lv, ~s(button[phx-click="close_publish_report"]))
    refute has_element?(lv, "#publish-changes-report")
  end

  test "the refused list shows when the current filter matches nothing any more", ctx do
    page = ctx.admin |> live!("Clash") |> hold!(%{"seo_title" => "Held"}, ctx.admin)
    other = pending!(ctx.admin, "Fine")
    CMS.update_page!(stored(page), %{seo_title: "From the API"}, actor: ctx.admin)
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMSWeb.Presence.topic("page", other.id))

    lv = open(ctx.conn, ctx.admin)
    Enum.each([page, other], &tick(lv, &1))
    render_patch(lv, "/editor?unpublished_changes=1&q=Fine")
    click(lv, @button)
    confirm(lv)

    refute has_element?(lv, "#content-list")
    assert has_element?(lv, "#publish-changes-refused-#{page.id}", "live page was changed")
    # An open editor of the published one is told.
    assert_receive {:record_saved, _from}
  end

  test "a failed check is not called nothing to publish", ctx do
    page = pending!(ctx.admin, "Pending")
    lv = open(ctx.conn, ctx.admin)
    tick(lv, page)

    html = KilnCMS.Test.FailingReads.error_reads(:page, fn -> click(lv, @button) end)
    assert html =~ "could not be checked just now"
    refute has_element?(lv, "#bulk-confirm")
  end

  test "another tick takes the question away, and a second confirm does nothing", ctx do
    [one, two] = for n <- 1..2, do: pending!(ctx.admin, "Pending #{n}")
    lv = open(ctx.conn, ctx.admin)
    tick(lv, one)
    click(lv, @button)
    tick(lv, two)
    refute has_element?(lv, "#bulk-confirm")

    render_hook(lv, "confirm_bulk", %{})
    assert WorkingCopy.pending?(stored(one))
    assert WorkingCopy.pending?(stored(two))
  end

  test "the list's Publish still leaves a live record's changes alone", ctx do
    page = pending!(ctx.admin, "Pending")
    lv = open(ctx.conn, ctx.admin)
    tick(lv, page)
    click(lv, ~s(#bulk-actions button[phx-value-action="publish"]))
    assert confirm(lv) =~ "1 skipped"
    assert WorkingCopy.pending?(stored(page))
  end

  test "says so when nothing selected has changes", ctx do
    page = pending!(ctx.admin, "Pending")
    lv = open(ctx.conn, ctx.admin)
    tick(lv, page)
    CMS.discard_page_changes!(stored(page), %{}, actor: ctx.admin)
    assert click(lv, @button) =~ "None of the selected items has unpublished changes."
    refute has_element?(lv, "#bulk-confirm")
  end

  describe "an editor" do
    test "is not offered it where only admins publish, and a crafted event is refused", ctx do
      allow_editors!(ctx.admin, false)
      page = pending!(ctx.admin, "Pending")
      lv = open(ctx.conn, authed_user(:editor))
      tick(lv, page)
      refute has_element?(lv, @button)

      html = render_hook(lv, "bulk", %{"action" => "publish_changes"})
      assert html =~ "Only an admin can publish the changes of many items at once"
      render_hook(lv, "confirm_bulk", %{})
      assert WorkingCopy.pending?(stored(page))
    end

    test "publishes where the site lets editors, until the switch goes off", ctx do
      allow_editors!(ctx.admin, true)
      [one, two] = for n <- 1..2, do: pending!(ctx.admin, "Pending #{n}")
      lv = open(ctx.conn, authed_user(:editor))

      tick(lv, one)
      click(lv, @button)
      assert confirm(lv) =~ "Published the changes of 1 item."
      refute WorkingCopy.pending?(stored(one))

      tick(lv, two)
      click(lv, @button)
      allow_editors!(ctx.admin, false)
      assert confirm(lv) =~ "Only an admin can publish the changes of many items at once"
      assert WorkingCopy.pending?(stored(two))
    end

    test "is told a type outside their scope is not theirs", ctx do
      allow_editors!(ctx.admin, true)
      page = pending!(ctx.admin, "Pending")
      slug = "elpc-post-#{System.unique_integer([:positive])}"
      CMS.create_post!(%{title: "Theirs", slug: slug}, actor: ctx.admin)
      lv = open(ctx.conn, authed_user(:editor, %{editable_types: ["post"]}))
      # The list does not show them the row; the events can still name it.
      render_hook(lv, "toggle_select", %{"key" => "page:#{page.id}"})
      render_hook(lv, "bulk", %{"action" => "publish_changes"})
      confirm(lv)

      assert has_element?(lv, "#publish-changes-refused-#{page.id}", "edit this content type")
      assert WorkingCopy.pending?(stored(page))
    end
  end
end
