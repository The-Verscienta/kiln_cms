defmodule KilnCMSWeb.ContentEditorRestoreUnsavedTest do
  @moduledoc """
  A restore rebuilds the editor's form, so what only that form holds is not
  dropped without a word (#3969): text waiting for autosave is saved first, and
  unsaved Settings stay unless the version would change settings. What the
  restore can't bring back is listed before it runs (#3995).
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  setup %{conn: conn} do
    email = "runs-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{admin: admin, conn: conn}
  end

  defp field!(admin, attrs) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :page,
          name: "runs_#{System.unique_integer([:positive])}",
          label: "Runs"
        },
        attrs
      ),
      actor: admin
    )
  end

  defp page!(admin, attrs \\ %{}) do
    CMS.create_page!(
      Map.merge(%{title: "One", slug: "runs-#{System.unique_integer([:positive])}"}, attrs),
      actor: admin
    )
  end

  defp stored(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp versions(page) do
    CMS.list_page_versions!(authorize?: false, tenant: page.org_id)
    |> Enum.filter(&(&1.version_source_id == page.id))
    |> Enum.sort_by(& &1.version_inserted_at, DateTime)
  end

  defp open(conn, page) do
    {:ok, lv, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
    lv
  end

  defp type(lv, field, value) do
    lv
    |> form("#page-editor")
    |> render_change(%{"form" => %{field => value}, "_target" => ["form", field]})
  end

  defp assigns(lv), do: :sys.get_state(lv.pid).socket.assigns
  defp preview(lv, version), do: render_click(lv, "restore", %{"version_id" => version.id})

  defp confirm(lv, version),
    do: render_click(lv, "confirm_restore", %{"version_id" => version.id})

  describe "text waiting for autosave" do
    setup %{admin: admin, conn: conn} do
      page = page!(admin)
      [first] = versions(page)
      page = CMS.update_page!(page, %{title: "Two"}, actor: admin)
      %{page: page, first: first, lv: open(conn, page)}
    end

    test "is saved before the preview, and so is in the history", ctx do
      type(ctx.lv, "title", "Typed")
      assert assigns(ctx.lv).save_state == :pending

      preview(ctx.lv, ctx.first)
      assert has_element?(ctx.lv, "#confirm-restore")
      assert stored(ctx.page).title == "Typed"
      assert %{save_state: :saved, autosave_timer: nil} = assigns(ctx.lv)

      assert confirm(ctx.lv, ctx.first) =~ "Restored that version."
      assert stored(ctx.page).title == "One"
      assert Enum.any?(versions(ctx.page), &(&1.changes["title"] == "Typed"))
    end

    test "typed while the preview is open is saved, and the preview shown again", ctx do
      preview(ctx.lv, ctx.first)
      type(ctx.lv, "title", "Typed late")

      assert confirm(ctx.lv, ctx.first) =~ "That version changed since the preview."
      assert has_element?(ctx.lv, "#confirm-restore")
      assert stored(ctx.page).title == "Typed late"

      assert confirm(ctx.lv, ctx.first) =~ "Restored that version."
      assert Enum.any?(versions(ctx.page), &(&1.changes["title"] == "Typed late"))
    end

    test "that can't be saved stops the restore and stays on screen", ctx do
      type(ctx.lv, "title", "")

      assert preview(ctx.lv, ctx.first) =~ "Couldn&#39;t save your latest changes"
      refute has_element?(ctx.lv, "#restore-preview-dialog")
      assert stored(ctx.page).title == "Two"
      refute has_element?(ctx.lv, ~s(#page-editor input[name="form[title]"][value="Two"]))
    end

    test "a version its autosave replaced is reported, with a fresh list", ctx do
      type(ctx.lv, "title", "Typed")
      send(ctx.lv.pid, :autosave)
      render(ctx.lv)
      autosave = List.last(versions(ctx.page))

      type(ctx.lv, "title", "Typed more")
      html = preview(ctx.lv, autosave)

      refute Enum.any?(versions(ctx.page), &(&1.id == autosave.id))
      assert html =~ "That version is no longer in the history"
      refute has_element?(ctx.lv, "#restore-preview-dialog")
      refute has_element?(ctx.lv, ~s([phx-value-version_id="#{autosave.id}"]))
      assert stored(ctx.page).title == "Typed more"
    end
  end

  test "text on content that doesn't autosave has to be saved first", %{admin: admin, conn: conn} do
    page = page!(admin)
    [first] = versions(page)
    page = CMS.submit_page_for_review!(page, %{}, actor: admin)
    lv = open(conn, page)
    type(lv, "title", "Typed")
    assert assigns(lv).save_state == :unsaved

    assert preview(lv, first) =~ "Save your changes first."
    refute has_element?(lv, "#restore-preview-dialog")
    assert has_element?(lv, ~s(#page-editor input[name="form[title]"][value="Typed"]))
  end

  # The session that saves the shared text may not have a title typed here.
  test "text another session is saving has to be saved first", %{admin: admin, conn: conn} do
    page = page!(admin)
    [first] = versions(page)
    lv = open(conn, page)
    type(lv, "title", "Typed")

    :sys.replace_state(lv.pid, fn state ->
      put_in(state.socket, Phoenix.Component.assign(state.socket, :save_state, :synced))
    end)

    assert preview(lv, first) =~ "Save your changes first."
    refute has_element?(lv, "#restore-preview-dialog")
    assert stored(page).title == "One"
  end

  describe "unsaved Settings on a live page" do
    setup %{admin: admin, conn: conn} do
      page = CMS.publish_page!(page!(admin, %{seo_title: "SEO one"}), %{}, actor: admin)
      page = CMS.save_page_working_copy!(page, %{working_title: "Held one"}, actor: admin)
      same = List.last(versions(page))

      # Later saves of the copy would replace that version's, but for a write
      # of another kind between them (`Changes.CoalesceAutosaveVersions`).
      page = CMS.restore_page_version!(stored(page), %{version_id: same.id}, actor: admin)

      page =
        CMS.save_page_working_copy!(page, %{working_title: "Held two"}, actor: admin)

      %{page: page, same: same, lv: open(conn, page)}
    end

    test "do not keep typed text from being saved to the copy first", ctx do
      type(ctx.lv, "title", "Typed live")
      preview(ctx.lv, ctx.same)
      assert stored(ctx.page).working_title == "Typed live"

      assert confirm(ctx.lv, ctx.same) =~ "Restored that version."
      assert %{title: "One", working_title: "Held one"} = stored(ctx.page)
      assert Enum.any?(versions(ctx.page), &(&1.changes["working_title"] == "Typed live"))
    end

    test "stay when the version changes no setting", ctx do
      type(ctx.lv, "seo_title", "My SEO")
      preview(ctx.lv, ctx.same)
      assert confirm(ctx.lv, ctx.same) =~ "Restored that version."

      assert stored(ctx.page).working_title == "Held one"
      assert assigns(ctx.lv).settings_dirty?
      assert has_element?(ctx.lv, ~s([name="form[seo_title]"][value="My SEO"]))

      ctx.lv |> form("#page-editor") |> render_submit()
      assert stored(ctx.page).working_fields["seo_title"] == "My SEO"
      assert stored(ctx.page).working_title == "Held one"
    end

    test "stop a version that would change them", ctx do
      CMS.save_page_working_copy!(ctx.page, %{fields: %{"seo_title" => "SEO two"}},
        actor: ctx.admin
      )

      lv = open(ctx.conn, ctx.page)
      type(lv, "seo_title", "My SEO")

      assert preview(lv, ctx.same) =~ "That version would change settings"
      refute has_element?(lv, "#restore-preview-dialog")
      assert has_element?(lv, ~s([name="form[seo_title]"][value="My SEO"]))
      assert stored(ctx.page).working_title == "Held two"
    end

    test "stop a version that would change held tags", ctx do
      tag =
        CMS.create_tag!(
          %{name: "Runs", slug: "runs-#{System.unique_integer([:positive])}"},
          actor: ctx.admin
        )

      CMS.save_page_working_copy!(ctx.page, %{fields: %{"tag_ids" => [tag.id]}}, actor: ctx.admin)

      lv = open(ctx.conn, ctx.page)
      type(lv, "seo_title", "My SEO")
      assert preview(lv, ctx.same) =~ "That version would change settings"
    end
  end

  test "values that can't be brought back are listed, then named", %{admin: admin, conn: conn} do
    size = field!(admin, %{label: "Size", field_type: :select, options: ["s", "gigantic"]})
    page = page!(admin, %{custom_fields: %{size.name => "gigantic"}})
    [first] = versions(page)

    page =
      CMS.update_page!(page, %{title: "Two", custom_fields: %{size.name => "s"}}, actor: admin)

    CMS.update_field_definition!(size, %{options: ["s"]}, actor: admin)

    lv = open(conn, page)
    preview(lv, first)

    assert has_element?(lv, "#restore-preview-left-out", "These values can't be brought back")
    row = lv |> element(~s(#restore-preview-left-out [data-left-out="#{size.name}"])) |> render()
    assert row =~ "Size"
    refute row =~ "gigantic"

    html = confirm(lv, first)
    assert html =~ "Restored that version, without"
    assert html =~ "Size."
    refute Map.has_key?(stored(page).custom_fields, size.name)
    assert stored(page).title == "One"
  end

  test "a clean restore lists nothing", %{admin: admin, conn: conn} do
    page = page!(admin)
    [first] = versions(page)
    page = CMS.update_page!(page, %{title: "Two"}, actor: admin)
    lv = open(conn, page)

    preview(lv, first)
    assert has_element?(lv, "#confirm-restore")
    refute has_element?(lv, "#restore-preview-left-out")
  end
end
