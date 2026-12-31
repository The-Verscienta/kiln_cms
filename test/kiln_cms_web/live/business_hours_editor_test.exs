defmodule KilnCMSWeb.BusinessHoursEditorTest do
  @moduledoc """
  The business hours input in the content editor, on the record, in a repeating
  group's rows and in a flexible field's item: the days, the copy and clear
  buttons, the save, and a client hook's address inside a row.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"
  @weekday %{"mon_opens" => "09:00", "mon_closes" => "17:00"}

  setup %{conn: conn} do
    email = "bhe-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    field!(admin, %{content_type: :page, name: "bhe_hours", field_type: :business_hours})

    group =
      field!(admin, %{
        content_type: :page,
        name: "bhe_places",
        field_type: :group,
        multiple: true
      })

    field!(admin, %{group_of_id: group.id, name: "city", field_type: :string, position: 0})

    field!(admin, %{
      group_of_id: group.id,
      name: "hours",
      field_type: :business_hours,
      position: 1
    })

    field!(admin, %{group_of_id: group.id, name: "ref", field_type: :lookup, position: 2})

    flexible = field!(admin, %{content_type: :page, name: "bhe_flex", field_type: :flexible})
    type = field!(admin, %{flex_of_id: flexible.id, name: "place", field_type: :group})
    field!(admin, %{group_of_id: type.id, name: "hours", field_type: :business_hours})
    field!(admin, %{group_of_id: type.id, name: "ref", field_type: :lookup})

    page =
      CMS.create_page!(
        %{
          title: "Places",
          slug: "bhe-#{System.unique_integer([:positive])}",
          custom_fields: %{
            "bhe_hours" => @weekday,
            "bhe_places" => [%{"city" => "Leeds", "hours" => @weekday}, %{"city" => "York"}],
            "bhe_flex" => [%{"_type" => "place", "hours" => @weekday}]
          }
        },
        actor: admin
      )

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/content/page/#{page.id}")

    [%{"_id" => item}] = page.custom_fields["bhe_flex"]
    %{admin: admin, page: page, lv: lv, item: item}
  end

  defp field!(admin, attrs) do
    attrs = Map.put_new(attrs, :label, String.capitalize(attrs.name))
    CMS.create_field_definition!(attrs, actor: admin)
  end

  defp save(ctx) do
    ctx.lv |> form("#page-editor") |> render_submit()
    CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
  end

  defp click(lv, selector), do: lv |> element(selector) |> render_click()

  test "shows a row per day with what its times amount to, wherever the field is", ctx do
    for id <- ["bhe_hours", "bhe_places-0-hours", "bhe_flex-#{ctx.item}-hours"] do
      root = "fieldset#custom-field-#{id}"
      assert has_element?(ctx.lv, "#{root} legend")
      assert has_element?(ctx.lv, "#custom-field-#{id}-mon", "Open")
      assert has_element?(ctx.lv, "#custom-field-#{id}-sun", "Closed")

      assert has_element?(
               ctx.lv,
               ~s(#custom-field-#{id}-mon_opens[type=time][value="09:00"][aria-label="Monday opens"])
             )

      refute has_element?(ctx.lv, "#custom-field-#{id}-sun-clear")
    end

    assert has_element?(ctx.lv, "#custom-field-bhe_places-1-hours-copy-week[disabled]")
  end

  test "copies Monday and clears a day, each in its own place, and saves", ctx do
    click(ctx.lv, "#custom-field-bhe_hours-copy-week")
    click(ctx.lv, "#custom-field-bhe_places-0-hours-copy-weekdays")
    click(ctx.lv, "#custom-field-bhe_places-0-hours-tue-clear")
    click(ctx.lv, "#custom-field-bhe_flex-#{ctx.item}-hours-copy-weekdays")

    stored = save(ctx)
    assert %{"sun_opens" => "09:00", "sun_closes" => "17:00"} = stored["bhe_hours"]

    assert [%{"hours" => hours}, %{"city" => "York"} = york] = stored["bhe_places"]
    assert %{"wed_opens" => "09:00", "fri_closes" => "17:00"} = hours
    refute Map.has_key?(hours, "tue_opens")
    refute Map.has_key?(hours, "sat_opens")
    refute Map.has_key?(york, "hours")

    assert [%{"hours" => %{"fri_opens" => "09:00"}}] = stored["bhe_flex"]
  end

  test "a day that closes past midnight says so while it is typed", ctx do
    ctx.lv
    |> form("#page-editor", %{
      "form" => %{
        "custom_fields" => %{
          "bhe_places" => %{
            "1" => %{"hours" => %{"fri_opens" => "18:00", "fri_closes" => "02:00"}}
          }
        }
      }
    })
    |> render_change()

    assert has_element?(ctx.lv, "#custom-field-bhe_places-1-hours-fri", "Closes the next day")

    assert [_, %{"hours" => %{"fri_opens" => "18:00", "fri_closes" => "02:00"}}] =
             save(ctx)["bhe_places"]
  end

  test "an autosave keeps an empty row with composite cells on screen", ctx do
    click(ctx.lv, "#custom-field-bhe_places-add")
    # The browser posts every part of an untouched cell.
    ctx.lv |> form("#page-editor") |> render_change()
    send(ctx.lv.pid, :autosave)
    _ = render(ctx.lv)
    assert has_element?(ctx.lv, "#cf-group-bhe_places-row-2")
  end

  test "LiveView's markers for untouched inputs are not parts", ctx do
    typed = %{"mon_opens" => "10:00", "mon_closes" => "16:00", "_unused_tue_opens" => ""}

    render_hook(ctx.lv, "save", %{
      "form" => %{
        "custom_fields" => %{
          "bhe_hours" => typed,
          "bhe_places" => %{"0" => %{"city" => "Leeds", "hours" => typed}},
          "bhe_flex" => %{"0" => %{"_id" => ctx.item, "_type" => "place", "hours" => typed}}
        }
      }
    })

    stored = CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
    hours = Map.delete(typed, "_unused_tue_opens")
    assert stored["bhe_hours"] == hours
    assert [%{"hours" => ^hours}] = stored["bhe_places"]
    assert [%{"hours" => ^hours}] = stored["bhe_flex"]
  end

  test "a forged copy or clear changes nothing", ctx do
    for params <- [
          %{"to" => "week", "field" => "title"},
          %{"to" => "year", "field" => "bhe_hours"},
          %{"to" => "week", "field" => "bhe_places", "sub" => "city", "index" => "0"},
          %{"to" => "week", "field" => "bhe_places", "sub" => "hours", "index" => "9"},
          %{"to" => "week", "field" => "bhe_places", "sub" => "hours", "index" => "1"}
        ],
        do: render_hook(ctx.lv, "hours_copy", params)

    render_hook(ctx.lv, "hours_clear", %{"day" => "note", "field" => "bhe_hours"})
    assert save(ctx) == ctx.page.custom_fields
  end

  test "a hooked type in a row or an item is asked by its address", ctx do
    for {id, address} <- [
          {"bhe_places-1-ref", "bhe_places/1/ref"},
          {"bhe_flex-#{ctx.item}-ref", "bhe_flex/#{ctx.item}/ref"}
        ] do
      assert has_element?(ctx.lv, ~s(#cf-hook-#{id}[data-field="#{address}"]))

      render_hook(ctx.lv, "kiln:field_event", %{
        "field" => address,
        "event" => "suggest",
        "params" => %{"q" => "Mill"},
        "ref" => 1
      })

      render_async(ctx.lv, 2_000)

      # The callback is handed the sub-field's own definition.
      assert_push_event(ctx.lv, "kiln:field_reply", %{
        field: ^address,
        ref: 1,
        reply: %{suggestions: ["Mill Street"], field: "ref"}
      })
    end

    for address <- [
          "bhe_places/7/ref",
          "bhe_places/ref",
          "bhe_places/1/city",
          "bhe_places/x/ref",
          "bhe_flex/nope/ref",
          "bhe_flex/ref",
          "bhe_hours/ref",
          "nope/1/ref"
        ] do
      render_hook(ctx.lv, "kiln:field_event", %{
        "field" => address,
        "event" => "suggest",
        "ref" => 2
      })

      assert_push_event(ctx.lv, "kiln:field_reply", %{field: ^address, error: "unhandled"})
    end
  end
end
