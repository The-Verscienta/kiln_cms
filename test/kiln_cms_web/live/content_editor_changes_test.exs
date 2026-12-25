defmodule KilnCMSWeb.ContentEditorChangesTest do
  @moduledoc """
  The History panel's read-only Changes list: a document's recent saves from
  the block event log, and a preview of the blocks as one of them left the
  document. Nothing here writes.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.History

  @password "password123456"

  defp authed_user(role, attrs \\ %{}) do
    email = "chg-#{System.unique_integer([:positive])}@example.com"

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

  defp open_editor(conn, user, record, kind \\ "page") do
    {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/#{kind}/#{record.id}")
    lv
  end

  defp open_history(lv), do: render_click(lv, "switch_inspector_tab", %{"tab" => "history"})

  defp slug, do: "chg-#{System.unique_integer([:positive])}"
  defp heading(text), do: %{"_type" => "heading", "text" => text, "level" => 2}

  defp stored(page) do
    CMS.get_page!(page.id, authorize?: false, tenant: page.org_id).blocks
    |> TypedBlocks.canonical()
  end

  defp saves(record, type \\ :page),
    do: History.changes(type, record.id, org_id: record.org_id).saves

  # Three saves: created with one block; that block edited and a second added
  # (two events, one save); the first removed.
  defp page_with_three_saves(actor) do
    page =
      CMS.create_page!(%{title: "Doc", slug: slug(), blocks: [heading("First wording")]},
        actor: actor
      )

    [one] = stored(page)

    page =
      CMS.update_page!(
        page,
        %{blocks: [Map.put(one, "text", "Second wording"), heading("Added later")]},
        actor: actor
      )

    [_one, two] = stored(page)
    CMS.update_page!(page, %{blocks: [two]}, actor: actor)
  end

  defp rows(lv) do
    lv
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#history-changes-list > li")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  defp preview(lv, seq), do: render_click(lv, "preview_change", %{"seq" => to_string(seq)})

  defp previewed(lv), do: lv |> element("#change-preview-blocks") |> render()

  test "nothing is shown until the History tab is opened", %{conn: conn} do
    editor = authed_user(:editor)
    lv = open_editor(conn, editor, page_with_three_saves(editor))

    refute has_element?(lv, "#history-changes")

    open_history(lv)
    assert has_element?(lv, "#history-changes-list")
  end

  test "lists one entry per save, newest first, with what each did and who", %{conn: conn} do
    editor = authed_user(:editor, %{name: "Edie Editor"})
    lv = open_editor(conn, editor, page_with_three_saves(editor))
    open_history(lv)

    assert [third, second, first] = rows(lv)

    assert third =~ "1 block removed"
    assert second =~ "1 block edited · 1 block added"
    assert first =~ "Content saved"
    assert Enum.all?([third, second, first], &(&1 =~ "Edie Editor"))

    refute has_element?(lv, "#history-changes-older")
    refute render(lv) =~ "block_updated"
  end

  test "a save with no user behind it is the system's", %{conn: conn} do
    editor = authed_user(:editor)

    page =
      CMS.create_page!(%{title: "Doc", slug: slug(), blocks: [heading("By a job")]},
        authorize?: false
      )

    lv = open_editor(conn, editor, page)
    open_history(lv)

    assert [row] = rows(lv)
    assert row =~ "System or API"
  end

  test "previewing an older save shows the blocks as it left them", %{conn: conn} do
    editor = authed_user(:editor)
    page = page_with_three_saves(editor)
    [_third, second, first] = saves(page)

    lv = open_editor(conn, editor, page)
    open_history(lv)

    html = preview(lv, first.seq)
    assert html =~ "Blocks as of"
    assert html =~ "A past state"
    assert previewed(lv) =~ "First wording"
    refute previewed(lv) =~ "Second wording"
    refute previewed(lv) =~ "Added later"

    preview(lv, second.seq)
    assert previewed(lv) =~ "Second wording"
    assert previewed(lv) =~ "Added later"
    refute previewed(lv) =~ "First wording"

    render_click(lv, "close_change_preview", %{})
    refute has_element?(lv, "#change-preview-dialog")

    # Looking wrote nothing.
    assert length(saves(page)) == 3
    assert [%{"text" => "Added later"}] = stored(page)
  end

  test "a seq that is not a listed save's last event previews nothing", %{conn: conn} do
    editor = authed_user(:editor)
    page = page_with_three_saves(editor)
    [_third, second, _first] = saves(page)

    lv = open_editor(conn, editor, page)
    open_history(lv)

    # Inside the second save: its first event, a state the document never held.
    preview(lv, second.seq - 1)
    refute has_element?(lv, "#change-preview-dialog")

    for forged <- ["9999", "0", "-1", "2 OR 1=1", ""] do
      render_click(lv, "preview_change", %{"seq" => forged})
      refute has_element?(lv, "#change-preview-dialog")
    end

    render_click(lv, "preview_change", %{"seq" => 2})
    render_click(lv, "preview_change", %{})
    refute has_element?(lv, "#change-preview-dialog")
  end

  test "the document named in an event is ignored: only this record's log is read",
       %{conn: conn} do
    editor = authed_user(:editor)
    page = page_with_three_saves(editor)

    other =
      CMS.create_page!(%{title: "Other", slug: slug(), blocks: [heading("Someone else's")]},
        actor: editor
      )

    lv = open_editor(conn, editor, page)
    open_history(lv)

    render_click(lv, "preview_change", %{
      "seq" => "1",
      "document_id" => other.id,
      "id" => other.id,
      "document_type" => "page",
      "org_id" => Ecto.UUID.generate()
    })

    assert previewed(lv) =~ "First wording"
    refute previewed(lv) =~ "Someone else"
  end

  test "another organization's events for the same document id never appear", %{conn: conn} do
    editor = authed_user(:editor)
    page = page_with_three_saves(editor)
    foreign = org("chg-foreign")

    # No foreign key reaches the content tables from the log, so a second org
    # can hold events under the same document id.
    for seq <- 1..5 do
      blocks = [Map.put(heading("Foreign #{seq}"), "id", Ecto.UUID.generate())]

      {:ok, %{seq: ^seq}} =
        History.record(
          :page,
          page.id,
          :snapshot,
          %{"blocks" => blocks, "head" => History.digest(blocks)},
          org_id: foreign.id
        )
    end

    lv = open_editor(conn, editor, page)
    open_history(lv)

    assert length(rows(lv)) == 3
    refute render(lv) =~ "Foreign"

    # Seq 1 exists in both logs, seq 5 only in the foreign one.
    preview(lv, 1)
    assert previewed(lv) =~ "First wording"
    render_click(lv, "close_change_preview", %{})

    preview(lv, 5)
    refute has_element?(lv, "#change-preview-dialog")
  end

  test "an editor who may not read the type's version history sees no list and no preview",
       %{conn: conn} do
    admin = authed_user(:admin)
    scoped = authed_user(:editor, %{editable_types: ["post"], readable_types: ["post"]})

    page = page_with_three_saves(admin)
    page = CMS.publish_page!(page, %{}, actor: admin)

    # What the gate stands in for: this editor reads none of the page's versions.
    assert CMS.list_page_versions!(actor: scoped, tenant: page.org_id) == []
    assert CMS.list_page_versions!(actor: admin, tenant: page.org_id) != []

    # Published, so this editor reads it as any signed-in reader does.
    lv = open_editor(conn, scoped, page)
    open_history(lv)

    refute has_element?(lv, "#history-changes")
    refute render(lv) =~ "First wording"

    preview(lv, 1)
    refute has_element?(lv, "#change-preview-dialog")
    refute render(lv) =~ "First wording"
  end

  test "an entry of an admin-defined type lists and previews like a page", %{conn: conn} do
    admin = authed_user(:admin)

    type =
      CMS.create_type_definition!(
        %{name: "chg_gadget_#{System.unique_integer([:positive])}", label: "Gadget"},
        actor: admin
      )

    entry =
      ContentTypes.create!(
        type.name,
        %{title: "Gadget", slug: slug(), blocks: [heading("Entry, first")]},
        actor: admin
      )

    [one] =
      CMS.get_entry!(entry.id, authorize?: false, tenant: entry.org_id).blocks
      |> TypedBlocks.canonical()

    CMS.update_entry!(entry, %{blocks: [Map.put(one, "text", "Entry, second")]}, actor: admin)

    lv = open_editor(conn, admin, entry, type.name)
    open_history(lv)

    assert [second, first] = rows(lv)
    assert second =~ "1 block edited"
    assert first =~ "Content saved"

    [_second, first_save] = saves(entry, :entry)
    preview(lv, first_save.seq)
    assert previewed(lv) =~ "Entry, first"
    refute previewed(lv) =~ "Entry, second"
  end

  test "a preview asked of a document that is not saved yet does nothing", %{conn: conn} do
    editor = authed_user(:editor)
    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/page/new")

    render_click(lv, "preview_change", %{"seq" => "1"})

    refute has_element?(lv, "#change-preview-blocks")
    refute has_element?(lv, "#history-changes-list")
  end

  test "a document with no recorded block changes says so", %{conn: conn} do
    editor = authed_user(:editor)
    page = CMS.create_page!(%{title: "Empty", slug: slug()}, actor: editor)

    lv = open_editor(conn, editor, page)
    open_history(lv)

    assert has_element?(lv, "#history-changes-empty", "No block changes recorded yet.")
    refute has_element?(lv, "#history-changes-list")
  end

  test "a save made while History is open joins the list", %{conn: conn} do
    editor = authed_user(:editor)

    page =
      CMS.create_page!(%{title: "Doc", slug: slug(), blocks: [heading("Only block")]},
        actor: editor
      )

    [%{"id" => block_id}] = stored(page)

    lv = open_editor(conn, editor, page)
    open_history(lv)
    assert [_created] = rows(lv)

    lv
    |> element("button[phx-click='duplicate_block'][phx-value-bid='#{block_id}']")
    |> render_click()

    lv |> form("#page-editor") |> render_submit()

    assert [newest, _created] = rows(lv)
    assert newest =~ "1 block added"
  end

  test "a list cut at its limit says older saves exist", %{conn: conn} do
    editor = authed_user(:editor)

    page =
      CMS.create_page!(%{title: "Doc", slug: slug(), blocks: [heading("v0")]}, actor: editor)

    Enum.reduce(1..31, page, fn n, page ->
      [block] = stored(page)
      CMS.update_page!(page, %{blocks: [Map.put(block, "text", "v#{n}")]}, actor: editor)
    end)

    lv = open_editor(conn, editor, page)
    open_history(lv)

    assert length(rows(lv)) == 30
    assert has_element?(lv, "#history-changes-older", "Only the most recent saves are listed.")
  end
end
