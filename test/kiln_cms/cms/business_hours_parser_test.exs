defmodule KilnCMS.CMS.BusinessHoursParserTest do
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.{Parser, Summary}

  @days BusinessHours.days()
  @weekdays ~w(mon tue wed thu fri)

  # What was read, as `%{"mon" => "09:00-17:00"}` with each break after it, and
  # "closed".
  defp read(text, locale \\ "en"),
    do: text |> Parser.parse(locale) |> Map.fetch!(:days) |> short()

  defp short(days), do: Map.new(days, fn {day, times} -> {day, short_day(times)} end)

  defp short_day(times) when times == %{}, do: "closed"

  defp short_day(times) do
    breaks =
      for prefix <- ~w(break break_2 break_3),
          from = times["#{prefix}_from"],
          do: " -#{from}-#{times["#{prefix}_to"]}"

    "#{times["opens"]}-#{times["closes"]}#{breaks}"
  end

  defp all(days, hours), do: Map.new(days, &{&1, hours})

  defp unread(text, locale \\ "en"),
    do: for(piece <- Parser.parse(text, locale).unread, do: {piece.text, piece.reason})

  test "the week an editor pastes" do
    text = "Mon-Fri 9-5, Sat 10am-2pm, closed Sunday"

    assert read(text) ==
             @weekdays
             |> all("09:00-17:00")
             |> Map.merge(%{"sat" => "10:00-14:00", "sun" => "closed"})

    assert unread(text) == []
  end

  test "day names, lists and ranges" do
    for {text, days} <- [
          {"Monday 9-5", ["mon"]},
          {"TUES. 9-5", ["tue"]},
          {"Mondays and Thursdays 9-5", ~w(mon thu)},
          {"Mon, Wed, Fri 9-5", ~w(mon wed fri)},
          {"Mon/Wed/Fri: 9-5", ~w(mon wed fri)},
          {"Monday to Wednesday & Sat 9-5", ~w(mon tue wed sat)},
          {"Mon–Tue, Thu–Fri 9-5", ~w(mon tue thu fri)},
          {"Sat-Mon 9-5", ~w(sat sun mon)},
          {"Weekdays 9-5", @weekdays},
          {"Weekends 9-5", ~w(sat sun)},
          {"Le week-end 9-5", ~w(sat sun)},
          {"Fin de semana 9-5", ~w(sat sun)},
          {"Every day 9-5", @days},
          {"Open daily from 9 to 5", @days},
          {"Monday - 9-5", ["mon"]},
          {"Lunes a miércoles 9-5", ~w(mon tue wed)},
          {"Du lundi au mercredi de 9h à 17h", ~w(mon tue wed)}
        ] do
      assert {text, read(text)} == {text, all(days, "09:00-17:00")}
      assert {text, unread(text)} == {text, []}
    end
  end

  test "12- and 24-hour times" do
    for {text, hours} <- [
          {"9am-5pm", "09:00-17:00"},
          {"9 a.m. – 5 p.m.", "09:00-17:00"},
          {"9:30 AM to 5:15 PM", "09:30-17:15"},
          {"9\u202FAM–5\u202FPM", "09:00-17:00"},
          {"9a-5p", "09:00-17:00"},
          {"9.30-5.30", "09:30-17:30"},
          {"9-5pm", "09:00-17:00"},
          {"9am-5", "09:00-17:00"},
          {"10-2", "10:00-14:00"},
          {"1-5pm", "13:00-17:00"},
          {"8-11 am", "08:00-11:00"},
          {"6am-2pm", "06:00-14:00"},
          {"5-10pm", "17:00-22:00"},
          {"11-1pm", "11:00-13:00"},
          {"9am-noon", "09:00-12:00"},
          {"noon-5", "12:00-17:00"},
          {"6pm-2", "18:00-02:00"},
          {"6pm-midnight", "18:00-00:00"},
          {"9-17", "09:00-17:00"},
          {"09:00-17:00", "09:00-17:00"},
          {"09:00-12:00", "09:00-12:00"},
          {"0900-1730", "09:00-17:30"},
          {"9h30-17h", "09:30-17:00"},
          {"9 h 30 – 17 h", "09:30-17:00"},
          {"18:00-02:00", "18:00-02:00"},
          {"9:00-24:00", "09:00-00:00"},
          {"24 hours", "00:00-00:00"},
          {"open 24 hours", "00:00-00:00"},
          {"all day", "00:00-00:00"},
          {"closed", "closed"}
        ] do
      assert {text, read("Mon " <> text)} == {text, %{"mon" => hours}}
      assert {text, unread("Mon " <> text)} == {text, []}
    end

    assert read("24/7") == all(@days, "00:00-00:00")
  end

  test "split hours and breaks" do
    for {text, hours} <- [
          {"9-12, 1-5", "09:00-17:00 -12:00-13:00"},
          {"9am-12pm and 1pm-5pm", "09:00-17:00 -12:00-13:00"},
          {"9-12, 1-5pm", "09:00-17:00 -12:00-13:00"},
          {"11-2, 5-10pm", "11:00-22:00 -14:00-17:00"},
          {"12-3pm, 5-10pm", "12:00-22:00 -15:00-17:00"},
          {"10am-2pm\n5pm-1am", "10:00-01:00 -14:00-17:00"},
          {"9-12, 13-17", "09:00-17:00 -12:00-13:00"},
          {"8-10, 11-1, 2-4, 5-6", "08:00-18:00 -10:00-11:00 -13:00-14:00 -16:00-17:00"},
          {"9-5 (closed 12-1)", "09:00-17:00 -12:00-13:00"},
          {"9-5, closed 12-1", "09:00-17:00 -12:00-13:00"},
          {"9-5, closed for lunch 12:30-1:15", "09:00-17:00 -12:30-13:15"},
          {"9-5 (closed 3-3:15, 12-1 pm)", "09:00-17:00 -12:00-13:00 -15:00-15:15"},
          {"6pm-2am (closed 10-10:30)", "18:00-02:00 -22:00-22:30"}
        ] do
      assert {text, read("Mon " <> text)} == {text, %{"mon" => hours}}
      assert {text, unread("Mon " <> text)} == {text, []}
    end
  end

  test "a day per line, as copied from a listing" do
    text = """
    Monday\t9 AM–5 PM
    Tuesday
    9 AM–12 PM
    1–5 PM
    Wednesday
    Closed
    Thursday: 9 AM–5 PM;
    Saturday Closed\r
    Sunday Open 24 hours
    """

    assert read(text) == %{
             "mon" => "09:00-17:00",
             "tue" => "09:00-17:00 -12:00-13:00",
             "wed" => "closed",
             "thu" => "09:00-17:00",
             "sat" => "closed",
             "sun" => "00:00-00:00"
           }

    assert unread(text) == []
  end

  test "closed before and after its days" do
    weekdays = all(@weekdays, "09:00-17:00")
    weekend = all(~w(sat sun), "closed")

    for text <- [
          "Mon-Fri 9-5, closed Sat-Sun",
          "Mon-Fri 9-5, Sat, Sun closed",
          "Mon-Fri 9-5, closed Sat, Sun",
          "Mon-Fri 9-5 Sat closed Sun closed",
          "Closed Sat and Sun, Mon-Fri 9-5"
        ] do
      assert {text, read(text), unread(text)} == {text, Map.merge(weekdays, weekend), []}
    end

    assert read("closed Sat, Sun 10-2") == %{"sat" => "closed", "sun" => "10:00-14:00"}
  end

  test "a time that could be morning or evening is not read" do
    for text <-
          ~w(9-12 1-5 6-2 5-11 9-9 9am-11 6am-11 7am-12 11am-2 8-10pm 7-11pm 01:00-05:00 10-2am 9-12am 09:00-05:00 7-9,10-11) do
      assert {text, read("Mon #{text}, Tue 9-5")} == {text, %{"tue" => "09:00-17:00"}}
      assert [{"Mon " <> _, :unclear}] = unread("Mon #{text}, Tue 9-5")
    end

    # A break is read only where one half of the day fits.
    assert unread("Mon 7am-11pm (closed 8-9)") == [{"Mon 7am-11pm (closed 8-9)", :unclear}]
  end

  test "hours that do not add up are not read" do
    for text <- [
          "9am-9am",
          "9am-5pm, 10am-2pm",
          "9am-12pm, 12pm-5pm",
          "5pm-9pm, 11am-2pm",
          "17-21, 9-12",
          "9-13, 2-6",
          "9-5 (closed 6pm-7pm)"
        ] do
      assert {text, read("Mon " <> text)} == {text, %{}}
      assert {text, [{"Mon " <> text, :invalid}]} == {text, unread("Mon " <> text)}
    end
  end

  test "a day named in a piece that is not read is left out everywhere" do
    assert read("Mon-Fri 9-5, except Wed") == all(~w(mon tue thu fri), "09:00-17:00")
    assert unread("Mon-Fri 9-5, except Wed") == [{"except Wed", :unknown}]

    for {text, pieces} <- [
          {"Mon-Fri 9-5 in summer", [{"Mon-Fri 9-5 in summer", :unknown}]},
          {"Mon-Fri 9-5, 10-4 in winter", [{"Mon-Fri 9-5, 10-4 in winter", :unknown}]},
          {"Mon-Fri 9-5, closed 1pm", [{"Mon-Fri 9-5, closed 1pm", :unknown}]},
          {"Mon 9-5, Mon closed", [{"Mon closed", :twice}]},
          {"Mon by appointment", [{"Mon by appointment", :unknown}]},
          {"Mon closed 10-2", [{"Mon closed 10-2", :unknown}]},
          {"Mon closed, 10-2", [{"Mon closed, 10-2", :unknown}]},
          {"Dec 25 Mon closed", [{"Dec 25 Mon closed", :unknown}]},
          {"Mon 12/25 9-5", [{"Mon 12/25 9-5", :unknown}]},
          {"Mon-Tue-Wed 9-5", [{"Mon-Tue-Wed 9-5", :unknown}]},
          {"Mon 9", [{"Mon 9", :unknown}]},
          {"Mon 25-26", [{"Mon 25-26", :unknown}]},
          {"Mon", [{"Mon", :no_hours}]},
          {"Ring the bell", [{"Ring the bell", :unknown}]}
        ] do
      assert {text, read(text), unread(text)} == {text, %{}, pieces}
    end

    # The same hours twice are no contradiction.
    assert read("Mon 9-5, Monday 9am-5pm") == %{"mon" => "09:00-17:00"}
  end

  test "days on different lines, or that may belong to either side, are not joined" do
    assert read("Sat\nSun 10-2") == %{"sun" => "10:00-14:00"}
    assert unread("Sat\nSun 10-2") == [{"Sat", :no_hours}]

    assert read("Closed Sat, Sun, Mon-Fri 9-5") ==
             Map.put(all(@weekdays, "09:00-17:00"), "sat", "closed")

    assert unread("Closed Sat, Sun, Mon-Fri 9-5") == [{"Sun", :no_hours}]
  end

  test "the editor's own examples are read, in every language" do
    week =
      @weekdays |> all("09:00-17:00") |> Map.merge(%{"sat" => "10:00-14:00", "sun" => "closed"})

    for {locale, text} <- [
          {"en", "Mon-Fri 9-5, Sat 10am-2pm, closed Sunday"},
          {"es", "lunes a viernes 9:00-17:00, sábado 10:00-14:00, cerrado domingo"},
          {"fr", "lundi au vendredi 9h-17h, samedi 10h-14h, fermé dimanche"}
        ] do
      assert {text, read(text, locale), unread(text, locale)} == {text, week, []}
    end
  end

  test "hours before their days make the whole text unreadable" do
    for text <- [
          "9-5 Mon-Fri, 10-2 Sat",
          "9am-5pm, Monday to Friday, 10am-2pm, Saturday",
          "10am-2pm\nMon\n9am-5pm\nTue",
          "Store Hours\n9am-5pm\nMon-Fri\n10am-2pm\nSat",
          "Closed\nMonday\n9-5\nTue-Fri",
          "9am-5pm roughly\nMon-Fri\n10am-2pm\nSat",
          "Open 24 hours"
        ] do
      assert {text, read(text), unread(text)} == {text, %{}, [{text, :order}]}
    end
  end

  test "a word that could be about several days holds them all back" do
    for {text, days} <- [
          {"Mon 1pm-5pm closed", ["mon"]},
          {"Mon 1-5pm closed Tue 9-5", ~w(mon)},
          {"Mercredi 12h-14h : fermé", ["wed"]},
          {"Mon-Fri 9-5, Sat 10-2, closed 12-1pm", @weekdays ++ ["sat"]},
          {"Mon-Fri 9-5\nSat 10-2\nClosed 12-1", @weekdays ++ ["sat"]},
          {"Tue-Sun 11am-10pm\nLunch 12pm-3pm", ~w(tue wed thu fri sat sun)},
          {"Mon, Tue\n9am-12pm, 1pm-5pm", ~w(mon tue)},
          {"Mon | Tue\n9am-12pm | 1pm-4pm", ~w(mon tue)},
          {"Mon closed 12-1 Wed", ~w(mon wed)},
          {"Mon-Fri 9-5 (closed 12-1 for lunch)", @weekdays},
          {"Mon 9-5 (closed 12-1\nFri closed", ["mon"]}
        ] do
      read = read(text)
      assert {text, Map.take(read, days)} == {text, %{}}

      assert {text, days -- Enum.flat_map(Parser.parse(text, "en").unread, & &1.days)} ==
               {text, []}
    end
  end

  test "days after \"closed\" are closed only in its own list" do
    assert read("Closed Mondays\nTuesday\nWednesday 9-5") ==
             %{"mon" => "closed", "wed" => "09:00-17:00"}

    assert read("closed Sunday, Saturday\nby arrangement") == %{"sun" => "closed"}
    assert read("Closed Mon Tue Wed 9-5") == %{"mon" => "closed", "wed" => "09:00-17:00"}
  end

  # `{headings, days}` for each group of hours that is held.
  defp held(text, locale \\ "en"),
    do: for(held <- Parser.parse(text, locale).held, do: {held.headings, short(held.days)})

  test "days under a heading it does not know are held, with the heading" do
    week = all(@weekdays, "10:00-14:00")

    for {locale, text, heading} <- [
          {"en", "Christmas week: Mon-Fri 10-2", "Christmas week"},
          {"en", "Christmas week:\nMon-Fri 10-2", "Christmas week"},
          {"en", "Christmas week\n\nMon-Fri 10-2", "Christmas week"},
          {"en", "Christmas week – Mon-Fri 10-2", "Christmas week"},
          {"en", "Christmas week, Mon-Fri 10-2", "Christmas week"},
          {"en", "Summer hours: Mon-Fri 10-2", "Summer hours"},
          {"en", "Summer hours\nMon-Fri 10-2", "Summer hours"},
          {"en", "Hours in summer\nMon-Fri 10-2", "Hours in summer"},
          {"en", "Closed for renovations\nMon-Fri 10-2", "Closed for renovations"},
          {"en", "Not in August:\nMon-Fri 10-2", "Not in August"},
          {"en", "Dec 20-23: Mon-Fri 10-2", "Dec 20-23"},
          {"en", "24 Dec - 2 Jan\nMon-Fri 10-2", "24 Dec - 2 Jan"},
          {"en", "Zorbleday\nMon-Fri 10-2", "Zorbleday"},
          {"en", "Acme, 12 High Street\nMon-Fri 10-2", "Acme, 12 High Street"},
          {"en", "👩‍🍳 Café\nMon-Fri 10-2", "👩‍🍳 Café"},
          {"es", "Horario de verano: lunes a viernes 10:00-14:00", "Horario de verano"},
          {"es", "Semana de Navidad\nlunes a viernes 10:00-14:00", "Semana de Navidad"},
          {"fr", "Semaine de Noël : lundi au vendredi 10h-14h", "Semaine de Noël"},
          {"fr", "Semaine de Noël :\nlundi au vendredi 10h-14h", "Semaine de Noël"},
          {"fr", "Horaires d’été\nlundi au vendredi 10h-14h", "Horaires d’été"}
        ] do
      assert {text, read(text, locale)} == {text, %{}}
      assert {text, held(text, locale)} == {text, [{[heading], week}]}
      assert {text, unread(text, locale)} == {text, []}
    end
  end

  test "a neutral heading limits nothing" do
    for {locale, text} <- [
          {"en", "Opening hours: Mon 9am-5pm"},
          {"en", "Opening hours:\nMon 9am-5pm"},
          {"en", "Our regular opening hours\nMon 9am-5pm"},
          {"en", "Store Hours\nMon 9am-5pm"},
          {"en", "Hours of operation: Mon 9am-5pm"},
          {"en", "Normal week: Mon 9am-5pm"},
          {"es", "Horario: lunes 9:00-17:00"},
          {"es", "Horario de atención al público:\nlunes 9:00-17:00"},
          {"fr", "Horaires : lundi 9h-17h"},
          {"fr", "Nos horaires d’ouverture\nlundi 9h-17h"},
          {"fr", "Heures d'ouverture : lundi 9h-17h"}
        ] do
      assert {text, read(text, locale)} == {text, %{"mon" => "09:00-17:00"}}
      assert {text, held(text, locale), unread(text, locale)} == {text, [], []}
    end
  end

  test "a heading holds what follows it, up to a neutral one" do
    regular = all(@weekdays, "09:00-17:00")
    christmas = all(@weekdays, "10:00-14:00")

    for text <- [
          "Mon-Fri 9-5\nChristmas week: Mon-Fri 10-2",
          "Mon-Fri 9-5, Christmas week: Mon-Fri 10-2",
          "Mon-Fri 9-5, except Christmas week: Mon-Fri 10-2",
          "Christmas week:\nMon-Fri 10-2\nOpening hours:\nMon-Fri 9-5"
        ] do
      assert {text, read(text)} == {text, regular}
      assert [{[heading], ^christmas}] = held(text)
      assert heading =~ "Christmas week"
      assert {text, unread(text)} == {text, []}
    end

    assert held("Summer\nMon 9-5\nWinter\nMon 10-4\nTue closed") == [
             {["Summer"], %{"mon" => "09:00-17:00"}},
             {["Winter"], %{"mon" => "10:00-16:00", "tue" => "closed"}}
           ]

    # Right under the other, the two are one heading.
    for heading <- ["Opening hours", "Opening hours:"] do
      assert read("Christmas week\n#{heading}\nMon 10-2") == %{}

      assert held("Christmas week\n#{heading}\nMon 10-2") ==
               [{["Christmas week"], %{"mon" => "10:00-14:00"}}]
    end

    assert held("Acme\nChristmas week\nMon 10-2") ==
             [{["Acme", "Christmas week"], %{"mon" => "10:00-14:00"}}]

    # A day still waiting for its hours takes them with it.
    assert read("Christmas week:\nMon\nOpening hours:\n9-5") == %{}
  end

  test "a label on each day's hours is no heading" do
    for {locale, heading, rest} <- [
          {"en", "Christmas week", "Monday:\nHours: 10am-2pm\nTuesday:\nHours: 10am-2pm"},
          {"en", "Christmas week", "Mon, hours 10am-2pm, Tue 10am-2pm"},
          {"en", "Christmas week", "Mon 10-2\nTue\nHours: 10-2"},
          {"es", "Semana de Navidad",
           "Lunes\nHorario: 10:00-14:00\nMartes\nHorario: 10:00-14:00"},
          {"fr", "Semaine de Noël", "Lundi\nHoraires : 10h-14h\nMardi\nHoraires : 10h-14h"}
        ] do
      days = all(~w(mon tue), "10:00-14:00")
      assert {rest, read(rest, locale)} == {rest, days}
      text = heading <> "\n" <> rest
      assert {text, read(text, locale), held(text, locale)} == {text, %{}, [{[heading], days}]}
    end
  end

  test "a heading made of days and dates holds what is under it" do
    for {locale, text} <- [
          {"en", "Until Friday\nMon-Thu 9-5"},
          {"en", "Until Friday, Mon-Thu 9-5"},
          {"en", "Closed until Mon\nTue-Fri 9-5"},
          {"en", "Mon 3 to Fri 7\nMon-Fri 10-2"},
          {"en", "Monday 24\nTue-Fri 10-2"},
          {"en", "Mon 24/12\nTue-Fri 10-2"},
          {"en", "Fri 1/5\nMon-Thu 10-2"},
          {"es", "Hasta el viernes\nlunes a jueves 9:00-17:00"},
          {"fr", "Mar : lun-ven 9h-17h"},
          {"es", "Mar: lunes a viernes 9:00-17:00"}
        ] do
      assert {text, read(text, locale)} == {text, %{}}
      assert [_held] = held(text, locale)
    end

    assert read("Wed by chance\nThu 9-5") == %{"thu" => "09:00-17:00"}
    assert read("Mon-Fri 9-5\nexcept Wed\nSat 9-5") == all(~w(mon tue thu fri sat), "09:00-17:00")
  end

  test "decoration and a table's own heading hold nothing" do
    for text <- [
          "Day | Hours\nMon | 9am-5pm\nTue | 9am-5pm",
          "Day\tHours\nMon\t9am-5pm\nTue\t9am-5pm",
          "Opening hours\n=====\nMon-Tue 9am-5pm",
          "**Opening hours**\nMon-Tue 9am-5pm",
          "🕒 Opening hours!\nMon-Tue 9am-5pm",
          "Hours - Mon-Tue 9-5",
          "Mon 9-5\n---\nTue 9-5"
        ] do
      assert {text, read(text), held(text), unread(text)} ==
               {text, all(~w(mon tue), "09:00-17:00"), [], []}
    end
  end

  test "a heading that names a day" do
    for text <- [
          "Week of Mon 24 Dec:\nMon-Fri 10-2",
          "Monday 24 December\nMon-Fri 10-2",
          "From Monday 24 December:\nMon-Fri 10-2"
        ] do
      assert {text, read(text)} == {text, %{}}
      assert [{[_heading], days}] = held(text)
      assert {text, days} == {text, all(~w(tue wed thu fri), "10:00-14:00")}
      assert [%{reason: :unknown, days: ["mon"]}] = Parser.parse(text, "en").unread
    end
  end

  test "words that may limit their line hold its days" do
    week = all(@weekdays, "09:00-17:00")

    assert held("Mon 9-5\nSat 10-2, every other week") ==
             [{["every other week"], %{"sat" => "10:00-14:00"}}]

    assert read("Mon 9-5\nSat 10-2, every other week") == %{"mon" => "09:00-17:00"}

    assert held("Mon-Fri 9-5, Sat 10-2, term time only") ==
             [{["term time only"], Map.put(week, "sat", "10:00-14:00")}]

    for text <- ["Sat 10-2. Every other week.", "Sat 10-2; every other week"] do
      assert {text, read(text)} == {text, %{}}
      assert [{[_words], %{"sat" => "10:00-14:00"}}] = held(text)
      assert {text, unread(text)} == {text, []}
    end

    # It may be about either side of the dash.
    text = "Mon-Fri 9-5, term time only - Sat 10-2"
    assert read(text) == %{}
    assert held(text) |> Enum.map(&elem(&1, 1)) |> Enum.reduce(&Map.merge/2) |> map_size() == 6

    # A break that came after the words is shown with them.
    assert held("Mon 9am-5pm, every other week, closed 12-1pm") ==
             [{["every other week", "closed 12-1pm"], %{"mon" => "09:00-17:00"}}]

    assert held("Mon 9-12\n1-5, summer only") ==
             [{["summer only"], %{"mon" => "09:00-17:00 -12:00-13:00"}}]

    assert held("Christmas week:\nMon 10-2, maybe\nTue 10-2") == [
             {["Christmas week", "maybe"], %{"mon" => "10:00-14:00"}},
             {["Christmas week"], %{"tue" => "10:00-14:00"}}
           ]
  end

  test "a day under \"Exceptions\" is not the week's" do
    for text <- ["Mon-Fri 9-5, except: Wed 10-2", "Mon-Fri 9-5\nExceptions:\nWed 10-2"] do
      assert {text, read(text)} == {text, all(~w(mon tue thu fri), "09:00-17:00")}
      assert [{[_exceptions], %{"wed" => "10:00-14:00"}}] = held(text)
    end
  end

  test "what cannot be read under a heading is reported, and leaves the week alone" do
    parsed = Parser.parse("Mon 9-5\nChristmas week: Mon 9-12, Tue 1-5", "en")
    assert short(parsed.days) == %{"mon" => "09:00-17:00"}
    assert parsed.held == []

    assert parsed.unread == [
             %{text: "Christmas week", reason: :unknown, days: []},
             %{text: "Mon 9-12", reason: :unclear, days: []},
             %{text: "Tue 1-5", reason: :unclear, days: ["tue"]}
           ]
  end

  test "a heading with nothing under it is only reported" do
    assert read("Mon 9-5\nRing the bell") == %{"mon" => "09:00-17:00"}
    assert unread("Mon 9-5\nRing the bell") == [{"Ring the bell", :unknown}]
  end

  test "\"by appointment\" under a heading is held" do
    read = Parser.parse("Mon 9-5\nChristmas week: by appointment only", "en")
    refute read.by_appointment
    assert [%{headings: ["Christmas week"], by_appointment: true, days: days}] = read.held
    assert days == %{}
  end

  test "the appointment mark is for the whole field or not set" do
    assert Parser.parse("Mon-Fri 9-5, by appointment only", "en").by_appointment

    for text <- [
          "Mon-Fri 9-5, by appointment only on Sat",
          "Mon-Fri 9-5, Sat 9-1 by appointment only",
          "Mon-Fri 9-5\nBy appointment only\nSat"
        ] do
      read = Parser.parse(text, "en")
      refute read.by_appointment
      assert "sat" in Enum.flat_map(read.unread, & &1.days)
      refute is_map_key(read.days, "sat")
    end
  end

  test "\"Mar\" is March in an English text" do
    assert read("Closed for renovations\nMar 9-15\nMon 9-5") |> Map.get("tue") == nil
    assert read("Mar 9-17", "es") == %{"tue" => "09:00-17:00"}
    assert read("Lun 9-17, mar 9-17") == all(~w(mon tue), "09:00-17:00")
  end

  test "no text raises, and no day is both read and reported" do
    :rand.seed(:exsss, {1, 2, 3})

    words =
      [
        "\n",
        ",",
        ", ",
        " ",
        " ",
        " ",
        "-",
        " - ",
        "|",
        "\t",
        ";",
        ".",
        "(",
        ")",
        "/",
        "&",
        "24/7"
      ] ++
        [
          "9",
          "12",
          "5pm",
          "9am",
          "17:00",
          "09:00",
          "0900",
          "9h30",
          "noon",
          "24:00",
          "٩",
          "９",
          "99"
        ] ++
        ~w(Mon Tue. Fri Sunday mar Weekdays daily closed fermé lunch break and to all\u00A0day) ++
        [
          "closed for lunch",
          "by appointment only",
          "Summer:",
          "Opening hours",
          "Exceptions:",
          "Hours:",
          "Until Fri",
          "---",
          "🕒",
          "2 special dates",
          "except",
          "9-5",
          "1-5",
          "10am-2pm"
        ]

    for _round <- 1..5_000 do
      text =
        Enum.map_join(1..:rand.uniform(12), fn _ ->
          Enum.random(words) <> Enum.random(["", " "])
        end)

      for locale <- ["en", "fr"] do
        read = Parser.parse(text, locale)
        doubtful = Enum.flat_map(read.unread, & &1.days)
        assert {text, Enum.filter(doubtful, &is_map_key(read.days, &1))} == {text, []}

        # Whatever follows a heading it does not know, short of a neutral one.
        for heading <- ["Zorble week\n", "Zorble week: "], not (text =~ ~r/hours/i) do
          assert {heading <> text, %{}} ==
                   {heading <> text, Parser.parse(heading <> text, locale).days}
        end

        for group <- read.held do
          assert {text, group.headings != []} == {text, true}
          assert {text, group.days != %{} or group.by_appointment} == {text, true}
        end

        for {_day, times} <- Enum.flat_map([read | read.held], & &1.days), times != %{} do
          value = Map.new(times, fn {part, time} -> {"mon_" <> part, time} end)
          assert {text, {:ok, value}} == {text, BusinessHours.cast(value, %{})}
        end
      end
    end
  end

  test "pieces are quoted as they were pasted" do
    assert unread("Lúnes 9-5, ¿Miércoles? 9-5") == [{"¿Miércoles? 9-5", :unknown}]
    assert unread("Mon 9-5\n👩‍🍳 Café") == [{"👩‍🍳 Café", :unknown}]
  end

  test "blank, over-long and malformed text" do
    assert Parser.parse(" \n ") == %{days: %{}, by_appointment: false, held: [], unread: []}
    assert unread(String.duplicate("Mon 9-5\n", 400)) == [{"", :too_long}]
    assert unread(<<255>>) == [{"", :too_long}]
    assert unread(String.duplicate("(", 2000)) != []
  end

  describe "what the summary prints" do
    defp value(times),
      do: for({part, time} <- times, day <- @days, into: %{}, do: {"#{day}_#{part}", time})

    defp summary(value, locale),
      do: Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn -> Summary.line(value) end)

    test "is read back in every language, whatever the times" do
      for locale <- ~w(en es fr), opens <- 0..23, closes <- 0..23, minute <- ["00", "30"] do
        pad = &String.pad_leading(to_string(&1), 2, "0")
        {opens, closes} = {"#{pad.(opens)}:#{minute}", "#{pad.(closes)}:00"}

        if opens != closes or opens == "00:00" do
          value = value(%{"opens" => opens, "closes" => closes})
          line = summary(value, locale)
          assert {line, read(line, locale)} == {line, all(@days, "#{opens}-#{closes}")}
          assert {line, unread(line, locale)} == {line, []}
        end
      end
    end

    test "is read back with closed days, breaks and an appointment mark" do
      value =
        %{
          "mon_opens" => "09:00",
          "mon_closes" => "17:00",
          "tue_opens" => "09:00",
          "tue_closes" => "17:00",
          "tue_break_from" => "12:00",
          "tue_break_to" => "13:00",
          "tue_break_2_from" => "15:00",
          "tue_break_2_to" => "15:15",
          "thu_opens" => "00:00",
          "thu_closes" => "00:00",
          "thu_break_from" => "10:30",
          "thu_break_to" => "11:00",
          "fri_opens" => "18:00",
          "fri_closes" => "02:00",
          "fri_break_from" => "23:30",
          "fri_break_to" => "00:30",
          "by_appointment" => true
        }

      for locale <- ~w(en es fr) do
        line = summary(value, locale)
        read = Parser.parse(line, locale)
        assert {line, read.unread, read.by_appointment} == {line, [], true}
        assert Map.keys(read.days) == Enum.sort(@days)
        assert {filled, kept} = Parser.fill(%{}, read)
        assert kept == %{}
        assert BusinessHours.cast(filled, %{}) == {:ok, value}
      end
    end

    test "says special dates are not in it, and leaves out a day to check" do
      for locale <- ~w(en es fr), special <- [1, 2] do
        dates = for day <- 1..special, do: %{"date" => "2026-12-2#{day}", "closed" => true}

        value = %{
          "mon_opens" => "09:00",
          "mon_closes" => "17:00",
          "tue_opens" => "09:00",
          "special" => dates
        }

        read = value |> summary(locale) |> Parser.parse(locale)

        assert short(read.days) ==
                 Map.put(all(~w(wed thu fri sat sun), "closed"), "mon", "09:00-17:00")

        assert [%{reason: :unknown, days: ["tue"]}, %{reason: :special, days: []}] = read.unread
      end
    end
  end

  describe "fill/3" do
    test "fills blank days, and keeps the ones that have other times" do
      value = %{
        "mon_opens" => "8:00",
        "mon_closes" => "12:00",
        "tue_opens" => "9:00",
        "tue_closes" => "17:00",
        "wed_opens" => "09:00",
        "sun_opens" => "10:00",
        "sun_closes" => "14:00",
        "note" => "Ring"
      }

      read = Parser.parse("Mon-Fri 9-5 (closed 12-1 pm), Tue 9-5, closed Sunday")
      # Tuesday is said twice, differently.
      assert {filled, kept} = Parser.fill(value, read)

      assert kept == %{
               "mon" => %{"opens" => "8:00", "closes" => "12:00"},
               "wed" => %{"opens" => "09:00"},
               "sun" => %{"opens" => "10:00", "closes" => "14:00"}
             }

      assert Map.take(filled, Map.keys(value)) == value
      assert %{"thu_opens" => "09:00", "thu_break_from" => "12:00"} = filled

      # Only what was shown is replaced.
      assert {replaced, still} =
               Parser.fill(value, read, %{kept | "mon" => %{"opens" => "07:00"}})

      assert Map.keys(still) == ["mon"]
      assert replaced["mon_opens"] == "8:00"
      assert replaced["wed_closes"] == "17:00"
      assert BusinessHours.day_state(replaced, "sun") == :closed
      assert replaced["note"] == "Ring"
    end

    test "a day that already has the same times is neither kept nor changed" do
      value = %{"mon_opens" => "9:00", "mon_closes" => "17:00"}
      assert Parser.fill(value, Parser.parse("Mon 9-5")) == {value, %{}}
      assert Parser.fill(nil, Parser.parse("closed Mon")) == {%{}, %{}}
    end

    test "sets the appointment mark and never takes it off" do
      assert {%{"by_appointment" => "true"}, %{}} =
               Parser.fill(%{}, Parser.parse("By appointment only"))

      value = %{"by_appointment" => true}
      assert {%{"by_appointment" => true}, %{}} = Parser.fill(value, Parser.parse("Mon 9-5"))
    end
  end
end
