defmodule KilnCMSWeb.ContentEditorTreeTest do
  @moduledoc """
  Setting a document's parent from the content editor (#1597, D21).

  The control is not a field on the editor's form — `parent_id` is not in
  `default_accept`, because a move is its own action — so choosing a parent
  writes straight away. The options offered are only ones the write accepts.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTree

  @password "password123456"

  defp authed_user(role) do
    email = "tree-ui-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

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

  defp page(actor, title) do
    CMS.create_page!(
      %{title: title, slug: "tui-#{System.unique_integer([:positive])}"},
      actor: actor
    )
  end

  defp open(conn, user, record),
    do: conn |> log_in(user) |> live(~p"/editor/content/page/#{record.id}")

  defp reload(record), do: CMS.get_page!(record.id, authorize?: false, tenant: record.org_id)

  test "choosing a parent moves the document immediately", %{conn: conn} do
    admin = authed_user(:admin)
    parent = page(admin, "Section")
    child = page(admin, "Leaf")

    {:ok, lv, html} = open(conn, admin, child)

    # The picker offers the other document, and says the choice writes at once.
    assert html =~ "Section"
    assert html =~ "Moving a document saves straight away"

    lv
    |> element("#parent-field select")
    |> render_change(%{"parent_id" => parent.id})

    assert reload(child).parent_id == parent.id
    assert render(lv) =~ "Moved."
  end

  # #3285: a move used to tell nobody, so another open editor's parent picker
  # and version list stayed as they were until its own next save.
  test "a move tells the other open editors of the document", %{conn: conn} do
    admin = authed_user(:admin)
    parent = page(admin, "Section")
    child = page(admin, "Leaf")
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMSWeb.Presence.topic("page", child.id))

    {:ok, lv, _html} = open(conn, admin, child)
    {:ok, other, _html} = open(build_conn(), authed_user(:admin), child)

    lv
    |> element("#parent-field select")
    |> render_change(%{"parent_id" => parent.id})

    pid = lv.pid
    assert_receive {:record_saved, {^pid, _nonce}}

    KilnCMS.Test.Eventually.eventually(
      fn -> has_element?(other, ~s(#parent-field option[value="#{parent.id}"][selected])) end,
      message: fn -> "the other editor's parent picker did not follow the move" end
    )
  end

  test "choosing no parent returns the document to the top level", %{conn: conn} do
    admin = authed_user(:admin)
    parent = page(admin, "Section")
    child = page(admin, "Leaf")
    {:ok, child} = CMS.move_page(child, %{parent_id: parent.id}, actor: admin)

    {:ok, lv, _html} = open(conn, admin, child)

    lv
    |> element("#parent-field select")
    |> render_change(%{"parent_id" => ""})

    assert is_nil(reload(child).parent_id)
  end

  test "the document's own subtree is not offered as a parent", %{conn: conn} do
    admin = authed_user(:admin)
    root = page(admin, "Root")
    mid = page(admin, "Middle")
    {:ok, mid} = CMS.move_page(mid, %{parent_id: root.id}, actor: admin)

    {:ok, lv, _html} = open(conn, admin, root)

    # `Middle` is a descendant of the document being edited, so it must not be
    # selectable — the picker applies the same rule as the write.
    refute has_element?(lv, "#parent-field option[value='#{mid.id}']")
  end

  # #2777: the move rebuilds the form, so unsaved Settings on a live page stop
  # it rather than vanishing.
  test "a move asks for a Save while a live page's Settings are unsaved", %{conn: conn} do
    admin = authed_user(:admin)
    parent = page(admin, "Section")
    child = CMS.publish_page!(page(admin, "Leaf"), %{}, actor: admin)

    {:ok, lv, _html} = open(conn, admin, child)

    lv
    |> form("#page-editor")
    |> render_change(%{
      "form" => %{"seo_title" => "Not saved yet"},
      "_target" => ["form", "seo_title"]
    })

    html =
      lv
      |> element("#parent-field select")
      |> render_change(%{"parent_id" => parent.id})

    assert html =~ "Save your changes first."
    assert is_nil(reload(child).parent_id)
    assert has_element?(lv, ~s(input[name="form[seo_title]"][value="Not saved yet"]))
  end

  test "a draft's title waiting for the autosave is saved before the move", %{conn: conn} do
    admin = authed_user(:admin)
    parent = page(admin, "Section")
    child = page(admin, "Leaf")

    {:ok, lv, _html} = open(conn, admin, child)

    lv |> form("#page-editor") |> render_change(%{"form" => %{"title" => "Renamed leaf"}})

    lv
    |> element("#parent-field select")
    |> render_change(%{"parent_id" => parent.id})

    moved = reload(child)
    assert moved.parent_id == parent.id
    assert moved.title == "Renamed leaf"
    assert has_element?(lv, ~s(input[name="form[title]"][value="Renamed leaf"]))
  end

  test "a refused move surfaces its reason rather than a generic failure", %{conn: conn} do
    admin = authed_user(:admin)
    deepest = List.last(chain(admin, ContentTree.max_depth()))
    mover = page(admin, "Mover")
    _carried = CMS.move_page!(page(admin, "Carried"), %{parent_id: mover.id}, actor: admin)

    {:ok, lv, _html} = open(conn, admin, mover)

    # Hand-sent: the picker would not offer this, which is the point — the
    # failure path has to say why rather than collapse to "couldn't move".
    html =
      lv
      |> element("#parent-field select")
      |> render_change(%{"parent_id" => deepest.id})

    assert html =~ "deeper than #{ContentTree.max_depth()} levels"
    assert is_nil(reload(mover).parent_id)
  end

  describe "under a trashed ancestor (#3378)" do
    defp under_trash(admin) do
      trashed = page(admin, "Binned")
      live = CMS.move_page!(page(admin, "Survivor"), %{parent_id: trashed.id}, actor: admin)
      CMS.destroy_page!(trashed, actor: admin)
      live
    end

    test "its subtree is offered, grouped apart, and choosing it moves", %{conn: conn} do
      admin = authed_user(:admin)
      editor = authed_user(:editor)
      live = under_trash(admin)
      mover = page(admin, "Mover")

      {:ok, lv, html} = open(conn, editor, mover)

      refute html =~ "Binned"

      assert has_element?(
               lv,
               ~s(#parent-select optgroup[label="Parent in the trash"] option[value="#{live.id}"]),
               "— Survivor"
             )

      lv |> element("#parent-field select") |> render_change(%{"parent_id" => live.id})

      assert reload(mover).parent_id == live.id
    end

    test "the breadcrumb and the select say the parent is unavailable", %{conn: conn} do
      admin = authed_user(:admin)
      live = under_trash(admin)
      leaf = CMS.move_page!(page(admin, "Leaf"), %{parent_id: live.id}, actor: admin)

      {:ok, _lv, html} = open(conn, admin, leaf)
      assert html =~ "In: Parent unavailable / Survivor"

      # The direct parent is the trashed one: the select must not claim "No
      # parent".
      {:ok, lv, _html} = open(conn, admin, live)

      assert has_element?(
               lv,
               ~s(#parent-select option[value="#{live.parent_id}"][selected][disabled]),
               "Parent unavailable"
             )

      refute has_element?(lv, ~s(#parent-select option[value=""][selected]))
    end
  end

  defp chain(actor, depth) do
    Enum.reduce(1..depth, [], fn i, acc ->
      record = page(actor, "C#{i}")

      case List.last(acc) do
        nil -> acc ++ [record]
        parent -> acc ++ [CMS.move_page!(record, %{parent_id: parent.id}, actor: actor)]
      end
    end)
  end
end
