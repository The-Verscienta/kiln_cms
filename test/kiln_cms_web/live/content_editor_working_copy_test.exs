defmodule KilnCMSWeb.ContentEditorWorkingCopyTest do
  @moduledoc """
  The content editor on a LIVE document (docs/working-copy.md): typing moves the
  working copy alone, the pill turns to "Live · draft" and the primary button to
  "Publish changes"; the menu offers "Discard the changes". Save holds the
  content settings in the working copy too (#1815) — nothing readers see moves
  until the changes are published.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest
  import KilnCMS.TipTapFixtures

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.WorkingCopy

  @password "password123456"

  defp authed_user(role) do
    email = "wc-live-#{System.unique_integer([:positive])}@example.com"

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

  defp slug, do: "wc-live-#{System.unique_integer([:positive])}"

  # A live document whose body is a rich-text block — the one the TipTap hook
  # pushes into, rather than a form input.
  defp live_rich_text_page(admin) do
    page =
      CMS.create_page!(
        %{
          title: "Live title",
          slug: slug(),
          blocks: [%{"_type" => "rich_text", "legacy_html" => ""}]
        },
        actor: admin
      )

    page = CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    reload(page)
  end

  defp live_page(admin) do
    page =
      CMS.create_page!(
        %{
          title: "Live title",
          slug: slug(),
          blocks: [%{"_type" => "heading", "text" => "Published heading"}]
        },
        actor: admin
      )

    page = CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    reload(page)
  end

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp heading_texts(blocks) do
    blocks
    |> KilnCMS.CMS.TypedBlocks.to_typed()
    |> Enum.map(fn %KilnCMS.Blocks.Heading{text: text} -> text end)
  end

  defp open(conn, user, page),
    do: conn |> log_in(user) |> live(~p"/editor/content/page/#{page.id}")

  defp type_title(lv, title) do
    lv
    |> form("#page-editor")
    |> render_change(%{"form" => %{"title" => title}, "_target" => ["form", "title"]})
  end

  # A Settings edit: no autosave, only the dirty flag.
  defp edit_setting(lv, field, value) do
    lv
    |> form("#page-editor")
    |> render_change(%{"form" => %{field => value}, "_target" => ["form", field]})
  end

  # Fire the debounce the way the timer would.
  defp autosave(lv) do
    send(lv.pid, :autosave)
    render(lv)
  end

  test "typing moves the working copy alone, and the chrome says so", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))

    {:ok, lv, html} = open(conn, editor, page)
    assert html =~ "Published"
    refute html =~ "Live · draft"
    refute has_element?(lv, "#publish-changes")

    type_title(lv, "Edited title")
    html = autosave(lv)

    # The row: readers' text untouched, the copy stamped.
    saved = reload(page)
    assert saved.title == "Live title"
    assert heading_texts(saved.blocks) == ["Published heading"]
    assert saved.working_title == "Edited title"
    assert heading_texts(saved.working_blocks) == ["Published heading"]
    assert WorkingCopy.pending?(saved)

    # The chrome: pill, primary button, menu, save line.
    assert html =~ "Live · draft"
    assert has_element?(lv, "#publish-changes", "Publish changes")
    assert has_element?(lv, "#live-draft-menu button", "Discard the changes")
    assert html =~ "Saved to the working copy"

    # The editor keeps showing the working copy, not the published title.
    assert has_element?(lv, ~s(input[name="form[title]"][value="Edited title"]))
  end

  test "Publish changes hands the working copy over, same URL and date", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Corrected title")
    autosave(lv)

    # A second edit still waiting for the debounce goes out too.
    type_title(lv, "Corrected title, final")
    html = lv |> element("#publish-changes") |> render_click()

    published = reload(page)
    assert published.title == "Corrected title, final"
    assert published.published_at == page.published_at
    assert published.slug == page.slug
    refute WorkingCopy.pending?(published)

    assert html =~ "Published your changes."
    refute html =~ "Live · draft"
    refute has_element?(lv, "#publish-changes")
    assert has_element?(lv, ~s(input[name="form[title]"][value="Corrected title, final"]))
  end

  test "Discard the changes puts the published text back", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Thrown away")
    autosave(lv)
    assert WorkingCopy.pending?(reload(page))

    html = lv |> element("#live-draft-menu button", "Discard the changes") |> render_click()

    discarded = reload(page)
    assert discarded.title == "Live title"
    refute WorkingCopy.pending?(discarded)

    assert html =~ "the published text is back"
    refute html =~ "Live · draft"
    assert has_element?(lv, ~s(input[name="form[title]"][value="Live title"]))

    # Kept as a version, as promised.
    assert CMS.list_page_versions!(actor: editor, tenant: page.org_id)
           |> Enum.any?(
             &(&1.version_source_id == page.id and &1.changes["working_title"] == "Thrown away")
           )
  end

  # #1815: Save on a live document used to put every setting live at once,
  # so a release found nothing to publish. Now a content setting joins the
  # working copy and nothing readers see moves until the changes are published.
  test "Save holds content settings in the working copy, beside the text", %{conn: conn} do
    editor = authed_user(:editor)
    admin = authed_user(:admin)
    page = live_page(admin)
    category = CMS.create_category!(%{name: "Held cat", slug: slug()}, actor: admin)
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Still a draft")
    autosave(lv)

    # A setting: no autosave, a dirty flag, then Save.
    html =
      lv
      |> form("#page-editor")
      |> render_change(%{
        "form" => %{"seo_title" => "Search title"},
        "_target" => ["form", "seo_title"]
      })

    assert html =~ "Unsaved changes"

    html =
      lv
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"category_id" => category.id}})

    assert html =~ "Readers see these changes once you publish them."
    refute html =~ "Unsaved changes"

    saved = reload(page)
    # Nothing readers get moved: not the setting, not the text …
    delivered = CMS.get_published_page_by_slug!(page.slug, page.locale)
    assert delivered.seo_title == nil
    assert delivered.category_id == nil
    assert delivered.title == "Live title"
    assert saved.seo_title == nil
    refute saved.search_text =~ "Search title"
    # … the copy holds all of it.
    assert saved.working_title == "Still a draft"
    assert WorkingCopy.view(saved).seo_title == "Search title"
    assert WorkingCopy.view(saved).category_id == category.id
    assert WorkingCopy.pending?(saved)

    # The editor shows the copy.
    assert has_element?(lv, ~s(input[name="form[title]"][value="Still a draft"]))
    assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Search title"]))
    assert has_element?(lv, "#publish-changes")

    # And Publish changes ships all of it at once.
    html = lv |> element("#publish-changes") |> render_click()
    assert html =~ "Published your changes."

    delivered = CMS.get_published_page_by_slug!(page.slug, page.locale)
    assert delivered.title == "Still a draft"
    assert delivered.seo_title == "Search title"
    assert delivered.category_id == category.id
    refute WorkingCopy.pending?(reload(page))
  end

  test "a settings-only Save starts a working copy a release will publish", %{conn: conn} do
    admin = authed_user(:admin)
    page = live_page(admin)
    {:ok, lv, _html} = open(conn, admin, page)

    lv
    |> form("#page-editor")
    |> render_submit(%{"form" => %{"seo_description" => "For the launch"}})

    saved = reload(page)
    assert WorkingCopy.pending?(saved)
    assert saved.working_title == "Live title"
    assert saved.seo_description == nil

    release = CMS.create_release!(%{name: "Launch #{slug()}"}, actor: admin)

    {:ok, item} =
      CMS.add_release_item(
        %{release_id: release.id, content_type: "page", content_id: page.id, action: :publish},
        actor: admin
      )

    assert KilnCMS.CMS.Releases.classify(item, authorize?: false, tenant: page.org_id) == :apply
  end

  test "a ticked tag is held: the picker shows it, readers do not", %{conn: conn} do
    admin = authed_user(:admin)
    page = live_page(admin)
    tag = CMS.create_tag!(%{name: "Held tag", slug: slug()}, actor: admin)
    {:ok, lv, _html} = open(conn, admin, page)

    lv
    |> form("#page-editor")
    |> render_submit(%{"form" => %{"tag_ids" => [tag.id]}})

    live_tags = CMS.get_page!(page.id, authorize?: false, tenant: page.org_id, load: [:tags]).tags
    assert live_tags == []
    assert WorkingCopy.held_ids(reload(page), :tag_ids) == [to_string(tag.id)]

    # Ticked in the picker, from the copy.
    assert has_element?(lv, ~s(input[type="checkbox"][value="#{tag.id}"][checked]))

    lv |> element("#publish-changes") |> render_click()

    live_tags = CMS.get_page!(page.id, authorize?: false, tenant: page.org_id, load: [:tags]).tags
    assert Enum.map(live_tags, & &1.id) == [tag.id]
  end

  test "a custom type's fields are held until the changes are published", %{conn: conn} do
    admin = authed_user(:admin)

    type =
      CMS.create_type_definition!(
        %{name: "dyn#{System.unique_integer([:positive])}", label: "Recipe"},
        actor: admin
      )

    CMS.create_field_definition!(
      %{type_definition_id: type.id, name: "servings", label: "Servings", field_type: :integer},
      actor: admin
    )

    entry =
      KilnCMS.CMS.ContentTypes.create!(
        type.name,
        %{title: "Pancakes", slug: slug(), custom_fields: %{"servings" => 2}},
        actor: admin
      )

    {:ok, entry} = KilnCMS.CMS.ContentTypes.transition(type.name, "publish", entry, actor: admin)

    {:ok, lv, _html} =
      conn |> log_in(admin) |> live(~p"/editor/content/#{type.name}/#{entry.id}")

    lv
    |> form("##{type.name}-editor")
    |> render_submit(%{"form" => %{"custom_fields" => %{"servings" => "6"}}})

    public = CMS.get_published_entry_by_slug!(entry.slug, entry.locale, type.id)
    assert public.custom_fields["servings"] == 2
    assert has_element?(lv, ~s(input[name="form[custom_fields][servings]"][value="6"]))

    lv |> element("#publish-changes") |> render_click()

    public = CMS.get_published_entry_by_slug!(entry.slug, entry.locale, type.id)
    assert public.custom_fields["servings"] == 6
  end

  # The lost-update guard (#1815): an API edit to a field the draft also
  # changed is not overwritten by "Publish changes" without a decision.
  describe "a live edit after the draft was saved" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      page = live_page(admin)
      {:ok, lv, _html} = open(conn, admin, page)

      lv
      |> form("#page-editor")
      |> render_submit(%{"form" => %{"seo_title" => "Mine", "seo_description" => "My words"}})

      # What a PATCH through the API does after the draft was saved; the
      # editor opened (or reloaded) since sees the live row as it is now.
      CMS.update_page!(reload(page), %{seo_title: "Theirs"}, actor: admin)
      {:ok, lv, _html} = open(conn, admin, page)
      %{admin: admin, page: page, lv: lv}
    end

    test "Publish changes asks instead of overwriting", %{page: page, lv: lv} do
      html = lv |> element("#publish-changes") |> render_click()

      assert html =~ "Someone changed the live page after you saved your draft"
      assert has_element?(lv, "#publish-conflict-seo_title", "SEO title")
      refute has_element?(lv, "#publish-conflict-seo_description")
      assert has_element?(lv, "#publish-conflicts-confirm[disabled]")

      # Nothing went live yet.
      live = CMS.get_published_page_by_slug!(page.slug, page.locale)
      assert live.seo_title == "Theirs"
      assert live.seo_description == nil
    end

    test "keeping the live version publishes the rest", %{page: page, lv: lv} do
      lv |> element("#publish-changes") |> render_click()

      lv
      |> element(~s(#publish-conflict-seo_title button[phx-value-choice="theirs"]))
      |> render_click()

      html = lv |> element("#publish-conflicts-confirm") |> render_click()
      assert html =~ "Published your changes."
      refute has_element?(lv, "#publish-conflicts")

      live = CMS.get_published_page_by_slug!(page.slug, page.locale)
      assert live.seo_title == "Theirs"
      assert live.seo_description == "My words"
      refute WorkingCopy.pending?(reload(page))
    end

    test "using mine for all overwrites, as chosen", %{page: page, lv: lv} do
      lv |> element("#publish-changes") |> render_click()

      lv
      |> element(~s(button[phx-click="conflict_choose_all"][phx-value-choice="mine"]))
      |> render_click()

      lv |> element("#publish-conflicts-confirm") |> render_click()

      live = CMS.get_published_page_by_slug!(page.slug, page.locale)
      assert live.seo_title == "Mine"
      assert live.seo_description == "My words"
    end

    test "Cancel closes the question and publishes nothing", %{page: page, lv: lv} do
      lv |> element("#publish-changes") |> render_click()
      lv |> element(~s(button[phx-click="conflict_cancel"])) |> render_click()

      refute has_element?(lv, "#publish-conflicts")
      assert WorkingCopy.pending?(reload(page))
    end

    # The panel's own Publish reaches the publish without the button's
    # unsaved-Settings check, and the publish rebuilds the form (#2777).
    test "its Publish asks for a Save while Settings are unsaved", %{page: page, lv: lv} do
      lv |> element("#publish-changes") |> render_click()
      edit_setting(lv, "seo_keywords", "not saved")

      lv
      |> element(~s(button[phx-click="conflict_choose_all"][phx-value-choice="theirs"]))
      |> render_click()

      html = lv |> element("#publish-conflicts-confirm") |> render_click()

      assert html =~ "Save draft first, then publish your changes."
      assert has_element?(lv, ~s(input[name="form[seo_keywords]"][value="not saved"]))
      assert CMS.get_published_page_by_slug!(page.slug, page.locale).seo_title == "Theirs"
      assert WorkingCopy.pending?(reload(page))
    end
  end

  test "Publish changes asks for a Save when settings are still unsaved", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Edited")
    autosave(lv)

    lv
    |> form("#page-editor")
    |> render_change(%{
      "form" => %{"seo_title" => "Not saved yet"},
      "_target" => ["form", "seo_title"]
    })

    html = lv |> element("#publish-changes") |> render_click()
    assert html =~ "Save draft first, then publish your changes."
    assert reload(page).title == "Live title"
  end

  # #2776: the text autosave rebuilds the form from the record it just wrote,
  # which holds none of the Settings edits still waiting for Save.
  describe "unsaved Settings edits across a text autosave" do
    test "stay on screen, and Save then holds them", %{conn: conn} do
      editor = authed_user(:editor)
      admin = authed_user(:admin)
      page = live_page(admin)
      {:ok, lv, _html} = open(conn, editor, page)

      edit_setting(lv, "seo_description", "Typed, not saved")
      type_title(lv, "Edited")
      html = autosave(lv)

      assert reload(page).working_title == "Edited"
      assert has_element?(lv, ~s(textarea[name="form[seo_description]"]), "Typed, not saved")
      assert html =~ "Unsaved changes"

      html = lv |> form("#page-editor") |> render_submit()
      assert html =~ "Readers see these changes once you publish them."
      assert WorkingCopy.view(reload(page)).seo_description == "Typed, not saved"

      lv |> element("#publish-changes") |> render_click()
      live = CMS.get_published_page_by_slug!(page.slug, page.locale)
      assert live.title == "Edited"
      assert live.seo_description == "Typed, not saved"
    end

    # The picked image is shown from a row resolved off the form's value; one
    # created after the editor opened is outside its media window, so the row
    # has to be resolved again for the form the edits went back onto.
    test "a picked featured image stays shown", %{conn: conn} do
      editor = authed_user(:editor)
      page = live_page(authed_user(:admin))
      {:ok, lv, _html} = open(conn, editor, page)

      image =
        CMS.create_media_item!(
          %{
            filename: "picked-later.png",
            content_type: "image/png",
            byte_size: 1024,
            storage_key: "uploads/picked-later-#{System.unique_integer([:positive])}.png",
            url: "/uploads/picked-later.png"
          },
          actor: editor
        )

      render_click(lv, "pick_image", %{"index" => "featured", "id" => image.id})
      assert render(lv) =~ "picked-later.png"

      type_title(lv, "Edited")
      html = autosave(lv)

      assert html =~ "picked-later.png"
      assert html =~ "Unsaved changes"
      assert has_element?(lv, ~s(input[name="form[featured_image_id]"][value="#{image.id}"]))
    end

    # The settings go back without `blocks`: `Form.params/1` does not carry
    # the rich-text bodies, so re-sending them would blank the body just saved.
    test "a body pushed by the editor hook is saved and the settings kept", %{conn: conn} do
      editor = authed_user(:editor)
      page = live_rich_text_page(authed_user(:admin))
      [%Ash.Union{value: block}] = page.blocks
      {:ok, lv, _html} = open(conn, editor, page)

      edit_setting(lv, "seo_title", "Kept title")

      render_hook(lv, "rich_text_body", %{
        "id" => block.id,
        "idx" => "0",
        "doc" => doc([para("typed into the live page")])
      })

      html = autosave(lv)

      assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Kept title"]))
      assert html =~ "Unsaved changes"

      saved = reload(page)

      assert [
               %Ash.Union{
                 value: %{body: [%{"children" => [%{"text" => "typed into the live page"}]}]}
               }
             ] =
               saved.working_blocks

      # A second autosave from the rebuilt form keeps the body too.
      type_title(lv, "Edited")
      autosave(lv)

      assert [
               %Ash.Union{
                 value: %{body: [%{"children" => [%{"text" => "typed into the live page"}]}]}
               }
             ] =
               reload(page).working_blocks

      assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Kept title"]))
    end
  end

  # #2777: a write that rebuilds the form asks for a Save instead of dropping
  # the Settings edits on the floor; Discard drops them on purpose.
  describe "unsaved Settings edits and the workflow" do
    test "Unpublish asks for a Save and keeps them", %{conn: conn} do
      admin = authed_user(:admin)
      page = live_page(admin)
      {:ok, lv, _html} = open(conn, admin, page)

      edit_setting(lv, "seo_title", "Not saved yet")
      html = render_click(lv, "workflow", %{"action" => "unpublish"})

      assert html =~ "Save your changes before changing this content&#39;s state."
      assert reload(page).state == :published
      assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Not saved yet"]))
      assert html =~ "Unsaved changes"
    end

    test "Unpublish without them still unpublishes", %{conn: conn} do
      admin = authed_user(:admin)
      page = live_page(admin)
      {:ok, lv, _html} = open(conn, admin, page)

      render_click(lv, "workflow", %{"action" => "unpublish"})

      assert reload(page).state == :draft
    end

    test "Discard drops them, and Publish changes works afterwards", %{conn: conn} do
      editor = authed_user(:editor)
      page = live_page(authed_user(:admin))
      {:ok, lv, _html} = open(conn, editor, page)

      type_title(lv, "Thrown away")
      autosave(lv)
      edit_setting(lv, "seo_title", "Thrown away too")

      html = render_click(lv, "workflow", %{"action" => "discard_changes"})

      assert html =~ "the published text is back"
      refute has_element?(lv, ~s(input[name="form[seo_title]"][value="Thrown away too"]))
      refute html =~ "Unsaved changes"

      type_title(lv, "Kept this time")
      autosave(lv)
      html = lv |> element("#publish-changes") |> render_click()

      refute html =~ "Save draft first"
      assert html =~ "Published your changes."
      assert reload(page).title == "Kept this time"
    end
  end

  # #3285: Discard cancels the autosave timer so it cannot write the text
  # being discarded. A refused discard (here, by a scope narrowed under the
  # open session) used to leave that text `:pending` with no timer, unsaved
  # until the next keystroke.
  test "a refused Discard gives text waiting for autosave its timer back", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Saved into the copy")
    autosave(lv)
    type_title(lv, "Still waiting")
    assert %{save_state: :pending} = :sys.get_state(lv.pid).socket.assigns

    # The editor may now author posts only, so the discard is refused by policy.
    :sys.replace_state(lv.pid, fn state ->
      put_in(state.socket.assigns.actor.editable_types, ["post"])
    end)

    html = render_click(lv, "workflow", %{"action" => "discard_changes"})

    refute html =~ "the published text is back"
    assert reload(page).working_title == "Saved into the copy"

    assert %{save_state: :pending, autosave_timer: timer} = :sys.get_state(lv.pid).socket.assigns
    assert is_reference(timer)
    assert has_element?(lv, ~s(input[name="form[title]"][value="Still waiting"]))
  end

  test "Discard the changes puts the published settings back too", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    lv
    |> form("#page-editor")
    |> render_submit(%{"form" => %{"seo_title" => "Thrown away"}})

    assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Thrown away"]))

    lv |> element("#live-draft-menu button", "Discard the changes") |> render_click()

    discarded = reload(page)
    refute WorkingCopy.pending?(discarded)
    assert discarded.working_fields == %{}
    refute has_element?(lv, ~s(input[name="form[seo_title]"][value="Thrown away"]))
  end

  test "Save flushes a text edit still waiting for the debounce into the copy", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Typed then saved")
    lv |> form("#page-editor") |> render_submit()

    saved = reload(page)
    assert saved.title == "Live title"
    assert saved.working_title == "Typed then saved"
  end

  test "a title typed back to the published one is no working copy", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Edited")
    autosave(lv)
    assert WorkingCopy.pending?(reload(page))

    type_title(lv, "Live title")
    html = autosave(lv)

    refute WorkingCopy.pending?(reload(page))
    refute html =~ "Live · draft"
  end

  # An edit that does not come through the form's own change event — the TipTap
  # hook pushes its document, `AshPhoenix.Form.params/1` only round-trips
  # TOUCHED fields, and the form is rebuilt untouched after every write — used
  # to submit `blocks` with no `title` at all. The working copy is written
  # whole, so the absent param landed as an explicit `nil`: the title input went
  # blank and "Publish changes" then failed forever against a `title` that
  # cannot be null, leaving a live document that saved and never went live.
  test "a body pushed by the editor hook keeps the title and still publishes", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_rich_text_page(authed_user(:admin))
    [%Ash.Union{value: block}] = page.blocks

    {:ok, lv, _html} = open(conn, editor, page)

    render_hook(lv, "rich_text_body", %{
      "id" => block.id,
      "idx" => "0",
      "doc" => doc([para("typed into the live page")])
    })

    html = autosave(lv)

    saved = reload(page)
    assert saved.working_title == "Live title"
    assert WorkingCopy.pending?(saved)
    assert has_element?(lv, ~s(input[name="form[title]"][value="Live title"]))
    assert html =~ "Live · draft"

    html = lv |> element("#publish-changes") |> render_click()
    assert html =~ "Published your changes."

    published = reload(page)
    assert published.title == "Live title"
    refute WorkingCopy.pending?(published)

    assert [%Ash.Union{value: %{body: [%{"children" => [%{"text" => text}]}]}}] = published.blocks
    assert text == "typed into the live page"
  end

  # The same absent-title hole through a second door: every block operation
  # rebuilds the params from the form (`AshPhoenix.Form.params/1`) and puts its
  # own `blocks` on them, so none of them carry the title either.
  test "adding a block keeps the working title", %{conn: conn} do
    editor = authed_user(:editor)
    page = live_page(authed_user(:admin))
    {:ok, lv, _html} = open(conn, editor, page)

    type_title(lv, "Edited title")
    autosave(lv)

    render_click(lv, "add_block", %{"type" => "heading"})
    autosave(lv)

    saved = reload(page)
    assert saved.title == "Live title"
    assert saved.working_title == "Edited title"
    assert has_element?(lv, ~s(input[name="form[title]"][value="Edited title"]))
  end

  # A working copy that cannot be promoted — the title emptied on a live
  # document — must say which field is in the way. The generic refusal left the
  # editor clicking a button that did nothing.
  test "a publish the row refuses names the field", %{conn: conn} do
    admin = authed_user(:admin)
    page = live_page(admin)

    {:ok, _} =
      CMS.save_page_working_copy(page, %{working_title: nil, working_blocks: page.blocks},
        actor: admin,
        tenant: page.org_id
      )

    # Stamped by hand: `:save_working_copy` clears a copy that matches the live
    # text, and a blank title is only reachable through the editor's own path.
    Ash.Seed.update!(reload(page), %{working_copy_at: DateTime.utc_now()})

    {:ok, lv, _html} = open(conn, admin, reload(page))
    html = lv |> element("#publish-changes") |> render_click()

    assert html =~ "Title"
    refute html =~ "That action isn&#39;t allowed right now."
    assert WorkingCopy.pending?(reload(page))
  end

  test "the content list marks a live record edited since publishing", %{conn: conn} do
    admin = authed_user(:admin)
    page = live_page(admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor?status=published")
    refute html =~ "edited since publishing"

    {:ok, _} =
      CMS.save_page_working_copy(page, %{working_title: "Ahead", working_blocks: page.blocks},
        actor: admin,
        tenant: page.org_id
      )

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor?status=published")
    assert html =~ "edited since publishing"
  end

  test "the signed-in preview shows the working copy and says so", %{conn: conn} do
    admin = authed_user(:admin)
    page = live_page(admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/preview/page/#{page.id}")
    assert html =~ "Preview of the published text"
    assert html =~ "Live title"

    {:ok, _} =
      CMS.save_page_working_copy(
        page,
        %{
          working_title: "Working title",
          working_blocks: [%{"_type" => "heading", "text" => "Working heading"}]
        },
        actor: admin,
        tenant: page.org_id
      )

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/preview/page/#{page.id}")
    assert html =~ "Previewing unpublished changes"
    assert html =~ "Working title"
    assert html =~ "Working heading"
    refute html =~ "Published heading"

    # Readers still get the published page.
    assert CMS.get_published_page_by_slug!(page.slug, page.locale).title == "Live title"
  end
end
