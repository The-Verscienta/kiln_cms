defmodule KilnCMS.Events.OccurrencesTest do
  @moduledoc """
  `Occurrences.first_unless_start/2` (#2862): the series' first date when the
  schedule's start is not one of the rule's dates, which is the date the site
  lists first while some calendar apps also show the start.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Events.Occurrences

  # 10 March 2026 is a Tuesday.
  @schedule %{"start" => "2026-03-10T09:00:00", "time_zone" => "Europe/London"}

  defp recurrence(rrule, exdates \\ []), do: %{"rrule" => rrule, "exdates" => exdates}

  test "nil when the start is one of the rule's dates" do
    assert Occurrences.first_unless_start(@schedule, recurrence("FREQ=WEEKLY;BYDAY=TU")) == nil
    assert Occurrences.first_unless_start(@schedule, recurrence("FREQ=YEARLY")) == nil
  end

  test "the first date when the rule skips the start, in the event's zone" do
    assert %{starts_at: starts_at, time_zone: "Europe/London", all_day?: false} =
             Occurrences.first_unless_start(@schedule, recurrence("FREQ=YEARLY;BYDAY=2TU"))

    # 12 January 2027, 09:00 London (GMT).
    assert starts_at == ~U[2027-01-12 09:00:00Z]
  end

  test "a skipped start on the same weekday is still a later date" do
    # The 20th Monday of 2026 is 18 May; the start (a Tuesday) is not one.
    assert %{starts_at: ~U[2026-05-18 08:00:00Z]} =
             Occurrences.first_unless_start(@schedule, recurrence("FREQ=YEARLY;BYDAY=20MO"))
  end

  test "an excluded start is not the first date" do
    assert %{starts_at: ~U[2026-03-17 09:00:00Z]} =
             Occurrences.first_unless_start(
               @schedule,
               recurrence("FREQ=WEEKLY;BYDAY=TU", ["2026-03-10"])
             )
  end

  test "the duration and all-day flag carry over" do
    schedule = Map.merge(@schedule, %{"end" => "2026-03-10T11:00:00", "all_day" => true})

    assert %{all_day?: true, starts_at: starts_at, ends_at: ends_at} =
             Occurrences.first_unless_start(schedule, recurrence("FREQ=MONTHLY;BYMONTHDAY=1"))

    assert starts_at == ~U[2026-04-01 08:00:00Z]
    assert DateTime.diff(ends_at, starts_at) == 7_200
  end

  test "nil when a value is missing or unreadable, or the rule has no date ahead" do
    assert Occurrences.first_unless_start(nil, recurrence("FREQ=YEARLY;BYDAY=2TU")) == nil
    assert Occurrences.first_unless_start(@schedule, nil) == nil
    assert Occurrences.first_unless_start(@schedule, recurrence("FREQ=SECONDLY")) == nil
    assert Occurrences.first_unless_start(%{"start" => "soon"}, recurrence("FREQ=DAILY")) == nil

    # Ended before it started: the site lists nothing, so there is no first
    # date to name.
    assert Occurrences.first_unless_start(@schedule, recurrence("FREQ=DAILY;UNTIL=20260301")) ==
             nil
  end
end
