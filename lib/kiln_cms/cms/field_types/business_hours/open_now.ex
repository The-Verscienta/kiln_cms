defmodule KilnCMS.CMS.FieldTypes.BusinessHours.OpenNow do
  @moduledoc """
  Whether a place is open at a moment, from its stored `:business_hours` value.

  Pure: it reads the value and the moment it is given. The hours are read by
  `OpeningHours`, as the structured data is, so the two cannot disagree.

  ## What it says

    * `{:open, until}`: open, and when it next closes. Hours that follow on from
      each other are one, so a place open past midnight, or all day after all
      day, closes when the last of them ends. `nil` when it does not close within
      a week.
    * `{:closed, opens}`: closed, a break included, and when it next opens. `nil`
      when it does not within a year.
    * `{:unknown, reason}`: nothing may be said. `:no_time_zone` when the value
      does not say what the time is there (the site's own zone is not assumed),
      `:no_hours` when it has no opening times at all, such as a note alone, and
      `:unreadable` for a value this release cannot read whole.

  Both moments are in the place's time zone. A closing time is the first minute
  it is closed.

  Times a clock change skips or repeats are settled as Kiln's events are
  (`KilnCMS.Events.to_utc/2`): one that does not exist moves past the gap, and
  one that happens twice is the first.

  It does not look at `by_appointment`: a caller that says "open" has to say that
  too.
  """

  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpeningHours
  alias KilnCMS.Events

  # A closure may last 366 days after its first, so this finds the day after it.
  @days_ahead 370
  @open_days_ahead 8

  @type status ::
          {:open, DateTime.t() | nil}
          | {:closed, DateTime.t() | nil}
          | {:unknown, :no_time_zone | :no_hours | :unreadable}

  @doc "What `value` says of the moment `now`."
  @spec at(term(), DateTime.t()) :: status()
  def at(value, %DateTime{} = now) do
    with {:ok, hours} <- OpeningHours.read(value),
         {:hours, false} <- {:hours, OpeningHours.never_open?(hours)},
         {:ok, local} <- local(value, now) do
      status(hours, local)
    else
      :error -> {:unknown, :unreadable}
      {:hours, true} -> {:unknown, :no_hours}
      {:unknown, _reason} = unknown -> unknown
    end
  end

  defp local(%{"time_zone" => zone}, now) when is_binary(zone) do
    case DateTime.shift_zone(now, zone) do
      {:ok, local} -> {:ok, local}
      {:error, _reason} -> {:unknown, :unreadable}
    end
  end

  defp local(%{"time_zone" => _not_a_zone}, _now), do: {:unknown, :unreadable}
  defp local(_value, _now), do: {:unknown, :no_time_zone}

  defp status(hours, local) do
    today = DateTime.to_date(local)
    # From the day before, whose hours may run into this one.
    yesterday = spans(hours, today, local.time_zone, -1..0)

    case Enum.find(yesterday, &during?(&1, local)) do
      nil ->
        {:closed, next_opening(hours, today, local)}

      {_opens, closes} ->
        spans = spans(hours, today, local.time_zone, -1..@open_days_ahead)
        {:open, spans |> closing(closes) |> within(local)}
    end
  end

  # Three days at a time: what resumes after midnight belongs to the day before,
  # and may come after the first opening of the day it is on.
  defp next_opening(hours, today, local) do
    Enum.find_value(-1..@days_ahead, fn offset ->
      hours |> spans(today, local.time_zone, offset..(offset + 2)) |> first_after(local)
    end)
  end

  defp first_after(spans, local) do
    Enum.find_value(spans, fn {opens, _closes} ->
      if DateTime.after?(opens, local), do: opens
    end)
  end

  # The end of the hours that follow on from each other, from `closes` on. Two
  # may overlap where a clock change moved one.
  defp closing(spans, closes) do
    Enum.reduce(spans, closes, fn {opens, next}, closes ->
      if not DateTime.after?(opens, closes) and DateTime.after?(next, closes),
        do: next,
        else: closes
    end)
  end

  defp within(closes, local) do
    if DateTime.diff(closes, local, :day) < 7, do: closes
  end

  defp during?({opens, closes}, local),
    do: not DateTime.after?(opens, local) and DateTime.after?(closes, local)

  # The hours that belong to the days `offsets` from `today`, in the order they
  # open.
  defp spans(hours, today, zone, offsets) do
    spans =
      for offset <- offsets,
          date = Date.add(today, offset),
          {start, stop} <- OpeningHours.periods_on(hours, date),
          opens = moment(date, start, zone),
          closes = moment(date, stop, zone),
          DateTime.after?(closes, opens),
          do: {opens, closes}

    Enum.sort_by(spans, &elem(&1, 0), DateTime)
  end

  defp moment(date, minute, zone) do
    naive = date |> NaiveDateTime.new!(~T[00:00:00]) |> NaiveDateTime.add(minute, :minute)
    {:ok, utc} = Events.to_utc(naive, zone)
    DateTime.shift_zone!(utc, zone)
  end
end
