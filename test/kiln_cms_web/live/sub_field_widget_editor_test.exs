defmodule KilnCMSWeb.SubFieldWidgetEditorTest do
  @moduledoc """
  A sub-field's editor input (#2673) in the content editor: a group row's
  select drawn as radios or buttons, plain text on one line, each row with
  inputs of its own; a stored widget the sub-field no longer offers drawn as
  the default; and an item type's sub-field in a flexible field likewise.
  `KilnCMSWeb.FieldWidgetEditorTest` covers top-level fields.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_admin do
    email = "sfw-#{System.unique_integer([:positive])}@example.com"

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

  defp sub!(admin, parent, attrs),
    do: CMS.create_field_definition!(Map.put(attrs, :group_of_id, parent.id), actor: admin)

  setup %{conn: conn} do
    admin = authed_admin()

    dosages =
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "sfw_dosages",
          label: "Dosages",
          field_type: :group,
          multiple: true,
          position: 0
        },
        actor: admin
      )

    sub!(admin, dosages, %{
      name: "unit",
      label: "Unit",
      field_type: :select,
      options: ["g", "mg"],
      widget: "radios",
      position: 0
    })

    sub!(admin, dosages, %{
      name: "form",
      label: "Form",
      field_type: :select,
      options: ["tablet", "liquid"],
      widget: "buttons",
      position: 1
    })

    sub!(admin, dosages, %{
      name: "note",
      label: "Note",
      field_type: :text,
      format: :plain,
      widget: "single_line",
      position: 2
    })

    route =
      sub!(admin, dosages, %{
        name: "route",
        label: "Route",
        field_type: :select,
        options: ["oral", "iv"],
        position: 3
      })

    # A widget no release offers a sub-field select (written around the
    # validation, as a newer release or a hand edit could leave it).
    Ash.Seed.update!(route, %{widget: "tags"})

    flexible =
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "sfw_sections",
          label: "Sections",
          field_type: :flexible,
          position: 1
        },
        actor: admin
      )

    callout =
      CMS.create_field_definition!(
        %{name: "callout", label: "Callout", field_type: :group, flex_of_id: flexible.id},
        actor: admin
      )

    sub!(admin, callout, %{
      name: "tone",
      label: "Tone",
      field_type: :select,
      options: ["calm", "loud"],
      widget: "buttons"
    })

    page =
      CMS.create_page!(
        %{
          title: "Widgets in rows",
          slug: "sfw-#{System.unique_integer([:positive])}",
          custom_fields: %{
            "sfw_dosages" => [
              %{"unit" => "g", "form" => "tablet", "note" => "after food", "route" => "oral"},
              %{"unit" => "mg"}
            ],
            "sfw_sections" => [%{"_type" => "callout", "tone" => "loud"}]
          }
        },
        actor: admin
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    {:ok, lv, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
    %{admin: admin, page: page, lv: lv}
  end

  defp stored(ctx), do: CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields

  test "each row draws its select as radios or buttons, with ids of its own", %{lv: lv} do
    for row <- [0, 1] do
      assert has_element?(
               lv,
               "fieldset#custom-field-sfw_dosages-#{row}-unit[role=radiogroup][data-widget=radios]"
             )

      assert has_element?(
               lv,
               "fieldset#custom-field-sfw_dosages-#{row}-form[data-widget=buttons]"
             )
    end

    assert has_element?(
             lv,
             ~s(#custom-field-sfw_dosages-0-unit-opt-0[name="form[custom_fields][sfw_dosages][0][unit]"][checked])
           )

    assert has_element?(
             lv,
             ~s(#custom-field-sfw_dosages-1-unit-opt-1[name="form[custom_fields][sfw_dosages][1][unit]"][checked])
           )

    # A row's sub-field is never required in the browser: "— None —" is offered.
    assert has_element?(lv, "#custom-field-sfw_dosages-1-unit-opt-none")
  end

  test "plain text with single_line is one line in its row", %{lv: lv} do
    assert has_element?(
             lv,
             ~s(input#custom-field-sfw_dosages-0-note[name="form[custom_fields][sfw_dosages][0][note]"][value="after food"])
           )

    refute has_element?(lv, "textarea#custom-field-sfw_dosages-0-note")
  end

  test "a stored widget the sub-field doesn't offer draws the default dropdown", %{lv: lv} do
    assert has_element?(
             lv,
             "select#custom-field-sfw_dosages-0-route option[value=oral][selected]"
           )

    refute has_element?(lv, "fieldset#custom-field-sfw_dosages-0-route")
  end

  test "a radio picked in a row saves; a blank row added beside it is dropped", ctx do
    ctx.lv |> element("#custom-field-sfw_dosages-add") |> render_click()
    assert has_element?(ctx.lv, "fieldset#custom-field-sfw_dosages-2-unit[data-widget=radios]")

    ctx.lv
    |> form("#page-editor", %{
      "form" => %{"custom_fields" => %{"sfw_dosages" => %{"1" => %{"unit" => "g"}}}}
    })
    |> render_change()

    ctx.lv |> form("#page-editor") |> render_submit()

    assert [%{"unit" => "g", "form" => "tablet"}, %{"unit" => "g"}] =
             stored(ctx)["sfw_dosages"]
  end

  test "an item type's select sub-field draws as its widget says", %{lv: lv} do
    assert has_element?(lv, "#custom-field-sfw_sections fieldset[data-widget=buttons]", "Tone")

    assert has_element?(
             lv,
             ~s(#custom-field-sfw_sections input[type=radio][name="form[custom_fields][sfw_sections][0][tone]"][value=loud][checked])
           )
  end
end
