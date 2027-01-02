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

  A range of dates is one map over its days, or several where they differ: its
  first day may have hours running over into it, and a single date inside it
  replaces the range's.

  Dates before `from` are left out: they say nothing about when the place is
  open. A range is left out once its last day is before it.

  ## A value it cannot read

  Gives `[]`, whole: a page never fails over its hours, and never states part of
  them. A key this release does not know is such a value. It may come from a
  later one, and say the place is closed.
  """

  alias KilnCMS.CMS.FieldTypes.BusinessHours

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
    case read(value) do
      {:ok, {week, special}} -> weekly(week) ++ dated(week, special, from)
      :error -> []
    end
  end

  def specifications(_value, _from), do: []

  @typedoc """
  What opens on a day, in minutes from its midnight. A period may run past the
  end of the day, or start after it (what follows a break in the small hours).
  """
  @type periods :: [{non_neg_integer(), pos_integer()}]

  @typedoc "A value read by `read/1`: ask it with `periods_on/2`."
  @opaque hours :: {%{(1..7) => periods()}, [{Date.t(), Date.t(), periods()}]}

  @doc """
  The hours of a stored value, or `:error` for one that cannot be read whole, a
  key this release does not know included.
  """
  @spec read(term()) :: {:ok, hours()} | :error
  def read(value) when is_map(value) and not is_struct(value) do
    with true <- BusinessHours.known_keys?(value),
         {:ok, week} <- week(value),
         {:ok, special} <- special(Map.get(value, "special")) do
      {:ok, {week, special}}
    else
      _unreadable -> :error
    end
  end

  def read(_value), do: :error

  @doc "What opens on `date`: its special date's periods, or the weekday's."
  @spec periods_on(hours(), Date.t()) :: periods()
  def periods_on({week, special}, date),
    do: special |> entry_on(date) |> periods_of(week[Date.day_of_week(date)])

  @doc "Where the hours of `date` come from: the week, or a special date or range."
  @spec source_on(hours(), Date.t()) :: :regular | :special_date | :special_range
  def source_on({_week, special}, date) do
    case entry_on(special, date) do
      nil -> :regular
      {same, same, _periods} -> :special_date
      _range -> :special_range
    end
  end

  @doc "Whether a weekday has times."
  @spec weekly?(hours()) :: boolean()
  def weekly?({week, _special}), do: Enum.any?(week, fn {_day, periods} -> periods != [] end)

  @doc "Whether there are special dates."
  @spec special?(hours()) :: boolean()
  def special?({_week, special}), do: special != []

  @doc "The same special dates in a week that is open all day, every day."
  @spec all_week(hours()) :: hours()
  def all_week({week, special}),
    do: {Map.new(week, fn {day, _} -> {day, [{0, @day}]} end), special}

  @doc "Whether the hours never open: no weekday has times, and no special date."
  @spec never_open?(hours()) :: boolean()
  def never_open?({week, special}) do
    Enum.all?(week, fn {_day, periods} -> periods == [] end) and
      Enum.all?(special, fn {_first, _last, periods} -> periods == [] end)
  end

  # --- reading ---------------------------------------------------------------

  # The periods that open on each day, by `Date.day_of_week/1`. A period is
  # `{start, stop}` in minutes from midnight of the day it belongs to; `start`
  # may be past `@day` (after a break in the small hours).
  defp week(value) do
    collect(Enum.with_index(@days, 1), fn {day, number} ->
      with {:ok, periods} <- periods(value, day <> "_"), do: {:ok, {number, periods}}
    end)
  end

  # `{first, last, periods}` for each entry, single dates first: they win over
  # a range they are in.
  defp special(nil), do: {:ok, []}

  defp special(entries) when is_list(entries) do
    with {:ok, by_dates} <- collect(entries, &special_date/1) do
      {singles, ranges} =
        by_dates
        |> Enum.map(fn {{first, last}, periods} -> {first, last, periods} end)
        |> Enum.sort_by(&elem(&1, 0), Date)
        |> Enum.split_with(fn {first, last, _periods} -> first == last end)

      if apart?(ranges), do: {:ok, singles ++ ranges}, else: :error
    end
  end

  defp special(_entries), do: :error

  defp special_date(%{"date" => date} = entry) when is_binary(date) do
    with {:ok, %Date{year: year} = date} when year in 1..9998 <- Date.from_iso8601(date),
         {:ok, last} <- last_day(Map.get(entry, "through"), date),
         {:ok, periods} <- periods(entry, ""),
         true <- Map.get(entry, "closed", false) == (periods == []) do
      {:ok, {{date, last}, periods}}
    else
      _unreadable -> :error
    end
  end

  defp special_date(_entry), do: :error

  defp last_day(nil, first), do: {:ok, first}

  defp last_day(through, first) when is_binary(through) do
    with {:ok, %Date{year: year} = last} when year in 1..9998 <- Date.from_iso8601(through),
         true <- Date.after?(last, first),
         do: {:ok, last}
  end

  defp last_day(_through, _first), do: :error

  defp apart?(ranges) do
    ranges
    |> Enum.zip(Enum.drop(ranges, 1))
    |> Enum.all?(fn {{_first, last, _}, {next, _last, _}} -> Date.before?(last, next) end)
  end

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
    special
    |> stretches()
    |> Enum.flat_map(&shown(&1, week, special))
    |> Enum.chunk_while(nil, &join/2, &{:cont, &1, nil})
    |> Enum.reject(&(&1 == nil or Date.before?(elem(&1, 2), from)))
    |> Enum.flat_map(fn {_entry, first, last, periods} ->
      dates = %{"validFrom" => Date.to_iso8601(first), "validThrough" => Date.to_iso8601(last)}
      Enum.map(periods, &Map.merge(specification(&1), dates))
    end)
  end

  # The days the special dates have a say in, cut wherever what a day shows can
  # change: at an entry's first day and the day after it, which has another day
  # before it, and the same after its last.
  defp stretches(special) do
    cuts =
      for {first, last, _periods} <- special,
          cut <- [first, Date.add(first, 1), Date.add(last, 1), Date.add(last, 2)],
          uniq: true,
          do: cut

    cuts = Enum.sort(cuts, Date)
    Enum.zip_with(cuts, Enum.drop(cuts, 1), fn first, next -> {first, Date.add(next, -1)} end)
  end

  # What a stretch shows, or nothing when the week says it already.
  defp shown({first, last}, week, special) do
    day_before = Date.add(first, -1)
    own = entry_on(special, first)
    before = entry_on(special, day_before)
    usual_before = week[Date.day_of_week(day_before)]

    if own == nil and run_over(periods_of(before, usual_before)) == run_over(usual_before) do
      []
    else
      periods =
        own
        |> periods_of(week[Date.day_of_week(first)])
        |> on_day(periods_of(before, usual_before))
        |> or_closed()

      [{own, first, last, periods}]
    end
  end

  defp entry_on(special, date) do
    Enum.find(special, fn {first, last, _periods} ->
      not Date.before?(date, first) and not Date.after?(date, last)
    end)
  end

  defp periods_of(nil, usual), do: usual
  defp periods_of({_first, _last, periods}, _usual), do: periods

  # Stretches of one range that show the same are one again.
  defp join({own, first, last, periods}, {own, start, stop, periods}) when own != nil do
    if Date.add(stop, 1) == first,
      do: {:cont, {own, start, last, periods}},
      else: {:cont, {own, start, stop, periods}, {own, first, last, periods}}
  end

  defp join(stretch, nil), do: {:cont, stretch}
  defp join(stretch, previous), do: {:cont, previous, stretch}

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
