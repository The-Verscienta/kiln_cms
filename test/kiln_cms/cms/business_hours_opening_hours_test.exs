defmodule KilnCMS.CMS.BusinessHoursOpeningHoursTest do
  @moduledoc """
  A stored `:business_hours` value as schema.org `OpeningHoursSpecification`s.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpeningHours

  # A Wednesday.
  @today ~D[2026-12-23]

  defp specs(value, from \\ @today), do: OpeningHours.specifications(value, from)

  # `{days, opens, closes}` or `{date, opens, closes}`, in order.
  defp brief(value, from \\ @today), do: value |> specs(from) |> Enum.map(&brief_one/1)

  defp brief_one(%{"@type" => "OpeningHoursSpecification", "dayOfWeek" => days} = spec) do
    refute Map.has_key?(spec, "validFrom")
    names = for "https://schema.org/" <> day <- days, do: String.slice(day, 0, 3)
    assert length(names) == length(days)
    {names, spec["opens"], spec["closes"]}
  end

  defp brief_one(%{"@type" => "OpeningHoursSpecification", "validFrom" => day} = spec) do
    assert spec["validThrough"] == day
    {day, spec["opens"], spec["closes"]}
  end

  defp day(day, times), do: Map.new(times, fn {part, time} -> {"#{day}_#{part}", time} end)

  defp week(days, times), do: days |> Enum.map(&day(&1, times)) |> Enum.reduce(&Map.merge/2)

  defp special(date, times),
    do: times |> Map.new(fn {part, time} -> {to_string(part), time} end) |> Map.put("date", date)

  test "is the documented shape" do
    assert specs(day("sat", opens: "10:00", closes: "14:00")) == [
             %{
               "@type" => "OpeningHoursSpecification",
               "dayOfWeek" => ["https://schema.org/Saturday"],
               "opens" => "10:00",
               "closes" => "14:00"
             }
           ]

    assert specs(%{"special" => [%{"date" => "2026-12-25", "closed" => true, "note" => "Xmas"}]}) ==
             [
               %{
                 "@type" => "OpeningHoursSpecification",
                 "validFrom" => "2026-12-25",
                 "validThrough" => "2026-12-25",
                 "opens" => "00:00",
                 "closes" => "00:00"
               }
             ]
  end

  describe "weekdays" do
    test "with the same periods share a specification, by their first day" do
      value =
        ~w(mon tue thu)
        |> week(opens: "09:00", closes: "17:00")
        |> Map.merge(week(~w(wed fri), opens: "10:00", closes: "16:00"))

      assert brief(value) == [
               {~w(Mon Tue Thu), "09:00", "17:00"},
               {~w(Wed Fri), "10:00", "16:00"}
             ]
    end

    test "three breaks make four periods, in any stored order" do
      expected = [
        {~w(Mon), "09:00", "12:00"},
        {~w(Mon), "13:00", "16:00"},
        {~w(Mon), "16:30", "18:00"},
        {~w(Mon), "18:15", "20:00"}
      ]

      times = [
        opens: "09:00",
        closes: "20:00",
        break_from: "12:00",
        break_to: "13:00",
        break_2_from: "16:00",
        break_2_to: "16:30",
        break_3_from: "18:00",
        break_3_to: "18:15"
      ]

      assert brief(day("mon", times)) == expected

      swapped =
        Keyword.merge(times,
          break_from: "18:00",
          break_to: "18:15",
          break_3_from: "12:00",
          break_3_to: "13:00"
        )

      assert brief(day("mon", swapped)) == expected
    end

    test "breaks that touch leave no empty period" do
      assert brief(
               day("mon",
                 opens: "09:00",
                 closes: "17:00",
                 break_from: "12:00",
                 break_to: "13:00",
                 break_2_from: "13:00",
                 break_2_to: "14:00"
               )
             ) == [{~w(Mon), "09:00", "12:00"}, {~w(Mon), "14:00", "17:00"}]
    end

    test "all day, and to midnight" do
      all_day = [opens: "00:00", closes: "00:00"]
      assert brief(day("mon", all_day)) == [{~w(Mon), "00:00", "23:59"}]
      assert brief(day("mon", opens: "18:00", closes: "00:00")) == [{~w(Mon), "18:00", "00:00"}]

      assert brief(day("mon", all_day ++ [break_from: "03:00", break_to: "05:00"])) ==
               [{~w(Mon), "00:00", "03:00"}, {~w(Mon), "05:00", "00:00"}]
    end

    test "overnight is one period on its own day, and a break splits it where it falls" do
      night = [opens: "18:00", closes: "02:00"]
      assert brief(day("fri", night)) == [{~w(Fri), "18:00", "02:00"}]

      # Before midnight: both periods open on Friday.
      assert brief(day("fri", night ++ [break_from: "21:00", break_to: "22:00"])) ==
               [{~w(Fri), "18:00", "21:00"}, {~w(Fri), "22:00", "02:00"}]

      # Across midnight, and up to it: the second one opens on Saturday.
      assert brief(day("fri", night ++ [break_from: "23:30", break_to: "00:15"])) ==
               [{~w(Fri), "18:00", "23:30"}, {~w(Sat), "00:15", "02:00"}]

      assert brief(day("fri", night ++ [break_from: "23:00", break_to: "00:00"])) ==
               [{~w(Fri), "18:00", "23:00"}, {~w(Sat), "00:00", "02:00"}]

      # After midnight: the first runs over, the second is Monday's from Sunday.
      assert brief(day("sun", night ++ [break_from: "00:30", break_to: "01:00"])) ==
               [{~w(Mon), "01:00", "02:00"}, {~w(Sun), "18:00", "00:30"}]
    end
  end

  describe "special dates" do
    test "come after the week in date order, with their own breaks" do
      value =
        "thu"
        |> day(opens: "09:00", closes: "17:00")
        |> Map.put("special", [
          special("2026-12-31",
            opens: "09:00",
            closes: "13:00",
            break_from: "11:00",
            break_to: "11:15"
          ),
          special("2026-12-25", closed: true),
          special("2026-12-30", opens: "00:00", closes: "00:00")
        ])

      assert brief(value) == [
               {~w(Thu), "09:00", "17:00"},
               {"2026-12-25", "00:00", "00:00"},
               {"2026-12-30", "00:00", "23:59"},
               {"2026-12-31", "09:00", "11:00"},
               {"2026-12-31", "11:15", "13:00"}
             ]
    end

    test "that are over are left out" do
      value = %{
        "special" => for(day <- ~w(22 23 24), do: special("2026-12-#{day}", closed: true))
      }

      assert [{"2026-12-23", _, _}, {"2026-12-24", _, _}] = brief(value)
      assert brief(value, ~D[2027-01-01]) == []
    end

    test "keep what runs over from the night before" do
      # Friday resumes at 01:00 on Saturday; the 26th is a Saturday.
      friday =
        day("fri", opens: "18:00", closes: "02:00", break_from: "00:30", break_to: "01:00")

      closed = &Map.put(friday, "special", [special(&1, closed: true)])

      assert brief(closed.("2026-12-26")) == [
               {~w(Fri), "18:00", "00:30"},
               {~w(Sat), "01:00", "02:00"},
               {"2026-12-26", "01:00", "02:00"}
             ]

      # A closed Friday takes Saturday's small hours with it.
      assert brief(closed.("2026-12-25")) == [
               {~w(Fri), "18:00", "00:30"},
               {~w(Sat), "01:00", "02:00"},
               {"2026-12-25", "00:00", "00:00"},
               {"2026-12-26", "00:00", "00:00"}
             ]
    end

    test "that run over leave the next day its own hours" do
      value =
        "fri"
        |> day(opens: "09:00", closes: "17:00")
        |> Map.put("special", [
          special("2026-12-31",
            opens: "20:00",
            closes: "03:00",
            break_from: "23:30",
            break_to: "00:30"
          )
        ])

      assert brief(value) == [
               {~w(Fri), "09:00", "17:00"},
               {"2026-12-31", "20:00", "23:30"},
               {"2027-01-01", "00:30", "03:00"},
               {"2027-01-01", "09:00", "17:00"}
             ]
    end
  end

  test "a note and by appointment are not hours" do
    assert specs(%{"by_appointment" => true, "note" => "Ring twice"}) == []
  end

  test "a value that cannot be read gives nothing, and never raises" do
    good = day("tue", opens: "09:00", closes: "17:00")

    for bad <- [
          nil,
          "9-5",
          [],
          %{},
          ~D[2026-01-01],
          day("mon", opens: "09:00"),
          day("mon", opens: 9, closes: 17),
          day("mon", opens: "9:00", closes: "17:00"),
          day("mon", opens: "24:00", closes: "17:00"),
          day("mon", opens: "29:00", closes: "17:00"),
          day("mon", opens: "09:00", closes: "09:00"),
          day("mon", break_from: "12:00", break_to: "13:00"),
          day("mon", opens: "09:00", closes: "17:00", break_from: "12:00"),
          day("mon", opens: "09:00", closes: "17:00", break_from: "13:00", break_to: "12:00"),
          day("mon", opens: "09:00", closes: "17:00", break_from: "18:00", break_to: "19:00"),
          day("mon",
            opens: "09:00",
            closes: "17:00",
            break_from: "12:00",
            break_to: "14:00",
            break_2_from: "13:00",
            break_2_to: "15:00"
          ),
          %{"special" => "2026-12-25"},
          %{"special" => ["2026-12-25"]},
          %{"special" => [%{"closed" => true}]},
          %{"special" => [special("2026-02-30", closed: true)]},
          %{"special" => [special("9999-12-31", closed: true)]},
          %{"special" => [special("2026-12-25", [])]},
          %{"special" => [special("2026-12-25", closed: "yes")]},
          %{"special" => [special("2026-12-25", closed: true, opens: "09:00", closes: "17:00")]},
          %{"special" => [special("2026-12-25", opens: "09:00")]}
        ] do
      assert specs(bad) == [], inspect(bad)
      if is_map(bad) and map_size(bad) > 0 and not is_struct(bad), do: assert_whole(good, bad)
    end
  end

  # Nothing is stated in part: one unreadable day silences the others.
  defp assert_whole(good, bad), do: assert(specs(Map.merge(good, bad)) == [], inspect(bad))
end
