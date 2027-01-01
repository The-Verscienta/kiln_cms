defmodule KilnCMS.CMS.FieldTypes.BusinessHours.OpeningHours do
  @moduledoc """
  A stored `:business_hours` value as schema.org `OpeningHoursSpecification`
  maps, the value of a `Place`'s `openingHoursSpecification`.

  Pure: it reads the stored value and the date it is given, nothing else.

  ## Shapes

  They follow Google's local business documentation:

    * a period is one map, `opens` and `closes` as `HH:MM`. A break splits its
      day into the periods around it. Weekdays with the same periods share one
      map, their names listed in `dayOfWeek`;
    * a period past midnight is one map on the day it opens, with `closes`
      earlier than `opens`. A period that *starts* after midnight (what follows
      a break in the small hours) is on the next day;
    * open all day is `00:00` to `23:59`;
    * a special date is a map with `validFrom` and `validThrough` both that date
      and no `dayOfWeek`; closed all day, it opens and closes at `00:00`.

  A weekday with no times has no map. `by_appointment` and `note` have no
  schema.org equivalent here and are left out.

  ## What a special date replaces

  A dated map replaces everything the week says about that date, small hours
  included, so it lists all of them: a closed Saturday after a Friday that
  resumes at 01:00 still has those hours. For the same reason the day *after* a
  special date gets a dated map of its own when the special date changes what
  runs over into it.

  Dates before `from` are left out: they say nothing about when the place is
  open.

  ## A value it cannot read

  Gives `[]`, whole: a page never fails over its hours, and never states part of
  them.
  """

  @days ~w(mon tue wed thu fri sat sun)
  @day_urls ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
            |> Enum.map(&"https://schema.org/#{&1}")
  @breaks ~w(break break_2 break_3)
  @day 1440

  @doc """
  The specifications of `value`, weekdays first and then dates in order,
  without the dates before `from`.
  """
  @spec specifications(term(), Date.t()) :: [map()]
  def specifications(value, %Date{} = from) when is_map(value) and not is_struct(value) do
    with {:ok, week} <- week(value),
         {:ok, special} <- special(Map.get(value, "special")) do
      weekly(week) ++ dated(week, special, from)
    else
      :error -> []
    end
  end

  def specifications(_value, _from), do: []

  # --- reading ---------------------------------------------------------------

  # The periods that open on each day, by `Date.day_of_week/1`. A period is
  # `{start, stop}` in minutes from midnight of the day it belongs to; `start`
  # may be past `@day` (after a break in the small hours).
  defp week(value) do
    collect(Enum.with_index(@days, 1), fn {day, number} ->
      with {:ok, periods} <- periods(value, day <> "_"), do: {:ok, {number, periods}}
    end)
  end

  defp special(nil), do: {:ok, %{}}
  defp special(entries) when is_list(entries), do: collect(entries, &special_date/1)
  defp special(_entries), do: :error

  defp special_date(%{"date" => date} = entry) when is_binary(date) do
    with {:ok, %Date{year: year} = date} when year in 1..9998 <- Date.from_iso8601(date),
         {:ok, periods} <- periods(entry, ""),
         true <- Map.get(entry, "closed", false) == (periods == []) do
      {:ok, {date, periods}}
    else
      _unreadable -> :error
    end
  end

  defp special_date(_entry), do: :error

  defp collect(entries, read) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, acc} ->
      case read.(entry) do
        {:ok, {key, value}} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp periods(value, prefix) do
    time = &minute(Map.get(value, prefix <> &1))
    breaks = Enum.map(@breaks, &{time.(&1 <> "_from"), time.(&1 <> "_to")})

    case {time.("opens"), time.("closes")} do
      {nil, nil} ->
        if Enum.all?(breaks, &(&1 == {nil, nil})), do: {:ok, []}, else: :error

      {opens, closes} when is_integer(opens) and is_integer(closes) ->
        open(opens, closes, Enum.reject(breaks, &(&1 == {nil, nil})))

      _incomplete ->
        :error
    end
  end

  # Only midnight to midnight may be equal: open all day.
  defp open(same, same, _breaks) when same != 0, do: :error

  defp open(opens, closes, breaks) do
    if Enum.all?(breaks, fn {from, to} -> is_integer(from) and is_integer(to) end) do
      # On one line from the opening on, so what crosses midnight stays in order.
      after_opening = &(opens + Integer.mod(&1 - opens, @day))
      stop = if closes == opens, do: opens + @day, else: after_opening.(closes)

      breaks
      |> Enum.map(fn {from, to} -> {after_opening.(from), after_opening.(to)} end)
      |> Enum.sort()
      |> split(opens, stop, [])
    else
      :error
    end
  end

  defp split([], start, stop, periods), do: {:ok, Enum.reverse([{start, stop} | periods])}

  defp split([{from, to} | breaks], start, stop, periods)
       when start < from and from < to and to < stop,
       do: split(breaks, to, stop, [{start, from} | periods])

  # Two breaks that touch are one.
  defp split([{start, to} | breaks], start, stop, [_ | _] = periods)
       when start < to and to < stop,
       do: split(breaks, to, stop, periods)

  defp split(_breaks, _start, _stop, _periods), do: :error

  defp minute(nil), do: nil

  defp minute(<<h1, h2, ?:, m1, m2>>)
       when h1 in ?0..?2 and h2 in ?0..?9 and m1 in ?0..?5 and m2 in ?0..?9 do
    minute = ((h1 - ?0) * 10 + h2 - ?0) * 60 + (m1 - ?0) * 10 + m2 - ?0
    if minute < @day, do: minute, else: :error
  end

  defp minute(_value), do: :error

  # --- writing ---------------------------------------------------------------

  defp weekly(week) do
    1..7
    |> Enum.map(&{&1, on_day(week[&1], week[previous(&1)])})
    |> Enum.group_by(fn {_day, periods} -> periods end, fn {day, _periods} -> day end)
    |> Enum.sort_by(fn {_periods, [first | _]} -> first end)
    |> Enum.flat_map(fn {periods, days} ->
      names = Enum.map(days, &Enum.at(@day_urls, &1 - 1))
      Enum.map(periods, &Map.put(specification(&1), "dayOfWeek", names))
    end)
  end

  defp dated(week, special, from) do
    hours = &Map.get_lazy(special, &1, fn -> week[Date.day_of_week(&1)] end)

    changed_next =
      for {date, periods} <- special,
          run_over(periods) != run_over(week[Date.day_of_week(date)]),
          do: Date.add(date, 1)

    (Map.keys(special) ++ changed_next)
    |> Enum.uniq()
    |> Enum.reject(&Date.before?(&1, from))
    |> Enum.sort(Date)
    |> Enum.flat_map(fn date ->
      day = Date.to_iso8601(date)

      hours.(date)
      |> on_day(hours.(Date.add(date, -1)))
      |> or_closed()
      |> Enum.map(&Map.merge(specification(&1), %{"validFrom" => day, "validThrough" => day}))
    end)
  end

  # What a day's readers see: the periods that start on it, its own and those
  # of the day before that start after midnight.
  defp on_day(own, day_before),
    do: Enum.sort(run_over(day_before) ++ Enum.filter(own, &(elem(&1, 0) < @day)))

  defp run_over(periods),
    do: for({start, stop} <- periods, start >= @day, do: {start - @day, stop - @day})

  defp previous(1), do: 7
  defp previous(day), do: day - 1

  defp or_closed([]), do: [:closed]
  defp or_closed(periods), do: periods

  defp specification(:closed), do: specification("00:00", "00:00")
  defp specification({0, @day}), do: specification("00:00", "23:59")
  defp specification({start, stop}), do: specification(format(start), format(rem(stop, @day)))

  defp specification(opens, closes),
    do: %{"@type" => "OpeningHoursSpecification", "opens" => opens, "closes" => closes}

  defp format(minute), do: pad(div(minute, 60)) <> ":" <> pad(rem(minute, 60))
  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
