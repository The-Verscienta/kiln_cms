defmodule KilnCMS.CMS.BusinessHoursSummaryTest do
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldDisplay
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.Summary

  @weekdays ~w(mon tue wed thu fri)

  defp hours(days, opens, closes),
    do:
      Map.new(days, &{"#{&1}_opens", opens})
      |> Map.merge(Map.new(days, &{"#{&1}_closes", closes}))

  test "days that follow each other with the same hours are read together" do
    week = hours(@weekdays, "09:00", "17:00")
    assert Summary.line(week) == "Mon–Fri 9–5, closed Sat–Sun"

    assert week |> Map.merge(hours(["sat"], "10:00", "14:00")) |> Summary.line() ==
             "Mon–Fri 9–5, Sat 10–2, closed Sun"

    assert week |> BusinessHours.clear_day("wed") |> Summary.line() ==
             "Mon–Tue 9–5, closed Wed, Thu–Fri 9–5, closed Sat–Sun"

    assert Summary.line(hours(BusinessHours.days(), "08:30", "18:00")) == "Every day 8:30–6"
  end

  test "am and pm are left out only where nothing else can be meant" do
    for {opens, closes, text} <- [
          {"09:00", "17:00", "9–5"},
          {"09:30", "17:15", "9:30–5:15"},
          {"07:00", "15:00", "7–3"},
          {"06:00", "14:00", "6 am–2 pm"},
          {"08:00", "20:00", "8 am–8 pm"},
          {"11:00", "23:30", "11 am–11:30 pm"},
          {"13:00", "17:00", "1–5 pm"},
          {"08:00", "11:00", "8–11 am"},
          {"20:00", "22:00", "8 pm–10 pm"},
          {"21:00", "05:00", "9 pm–5 am"},
          {"22:00", "21:00", "10 pm–9 pm"},
          {"09:00", "12:00", "9 am–12 pm"},
          {"09:00", "00:00", "9 am–12 am"},
          {"00:00", "09:00", "12–9 am"},
          {"00:30", "14:00", "12:30 am–2 pm"},
          {"00:00", "00:00", "open all day"}
        ] do
      assert Summary.line(hours(BusinessHours.days(), opens, closes)) == "Every day " <> text
    end
  end

  test "breaks, appointments and special dates" do
    value =
      BusinessHours.days()
      |> hours("09:00", "17:00")
      |> Map.merge(Map.new(BusinessHours.days(), &{"#{&1}_break_from", "12:00"}))
      |> Map.merge(Map.new(BusinessHours.days(), &{"#{&1}_break_to", "13:00"}))

    assert Summary.line(value) == "Every day 9–5 (closed 12–1 pm)"
    assert Summary.line(%{"by_appointment" => true}) == "By appointment only"

    assert value
           |> Map.merge(%{"by_appointment" => "true", "special" => [%{"date" => "2026-12-25"}]})
           |> Summary.line() ==
             "Every day 9–5 (closed 12–1 pm), by appointment only, 1 special date"
  end

  test "a value half typed, empty or malformed" do
    assert %{"mon_opens" => "09:00"} |> Summary.line() == "Check Mon, closed Tue–Sun"

    for empty <- [nil, "", [], %{}, %{"mon_opens" => "", "by_appointment" => "false"}],
        do: assert(Summary.line(empty) == nil)

    # A time the type reads, though not as it stores one.
    assert Summary.line(%{"mon_opens" => "9:00", "mon_closes" => " 17:00"}) ==
             "Mon 9–5, closed Tue–Sun"

    assert Summary.line(%{"by_appointment" => %{"x" => "1"}, "special" => [%{"date" => ""}]}) ==
             nil

    assert Summary.line(%{"mon_opens" => 9, "special" => "x"}) == "Check Mon, closed Tue–Sun"
  end

  test "other languages use the 24-hour clock" do
    value = hours(@weekdays, "09:00", "17:00")

    Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
      assert Summary.line(value) == "Lun.–ven. 09:00–17:00, fermé sam.–dim."
    end)

    Gettext.with_locale(KilnCMSWeb.Gettext, "es", fn ->
      assert Summary.line(value) =~ "09:00–17:00, cerrado "
    end)
  end

  test "the version history shows the line and the note" do
    value = @weekdays |> hours("09:00", "17:00") |> Map.put("note", "Ring first")

    assert FieldDisplay.display(
             %{field_type: :business_hours},
             value,
             FieldDisplay.empty_context()
           ) ==
             "Mon–Fri 9–5, closed Sat–Sun · Ring first"
  end

  test "a special date or range as text" do
    for {entry, text} <- [
          {%{"date" => "2026-12-25", "closed" => true, "note" => "Christmas Day"},
           "closed 2026-12-25 (Christmas Day)"},
          {%{"date" => "2026-12-24", "through" => "2027-01-02", "closed" => true},
           "closed 2026-12-24 – 2027-01-02"},
          {%{"date" => "2026-12-24", "through" => "", "closed" => true}, "closed 2026-12-24"},
          {%{"date" => "2026-12-31", "opens" => "10:00", "closes" => "14:00"}, "2026-12-31 10–2"},
          {%{"date" => "2026-12-31", "opens" => "10:00"}, "check 2026-12-31"},
          {%{"date" => %{}, "note" => 3}, "check "}
        ] do
      assert Summary.special_text(entry) == text
    end
  end

  test "a change shows the special dates that differ, and the time zone" do
    change = fn value, other ->
      FieldDisplay.display_change(
        %{field_type: :business_hours},
        value,
        other,
        FieldDisplay.empty_context()
      )
    end

    week = hours(@weekdays, "09:00", "17:00")
    xmas = &Map.merge(%{"date" => "2026-12-25"}, &1)

    others =
      for day <- 1..28,
          do: %{"date" => "2026-02-#{String.pad_leading("#{day}", 2, "0")}", "closed" => true}

    old = Map.put(week, "special", others ++ [xmas.(%{"closed" => true})])
    new = Map.put(week, "special", others ++ [xmas.(%{"opens" => "10:00", "closes" => "14:00"})])
    line = "Mon–Fri 9–5, closed Sat–Sun, 29 special dates"

    assert change.(old, new) == "#{line} · closed 2026-12-25"
    assert change.(new, old) == "#{line} · 2026-12-25 10–2"
    assert change.(Map.put(week, "time_zone", "Europe/Paris"), week) =~ " · Europe/Paris"
    assert change.(old, nil) =~ "closed 2026-02-01; closed 2026-02-02"
  end

  test "hours in a row show how many special dates there are, and the note" do
    day = &%{"date" => "2026-12-2#{&1}", "closed" => true, "note" => "Winter holiday"}
    hours = %{"note" => "Ring A", "special" => Enum.map(0..8, day)}
    hours_field = %{name: "hours", label: "Hours", field_type: :business_hours, position: 0}
    group = %{name: "places", field_type: :group, group_fields: [hours_field]}

    assert FieldDisplay.display(group, [%{"hours" => hours}], FieldDisplay.empty_context()) ==
             "Hours: 9 special dates · Ring A"
  end
end
