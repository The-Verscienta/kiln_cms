defmodule KilnCMSWeb.ContentEditorNonStringValuesTest do
  @moduledoc """
  A change event that puts a map or a list where the editor expects a string
  (#3643). The editor's own inputs only post strings, so this takes a
  hand-crafted event or a client that sends JSON values; it used to crash the
  editor's LiveView, either in `<.input>` (which cannot render a map as its
  `value=`) or in a block's preview render. Such a value now reads as empty.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role \\ :editor) do
    email = "nonstring-#{System.unique_integer([:positive])}@example.com"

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
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp open_with(conn, blocks), do: conn |> open_page(blocks) |> elem(0)

  defp open_page(conn, blocks) do
    editor = authed_user()

    page =
      CMS.create_page!(
        %{
          title: "Non-string values",
          slug: "nonstring-#{System.unique_integer([:positive])}",
          blocks: blocks
        },
        actor: editor
      )

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(editor)
      |> live(~p"/editor/content/page/#{page.id}")

    {lv, page}
  end

  defp change(lv, params), do: render_change(lv, "validate", %{"form" => params})

  defp block(type, fields), do: %{"blocks" => %{"0" => Map.put(fields, "_type", type)}}

  for {label, value} <- [map: %{"en" => "x"}, list: [%{"en" => "x"}]] do
    describe "a #{label} value" do
      test "in the page title leaves the editor up", %{conn: conn} do
        lv = open_with(conn, [])

        change(lv, %{"title" => unquote(Macro.escape(value))})
        assert Process.alive?(lv.pid)

        assert change(lv, %{"title" => "Back to text"}) =~ "Back to text"
      end

      test "in a block's own title leaves the editor up", %{conn: conn} do
        lv = open_with(conn, [%{"_type" => "faq", "title" => "Questions"}])

        change(lv, block("faq", %{"title" => unquote(Macro.escape(value))}))
        assert Process.alive?(lv.pid)

        assert change(lv, block("faq", %{"title" => "Answers here"})) =~ "Answers here"
      end

      test "in a heading's text leaves the editor up", %{conn: conn} do
        lv = open_with(conn, [%{"_type" => "heading", "text" => "Intro", "level" => 2}])

        change(lv, block("heading", %{"text" => unquote(Macro.escape(value))}))
        assert Process.alive?(lv.pid)

        assert change(lv, block("heading", %{"text" => "Heading again"})) =~ "Heading again"
      end

      test "is refused by Save, and the editor stays up", %{conn: conn} do
        {lv, page} = open_page(conn, [%{"_type" => "heading", "text" => "Intro", "level" => 2}])

        render_submit(lv, "save", %{
          "form" =>
            Map.merge(
              %{"title" => unquote(Macro.escape(value))},
              block("heading", %{"text" => unquote(Macro.escape(value))})
            )
        })

        assert Process.alive?(lv.pid)

        stored = CMS.get_page!(page.id, authorize?: false)
        assert stored.title == "Non-string values"
        assert [%{value: %{text: "Intro"}}] = stored.blocks

        assert change(lv, %{"title" => "Saved later"}) =~ "Saved later"
      end
    end
  end

  # A columns block's children are not bound inputs: their edits arrive
  # through `col_update_child`, which stages the value in socket state.
  for {label, value} <- [map: %{"en" => "x"}, list: [%{"en" => "x"}]] do
    test "a #{label} in a nested heading's text leaves the editor up", %{conn: conn} do
      id = Ash.UUID.generate()
      child_id = Ash.UUID.generate()
      child = %{"_type" => "heading", "id" => child_id, "text" => "Nested", "level" => 2}

      lv =
        open_with(conn, [
          %{"_type" => "columns", "id" => id, "columns" => [%{"blocks" => [child]}]}
        ])

      nested = fn value ->
        render_hook(lv, "col_update_child", %{
          "id" => id,
          "child" => child_id,
          "field" => "text",
          "value" => value
        })
      end

      nested.(unquote(Macro.escape(value)))
      assert Process.alive?(lv.pid)

      assert nested.("Nested again") =~ "Nested again"
    end
  end

  test "a map in a nested rich-text child's prose leaves the editor up", %{conn: conn} do
    id = Ash.UUID.generate()
    child_id = Ash.UUID.generate()
    child = %{"_type" => "rich_text", "id" => child_id, "body" => []}

    lv =
      open_with(conn, [%{"_type" => "columns", "id" => id, "columns" => [%{"blocks" => [child]}]}])

    nested = fn value ->
      render_hook(lv, "col_update_child", %{
        "id" => id,
        "child" => child_id,
        "field" => "html",
        "value" => value
      })
    end

    nested.(%{"en" => "x"})
    assert Process.alive?(lv.pid)

    assert nested.("<p>Prose again</p>") =~ "Prose again"
  end

  for {label, value} <- [map: %{"en" => "x"}, list: [%{"en" => "x"}]] do
    test "a #{label} in a string custom field leaves the editor up", %{conn: conn} do
      name = "subtitle_#{System.unique_integer([:positive])}"

      CMS.create_field_definition!(
        %{content_type: :page, name: name, label: "Subtitle", field_type: :string},
        actor: authed_user(:admin)
      )

      lv = open_with(conn, [])

      change(lv, %{"custom_fields" => %{name => unquote(Macro.escape(value))}})
      assert Process.alive?(lv.pid)

      assert change(lv, %{"custom_fields" => %{name => "Subtitle again"}}) =~ "Subtitle again"
    end
  end

  # A `multiple` string field's inputs post a list, which must arrive intact.
  test "a multiple string custom field keeps its list", %{conn: conn} do
    name = "phrases_#{System.unique_integer([:positive])}"

    CMS.create_field_definition!(
      %{content_type: :page, name: name, label: "Phrases", field_type: :string, multiple: true},
      actor: authed_user(:admin)
    )

    lv = open_with(conn, [])

    change(lv, %{"custom_fields" => %{name => ["one", "two"]}})

    form = :sys.get_state(lv.pid).socket.assigns.form.source
    assert %{^name => ["one", "two"]} = AshPhoenix.Form.params(form)["custom_fields"]
  end

  # Only string-typed fields read a map as empty: a map-typed field keeps its
  # value. The custom block's `data` is a `:map` field.
  test "a map-typed block field keeps its map", %{conn: conn} do
    id = Ash.UUID.generate()
    lv = open_with(conn, [%{"_type" => "custom", "id" => id, "data" => %{"a" => "1"}}])

    change(lv, block("custom", %{"id" => id, "data" => %{"b" => "2"}}))
    assert Process.alive?(lv.pid)

    assert [sub] = :sys.get_state(lv.pid).socket.assigns.form.source.forms[:blocks]
    assert AshPhoenix.Form.value(sub, :data) == %{"b" => "2"}
  end
end
