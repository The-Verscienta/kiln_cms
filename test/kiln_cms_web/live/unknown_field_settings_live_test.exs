defmodule KilnCMSWeb.UnknownFieldSettingsLiveTest do
  @moduledoc """
  `/editor/fields`, the content editor and the APIs with a field setting a
  newer release wrote (#3890, `KilnCMS.CMS.FieldDefinition.unknown_settings/1`).

  A select whose options lacked the stored value would post its first option,
  and the next save of anything else would store it over the newer value. So
  the stored text is an option, selected, and posting it back is no change.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.NewerReleaseRows

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()
  defp stored(field), do: NewerReleaseRows.stored_row("field_definitions", field.id)

  defp admin do
    email = "ufsl-#{uniq()}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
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

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp field!(admin, settings, attrs) do
    field =
      CMS.create_field_definition!(
        Map.merge(
          %{content_type: :page, name: "ufs_#{uniq()}", label: "Field", field_type: :string},
          attrs
        ),
        actor: admin
      )

    Enum.each(settings, &NewerReleaseRows.field_setting!(field.id, &1))
    field
  end

  defp edit(conn, admin, field) do
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    lv |> element("#field-#{field.id} button[phx-click=edit]") |> render_click()
    lv
  end

  setup do
    %{admin: admin()}
  end

  test "the row is listed and marked; a field with known settings isn't", ctx do
    %{conn: conn, admin: admin} = ctx
    newer = field!(admin, [:width], %{})
    known = field!(admin, [], %{})

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    assert has_element?(lv, "#field-#{newer.id}-newer")
    assert has_element?(lv, "#field-#{known.id}")
    refute has_element?(lv, "#field-#{known.id}-newer")
  end

  test "the selects show the stored text, and saving a label keeps it", ctx do
    %{conn: conn, admin: admin} = ctx
    settings = [:width, :localization, :default_source]
    field = field!(admin, settings, %{})
    lv = edit(conn, admin, field)

    for setting <- settings do
      select = ~s(#edit-field-#{field.id} select[name="field_definition[#{setting}]"])
      assert has_element?(lv, ~s(#{select} option[value="#{unknown()}"][selected]))
    end

    form = form(lv, "#edit-field-#{field.id}", field_definition: %{label: "Renamed"})
    render_change(form)

    for setting <- settings do
      select = ~s(#edit-field-#{field.id} select[name="field_definition[#{setting}]"])
      assert has_element?(lv, ~s(#{select} option[value="#{unknown()}"][selected]))
    end

    render_submit(form)

    row = stored(field)
    assert row["label"] == "Renamed"
    for setting <- settings, do: assert(row[to_string(setting)] == unknown())
  end

  test "choosing a known value stores it", %{conn: conn, admin: admin} do
    field = field!(admin, [:width, :localization], %{})

    conn
    |> edit(admin, field)
    |> form("#edit-field-#{field.id}", field_definition: %{width: "half"})
    |> render_submit()

    assert %{"width" => "half", "localization" => localization} = stored(field)
    assert localization == unknown()
  end

  test "a forged unknown value is refused", %{conn: conn, admin: admin} do
    field = field!(admin, [:width], %{})
    lv = edit(conn, admin, field)

    lv
    |> element("#edit-field-#{field.id}")
    |> render_submit(%{field_definition: %{label: "Forged", width: "zz_forged"}})

    assert %{"label" => "Field", "width" => width} = stored(field)
    assert width == unknown()
  end

  test "a reference's delete rule and meaning are explained and kept", ctx do
    %{conn: conn, admin: admin} = ctx

    field =
      field!(admin, [:on_target_delete, :schema_org_property], %{
        field_type: :reference,
        target_type: "post"
      })

    lv = edit(conn, admin, field)
    assert lv |> element("#field-#{field.id}") |> render() =~ "be deleted for good while anything"
    edit = "#edit-field-#{field.id}"
    assert has_element?(lv, ~s(#{edit} [id$="-delete-newer"]), unknown())

    refute has_element?(
             lv,
             ~s(#{edit} input[name="field_definition[on_target_delete]"][checked])
           )

    lv |> form(edit, field_definition: %{label: "Renamed"}) |> render_submit()

    row = stored(field)
    assert row["label"] == "Renamed"
    assert row["on_target_delete"] == unknown()
    assert row["schema_org_property"] == unknown()
  end

  test "a text format's dependent options are kept", %{conn: conn, admin: admin} do
    field =
      field!(admin, [:format], %{
        field_type: :text,
        format: :plain,
        widget: "single_line",
        validation: %{"max_length" => 40}
      })

    lv = edit(conn, admin, field)
    assert has_element?(lv, ~s(#edit-field-#{field.id} [id$="-newer"]), unknown())

    lv
    |> form("#edit-field-#{field.id}", field_definition: %{label: "Renamed"})
    |> render_submit()

    row = stored(field)
    assert row["label"] == "Renamed"
    assert row["format"] == unknown()
    assert row["widget"] == "single_line"
    assert row["validation"] == %{"max_length" => 40}
  end

  test "an unknown format on another type doesn't hold its constraints", ctx do
    %{conn: conn, admin: admin} = ctx
    field = field!(admin, [:format], %{field_type: :integer})

    conn
    |> edit(admin, field)
    |> form("#edit-field-#{field.id}", field_definition: %{validation: %{min: "3"}})
    |> render_submit()

    assert stored(field)["validation"] == %{"min" => 3}
  end

  test "the content editor shows the field as escaped text on a full row", ctx do
    %{conn: conn, admin: admin} = ctx
    field = field!(admin, [:format, :width], %{field_type: :text})

    page =
      CMS.create_page!(
        %{
          title: "Page",
          slug: "ufsl-#{uniq()}",
          custom_fields: %{field.name => "<p>Hi</p>"}
        },
        actor: admin
      )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/content/page/#{page.id}")
    input = ~s(textarea[name="form[custom_fields][#{field.name}]"])
    assert lv |> element(input) |> render() =~ "&lt;p&gt;Hi&lt;/p&gt;"
    refute has_element?(lv, "#cf-cell-#{field.name}")
  end

  describe "the APIs" do
    setup %{admin: admin} do
      type = CMS.create_type_definition!(%{name: "ufsl#{uniq()}", label: "U"}, actor: admin)

      field!(admin, [:format, :on_target_delete], %{
        content_type: nil,
        type_definition_id: type.id,
        name: "newer"
      })

      key =
        Accounts.mint_api_key!(
          admin.id,
          "ufsl",
          DateTime.add(DateTime.utc_now(), 30, :day),
          %{access: :read},
          actor: admin
        )

      %{type: type, key: Ash.Resource.get_metadata(key, :plaintext_api_key)}
    end

    test "JSON:API answers the stored text", %{conn: conn, type: type, key: key} do
      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> put_req_header("authorization", "Bearer #{key}")
        |> get("/api/json/type-definitions/#{type.id}?include=field_definitions")

      assert conn.status == 200
      assert %{"included" => [%{"attributes" => attrs}]} = Jason.decode!(conn.resp_body)
      assert attrs["format"] == unknown()
      assert attrs["on_target_delete"] == unknown()
    end

    test "MCP answers the stored text", %{conn: conn, key: key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{key}")
        |> put_req_header("content-type", "application/json")
        |> post(
          ~p"/mcp",
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{name: "read_field_definitions", arguments: %{}}
          })
        )

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ unknown()
    end
  end
end
