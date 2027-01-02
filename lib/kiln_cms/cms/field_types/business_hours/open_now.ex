defmodule KilnCMS.CMS.FieldTypes.BusinessHours.OpenNow do
  @moduledoc """
  Whether a place is open at a moment, from its stored `:business_hours` value.

  Pure: it reads the value and the moment it is given. The hours are read by
  `OpeningHours`, as the structured data is, so the two cannot disagree.

  ## What it says

  `:status` is one of

    * `:open`. `:changes_at` is when it next closes. Hours that follow on from
      each other are one, so a place open past midnight, or all day after all
      day, closes when the last of them ends; nil when that is not within a week.
      `:closing_soon` is true for the last `closing_soon_minutes/0` of them, a
      break being a closing too.
    * `:by_appointment`: as open, for hours marked "by appointment only", so that
      nothing says a visitor may walk in. A place with that mark and no times in
      its week takes appointments on any day a special date does not change.
    * `:closed`. `:changes_at` is when it next opens, nil when that is not within a
      year. `:reason` is `:break`, between two of the same day's hours;
      `:special_date`, when a special date or range closes it all day; and
      `:outside_hours` otherwise.
    * `:unknown`: nothing may be said. `:reason` is `:no_time_zone` when the value
      does not say what the time is there (the site's own zone is not assumed),
      `:no_hours` when it has no opening times at all, such as a note alone, and
      `:unreadable` for a value this release cannot read whole.

  `:today` is the date there, whether its hours are the week's or a special
  date's, and those hours. They are the ones that start with that day: what runs
  over from the night before counts for the status and is not among them, and
  appointments at any time have none. Nil when the time there is not known.

  `:valid_until` is the first moment any of this may be different, nil when only an
  edit can change it.

  Every moment is in the place's time zone. A closing time is the first minute it
  is closed.

  Times a clock change skips or repeats are settled as Kiln's events are
  (`KilnCMS.Events.to_utc/2`): one that does not exist moves past the gap, and
  one that happens twice is the first.
  """

  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpeningHours
  alias KilnCMS.Events

  # A closure may last 366 days after its first, so this finds the day after it.
  @days_ahead 370
  @open_days_ahead 8
  @closing_soon_minutes 30

  @type period :: %{opens: DateTime.t(), closes: DateTime.t()}

  @type today :: %{
          date: Date.t(),
          source: :regular | :special_date | :special_range,
          hours: [period()]
        }

  @type t :: %__MODULE__{
          status: :open | :closed | :by_appointment | :unknown,
          changes_at: DateTime.t() | nil,
          closing_soon: boolean(),
          reason:
            :break
            | :special_date
            | :outside_hours
            | :no_time_zone
            | :no_hours
            | :unreadable
            | nil,
          today: today() | nil,
          valid_until: DateTime.t() | nil
        }

  @enforce_keys [:status]
  defstruct [:status, :changes_at, :reason, :today, :valid_until, closing_soon: false]

  @doc "How long before it closes a place is closing soon."
  @spec closing_soon_minutes() :: pos_integer()
  def closing_soon_minutes, do: @closing_soon_minutes

  @doc "What `value` says of the moment `now`."
  @spec at(term(), DateTime.t()) :: t()
  def at(value, %DateTime{} = now) do
    with {:ok, hours} <- OpeningHours.read(value),
         {:ok, appointment?} <- appointment(value),
         {:ok, counted} <- counted(hours, appointment?, value),
         {:ok, local} <- local(value, now) do
      counted |> answer(local, appointment?) |> with_today(hours, local)
    else
      :error -> unknown(:unreadable)
      :any_time -> %__MODULE__{status: :by_appointment}
      {:unknown, reason} -> unknown(reason)
    end
  end

  defp unknown(reason), do: %__MODULE__{status: :unknown, reason: reason}

  defp appointment(value) do
    case Map.get(value, "by_appointment") do
      nil -> {:ok, false}
      mark when is_boolean(mark) -> {:ok, mark}
      _other -> :error
    end
  end

  # The hours to go by. Appointments with no times in the week are for any time,
  # which needs no time zone unless a special date changes some of it. With a zone
  # the day there can be told all the same.
  defp counted(hours, appointment?, value) do
    cond do
      not appointment? and OpeningHours.never_open?(hours) ->
        {:unknown, :no_hours}

      not appointment? or OpeningHours.weekly?(hours) ->
        {:ok, hours}

      OpeningHours.special?(hours) or is_map_key(value, "time_zone") ->
        {:ok, OpeningHours.all_week(hours)}

      true ->
        :any_time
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

  defp answer(hours, local, appointment?) do
    today = DateTime.to_date(local)
    # From the day before, whose hours may run into this one.
    yesterday = spans(hours, today, local.time_zone, -1..0)

    case Enum.find(yesterday, &during?(&1, local)) do
      nil ->
        %__MODULE__{
          status: :closed,
          changes_at: next_opening(hours, today, local),
          reason: why_closed(hours, today, local)
        }

      {_opens, closes} ->
        spans = spans(hours, today, local.time_zone, -1..@open_days_ahead)
        spans |> closing(closes) |> open(local, appointment?)
    end
  end

  # A closing is said from a week before it on.
  defp open(closes, local, appointment?) do
    said_from = DateTime.add(closes, -7, :day)
    status = if appointment?, do: :by_appointment, else: :open

    if DateTime.before?(local, said_from),
      do: %__MODULE__{status: status, valid_until: said_from},
      else: %__MODULE__{
        status: status,
        changes_at: closes,
        closing_soon: status == :open and not DateTime.before?(local, soon(closes))
      }
  end

  defp soon(closes), do: DateTime.add(closes, -@closing_soon_minutes, :minute)

  defp why_closed(hours, today, local) do
    cond do
      Enum.any?(-1..0, &on_break?(spans(hours, today, local.time_zone, &1..&1), local)) ->
        :break

      OpeningHours.source_on(hours, today) != :regular and
          OpeningHours.periods_on(hours, today) == [] ->
        :special_date

      true ->
        :outside_hours
    end
  end

  # Whether `local`, which is in none of one day's hours, is between two of them.
  defp on_break?(spans, local) do
    Enum.any?(spans, fn {opens, _closes} -> DateTime.before?(opens, local) end) and
      Enum.any?(spans, fn {opens, _closes} -> DateTime.after?(opens, local) end)
  end

  defp with_today(answer, hours, local) do
    date = DateTime.to_date(local)

    today = %{
      date: date,
      source: OpeningHours.source_on(hours, date),
      hours:
        for(
          {opens, closes} <- spans(hours, date, local.time_zone, 0..0),
          do: %{opens: opens, closes: closes}
        )
    }

    soon = if answer.status == :open and answer.changes_at, do: soon(answer.changes_at)
    midnight = moment(Date.add(date, 1), 0, local.time_zone)

    valid_until =
      [answer.changes_at, answer.valid_until, soon, midnight]
      |> Enum.filter(&(&1 != nil and DateTime.after?(&1, local)))
      |> Enum.min(DateTime)

    %{answer | today: today, valid_until: valid_until}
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
