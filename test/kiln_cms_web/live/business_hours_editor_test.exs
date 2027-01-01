defmodule KilnCMSWeb.BusinessHoursEditorTest do
  @moduledoc """
  The business hours input in the content editor, on the record, in a repeating
  group's rows and in a flexible field's item: the days, the copy, clear
  and break buttons, the save, and a client hook's address inside a row.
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

  # The three places a field may be, by the id of its input and the nesting of
  # its name in the form.
  defp places(item) do
    [
      {"bhe_hours", &%{"bhe_hours" => &1}},
      {"bhe_places-0-hours", &%{"bhe_places" => %{"0" => %{"hours" => &1}}}},
      {"bhe_flex-#{item}-hours", &%{"bhe_flex" => %{"0" => %{"hours" => &1}}}}
    ]
  end

  defp type(lv, fields),
    do: lv |> form("#page-editor", %{"form" => %{"custom_fields" => fields}}) |> render_change()

  test "a day takes up to three breaks, wherever the field is", ctx do
    for {id, fields} <- places(ctx.item) do
      day = "#custom-field-#{id}-mon"
      refute has_element?(ctx.lv, "#{day}-break-2")
      # A closed day has no break to add to.
      refute has_element?(ctx.lv, "#custom-field-#{id}-sun-break-add")

      click(ctx.lv, "#{day}-break-add")
      focus = "#{id}-mon_break_2_from"
      assert_push_event(ctx.lv, "kiln:focus-field", %{field: ^focus})
      assert has_element?(ctx.lv, ~s(#{day}_break_2_from[aria-label="Monday break 2 starts"]))
      assert has_element?(ctx.lv, day, "Open")

      type(
        ctx.lv,
        fields.(%{"mon_break_2_from" => "15:00", "mon_break_2_to" => "15:15"})
      )

      click(ctx.lv, "#{day}-break-add")
      refute has_element?(ctx.lv, "#{day}-break-add")

      # Typed out of order, and shown as typed until it is saved.
      type(
        ctx.lv,
        fields.(%{"mon_break_3_from" => "12:00", "mon_break_3_to" => "13:00"})
      )

      assert has_element?(ctx.lv, ~s(#{day}_break_3_from[value="12:00"]))
    end

    hours =
      Map.merge(@weekday, %{
        "mon_break_from" => "12:00",
        "mon_break_to" => "13:00",
        "mon_break_2_from" => "15:00",
        "mon_break_2_to" => "15:15"
      })

    stored = save(ctx)
    assert stored["bhe_hours"] == hours
    assert [%{"hours" => ^hours}, _york] = stored["bhe_places"]
    assert [%{"hours" => ^hours}] = stored["bhe_flex"]

    for {id, _fields} <- places(ctx.item) do
      assert has_element?(ctx.lv, "#custom-field-#{id}-mon-break-2")
      refute has_element?(ctx.lv, "#custom-field-#{id}-mon-break-3")
    end
  end

  test "says whether the place is open now once it has a time zone", ctx do
    all_day =
      for day <- ~w(mon tue wed thu fri sat sun), part <- ~w(opens closes), into: %{} do
        {"#{day}_#{part}", "00:00"}
      end

    for {id, fields} <- places(ctx.item) do
      line = "#custom-field-#{id}-open-now"
      type(ctx.lv, fields.(all_day))

      assert ctx.lv |> element(line) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text() =~
               ~r/^\s*$/

      type(ctx.lv, fields.(%{"time_zone" => "Europe/London"}))
      assert has_element?(ctx.lv, line, "Open now")

      type(ctx.lv, fields.(%{"by_appointment" => "true"}))
      assert has_element?(ctx.lv, line, "Open now (by appointment only)")

      # Not of hours that do not add up yet.
      type(ctx.lv, fields.(%{"mon_closes" => ""}))
      refute has_element?(ctx.lv, line, "now")
      type(ctx.lv, fields.(%{"mon_closes" => "00:00"}))
      assert has_element?(ctx.lv, line, "Open now")
    end
  end

  test "a break just added stays through a change and an autosave, and saves as none", ctx do
    for {id, _fields} <- places(ctx.item),
        do: click(ctx.lv, "#custom-field-#{id}-mon-break-add")

    still_there = fn ->
      for {id, _fields} <- places(ctx.item),
          do: assert(has_element?(ctx.lv, "#custom-field-#{id}-mon-break-2"))
    end

    still_there.()
    ctx.lv |> form("#page-editor") |> render_change()
    still_there.()
    ctx.lv |> form("#page-editor", %{"form" => %{"title" => "Our places"}}) |> render_change()
    send(ctx.lv.pid, :autosave)
    _ = render(ctx.lv)
    assert CMS.get_page!(ctx.page.id, actor: ctx.admin).title == "Our places"
    still_there.()

    assert save(ctx) == ctx.page.custom_fields
  end

  test "an autosave leaves breaks typed out of order where they are typed", ctx do
    breaks = %{"mon_break_from" => "15:00", "mon_break_to" => "15:15"}

    for {id, fields} <- places(ctx.item) do
      click(ctx.lv, "#custom-field-#{id}-mon-break-add")

      type(
        ctx.lv,
        fields.(Map.merge(breaks, %{"mon_break_2_from" => "12:00", "mon_break_2_to" => "13:00"}))
      )
    end

    send(ctx.lv.pid, :autosave)
    _ = render(ctx.lv)
    stored = CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
    assert %{"mon_break_from" => "12:00", "mon_break_2_from" => "15:00"} = stored["bhe_hours"]

    for {id, _fields} <- places(ctx.item) do
      assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_break_from[value="15:00"]))
      assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_break_2_from[value="12:00"]))
    end

    assert save(ctx) == stored
  end

  test "a break is removed, and the later one moves up", ctx do
    for {id, fields} <- places(ctx.item) do
      day = "#custom-field-#{id}-mon"
      click(ctx.lv, "#{day}-break-add")
      click(ctx.lv, "#{day}-break-add")

      type(
        ctx.lv,
        fields.(%{
          "mon_break_from" => "10:00",
          "mon_break_to" => "10:15",
          "mon_break_2_from" => "12:00",
          "mon_break_2_to" => "13:00",
          "mon_break_3_from" => "15:00",
          "mon_break_3_to" => "15:15"
        })
      )

      click(ctx.lv, "#{day}-break-2-remove")
      refute has_element?(ctx.lv, "#{day}-break-3")
      assert has_element?(ctx.lv, ~s(#{day}_break_2_from[value="15:00"]))
    end

    stored = save(ctx)
    assert %{"mon_break_from" => "10:00", "mon_break_2_to" => "15:15"} = stored["bhe_hours"]
    assert [%{"hours" => hours}, _york] = stored["bhe_places"]
    assert hours == stored["bhe_hours"]
    assert [%{"hours" => ^hours}] = stored["bhe_flex"]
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

    for {event, params} <- [
          {"hours_break_add", %{"day" => "note", "break" => "2", "field" => "bhe_hours"}},
          {"hours_break_add", %{"day" => "sun", "break" => "2", "field" => "bhe_hours"}},
          {"hours_break_add", %{"day" => "mon", "break" => "3", "field" => "bhe_hours"}},
          {"hours_break_add", %{"day" => "mon", "break" => "2", "field" => "title"}},
          {"hours_break_add",
           %{
             "day" => "mon",
             "break" => "2",
             "field" => "bhe_places",
             "sub" => "city",
             "index" => "0"
           }},
          {"hours_break_remove", %{"day" => "mon", "break" => "2", "field" => "bhe_hours"}},
          {"hours_break_remove", %{"day" => "note", "break" => "2", "field" => "bhe_hours"}}
        ],
        do: render_hook(ctx.lv, event, params)

    refute has_element?(ctx.lv, "#custom-field-bhe_hours-mon-break-2")
    assert save(ctx) == ctx.page.custom_fields
  end

  describe "special dates" do
    # The three places, each with its element id and the path its inputs post to.
    defp special_places(ctx) do
      [
        {"bhe_hours", &%{"bhe_hours" => &1}, & &1["bhe_hours"]},
        {"bhe_places-1-hours", &%{"bhe_places" => %{"1" => %{"hours" => &1}}},
         &Enum.at(&1["bhe_places"], 1)["hours"]},
        {"bhe_flex-#{ctx.item}-hours", &%{"bhe_flex" => %{"0" => %{"hours" => &1}}},
         &hd(&1["bhe_flex"])["hours"]}
      ]
    end

    defp change(lv, custom) do
      lv |> form("#page-editor", %{"form" => %{"custom_fields" => custom}}) |> render_change()
    end

    test "are added, filled in, saved in date order and removed, wherever the field is", ctx do
      for {id, post, _read} <- special_places(ctx) do
        special = "#custom-field-#{id}-special"
        refute has_element?(ctx.lv, "#{special}-0")
        click(ctx.lv, "#{special}-add")
        assert has_element?(ctx.lv, "#{special}-0-date[type=date]")
        click(ctx.lv, "#{special}-add")
        click(ctx.lv, "#{special}-add")

        change(
          ctx.lv,
          post.(%{
            "special" => %{
              "0" => %{
                "date" => "2026-12-31",
                "opens" => "09:00",
                "closes" => "13:00",
                "break_from" => "11:00",
                "break_to" => "11:15"
              },
              "1" => %{"date" => "2027-01-01", "opens" => "10:00", "closes" => "02:00"},
              "2" => %{"date" => "2026-12-25", "closed" => "true", "note" => "Christmas Day"}
            }
          })
        )

        assert has_element?(ctx.lv, "#{special}-0", "Open")
        assert has_element?(ctx.lv, "#{special}-1", "Closes the next day")
        assert has_element?(ctx.lv, "#{special}-2", "Closed")
        # A date that is closed has no times to fill in.
        refute has_element?(ctx.lv, "#{special}-2-opens")
        click(ctx.lv, "#{special}-1-remove")
        refute has_element?(ctx.lv, "#{special}-2")
      end

      stored = save(ctx)

      for {_id, _post, read} <- special_places(ctx) do
        assert read.(stored)["special"] == [
                 %{"date" => "2026-12-25", "closed" => true, "note" => "Christmas Day"},
                 %{
                   "date" => "2026-12-31",
                   "opens" => "09:00",
                   "closes" => "13:00",
                   "break_from" => "11:00",
                   "break_to" => "11:15"
                 }
               ]
      end

      # Emptied, the list goes and the week stays.
      for {id, _post, _read} <- special_places(ctx), _entry <- 1..2 do
        click(ctx.lv, "#custom-field-#{id}-special-0-remove")
      end

      stored = save(ctx)
      assert stored["bhe_hours"] == @weekday
      assert stored["bhe_places"] == ctx.page.custom_fields["bhe_places"]
      assert [%{"hours" => @weekday}] = stored["bhe_flex"]
    end

    test "marking a date closed takes its times off", ctx do
      click(ctx.lv, "#custom-field-bhe_hours-special-add")
      times = %{"date" => "2026-12-25", "opens" => "09:00", "closes" => "13:00"}
      change(ctx.lv, %{"bhe_hours" => %{"special" => %{"0" => times}}})
      # The post that brings the mark still has the times.
      change(ctx.lv, %{"bhe_hours" => %{"special" => %{"0" => Map.put(times, "closed", "true")}}})

      assert save(ctx)["bhe_hours"]["special"] == [%{"date" => "2026-12-25", "closed" => true}]
    end

    test "an untouched entry is dropped by a save, and is no value of its own", ctx do
      for {id, _post, _read} <- special_places(ctx),
          do: click(ctx.lv, "#custom-field-#{id}-special-add")

      ctx.lv |> form("#page-editor") |> render_change()
      assert save(ctx) == ctx.page.custom_fields
    end

    test "an autosave keeps an untouched entry, and the order on screen", ctx do
      for {id, post, read} <- special_places(ctx) do
        special = "#custom-field-#{id}-special"
        for _entry <- 1..2, do: click(ctx.lv, "#{special}-add")

        change(
          ctx.lv,
          post.(%{
            "special" => %{
              "0" => %{"date" => "2026-12-31", "closed" => "true"},
              "1" => %{"date" => "2026-12-25", "closed" => "true"}
            }
          })
        )

        send(ctx.lv.pid, :autosave)
        assert has_element?(ctx.lv, ~s(#{special}-0-date[value="2026-12-31"]))
        assert has_element?(ctx.lv, ~s(#{special}-1-date[value="2026-12-25"]))

        stored = CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
        assert ["2026-12-25", "2026-12-31"] = Enum.map(read.(stored)["special"], & &1["date"])

        click(ctx.lv, "#{special}-0-remove")
        click(ctx.lv, "#{special}-add")
        ctx.lv |> form("#page-editor") |> render_change()
        send(ctx.lv.pid, :autosave)
        assert has_element?(ctx.lv, ~s(#{special}-0-date[value="2026-12-25"]))
        assert has_element?(ctx.lv, "#{special}-1-date")
      end
    end

    test "LiveView's markers and the browser's order of entries do not matter", ctx do
      entry = &%{"date" => &1, "closed" => "true", "_unused_note" => "", "note" => ""}

      typed = %{
        "special" => Map.new(1..11, &{to_string(&1), entry.("2026-12-#{10 + &1}")}),
        "_unused_note" => ""
      }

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
      special = for day <- 11..21, do: %{"date" => "2026-12-#{day}", "closed" => true}
      assert stored["bhe_hours"] == %{"special" => special}
      assert [%{"hours" => %{"special" => ^special}}] = stored["bhe_places"]
      assert [%{"hours" => %{"special" => ^special}}] = stored["bhe_flex"]
    end

    test "an error names the date", ctx do
      click(ctx.lv, "#custom-field-bhe_hours-special-add")
      change(ctx.lv, %{"bhe_hours" => %{"special" => %{"0" => %{"date" => "2026-12-25"}}}})
      ctx.lv |> form("#page-editor") |> render_submit()

      assert has_element?(
               ctx.lv,
               "#custom-field-bhe_hours-errors",
               "2026-12-25: needs an opening and a closing time, or to be closed all day"
             )
    end

    test "a special date's breaks are added, removed and kept by a save", ctx do
      for {id, posted, read} <- special_places(ctx) do
        special = "#custom-field-#{id}-special"
        click(ctx.lv, "#{special}-add")
        refute has_element?(ctx.lv, "#{special}-0-break-add")

        entry = %{
          "date" => "2026-12-31",
          "opens" => "09:00",
          "closes" => "17:00",
          "break_from" => "12:00",
          "break_to" => "12:30"
        }

        change(ctx.lv, posted.(%{"special" => %{"0" => entry}}))
        click(ctx.lv, "#{special}-0-break-add")
        click(ctx.lv, "#{special}-0-break-add")
        assert has_element?(ctx.lv, "#{special}-0-break_3_from")
        refute has_element?(ctx.lv, "#{special}-0-break-add")
        click(ctx.lv, "#{special}-0-break-2-remove")

        second = Map.merge(entry, %{"break_2_from" => "15:00", "break_2_to" => "15:15"})
        change(ctx.lv, posted.(%{"special" => %{"0" => second}}))
        assert read.(save(ctx))["special"] == [second]
      end
    end

    test "adding and removing moves the caret, and a part of the wrong shape draws empty", ctx do
      click(ctx.lv, "#custom-field-bhe_hours-special-add")
      assert_push_event(ctx.lv, "kiln:focus-field", %{field: "bhe_hours-special-0-date"})
      click(ctx.lv, "#custom-field-bhe_hours-special-0-remove")
      assert_push_event(ctx.lv, "kiln:focus-field", %{field: "bhe_hours-special-add"})

      odd = %{"mon_opens" => %{"x" => "1"}, "special" => %{"0" => %{"date" => %{"x" => "1"}}}}

      render_change(ctx.lv, "validate", %{
        "form" => %{"title" => "Places", "custom_fields" => %{"bhe_hours" => odd}}
      })

      assert has_element?(ctx.lv, "#custom-field-bhe_hours-special-0-date:not([value])")
      assert has_element?(ctx.lv, "#custom-field-bhe_hours-mon", "Check the times")
    end

    # Hours with a range and a time zone in every place, and the editor on them.
    defp open_with_range(ctx) do
      hours = %{
        "mon_opens" => "09:00",
        "mon_closes" => "17:00",
        "time_zone" => "Europe/London",
        "special" => [%{"date" => "2030-12-24", "through" => "2031-01-02", "closed" => true}]
      }

      fields = ctx.page.custom_fields

      custom = %{
        "bhe_hours" => hours,
        "bhe_places" => Enum.map(fields["bhe_places"], &Map.put(&1, "hours", hours)),
        "bhe_flex" => Enum.map(fields["bhe_flex"], &Map.put(&1, "hours", hours))
      }

      CMS.update_page!(ctx.page, %{custom_fields: custom}, actor: ctx.admin)

      {:ok, lv, _html} =
        ctx.conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(ctx.admin)
        |> live(~p"/editor/content/page/#{ctx.page.id}")

      %{ctx | lv: lv} |> Map.put(:hours, hours)
    end

    test "a range and a time zone that came by the API stay through a save", ctx do
      ctx = open_with_range(ctx)
      lv = ctx.lv
      hours = ctx.hours

      for {id, post, _read} <- special_places(ctx) do
        assert has_element?(lv, ~s(#custom-field-#{id}-time-zone[value="Europe/London"]))
        assert has_element?(lv, ~s(#custom-field-#{id}-special-0-through[value="2031-01-02"]))
        # As the browser posts it: only what the page draws.
        change(lv, post.(%{"tue_opens" => "10:00", "tue_closes" => "12:00"}))
      end

      saved = save(ctx)

      for {_id, _post, read} <- special_places(ctx) do
        assert read.(saved) ==
                 Map.merge(hours, %{"tue_opens" => "10:00", "tue_closes" => "12:00"})
      end
    end

    test "a last day or a time zone cleared to be retyped survives an autosave", ctx do
      ctx = open_with_range(ctx)
      stored = CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields

      autosave = fn ->
        send(ctx.lv.pid, :autosave)
        render(ctx.lv)
        CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
      end

      for {id, post, _read} <- special_places(ctx) do
        through = &post.(%{"special" => %{"0" => %{"through" => &1}}})

        # Never saved as a single day, which would open the rest of a closure.
        change(ctx.lv, through.(""))
        assert autosave.() == stored
        assert has_element?(ctx.lv, "#custom-field-#{id}-special-0-through")
        change(ctx.lv, through.("2031-01-02"))

        change(ctx.lv, post.(%{"time_zone" => ""}))
        autosave.()
        assert has_element?(ctx.lv, "#custom-field-#{id}-time-zone")
        change(ctx.lv, post.(%{"time_zone" => "Europe/London"}))
        assert autosave.() == stored
      end

      assert save(ctx) == stored
    end

    test "a last day and a time zone are added in the editor, wherever the field is", ctx do
      assert has_element?(ctx.lv, ~s(#hours-time-zones option[value="Europe/London"]))

      for {id, post, _read} <- special_places(ctx) do
        entry = "#custom-field-#{id}-special-0"
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-time-zone[list="hours-time-zones"]))

        click(ctx.lv, "#custom-field-#{id}-special-add")
        refute has_element?(ctx.lv, "#{entry}-through")

        special = &post.(%{"special" => %{"0" => &1}})
        change(ctx.lv, special.(%{"date" => "2030-12-24"}))
        change(ctx.lv, special.(%{"closed" => "true"}))

        # Taken back, it is one day again.
        click(ctx.lv, "#{entry}-through-add")
        through = "#{id}-special-0-through"
        assert_push_event(ctx.lv, "kiln:focus-field", %{field: ^through})
        refute has_element?(ctx.lv, "#{entry}-through-add")
        click(ctx.lv, "#{entry}-through-remove")
        refute has_element?(ctx.lv, "#{entry}-through")

        click(ctx.lv, "#{entry}-through-add")
        change(ctx.lv, special.(%{"through" => "2031-01-02"}))

        change(
          ctx.lv,
          post.(%{
            "mon_opens" => "09:00",
            "mon_closes" => "17:00",
            "time_zone" => "Europe/London"
          })
        )
      end

      saved = save(ctx)

      for {_id, _post, read} <- special_places(ctx) do
        assert read.(saved) ==
                 Map.merge(@weekday, %{
                   "time_zone" => "Europe/London",
                   "special" => [
                     %{"date" => "2030-12-24", "through" => "2031-01-02", "closed" => true}
                   ]
                 })
      end
    end

    test "a last day just added and left blank is not saved as one day", ctx do
      click(ctx.lv, "#custom-field-bhe_hours-special-add")
      entry = &%{"bhe_hours" => %{"special" => %{"0" => &1}}}
      change(ctx.lv, entry.(%{"date" => "2030-12-24"}))
      change(ctx.lv, entry.(%{"closed" => "true"}))
      click(ctx.lv, "#custom-field-bhe_hours-special-0-through-add")

      send(ctx.lv.pid, :autosave)
      assert render(ctx.lv) =~ "the last day is blank"
      assert has_element?(ctx.lv, "#custom-field-bhe_hours-special-0-through")
      assert save(ctx) == ctx.page.custom_fields
    end

    test "a forged last day changes nothing", ctx do
      for event <- ["hours_through_add", "hours_through_remove"],
          params <- [
            %{"field" => "bhe_hours", "entry" => "0"},
            %{"field" => "bhe_hours", "entry" => "-1"},
            %{"field" => "bhe_hours", "entry" => "x"},
            %{"field" => "bhe_hours"},
            %{"field" => "title", "entry" => "0"},
            %{"field" => "bhe_places", "sub" => "hours", "index" => "9", "entry" => "0"}
          ],
          do: render_hook(ctx.lv, event, params)

      assert save(ctx) == ctx.page.custom_fields
    end

    test "a forged add or remove changes nothing", ctx do
      for params <- [
            %{"field" => "title"},
            %{"field" => "bhe_places", "sub" => "city", "index" => "0"},
            %{"field" => "bhe_places", "sub" => "hours", "index" => "9"}
          ],
          do: render_hook(ctx.lv, "hours_special_add", params)

      for entry <- ["0", "-1", "x"],
          do:
            render_hook(ctx.lv, "hours_special_remove", %{
              "field" => "bhe_hours",
              "entry" => entry
            })

      assert save(ctx) == ctx.page.custom_fields
    end
  end

  describe "pasted hours" do
    defp paste(lv, id, text) do
      box = "#custom-field-#{id}-paste"
      unless has_element?(lv, "#{box}-text"), do: click(lv, "#{box}-toggle")

      lv
      |> element("#{box}-text")
      |> render_change(%{"_kiln_hours_paste" => %{"custom-field-#{id}-paste" => text}})

      click(lv, "#{box}-fill")
      # The filling is asked of the editor, whose answer is the next render.
      render(lv)
    end

    test "fill the week in, and replace a day only when asked, wherever the field is", ctx do
      for {id, _fields} <- places(ctx.item) do
        box = "#custom-field-#{id}-paste"
        refute has_element?(ctx.lv, "#{box}-text")
        # Monday has 9 to 5.
        paste(ctx.lv, id, "Mon-Fri 10-4 (closed 12-1), Sat 10am-2pm, closed Sunday")

        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_opens[value="09:00"]))
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-tue_opens[value="10:00"]))
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-fri_break_to[value="13:00"]))
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-sat_closes[value="14:00"]))

        assert has_element?(ctx.lv, "#{box}-read", "Tuesday, Wednesday, Thursday")
        refute has_element?(ctx.lv, "#{box}-read", "Monday")

        assert has_element?(
                 ctx.lv,
                 "#{box}-kept li",
                 "Mon 9–5. The text says: Mon 10–4 (closed 12–1 pm)."
               )

        refute has_element?(ctx.lv, "#{box}-unread")
        refute has_element?(ctx.lv, "#{box}-unmentioned")
      end

      stored = save(ctx)
      assert %{"mon_opens" => "09:00", "tue_opens" => "10:00"} = hours = stored["bhe_hours"]
      refute Map.has_key?(hours, "mon_break_from")
      refute Map.has_key?(hours, "sun_opens")

      assert [%{"city" => "Leeds", "hours" => ^hours}, %{"city" => "York"} = york] =
               stored["bhe_places"]

      refute Map.has_key?(york, "hours")
      assert [%{"hours" => ^hours}] = stored["bhe_flex"]

      for {id, _fields} <- places(ctx.item) do
        click(ctx.lv, "#custom-field-#{id}-paste-replace")
        focus = "#{id}-paste-text"
        assert_push_event(ctx.lv, "kiln:focus-field", %{field: ^focus})
        render(ctx.lv)
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_opens[value="10:00"]))
        refute has_element?(ctx.lv, "#custom-field-#{id}-paste-kept")
      end

      replaced =
        Map.merge(hours, %{
          "mon_opens" => "10:00",
          "mon_closes" => "16:00",
          "mon_break_from" => "12:00",
          "mon_break_to" => "13:00"
        })

      stored = save(ctx)
      assert stored["bhe_hours"] == replaced
      assert [%{"hours" => ^replaced}, _york] = stored["bhe_places"]
      assert [%{"hours" => ^replaced}] = stored["bhe_flex"]
    end

    test "what cannot be read is listed and left blank", ctx do
      paste(ctx.lv, "bhe_places-1-hours", "Tue 9-12, Wed by chance, Thu 9-5")
      box = "#custom-field-bhe_places-1-hours-paste"

      assert has_element?(ctx.lv, "#{box}-unread li:nth-child(1)", "Tue 9-12")
      assert has_element?(ctx.lv, "#{box}-unread li:nth-child(1)", "could be morning or evening")
      assert has_element?(ctx.lv, "#{box}-unread li:nth-child(2)", "Wed by chance")
      assert has_element?(ctx.lv, "#{box}-unmentioned", "Monday, Friday, Saturday, Sunday")

      assert [_leeds, %{"hours" => hours}] = save(ctx)["bhe_places"]
      assert hours == %{"thu_opens" => "09:00", "thu_closes" => "17:00"}

      # New text is a new question.
      ctx.lv
      |> element("#{box}-text")
      |> render_change(%{"_kiln_hours_paste" => %{String.trim_leading(box, "#") => "<b>x</b>"}})

      refute has_element?(ctx.lv, "#{box}-unread")
      click(ctx.lv, "#{box}-fill")
      assert has_element?(ctx.lv, "#{box}-nothing")
      assert has_element?(ctx.lv, "#{box}-other q", "<b>x</b>")
    end

    test "hours under a heading wait for the editor, wherever the field is", ctx do
      for {id, _fields} <- places(ctx.item) do
        box = "#custom-field-#{id}-paste"
        # Monday has 9 to 5.
        paste(ctx.lv, id, "Wed 9-5\nChristmas week:\nMon-Tue 10-2\nWinter: Tue 11-3")

        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-wed_opens[value="09:00"]))
        refute has_element?(ctx.lv, ~s(#custom-field-#{id}-tue_opens[value="10:00"]))
        assert has_element?(ctx.lv, "#{box}-read", "Wednesday")
        assert has_element?(ctx.lv, "#{box}-held-0-why q", "Christmas week")
        assert has_element?(ctx.lv, "#{box}-held-0 li", "Mon 10–2")
        assert has_element?(ctx.lv, "#{box}-held-1-why q", "Winter")
        refute has_element?(ctx.lv, "#{box}-kept")
        refute has_element?(ctx.lv, "#{box}-other")
        assert has_element?(ctx.lv, "#{box}-unmentioned", "Thursday, Friday, Saturday, Sunday")
      end

      week = Map.merge(@weekday, %{"wed_opens" => "09:00", "wed_closes" => "17:00"})
      stored = save(ctx)
      assert stored["bhe_hours"] == week
      assert [%{"hours" => ^week}, _york] = stored["bhe_places"]
      assert [%{"hours" => ^week}] = stored["bhe_flex"]

      for {id, _fields} <- places(ctx.item) do
        box = "#custom-field-#{id}-paste"
        click(ctx.lv, "#{box}-held-0-use")
        focus = "#{id}-paste-text"
        assert_push_event(ctx.lv, "kiln:focus-field", %{field: ^focus})
        render(ctx.lv)

        # Tuesday was blank. Monday was not, and keeps its times as ever.
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-tue_opens[value="10:00"]))
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_opens[value="09:00"]))
        assert has_element?(ctx.lv, "#{box}-kept li", "Mon 9–5. The text says: Mon 10–2.")
        refute has_element?(ctx.lv, "#{box}-held-0")

        # A second click that was on its way does not use the next one.
        ctx.lv |> with_target(box) |> render_click("use", %{"held" => "0"})
        render(ctx.lv)
        assert has_element?(ctx.lv, "#{box}-held-1")
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-tue_opens[value="10:00"]))

        click(ctx.lv, "#{box}-replace")
        render(ctx.lv)
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-mon_opens[value="10:00"]))

        # The other heading's Tuesday does not write over this one's.
        click(ctx.lv, "#{box}-held-1-use")
        render(ctx.lv)
        assert has_element?(ctx.lv, "#{box}-kept li", "Tue 10–2. The text says: Tue 11–3.")
        assert has_element?(ctx.lv, ~s(#custom-field-#{id}-tue_opens[value="10:00"]))
      end
    end

    test "a heading over the whole text is no text without hours", ctx do
      paste(ctx.lv, "bhe_places-1-hours", "Summer hours\nby appointment only")
      box = "#custom-field-bhe_places-1-hours-paste"
      refute has_element?(ctx.lv, "#{box}-nothing")
      refute has_element?(ctx.lv, "#page-editor[data-dirty=true]")
      assert has_element?(ctx.lv, "#{box}-held-0 li", "By appointment only")

      for forged <- [%{}, %{"held" => "9"}, %{"held" => %{}}],
          do: ctx.lv |> with_target(box) |> render_click("use", forged)

      refute has_element?(ctx.lv, "#page-editor[data-dirty=true]")
      click(ctx.lv, "#{box}-held-0-use")
      assert [_leeds, %{"hours" => %{"by_appointment" => true}}] = save(ctx)["bhe_places"]
    end

    test "leave the time zone, the special dates and the note alone", ctx do
      hours =
        Map.merge(@weekday, %{
          "time_zone" => "Europe/London",
          "note" => "Ring the bell",
          "special" => [%{"date" => "2030-08-02", "through" => "2030-08-15", "closed" => true}]
        })

      page =
        CMS.create_page!(
          %{
            title: "Zone",
            slug: "bhe-zone-#{System.unique_integer([:positive])}",
            custom_fields: %{
              "bhe_hours" => hours,
              "bhe_places" => [%{"city" => "Leeds", "hours" => hours}],
              "bhe_flex" => [%{"_type" => "place", "hours" => hours}]
            }
          },
          actor: ctx.admin
        )

      {:ok, lv, _html} =
        ctx.conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(ctx.admin)
        |> live(~p"/editor/content/page/#{page.id}")

      [%{"_id" => item}] = page.custom_fields["bhe_flex"]

      for {id, _fields} <- places(item) do
        paste(lv, id, "Mon 10-4, Tue 9-5\nChristmas week: Wed 10-2")
        click(lv, "#custom-field-#{id}-paste-replace")
        click(lv, "#custom-field-#{id}-paste-held-0-use")
        render(lv)
      end

      expected =
        Map.merge(hours, %{
          "mon_opens" => "10:00",
          "mon_closes" => "16:00",
          "tue_opens" => "09:00",
          "tue_closes" => "17:00",
          "wed_opens" => "10:00",
          "wed_closes" => "14:00"
        })

      stored = save(%{ctx | lv: lv, page: page})
      assert stored["bhe_hours"] == expected
      assert [%{"hours" => ^expected}] = stored["bhe_places"]
      assert [%{"hours" => ^expected}] = stored["bhe_flex"]
    end

    test "pasting, and text that adds nothing, leave the record as it was", ctx do
      paste(ctx.lv, "bhe_hours", "Mon 9am-5pm, closed Tuesday")
      assert has_element?(ctx.lv, "#custom-field-bhe_hours-paste-read", "Monday, Tuesday")
      refute has_element?(ctx.lv, "#page-editor[data-dirty=true]")
      paste(ctx.lv, "bhe_hours", "Tue 9am-5pm")
      assert has_element?(ctx.lv, "#page-editor[data-dirty=true]")
    end

    test "a day changed since it was listed is not replaced", ctx do
      paste(ctx.lv, "bhe_hours", "Mon 10-4")
      type(ctx.lv, %{"bhe_hours" => %{"mon_opens" => "08:00"}})
      refute has_element?(ctx.lv, "#custom-field-bhe_hours-paste-kept")
      assert %{"mon_opens" => "08:00"} = save(ctx)["bhe_hours"]
    end

    test "does not follow a row's place to another location", ctx do
      paste(ctx.lv, "bhe_places-0-hours", "Mon 10-4")
      assert has_element?(ctx.lv, "#custom-field-bhe_places-0-hours-paste-kept")

      render_hook(ctx.lv, "group_row_move", %{
        "field" => "bhe_places",
        "index" => "0",
        "dir" => "down"
      })

      render(ctx.lv)
      refute has_element?(ctx.lv, "#custom-field-bhe_places-0-hours-paste-text")
      assert has_element?(ctx.lv, ~s(#custom-field-bhe_places-1-hours-mon_opens[value="09:00"]))
    end

    test "a save that drops a blank row does not leave it with the next location", ctx do
      click(ctx.lv, "#custom-field-bhe_places-add")

      # The new row is last; the one before it is emptied.
      type(ctx.lv, %{"bhe_places" => %{"1" => %{"city" => ""}, "2" => %{"city" => "Hull"}}})
      paste(ctx.lv, "bhe_places-1-hours", "no hours here")
      send(ctx.lv.pid, :autosave)
      render(ctx.lv)
      assert has_element?(ctx.lv, "#custom-field-bhe_places-1-hours-paste-other")

      assert [_leeds, %{"city" => "Hull"}] = save(ctx)["bhe_places"]
      render(ctx.lv)
      refute has_element?(ctx.lv, "#custom-field-bhe_places-1-hours-paste-text")
    end

    test "the first save of a new draft, whose form has no rows yet, opens the editor", ctx do
      {:ok, lv, _html} =
        ctx.conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(ctx.admin)
        |> live(~p"/editor/content/page/new")

      lv |> form("#page-editor") |> render_submit()

      assert assert_patch(lv) =~ ~r"/editor/content/page/[0-9a-f-]{36}$"
      assert has_element?(lv, "#inspector-tabs")
    end

    test "a field that is not there, or is no business hours, is not filled", ctx do
      read = KilnCMS.CMS.FieldTypes.BusinessHours.Parser.parse("Tue 9-5")

      for target <- [
            %{"field" => "title"},
            %{"field" => "bhe_places", "sub" => "city", "index" => "0"},
            %{"field" => "bhe_places", "sub" => "hours", "index" => "9"},
            %{}
          ],
          do: send(ctx.lv.pid, {KilnCMSWeb.ContentEditor.HoursPaste, {target, read, %{}}})

      assert save(ctx) == ctx.page.custom_fields
    end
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
