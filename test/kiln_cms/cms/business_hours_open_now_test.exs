defmodule KilnCMS.CMS.BusinessHoursOpenNowTest do
  @moduledoc "Whether a place is open at a moment, and how the editor says it."
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldTypes.BusinessHours.{OpenNow, Summary}

  @zone "Europe/London"
  # A Monday in winter, when London is on UTC.
  @monday ~D[2026-11-30]

  defp value(parts), do: Map.put_new(parts, "time_zone", @zone)

  defp week(opens, closes) do
    for day <- ~w(mon tue wed thu fri sat sun), into: %{} do
      {day, %{"#{day}_opens" => opens, "#{day}_closes" => closes}}
    end
    |> Map.values()
    |> Enum.reduce(%{}, &Map.merge/2)
  end

  defp at(parts, date \\ @monday, time), do: parts |> value() |> ask(date, time)

  defp ask(value, date, time) do
    {:ok, now, 0} = DateTime.from_iso8601("#{date}T#{time}:00Z")

    case OpenNow.at(value, now) do
      %{status: :unknown, reason: reason} -> {:unknown, reason}
      %{status: status, changes_at: nil} -> {status, nil}
      %{status: status, changes_at: at} -> {status, DateTime.to_iso8601(at)}
    end
  end

  defp answer(parts, date \\ @monday, time) do
    {:ok, now, 0} = DateTime.from_iso8601("#{date}T#{time}Z")
    parts |> value() |> OpenNow.at(now)
  end

  defp iso(nil), do: nil
  defp iso(at), do: DateTime.to_iso8601(at)

  describe "a day's hours" do
    @day %{
      "mon_opens" => "09:00",
      "mon_closes" => "17:00",
      "mon_break_from" => "12:00",
      "mon_break_to" => "13:00"
    }

    test "are open from the opening minute and closed from the closing one" do
      assert at(@day, "08:59") == {:closed, "2026-11-30T09:00:00+00:00"}
      assert at(@day, "09:00") == {:open, "2026-11-30T12:00:00+00:00"}
      assert at(@day, "11:59") == {:open, "2026-11-30T12:00:00+00:00"}
      assert at(@day, "12:00") == {:closed, "2026-11-30T13:00:00+00:00"}
      assert at(@day, "13:00") == {:open, "2026-11-30T17:00:00+00:00"}
      assert at(@day, "17:00") == {:closed, "2026-12-07T09:00:00+00:00"}
    end

    test "are in the place's own time zone" do
      tokyo = Map.put(@day, "time_zone", "Asia/Tokyo")
      # 09:00 on Monday there is midnight UTC.
      assert at(tokyo, "00:00") == {:open, "2026-11-30T12:00:00+09:00"}
      assert at(tokyo, ~D[2026-11-29], "23:59") == {:closed, "2026-11-30T09:00:00+09:00"}
    end
  end

  describe "hours past midnight" do
    test "belong to the day they open on" do
      bar = %{"mon_opens" => "18:00", "mon_closes" => "02:00"}
      assert at(bar, "23:00") == {:open, "2026-12-01T02:00:00+00:00"}
      assert at(bar, ~D[2026-12-01], "01:59") == {:open, "2026-12-01T02:00:00+00:00"}
      assert at(bar, ~D[2026-12-01], "02:00") == {:closed, "2026-12-07T18:00:00+00:00"}
      # Monday's own small hours are Sunday's, which is closed.
      assert at(bar, "01:00") == {:closed, "2026-11-30T18:00:00+00:00"}
    end

    test "may resume after a break in the small hours" do
      bar = %{
        "mon_opens" => "18:00",
        "mon_closes" => "03:00",
        "mon_break_from" => "00:30",
        "mon_break_to" => "01:00"
      }

      assert at(bar, ~D[2026-12-01], "00:45") == {:closed, "2026-12-01T01:00:00+00:00"}
      assert at(bar, ~D[2026-12-01], "01:00") == {:open, "2026-12-01T03:00:00+00:00"}
    end

    test "run on into the next day's" do
      two = %{
        "mon_opens" => "00:00",
        "mon_closes" => "00:00",
        "tue_opens" => "00:00",
        "tue_closes" => "11:00"
      }

      assert at(two, "12:00") == {:open, "2026-12-01T11:00:00+00:00"}
    end

    test "may resume after the next day has opened" do
      late = %{
        "fri_opens" => "18:00",
        "fri_closes" => "04:00",
        "fri_break_from" => "23:30",
        "fri_break_to" => "02:00",
        "sat_opens" => "01:00",
        "sat_closes" => "10:00"
      }

      assert at(late, ~D[2026-12-05], "00:15") == {:closed, "2026-12-05T01:00:00+00:00"}
      assert at(late, ~D[2026-12-04], "23:45") == {:closed, "2026-12-05T01:00:00+00:00"}

      joined = %{
        "fri_opens" => "18:00",
        "fri_closes" => "03:00",
        "fri_break_from" => "00:00",
        "fri_break_to" => "02:00",
        "sat_opens" => "00:00",
        "sat_closes" => "02:00"
      }

      assert at(joined, ~D[2026-12-04], "20:00") == {:open, "2026-12-05T03:00:00+00:00"}
    end

    test "that never stop have no closing time" do
      assert at(week("00:00", "00:00"), "12:00") == {:open, nil}
    end
  end

  describe "special dates" do
    test "replace the weekday's hours" do
      hours =
        Map.put(week("09:00", "17:00"), "special", [
          %{"date" => "2026-12-25", "closed" => true},
          %{"date" => "2026-12-26", "opens" => "11:00", "closes" => "15:00"}
        ])

      assert at(hours, ~D[2026-12-25], "12:00") == {:closed, "2026-12-26T11:00:00+00:00"}
      assert at(hours, ~D[2026-12-26], "12:00") == {:open, "2026-12-26T15:00:00+00:00"}
    end

    test "leave the small hours of the day before" do
      hours =
        Map.put(week("18:00", "02:00"), "special", [%{"date" => "2026-12-25", "closed" => true}])

      assert at(hours, ~D[2026-12-25], "01:00") == {:open, "2026-12-25T02:00:00+00:00"}
      assert at(hours, ~D[2026-12-25], "20:00") == {:closed, "2026-12-26T18:00:00+00:00"}
    end

    test "may be a range, in which a single date wins" do
      hours =
        Map.put(week("09:00", "17:00"), "special", [
          %{"date" => "2026-12-01", "through" => "2026-12-31", "closed" => true},
          %{"date" => "2026-12-10", "opens" => "10:00", "closes" => "12:00"}
        ])

      assert at(hours, ~D[2026-12-01], "10:00") == {:closed, "2026-12-10T10:00:00+00:00"}
      assert at(hours, ~D[2026-12-10], "10:00") == {:open, "2026-12-10T12:00:00+00:00"}
      assert at(hours, ~D[2026-12-31], "10:00") == {:closed, "2027-01-01T09:00:00+00:00"}
    end

    test "find the day after the longest range" do
      hours =
        Map.put(week("09:00", "17:00"), "special", [
          %{"date" => "2026-12-01", "through" => "2027-12-02", "closed" => true}
        ])

      assert at(hours, ~D[2026-12-01], "10:00") == {:closed, "2027-12-03T09:00:00+00:00"}
    end

    test "that are over leave nothing to open" do
      hours = %{"special" => [%{"date" => "2026-01-01", "opens" => "09:00", "closes" => "17:00"}]}
      assert at(hours, "12:00") == {:closed, nil}
    end
  end

  describe "a clock change" do
    test "moves a time that does not exist past the gap" do
      # London, 29 March 2026: 01:00 becomes 02:00.
      hours = %{"sun_opens" => "01:30", "sun_closes" => "05:00"}
      assert at(hours, ~D[2026-03-29], "00:59") == {:closed, "2026-03-29T02:00:00+01:00"}
      assert at(hours, ~D[2026-03-29], "01:00") == {:open, "2026-03-29T05:00:00+01:00"}
    end

    test "takes the first of a time that happens twice" do
      # London, 25 October 2026: 02:00 becomes 01:00.
      hours = %{"sat_opens" => "20:00", "sat_closes" => "01:30"}
      assert at(hours, ~D[2026-10-25], "00:29") == {:open, "2026-10-25T01:30:00+01:00"}
      assert {:closed, _} = at(hours, ~D[2026-10-25], "01:00")
    end

    test "does not open a gap in a place that never closes" do
      assert at(week("00:00", "00:00"), ~D[2026-10-24], "23:30") == {:open, nil}
      assert at(week("00:00", "00:00"), ~D[2026-03-28], "23:30") == {:open, nil}
    end
  end

  describe "it is not known" do
    test "without a time zone" do
      assert ask(week("00:00", "00:00"), @monday, "12:00") == {:unknown, :no_time_zone}
    end

    test "without any hours" do
      for value <- [
            %{},
            %{"note" => "Ring the bell"},
            %{"special" => [%{"date" => "2026-12-25", "closed" => true}]}
          ],
          do: assert(at(value, "12:00") == {:unknown, :no_hours})
    end

    test "for a value this release cannot read whole" do
      day = %{"mon_opens" => "09:00", "mon_closes" => "17:00"}

      for value <- [
            nil,
            "9 to 5",
            [],
            value(%{"mon_opens" => "09:00"}),
            value(Map.put(day, "season", "summer")),
            Map.put(day, "time_zone", "Mars/Olympus"),
            Map.put(day, "time_zone", 1),
            value(Map.put(day, "by_appointment", "yes")),
            value(Map.put(day, "special", [%{"date" => "2026-12-25", "through" => ""}]))
          ],
          do: assert(ask(value, @monday, "12:00") == {:unknown, :unreadable})
    end
  end

  describe "why it is closed" do
    @split %{
      "mon_opens" => "18:00",
      "mon_closes" => "03:00",
      "mon_break_from" => "23:30",
      "mon_break_to" => "00:30"
    }

    test "is a break only between one day's hours" do
      assert %{status: :closed, reason: :break} = answer(@split, "23:30:00")
      assert %{status: :closed, reason: :break} = answer(@split, ~D[2026-12-01], "00:29:59")
      assert %{status: :open, reason: nil} = answer(@split, ~D[2026-12-01], "00:30:00")
      assert %{status: :closed, reason: :outside_hours} = answer(@split, "17:59:59")
      assert %{reason: :outside_hours} = answer(@split, ~D[2026-12-01], "03:00:00")

      # From one day's closing to the next day's opening is no break.
      assert %{reason: :outside_hours} = answer(week("09:00", "17:00"), "20:00:00")
    end

    test "is a special date only when that closes the whole day" do
      hours =
        Map.put(week("09:00", "17:00"), "special", [
          %{"date" => "2026-12-24", "opens" => "10:00", "closes" => "12:00"},
          %{"date" => "2026-12-25", "closed" => true},
          %{"date" => "2026-12-28", "through" => "2026-12-31", "closed" => true}
        ])

      assert %{reason: :outside_hours} = answer(hours, ~D[2026-12-24], "13:00:00")
      assert %{reason: :special_date} = answer(hours, ~D[2026-12-25], "13:00:00")
      assert %{reason: :outside_hours} = answer(hours, ~D[2026-12-26], "08:00:00")
      assert %{reason: :special_date} = answer(hours, ~D[2026-12-30], "13:00:00")
    end
  end

  describe "closing soon" do
    @day %{
      "mon_opens" => "09:00",
      "mon_closes" => "17:00",
      "mon_break_from" => "12:00",
      "mon_break_to" => "13:00"
    }

    test "is the last half hour, before a break too" do
      for {time, soon?} <- [
            {"11:29:59", false},
            {"11:30:00", true},
            {"11:59:59", true},
            {"12:00:00", false},
            {"13:00:00", false},
            {"16:29:59", false},
            {"16:30:00", true},
            {"17:00:00", false}
          ],
          do: assert({time, answer(@day, time).closing_soon} == {time, soon?})
    end

    test "is not midnight when the next day goes on from it" do
      refute answer(week("00:00", "00:00"), "23:45:00").closing_soon
      assert answer(%{"mon_opens" => "09:00", "mon_closes" => "00:00"}, "23:45:00").closing_soon
    end
  end

  describe "by appointment only" do
    test "is never open" do
      hours = Map.put(week("09:00", "17:00"), "by_appointment", true)
      assert %{status: :by_appointment, closing_soon: false} = open = answer(hours, "16:45:00")
      assert iso(open.changes_at) == "2026-11-30T17:00:00+00:00"
      assert %{status: :closed, reason: :outside_hours} = answer(hours, "17:00:00")
    end

    test "with no times is at any time, and needs no time zone" do
      assert %{status: :by_appointment, changes_at: nil, today: nil, valid_until: nil} =
               OpenNow.at(%{"by_appointment" => true}, ~U[2026-11-30 12:00:00Z])

      # Hours do: what the time is there decides.
      hours = Map.put(week("09:00", "17:00"), "by_appointment", true)
      assert ask(hours, @monday, "12:00") == {:unknown, :no_time_zone}
    end

    test "with no times but a time zone knows the day there" do
      hours = %{"by_appointment" => true}

      assert %{status: :by_appointment, changes_at: nil, today: today, valid_until: until} =
               answer(hours, "12:00:00")

      assert %{date: @monday, source: :regular, hours: []} = today
      assert iso(until) == "2026-12-01T00:00:00+00:00"

      assert ask(%{"by_appointment" => true, "time_zone" => "Mars/X"}, @monday, "12:00") ==
               {:unknown, :unreadable}
    end

    test "with no times gives way to a special date" do
      closed = %{
        "by_appointment" => true,
        "special" => [%{"date" => "2026-12-25", "closed" => true}]
      }

      assert at(closed, ~D[2026-12-24], "12:00") == {:by_appointment, "2026-12-25T00:00:00+00:00"}
      assert at(closed, ~D[2026-12-25], "12:00") == {:closed, "2026-12-26T00:00:00+00:00"}
      assert answer(closed, ~D[2026-12-25], "12:00:00").reason == :special_date
      assert %{status: :by_appointment, today: %{hours: []}} = answer(closed, "12:00:00")
      assert ask(closed, ~D[2026-12-25], "12:00") == {:unknown, :no_time_zone}
    end
  end

  describe "today" do
    defp today(parts, date \\ @monday, time) do
      %{date: date, source: source, hours: hours} = answer(parts, date, time).today
      {Date.to_iso8601(date), source, for(h <- hours, do: {iso(h.opens), iso(h.closes)})}
    end

    test "has the hours that start with the day, and where they come from" do
      hours =
        Map.put(@split, "special", [
          %{"date" => "2026-12-07", "opens" => "10:00", "closes" => "12:00"},
          %{"date" => "2026-12-14", "through" => "2026-12-20", "closed" => true}
        ])

      assert today(hours, "12:00:00") ==
               {"2026-11-30", :regular,
                [
                  {"2026-11-30T18:00:00+00:00", "2026-11-30T23:30:00+00:00"},
                  {"2026-12-01T00:30:00+00:00", "2026-12-01T03:00:00+00:00"}
                ]}

      # Open from the night before, which Tuesday's own hours do not say.
      assert %{status: :open} = answer(hours, ~D[2026-12-01], "01:00:00")
      assert today(hours, ~D[2026-12-01], "01:00:00") == {"2026-12-01", :regular, []}

      assert today(hours, ~D[2026-12-07], "12:00:00") ==
               {"2026-12-07", :special_date,
                [{"2026-12-07T10:00:00+00:00", "2026-12-07T12:00:00+00:00"}]}

      assert today(hours, ~D[2026-12-14], "12:00:00") == {"2026-12-14", :special_range, []}
    end

    test "is the day it is there, at one instant in two places" do
      hours = week("09:00", "17:00")

      assert {"2026-12-01", :regular, [{"2026-12-01T09:00:00+09:00", _}]} =
               hours |> Map.put("time_zone", "Asia/Tokyo") |> today("20:00:00")

      assert {"2026-11-30", :regular, [{"2026-11-30T09:00:00-05:00", _}]} =
               hours |> Map.put("time_zone", "America/New_York") |> today("20:00:00")
    end

    test "is not known without the time there" do
      assert OpenNow.at(week("09:00", "17:00"), ~U[2026-11-30 12:00:00Z]).today == nil
    end
  end

  test "the answer holds until the first thing in it changes" do
    for {time, until} <- [
          {"08:00:00", "2026-11-30T09:00:00+00:00"},
          {"09:00:00", "2026-11-30T11:30:00+00:00"},
          {"11:30:00", "2026-11-30T12:00:00+00:00"},
          {"12:00:00", "2026-11-30T13:00:00+00:00"},
          # Today is another day at midnight.
          {"17:00:00", "2026-12-01T00:00:00+00:00"}
        ],
        do: assert({time, iso(answer(@day, time).valid_until)} == {time, until})

    assert iso(answer(week("00:00", "00:00"), "12:00:00").valid_until) ==
             "2026-12-01T00:00:00+00:00"

    assert OpenNow.at(%{"note" => "Ring"}, ~U[2026-11-30 12:00:00Z]).valid_until == nil
  end

  test "a closing is said from exactly a week before, and the answer holds until then" do
    hours =
      Map.put(week("00:00", "00:00"), "special", [
        %{"date" => "2026-12-25", "opens" => "00:00", "closes" => "17:00"}
      ])

    before = answer(hours, ~D[2026-12-18], "16:59:30")
    assert {before.changes_at, iso(before.valid_until)} == {nil, "2026-12-18T17:00:00+00:00"}

    assert iso(answer(hours, ~D[2026-12-18], "17:00:00").changes_at) ==
             "2026-12-25T17:00:00+00:00"
  end

  describe "in the editor's words" do
    defp words(parts, date \\ @monday, time) do
      {:ok, now, 0} = DateTime.from_iso8601("#{date}T#{time}:00Z")
      parts |> value() |> OpenNow.at(now) |> Summary.open_now(now)
    end

    test "a time today is a time, another day is named" do
      day = %{"mon_opens" => "09:00", "mon_closes" => "17:30"}
      assert words(day, "12:00") == "Open now, until 5:30 pm"
      assert words(day, "08:00") == "Closed now, opens 9 am"
      assert words(day, ~D[2026-11-29], "12:00") == "Closed now, opens Mon 9 am"
      # A week on, "Mon" could be today.
      assert words(day, "18:00") == "Closed now, opens 2026-12-07 9 am"
    end

    test "a break, closing soon, a special date and appointments" do
      assert words(@day, "12:30") == "On a break, reopens 1 pm"
      assert words(@day, "16:45") == "Closing soon, at 5 pm"

      closed =
        Map.put(@day, "special", [%{"date" => "2026-12-14", "closed" => true}])

      assert words(closed, ~D[2026-12-14], "12:00") ==
               "Closed today, a special date, opens 2026-12-21 9 am"

      over = %{
        "special" => [
          %{"date" => "2026-01-01", "opens" => "09:00", "closes" => "17:00"},
          %{"date" => "2026-12-14", "closed" => true}
        ]
      }

      assert words(over, ~D[2026-12-14], "12:00") == "Closed today, a special date"

      assert words(Map.put(@day, "by_appointment", true), "10:00") ==
               "Open now by appointment only, until 12 pm"

      assert words(%{"by_appointment" => true}, "10:00") == "Open now by appointment only"
    end

    test "midnight, no end, no opening, and nothing" do
      assert words(%{"mon_opens" => "09:00", "mon_closes" => "00:00"}, "12:00") ==
               "Open now, until midnight"

      assert words(week("00:00", "00:00"), "12:00") == "Open now"

      over = %{"special" => [%{"date" => "2026-01-01", "opens" => "09:00", "closes" => "17:00"}]}
      assert words(over, "12:00") == "Closed now"
      assert words(%{"note" => "Ring"}, "12:00") == nil
    end

    test "the day is the place's, not UTC's" do
      hours = %{"tue_opens" => "09:00", "tue_closes" => "17:00", "time_zone" => "Asia/Tokyo"}
      # 08:00 on Tuesday in Tokyo.
      assert words(hours, "23:00") == "Closed now, opens 9 am"
    end
  end
end
