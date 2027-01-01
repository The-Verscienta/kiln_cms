defmodule KilnCMS.CMS.BusinessHoursFieldTest do
  @moduledoc """
  The built-in `:business_hours` field type: cast and its errors, what a day's
  times amount to, and the round trip at the top level, in a repeating group's
  rows and in a flexible field's items.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.{FieldKind, FieldTypes, SearchableFields}
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.JsonSchemaValidator
  alias KilnCMS.NewerReleaseRows

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "bhf-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp define!(actor, attrs) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :page,
          name: "bhf_#{System.unique_integer([:positive])}",
          label: "Field"
        },
        attrs
      ),
      actor: actor
    )
  end

  defp sub!(actor, parent, attrs),
    do:
      CMS.create_field_definition!(Map.merge(%{group_of_id: parent.id, label: "Sub"}, attrs),
        actor: actor
      )

  defp page(actor, fields),
    do:
      CMS.create_page(
        %{title: "Bhf", slug: "bhf-#{System.unique_integer([:positive])}", custom_fields: fields},
        actor: actor
      )

  defp page!(actor, fields) do
    {:ok, page} = page(actor, fields)
    page
  end

  defp save(page, actor, fields),
    do: CMS.update_page(page, %{custom_fields: fields}, actor: actor)

  defp cast(value), do: BusinessHours.cast(value, %{})
  defp mon(times), do: Map.new(times, fn {part, time} -> {"mon_#{part}", time} end)

  test "is built in, reserved, described and served as generic JSON" do
    assert FieldTypes.get(:business_hours) == BusinessHours
    assert :business_hours in FieldTypes.reserved()
    assert is_binary(BusinessHours.description())
    assert FieldKind.kind_for(%{field_type: :business_hours}) == :json
  end

  describe "cast/2" do
    test "keeps what is set, zero-padded, and drops blanks" do
      assert cast(%{
               "mon_opens" => "9:00",
               "mon_closes" => "17:00:00",
               "mon_break_from" => "12:00",
               "mon_break_to" => "13:00",
               "tue_opens" => "",
               "by_appointment" => "true",
               "note" => " By the park "
             }) ==
               {:ok,
                %{
                  "mon_opens" => "09:00",
                  "mon_closes" => "17:00",
                  "mon_break_from" => "12:00",
                  "mon_break_to" => "13:00",
                  "by_appointment" => true,
                  "note" => "By the park"
                }}

      assert cast(%{wed_opens: "08:30", wed_closes: "24:00"}) ==
               {:ok, %{"wed_opens" => "08:30", "wed_closes" => "00:00"}}
    end

    test "a closing time past midnight, midnight itself, and all day" do
      for times <- [
            [opens: "18:00", closes: "02:00"],
            [opens: "18:00", closes: "00:00"],
            [opens: "00:00", closes: "00:00"],
            [opens: "18:00", closes: "02:00", break_from: "23:30", break_to: "00:15"]
          ] do
        assert cast(mon(times)) == {:ok, mon(times)}
      end
    end

    test "names the day of what is wrong" do
      for {times, message} <- [
            {[opens: "09:00"], "Monday: needs both an opening and a closing time"},
            {[break_from: "12:00", break_to: "13:00"],
             "Monday: a break needs an opening and a closing time"},
            {[opens: "09:00", closes: "09:00"],
             "Monday: opening and closing time must not be the same"},
            {[opens: "09:00", closes: "17:00", break_from: "12:00"],
             "Monday: a break needs both a start and an end"},
            {[opens: "09:00", closes: "17:00", break_from: "13:00", break_to: "12:00"],
             "Monday: the break must be between opening and closing time"},
            {[opens: "18:00", closes: "02:00", break_from: "12:00", break_to: "13:00"],
             "Monday: the break must be between opening and closing time"},
            {[opens: "25:00", closes: "26:00"],
             "Monday: times must be a time of day such as 09:30"},
            {[opens: 9, closes: 17], "Monday: times must be a time of day such as 09:30"}
          ] do
        assert cast(mon(times)) == {:error, message}
      end
    end

    test "up to three breaks, packed and in order from the opening" do
      day = [opens: "09:00", closes: "20:00"]

      assert cast(
               mon(
                 day ++
                   [
                     break_from: "18:00",
                     break_to: "18:15",
                     break_2_from: "12:00",
                     break_2_to: "13:00",
                     break_3_from: "16:00",
                     break_3_to: "16:30"
                   ]
               )
             ) ==
               {:ok,
                mon(
                  day ++
                    [
                      break_from: "12:00",
                      break_to: "13:00",
                      break_2_from: "16:00",
                      break_2_to: "16:30",
                      break_3_from: "18:00",
                      break_3_to: "18:15"
                    ]
                )}

      # Blank ones are no breaks, wherever they are.
      assert cast(
               mon(
                 day ++ [break_from: "", break_to: "", break_3_from: "12:00", break_3_to: "13:00"]
               )
             ) == {:ok, mon(day ++ [break_from: "12:00", break_to: "13:00"])}

      assert cast(mon(day ++ [break_2_from: "", break_2_to: " "])) == {:ok, mon(day)}

      # Before midnight comes first, whatever the clock says.
      night = [opens: "18:00", closes: "04:00"]
      late = [break_from: "01:00", break_to: "01:30", break_2_from: "23:45", break_2_to: "00:15"]

      sorted = [
        break_from: "23:45",
        break_to: "00:15",
        break_2_from: "01:00",
        break_2_to: "01:30"
      ]

      assert cast(mon(night ++ late)) == {:ok, mon(night ++ sorted)}

      # A day with no closing time to speak of has no room for one over midnight.
      assert {:error, "Monday: the break must be" <> _} =
               cast(mon([opens: "00:00", closes: "00:00"] ++ sorted))
    end

    test "names the day of what is wrong with a further break" do
      day = [opens: "09:00", closes: "17:00", break_from: "12:00", break_to: "13:00"]

      for {times, message} <- [
            {[break_2_from: "15:00"], "Monday: a break needs both a start and an end"},
            {[break_3_to: "15:00"], "Monday: a break needs both a start and an end"},
            {[break_2_from: "16:30", break_2_to: "17:30"],
             "Monday: the break must be between opening and closing time"},
            {[break_2_from: "12:30", break_2_to: "13:30"],
             "Monday: breaks must not overlap or follow on from each other"},
            {[break_2_from: "12:15", break_2_to: "12:30"],
             "Monday: breaks must not overlap or follow on from each other"},
            {[break_2_from: "13:00", break_2_to: "13:30"],
             "Monday: breaks must not overlap or follow on from each other"},
            {[break_2_from: "noon", break_2_to: "13:30"],
             "Monday: times must be a time of day such as 09:30"}
          ] do
        assert cast(mon(day ++ times)) == {:error, message}
      end

      assert cast(mon(break_2_from: "12:00", break_2_to: "13:00")) ==
               {:error, "Monday: a break needs an opening and a closing time"}

      assert {:error, "may only have opens" <> _} =
               cast(mon(day ++ [break_4_from: "15:00", break_4_to: "15:15"]))
    end

    test "refuses an unknown key, a wrong shape and a bad note" do
      assert {:error, "may only have opens" <> _} = cast(%{"mon_open" => "09:00"})
      assert {:error, _} = cast("9-5")
      assert {:error, _} = cast(["mon"])
      assert {:error, _} = cast(~D[2026-01-01])
      assert {:error, _} = cast(%{"by_appointment" => "maybe"})
      assert {:error, _} = cast(%{"by_appointment" => "false"})
      assert {:error, "note is too long" <> _} = cast(%{"note" => String.duplicate("é", 201)})
      assert {:error, "note must be a single line"} = cast(%{"note" => "a\nb"})
      assert {:ok, _} = cast(%{"note" => String.duplicate("é", 200)})
    end

    test "every stored value meets the schema and casts to itself" do
      {:ok, stored} =
        cast(%{
          "fri_opens" => "18:00",
          "fri_closes" => "02:00",
          "fri_break_from" => "20:00",
          "fri_break_to" => "20:15",
          "fri_break_2_from" => "23:45",
          "fri_break_2_to" => "00:15",
          "by_appointment" => true
        })

      assert JsonSchemaValidator.validate(stored, BusinessHours.json_schema(%{})) == :ok
      assert cast(stored) == {:ok, stored}
    end
  end

  describe "cast/2, the special dates" do
    defp special(entries), do: cast(%{"special" => entries})

    defp on(date, parts),
      do: Map.new(parts, fn {k, v} -> {to_string(k), v} end) |> Map.put("date", date)

    test "are normalised and put in date order, past ones too" do
      assert special([
               %{
                 date: " 2026-12-31 ",
                 opens: "9:00",
                 closes: "13:00:00",
                 break_from: "11:00",
                 break_to: "11:15",
                 closed: "false"
               },
               on("2001-12-25", closed: "true", opens: "", closes: nil, note: " Christmas ")
             ]) ==
               {:ok,
                %{
                  "special" => [
                    %{"date" => "2001-12-25", "closed" => true, "note" => "Christmas"},
                    %{
                      "date" => "2026-12-31",
                      "opens" => "09:00",
                      "closes" => "13:00",
                      "break_from" => "11:00",
                      "break_to" => "11:15"
                    }
                  ]
                }}
    end

    test "follow a day's rules: overnight, midnight, all day" do
      for times <- [
            [opens: "18:00", closes: "02:00", break_from: "23:30", break_to: "00:15"],
            [opens: "18:00", closes: "00:00"],
            [opens: "00:00", closes: "00:00"]
          ] do
        entry = on("2026-12-24", times)
        assert special([entry]) == {:ok, %{"special" => [entry]}}
      end
    end

    test "a blank entry is dropped, and an empty list is absent" do
      blank = %{"date" => "", "opens" => " ", "note" => nil}
      closed = on("2026-12-25", closed: true)
      assert special([blank, closed, %{}]) == {:ok, %{"special" => [closed]}}

      for none <- [[], nil, "", [blank]] do
        assert cast(%{"note" => "Hi", "special" => none}) == {:ok, %{"note" => "Hi"}}
      end
    end

    test "name the date of what is wrong, or the place of an entry with none" do
      date = "2026-12-25"

      for {entries, message} <- [
            {[on(date, [])],
             "#{date}: needs an opening and a closing time, or to be closed all day"},
            {[on(date, closed: true, opens: "09:00", closes: "12:00")],
             "#{date}: a day that is closed cannot have times"},
            {[on(date, closed: true), on(date, opens: "09:00", closes: "12:00")],
             "#{date}: is in the special dates twice"},
            {[on(date, opens: "09:00")], "#{date}: needs both an opening and a closing time"},
            {[on(date, opens: "9", closes: "12")],
             "#{date}: times must be a time of day such as 09:30"},
            {[on(date, opens: "09:00", closes: "12:00", break_from: "13:00", break_to: "14:00")],
             "#{date}: the break must be between opening and closing time"},
            {[on(date, closed: "maybe")], "#{date}: closed must be true or false"},
            {[on(date, closed: true, note: "a\nb")], "#{date}: note must be a single line"},
            {[on(date, closed: true, by: "x")],
             "#{date}: may only have date, through, closed, opens, closes, up to three breaks (break_from to break_3_to) and note"},
            {[%{}, %{"note" => "Christmas"}], "special date 2: needs a date such as 2026-12-25"},
            {[on("2026-02-30", closed: true)], "special date 1: needs a date such as 2026-12-25"},
            {[on("25/12/2026", closed: true)], "special date 1: needs a date such as 2026-12-25"},
            {[on("9999-12-31", closed: true)], "special date 1: needs a date such as 2026-12-25"},
            {[on("0026-12-25", closed: true)], "special date 1: needs a date such as 2026-12-25"},
            {["2026-12-25"], "special date 1: needs a date such as 2026-12-25"}
          ] do
        assert special(entries) == {:error, message}
      end

      for bad <- ["2026-12-25", %{"0" => on(date, closed: true)}] do
        assert special(bad) == {:error, "special dates must be a list"}
      end
    end

    test "are at most 60, blank ones not counted" do
      dates =
        for day <- 0..60, do: on(Date.to_iso8601(Date.add(~D[2026-01-01], day)), closed: true)

      assert {:ok, %{"special" => kept}} = special([%{} | Enum.take(dates, 60)])
      assert length(kept) == 60
      assert special(dates) == {:error, "has too many special dates (at most 60)"}
    end

    test "meet the schema as stored and cast to themselves" do
      {:ok, stored} =
        special([
          on("2026-12-31", opens: "18:00", closes: "02:00", note: "New Year"),
          on("2026-12-25", closed: true)
        ])

      schema = BusinessHours.json_schema(%{})
      assert JsonSchemaValidator.validate(stored, schema) == :ok
      assert cast(stored) == {:ok, stored}

      assert {:error, _} =
               JsonSchemaValidator.validate(%{"special" => [%{"opens" => "09:00"}]}, schema)
    end
  end

  describe "cast/2, a range of dates" do
    defp range(date, through, times \\ [closed: true]),
      do: date |> on(times) |> Map.put("through", through)

    test "is kept whole, in date order, a single date before a range that starts on it" do
      winter = range("2026-12-24", "2027-01-02", closed: true, note: "Break")
      eve = on("2026-12-24", opens: "09:00", closes: "12:00")
      year = on("2027-01-01", opens: "10:00", closes: "12:00")
      next = range("2027-01-03", "2027-01-05", opens: "10:00", closes: "14:00")

      assert special([next, year, winter, eve]) ==
               {:ok, %{"special" => [eve, winter, year, next]}}

      stored = %{"special" => [eve, winter, year, next]}
      assert cast(stored) == {:ok, stored}
      assert JsonSchemaValidator.validate(stored, BusinessHours.json_schema(%{})) == :ok
      refute BusinessHours.unsettled?(stored)
      assert BusinessHours.unsettled?(%{"special" => [winter, eve]})
    end

    test "no last day is a single date, and 366 days is the longest" do
      closed = on("2026-12-24", closed: true)
      assert special([Map.put(closed, "through", nil)]) == {:ok, %{"special" => [closed]}}
      assert {:ok, _} = special([range("2026-01-01", "2027-01-02")])
    end

    test "says what is wrong with it" do
      for bad <- ["2026-12-24", "2026-12-23", "2027-12-26", "soon", "2027-02-30", 7, %{}] do
        assert special([range("2026-12-24", bad)]) ==
                 {:error,
                  "2026-12-24: the last day must be a date after it, at most 366 days later"}
      end

      for blank <- ["", " "] do
        assert special([range("2026-12-24", blank)]) ==
                 {:error,
                  "2026-12-24: the last day is blank: add it, or remove it for a single day"}
      end

      for start <- ["2026-12-24", "2026-12-26", "2026-12-28"] do
        assert special([
                 range(start, "2026-12-30"),
                 range("2026-12-24", "2026-12-28")
               ]) ==
                 {:error, "#{start}: overlaps another range of special dates"}
      end
    end

    test "gets its last day, and loses it, where it is" do
      closed = on("2026-12-24", closed: true)
      value = %{"special" => [%{"date" => ""}, closed]}

      assert {:ok, %{"special" => [%{"date" => ""}, open]} = opened} =
               BusinessHours.add_through(value, 1)

      assert open == Map.put(closed, "through", "")
      assert BusinessHours.remove_through(opened, 1) == {:ok, value}

      # Asked twice, or of a date that is not there, nothing changes.
      assert BusinessHours.add_through(opened, 1) == :error
      assert BusinessHours.remove_through(value, 1) == :error

      for index <- [-1, 2], value <- [value, nil, %{"special" => "x"}] do
        assert BusinessHours.add_through(value, index) == :error
        assert BusinessHours.remove_through(value, index) == :error
      end
    end
  end

  test "a time zone is kept as given, never filled in, and no value on its own" do
    hours = mon(opens: "09:00", closes: "17:00")
    zoned = Map.put(hours, "time_zone", "Europe/London")
    assert cast(Map.put(hours, "time_zone", " Europe/London ")) == {:ok, zoned}
    assert cast(zoned) == {:ok, zoned}
    assert JsonSchemaValidator.validate(zoned, BusinessHours.json_schema(%{})) == :ok

    for none <- [nil, "", " "],
        do: assert(cast(Map.put(hours, "time_zone", none)) == {:ok, hours})

    assert cast(hours) == {:ok, hours}

    for bad <- ["London", "+01:00", 1, %{}, String.duplicate("a", 100)] do
      assert cast(Map.put(hours, "time_zone", bad)) ==
               {:error, "time zone must be a known name such as Europe/London"}
    end

    assert cast(%{"time_zone" => "Europe/London"}) ==
             {:error, "has a time zone but no hours: add hours or clear it"}

    # Its input is always on the page, so a blank one loses nothing.
    refute BusinessHours.unsettled?(Map.put(hours, "time_zone", ""))
    refute BusinessHours.unsettled?(zoned)
  end

  test "a special date takes three breaks, by a weekday's rules" do
    entry = %{
      "date" => "2026-12-31",
      "opens" => "09:00",
      "closes" => "20:00",
      "break_from" => "16:00",
      "break_to" => "16:30",
      "break_3_from" => "12:00",
      "break_3_to" => "13:00"
    }

    assert {:ok, %{"special" => [stored]}} = cast(%{"special" => [entry]})

    assert %{"break_from" => "12:00", "break_2_from" => "16:00", "break_2_to" => "16:30"} = stored
    refute Map.has_key?(stored, "break_3_from")
    assert BusinessHours.unsettled?(%{"special" => [entry]})
    refute BusinessHours.unsettled?(%{"special" => [stored]})

    assert cast(%{"special" => [%{entry | "break_to" => "21:00"}]}) ==
             {:error, "2026-12-31: the break must be between opening and closing time"}
  end

  test "the special dates' editing: add, remove, state and whether a save moves one" do
    closed = %{"date" => "2026-12-25", "closed" => "true"}
    open = %{"date" => "2026-12-24", "opens" => "09:00", "closes" => "12:00"}

    assert {:ok, %{"special" => [%{"date" => ""}]} = one} = BusinessHours.add_special(nil)
    assert BusinessHours.unsettled?(one)

    assert {:ok, %{"note" => "Hi", "special" => [^closed, _blank]} = two} =
             BusinessHours.add_special(%{"note" => "Hi", "special" => [closed]})

    assert BusinessHours.remove_special(two, 1) == {:ok, %{"note" => "Hi", "special" => [closed]}}
    for index <- [-1, 2], do: assert(BusinessHours.remove_special(two, index) == :error)
    assert BusinessHours.remove_special(nil, 0) == :error
    assert BusinessHours.add_special(%{"special" => List.duplicate(closed, 60)}) == :error

    assert BusinessHours.unsettled?(%{"special" => [closed, open]})
    refute BusinessHours.unsettled?(%{"special" => [open, closed]})
    refute BusinessHours.unsettled?(nil)

    for {entry, state} <- [
          {%{"date" => ""}, :blank},
          {closed, :closed},
          {open, :open},
          {%{open | "closes" => "02:00"}, :overnight},
          {%{"date" => "2026-12-24"}, :incomplete},
          {%{open | "closes" => ""}, :incomplete},
          {Map.put(open, "closed", true), :incomplete}
        ] do
      assert BusinessHours.special_state(entry) == state
    end
  end

  test "day_state/2, copy_day/3 and clear_day/2" do
    assert BusinessHours.day_state(nil, "mon") == :closed
    assert BusinessHours.day_state(mon(opens: "", closes: ""), "mon") == :closed
    assert BusinessHours.day_state(mon(opens: "09:00", closes: "17:00"), "mon") == :open
    assert BusinessHours.day_state(mon(opens: "09:00", closes: "00:00"), "mon") == :open
    assert BusinessHours.day_state(mon(opens: "18:00", closes: "02:00"), "mon") == :overnight
    assert BusinessHours.day_state(mon(opens: "00:00", closes: "00:00"), "mon") == :all_day
    assert BusinessHours.day_state(mon(opens: "09:00"), "mon") == :incomplete
    assert BusinessHours.day_state(mon(opens: "x", closes: "y"), "mon") == :incomplete

    copied = BusinessHours.copy_day(mon(opens: "09:00", closes: "17:00"), "mon", ["tue"])
    assert %{"tue_opens" => "09:00", "tue_closes" => "17:00", "tue_break_from" => ""} = copied
    assert %{"tue_opens" => ""} = BusinessHours.clear_day(copied, "tue")
  end

  test "input_parts/1 has the inputs of three breaks a day, each with a name of its own" do
    parts = BusinessHours.input_parts(%{})
    keys = Enum.map(parts, & &1.key)

    assert "sun_break_3_to" in keys
    assert keys -- Map.keys(BusinessHours.json_schema(%{})["properties"]) == []
    assert length(Enum.uniq_by(parts, & &1.label)) == length(parts)
    assert Enum.find(parts, &(&1.key == "mon_break_2_from")).label == "Monday break 2 starts"
  end

  describe "further breaks as they are edited" do
    @day [opens: "09:00", closes: "17:00", break_from: "12:00", break_to: "13:00"]

    test "day_state/2" do
      blank = [break_2_from: "", break_2_to: ""]
      assert BusinessHours.day_state(mon(@day ++ blank), "mon") == :open
      half = [break_2_from: "15:00", break_2_to: ""]
      assert BusinessHours.day_state(mon(@day ++ half), "mon") == :incomplete
      overlap = [break_2_from: "12:30", break_2_to: "14:00"]
      assert BusinessHours.day_state(mon(@day ++ overlap), "mon") == :incomplete
      assert BusinessHours.day_state(mon(blank), "mon") == :closed
      # One day's own times, with no day in the keys.
      assert BusinessHours.day_state(%{"opens" => "18:00", "closes" => "02:00"}, nil) ==
               :overnight
    end

    test "add_break/2 and remove_break/3" do
      assert BusinessHours.break_numbers(nil, "mon") == [1]
      two = BusinessHours.add_break(mon(@day), "mon")
      assert two == mon(@day ++ [break_2_from: "", break_2_to: ""])
      assert BusinessHours.break_numbers(two, "mon") == [1, 2]
      assert BusinessHours.break_numbers(two, "tue") == [1]

      three =
        two
        |> BusinessHours.add_break("mon")
        |> Map.merge(mon(break_3_from: "15:00", break_3_to: "15:15"))

      assert BusinessHours.break_numbers(three, "mon") == [1, 2, 3]
      assert BusinessHours.add_break(three, "mon") == three

      assert BusinessHours.remove_break(three, "mon", 2) ==
               mon(@day ++ [break_2_from: "15:00", break_2_to: "15:15"])

      assert BusinessHours.remove_break(mon(@day), "mon", 1) ==
               mon(Keyword.merge(@day, break_from: "", break_to: ""))

      assert BusinessHours.remove_break(two, "mon", 3) == two
    end

    test "copy_day/3 and clear_day/2 leave no other break behind" do
      tuesday = %{"tue_break_2_from" => "15:00", "tue_break_3_to" => "19:00"}

      copied =
        mon(
          @day ++ [break_2_from: "", break_2_to: "", break_3_from: "15:00", break_3_to: "16:00"]
        )
        |> Map.merge(tuesday)
        |> BusinessHours.copy_day("mon", ["tue"])

      assert %{"tue_break_to" => "13:00", "tue_break_2_from" => "15:00"} = copied
      assert BusinessHours.break_numbers(copied, "tue") == [1, 2]

      cleared = BusinessHours.clear_day(copied, "tue")
      assert BusinessHours.break_numbers(cleared, "tue") == [1]
      assert BusinessHours.day_state(cleared, "tue") == :closed
      assert BusinessHours.break_numbers(cleared, "mon") == [1, 2, 3]
    end

    test "moves_breaks?/2 is what a save would drop or put in order" do
      refute BusinessHours.moves_breaks?(nil)
      refute BusinessHours.moves_breaks?(mon(opens: "", break_from: "", break_to: ""))
      refute BusinessHours.moves_breaks?(mon(@day))

      refute BusinessHours.moves_breaks?(
               mon(@day ++ [break_2_from: "15:00", break_2_to: "15:15"])
             )

      assert BusinessHours.moves_breaks?(mon(@day ++ [break_2_from: "", break_2_to: ""]))

      assert BusinessHours.moves_breaks?(
               mon(@day ++ [break_2_from: "10:00", break_2_to: "10:15"])
             )
    end
  end

  test "round trips at the top level; a blank widget is no value; the note is searchable" do
    admin = admin()
    field = define!(admin, %{field_type: :business_hours, searchable: true})
    hours = %{"mon_opens" => "09:00", "mon_closes" => "17:00", "note" => "Ring twice"}

    assert page!(admin, %{field.name => hours}).custom_fields[field.name] == hours

    blank = Map.new(BusinessHours.input_parts(field), &{&1.key, ""})
    refute Map.has_key?(page!(admin, %{field.name => blank}).custom_fields, field.name)

    assert SearchableFields.texts(%{field.name => hours}, [field]) == ["Ring twice"]

    # Special dates are a value without a week, an untouched one is none, and
    # their notes join the field's.
    christmas = %{"date" => "2026-12-25", "closed" => true, "note" => "Christmas Day"}
    special = %{"special" => [christmas]}
    assert page!(admin, %{field.name => special}).custom_fields[field.name] == special

    untouched = Map.put(blank, "special", [%{"date" => "", "note" => ""}])
    refute Map.has_key?(page!(admin, %{field.name => untouched}).custom_fields, field.name)

    assert SearchableFields.texts(%{field.name => Map.merge(hours, special)}, [field]) ==
             ["Ring twice", "Christmas Day"]
  end

  describe "in a repeating group" do
    setup do
      admin = admin()
      group = define!(admin, %{field_type: :group, multiple: true, label: "Locations"})
      sub!(admin, group, %{name: "city", label: "City", field_type: :string, position: 0})

      sub!(admin, group, %{
        name: "hours",
        label: "Hours",
        field_type: :business_hours,
        position: 1
      })

      sub!(admin, group, %{name: "addr", label: "Address", field_type: :address, position: 2})
      %{admin: admin, group: group}
    end

    test "each row keeps its own hours and address", %{admin: admin, group: group} do
      rows = [
        %{
          "city" => "Leeds",
          "hours" => %{"mon_opens" => "09:00", "mon_closes" => "17:00"},
          "addr" => %{"country" => "GB", "locality" => "Leeds"}
        },
        %{"city" => "York", "hours" => %{"sat_opens" => "10:00", "sat_closes" => "14:00"}}
      ]

      assert page!(admin, %{group.name => rows}).custom_fields[group.name] == rows
    end

    test "an untouched composite is no value, and a row of them is dropped",
         %{admin: admin, group: group} do
      blank = %{
        "mon_opens" => "",
        "mon_closes" => "",
        "note" => "",
        "special" => [%{"date" => "", "opens" => ""}]
      }

      page =
        page!(admin, %{
          group.name => [
            %{"city" => "Leeds", "hours" => blank},
            %{"city" => "", "hours" => blank, "addr" => %{"country" => "", "locality" => ""}}
          ]
        })

      assert page.custom_fields[group.name] == [%{"city" => "Leeds"}]
    end

    test "an error names the row and the sub-field", %{admin: admin, group: group} do
      assert {:error, error} =
               page(admin, %{
                 group.name => [%{"city" => "A"}, %{"hours" => %{"mon_opens" => "09:00"}}]
               })

      assert Exception.message(error) =~
               "Hours (#{group.name}[1].hours) Monday: needs both an opening and a closing time"
    end

    test "a scalar sub-field still refuses a map or a list", %{admin: admin, group: group} do
      sub!(admin, group, %{name: "mail", label: "Mail", field_type: :email})

      for bad <- [%{"a" => "b"}, ["a@example.com"]] do
        assert {:error, _} = page(admin, %{group.name => [%{"mail" => bad}]})
        assert {:error, _} = page(admin, %{group.name => [%{"city" => bad}]})
      end
    end
  end

  test "a flexible field's item takes hours" do
    admin = admin()
    flexible = define!(admin, %{field_type: :flexible})

    type =
      CMS.create_field_definition!(
        %{flex_of_id: flexible.id, name: "place", label: "Place", field_type: :group},
        actor: admin
      )

    sub!(admin, type, %{name: "hours", label: "Hours", field_type: :business_hours})
    hours = %{"mon_opens" => "09:00", "mon_closes" => "17:00"}

    assert [%{"_type" => "place", "hours" => ^hours}] =
             page!(admin, %{flexible.name => [%{"_type" => "place", "hours" => hours}]}).custom_fields[
               flexible.name
             ]
  end

  describe "a sub-field whose type is gone" do
    setup do
      admin = admin()
      group = define!(admin, %{field_type: :group, multiple: true})
      sub!(admin, group, %{name: "city", label: "City", field_type: :string})

      page =
        page!(admin, %{
          group.name => [%{"city" => "Leeds"}, %{"city" => "York"}, %{"city" => "Hull"}]
        })

      rows = [
        %{"city" => "Leeds", "gone" => %{"mon" => "9-5"}},
        %{"city" => "York", "gone" => %{"mon" => "10-4"}},
        %{"city" => "Hull"}
      ]

      NewerReleaseRows.field_definition!(%{
        content_type: nil,
        group_of_id: group.id,
        name: "gone"
      })

      KilnCMS.Repo.query!("UPDATE pages SET custom_fields = $1 WHERE id = $2", [
        %{group.name => rows},
        Ecto.UUID.dump!(page.id)
      ])

      %{admin: admin, group: group, rows: rows, page: CMS.get_page!(page.id, actor: admin)}
    end

    defp visible(rows), do: Enum.map(rows, &Map.delete(&1, "gone"))

    test "keeps its value when the rows are saved, moved or added to", ctx do
      %{admin: admin, group: group, rows: [leeds, york, hull] = rows} = ctx

      {:ok, page} = save(ctx.page, admin, %{group.name => visible(rows)})
      assert page.custom_fields[group.name] == rows

      {:ok, page} = save(page, admin, %{group.name => visible([york, leeds, hull])})
      assert page.custom_fields[group.name] == [york, leeds, hull]

      # What an API client read, it can write back.
      {:ok, page} = save(page, admin, %{group.name => rows ++ [%{"city" => "Bath"}]})
      assert page.custom_fields[group.name] == rows ++ [%{"city" => "Bath"}]

      # A row that holds no such value goes freely.
      {:ok, page} = save(page, admin, %{group.name => visible([leeds, york])})
      assert page.custom_fields[group.name] == [leeds, york]
    end

    test "a save that would lose or forge it is refused, and changes nothing", ctx do
      %{admin: admin, group: group, rows: [leeds, york, hull] = rows} = ctx

      for bad <- [
            visible([leeds, hull]),
            [],
            [%{"city" => "Leeds 2"} | visible([york, hull])],
            [%{leeds | "gone" => "forged"}, york, hull]
          ] do
        assert {:error, error} = save(ctx.page, admin, %{group.name => bad})
        assert Exception.message(error) =~ ~s(stored values of "gone")
      end

      assert CMS.get_page!(ctx.page.id, actor: admin).custom_fields[group.name] == rows
    end

    test "a row that names its value may change the rest", ctx do
      %{admin: admin, group: group, rows: [leeds, york, hull]} = ctx
      changed = [%{leeds | "city" => "Leeds 2"}, york, hull]

      {:ok, page} = save(ctx.page, admin, %{group.name => changed})
      assert page.custom_fields[group.name] == changed
    end

    test "a sub-field added since is no change to the rows", ctx do
      %{admin: admin, group: group, rows: [leeds, york, hull]} = ctx
      sub!(admin, group, %{name: "open", label: "Open", field_type: :boolean})
      sub!(admin, group, %{name: "zone", label: "Zone", field_type: :string, default: "UK"})
      new = %{"open" => false, "zone" => "UK"}
      sent = Enum.map(visible([york, leeds, hull]), &Map.put(&1, "open", "false"))

      {:ok, page} = save(ctx.page, admin, %{group.name => sent})
      assert page.custom_fields[group.name] == Enum.map([york, leeds, hull], &Map.merge(&1, new))
    end

    test "a row with nothing else in it stays", ctx do
      %{admin: admin, group: group, rows: [leeds, york, _hull]} = ctx
      alone = Map.delete(leeds, "city")
      store!(ctx.page, %{group.name => [alone, york]})
      page = CMS.get_page!(ctx.page.id, actor: admin)
      blank = %{"city" => ""}

      {:ok, page} = save(page, admin, %{group.name => [blank | visible([york])]})
      assert page.custom_fields[group.name] == [alone, york]

      {:ok, page} =
        save(page, admin, %{group.name => [blank | visible([york])] ++ [%{"city" => "Bath"}]})

      assert page.custom_fields[group.name] == [alone, york, %{"city" => "Bath"}]
    end

    test "an unchanged row is not held to a limit set since", ctx do
      %{admin: admin, group: group, rows: rows} = ctx

      [city] =
        CMS.list_field_definitions!(
          actor: admin,
          query: [filter: [group_of_id: group.id, name: "city"]]
        )

      CMS.update_field_definition!(city, %{validation: %{"max_length" => 4}}, actor: admin)

      {:ok, page} = save(ctx.page, admin, %{group.name => visible(rows)})
      assert page.custom_fields[group.name] == rows
    end

    test "restoring a version brings it back as it was saved", ctx do
      %{admin: admin, group: group, rows: [_leeds, york, _hull] = rows} = ctx
      {:ok, page} = save(ctx.page, admin, %{group.name => rows ++ [%{"city" => "Bath"}]})

      [version | _] =
        CMS.list_page_versions!(
          actor: admin,
          query: [
            filter: [version_source_id: page.id],
            sort: [version_inserted_at: :desc],
            limit: 1
          ]
        )

      {:ok, page} =
        save(page, admin, %{group.name => [%{york | "city" => "Selby"} | rows -- [york]]})

      {:ok, restored} = CMS.restore_page_version(page, %{version_id: version.id}, actor: admin)
      assert restored.custom_fields[group.name] == rows ++ [%{"city" => "Bath"}]
    end
  end

  test "a group that is one object keeps the value whatever else changes" do
    admin = admin()
    group = define!(admin, %{field_type: :group})
    sub!(admin, group, %{name: "city", label: "City", field_type: :string})
    page = page!(admin, %{group.name => %{"city" => "Leeds"}})
    NewerReleaseRows.field_definition!(%{content_type: nil, group_of_id: group.id, name: "gone"})
    store!(page, %{group.name => %{"city" => "Leeds", "gone" => "9-5"}})
    page = CMS.get_page!(page.id, actor: admin)

    {:ok, page} = save(page, admin, %{group.name => %{"city" => "York"}})
    assert page.custom_fields[group.name] == %{"city" => "York", "gone" => "9-5"}

    {:ok, page} = save(page, admin, %{group.name => %{"city" => ""}})
    assert page.custom_fields[group.name] == %{"gone" => "9-5"}

    assert {:error, _} = save(page, admin, %{group.name => %{"gone" => "forged"}})
  end

  defp store!(page, fields) do
    KilnCMS.Repo.query!("UPDATE pages SET custom_fields = $1 WHERE id = $2", [
      fields,
      Ecto.UUID.dump!(page.id)
    ])
  end

  test "a flexible item keeps the value of a sub-field whose type is gone" do
    admin = admin()
    flexible = define!(admin, %{field_type: :flexible})

    type =
      CMS.create_field_definition!(
        %{flex_of_id: flexible.id, name: "place", label: "Place", field_type: :group},
        actor: admin
      )

    sub!(admin, type, %{name: "city", label: "City", field_type: :string})

    quote_type =
      CMS.create_field_definition!(
        %{flex_of_id: flexible.id, name: "quote", label: "Quote", field_type: :group},
        actor: admin
      )

    sub!(admin, quote_type, %{name: "text", label: "Text", field_type: :string})

    page = page!(admin, %{flexible.name => [%{"_type" => "place", "city" => "Leeds"}]})
    [item] = page.custom_fields[flexible.name]
    held = Map.put(item, "gone", %{"mon" => "9-5"})

    NewerReleaseRows.field_definition!(%{content_type: nil, group_of_id: type.id, name: "gone"})

    KilnCMS.Repo.query!("UPDATE pages SET custom_fields = $1 WHERE id = $2", [
      %{flexible.name => [held]},
      Ecto.UUID.dump!(page.id)
    ])

    page = CMS.get_page!(page.id, actor: admin)

    {:ok, page} = save(page, admin, %{flexible.name => [%{item | "city" => "York"}]})
    assert page.custom_fields[flexible.name] == [%{held | "city" => "York"}]

    # Emptied otherwise, the item stays for the value it still holds.
    {:ok, page} = save(page, admin, %{flexible.name => [%{item | "city" => ""}]})
    assert page.custom_fields[flexible.name] == [Map.delete(held, "city")]

    assert {:error, error} = save(page, admin, %{flexible.name => []})
    assert Exception.message(error) =~ ~s(stored values of "gone")

    assert {:error, _} = save(page, admin, %{flexible.name => [%{held | "gone" => "forged"}]})

    # Given another type, the item would keep nothing the old one held.
    retyped = %{"_id" => item["_id"], "_type" => "quote", "text" => "Hi"}
    assert {:error, error} = save(page, admin, %{flexible.name => [retyped]})
    assert Exception.message(error) =~ ~s(stored values of "gone")
  end

  test "a searchable group indexes its rows by each sub-field's own rule" do
    sub = fn name, type, position ->
      %{name: name, field_type: type, position: position, searchable: false}
    end

    group = %{
      name: "places",
      position: 0,
      field_type: :group,
      group_fields: [
        sub.("city", :string, 0),
        sub.("hours", :business_hours, 1),
        sub.("site", :link, 2)
      ]
    }

    row = %{
      "city" => "Leeds",
      "hours" => %{"mon_opens" => "09:00", "mon_closes" => "17:00", "note" => "Ring first"},
      "site" => %{"url" => "https://example.com", "label" => "Our site"}
    }

    assert SearchableFields.texts(%{"places" => [row]}, [Map.put(group, :searchable, true)]) ==
             ["Leeds", "Ring first", "Our site"]
  end
end
