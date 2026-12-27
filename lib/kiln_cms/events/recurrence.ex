defmodule KilnCMS.Events.Recurrence do
  @moduledoc """
  An RFC 5545 recurrence subset, and a **bounded** expansion of it (#480).

  A recurring event is a rule, not a list. "Every second Tuesday until March"
  is one row; the occurrences are derived on demand, inside a window a caller
  names. Nothing here ever materializes an unbounded series.

  ## Why bounded is a correctness property, not a precaution

  `FREQ=SECONDLY` with no `UNTIL` and no `COUNT` is a legal rule. So is
  `FREQ=DAILY;UNTIL=99991231T000000Z`. Expanding either without a ceiling is a
  denial of service an editor can type into a form. Every entry point therefore
  takes a window *and* a hard `:max` (default `@default_max`), and expansion
  stops at whichever comes first — so a caller cannot ask for "all of them" even
  by mistake.

  ## Wall-clock, not UTC

  This is the reason the project now has a timezone database at all. "Every
  Tuesday at 19:00" means 19:00 *local*, on both sides of a DST boundary — the
  UTC instant moves by an hour and the rule does not. So expansion walks in the
  event's own zone and converts each occurrence to UTC at the end, rather than
  adding 7×86400 seconds to an instant.

  Two edge cases that arithmetic produces and this handles explicitly:

    * **A skipped local time.** On a spring-forward day 01:30 does not exist. An
      occurrence landing there is shifted forward past the gap rather than
      dropped — an editor who scheduled a weekly 01:30 slot expects 52 of them.
    * **An ambiguous local time.** On an autumn-back day 01:30 happens twice.
      The *first* is used, deterministically, because "the meeting is at 01:30"
      means the first one and picking the later one silently moves it an hour.

  ## The subset

  `FREQ` (`DAILY` `WEEKLY` `MONTHLY` `YEARLY`), `INTERVAL`, `COUNT`, `UNTIL`,
  `BYMONTH`, `BYDAY` (with an optional ordinal for monthly and yearly rules —
  `2TU`, `-1FR`, bounded to ±1..5, or ±1..53 for a yearly rule without
  `BYMONTH`), `BYMONTHDAY`, and `EXDATE`. Deliberately
  not the whole spec: `BYSETPOS`, `BYWEEKNO`, `BYYEARDAY`, `BYHOUR`/`BYMINUTE`/
  `BYSECOND`, a week start other than Monday and sub-daily frequencies are
  rejected at parse time rather than silently ignored, because an editor whose
  rule is quietly reinterpreted gets a calendar that is wrong in a way nothing
  surfaces.

  A rejected rule is an error at *parse* time, which is the field type's
  validation — so it never reaches storage and never has to be reinterpreted at
  render time. The reverse also holds: every rule that parses has to expand the
  way RFC 5545 and every calendar client expand it, because `to_rrule/2` hands
  subscribers the rule text, not Kiln's dates.

  ## How the parts combine (RFC 5545 §3.3.10)

    * **The period.** DAILY steps days, WEEKLY Monday-start weeks, MONTHLY
      calendar months and YEARLY calendar years, from DTSTART's, by `INTERVAL`.
    * **Every BY\* part limits.** A date is an occurrence when its month is in
      `BYMONTH`, its day in `BYMONTHDAY` (negative counts from the month's
      end) and its weekday in `BYDAY`, for every part that is given. So `BYDAY`
      with `BYMONTHDAY` is their intersection — `BYDAY=FR;BYMONTHDAY=13` is
      Friday the 13th — and `BYMONTH` limits DAILY and WEEKLY rules too.
    * **An ordinal `BYDAY`** counts within the month for MONTHLY, and for
      YEARLY with `BYMONTH`; within the year for YEARLY without it.
      `FREQ=YEARLY;BYDAY=2TU` is the second Tuesday of the year, in January,
      and `FREQ=YEARLY;BYDAY=20MO` the twentieth Monday of the year. The
      ordinal is bounded by its scope: ±1..5 within a month, ±1..53 within a
      year. An nth weekday a scope does not have (a 53rd Monday in a year
      with 52) is no date that period, not some other weekday.
    * **Defaults from DTSTART**, applied only when nothing narrower is given:
      WEEKLY recurs on DTSTART's weekday; MONTHLY on its day of the month;
      YEARLY on its month and day, or on its day of the `BYMONTH` months. A
      YEARLY rule with `BYMONTHDAY` or `BYDAY` and no `BYMONTH` ranges over the
      whole year.
    * **Invalid dates are skipped**, not rolled over: `FREQ=YEARLY` from 29
      February recurs in leap years only, and `COUNT` counts real dates.
    * **`COUNT`, then `EXDATE`.** `COUNT` is counted from DTSTART, before
      `EXDATE` subtracts.
    * **`UNTIL` keeps its value type** (#2861). A date (`UNTIL=20261231`) is
      an inclusive date in the event's zone: an occurrence at any time that
      day is kept. A date-time is an inclusive *instant*: `…T000000Z` is UTC,
      and a floating `…T000000` is local time in the event's own zone,
      resolved the way an occurrence is (a DST gap shifts forward, an
      ambiguous time is the first), so an occurrence at exactly the `UNTIL`
      wall time is kept on a changeover day too. The zone is the one
      expansion already walks in, so no zone is stored with the rule.

  ## Known divergences from RFC 5545

    * **A nonexistent local time is shifted forward** past a DST gap; RFC
      5545 §3.3.10 says such an instance is ignored. See "Wall-clock, not
      UTC" for why.
    * **DTSTART is not emitted, or counted by `COUNT`, unless it matches the
      rule.** RFC 5545 §3.8.5.3 calls a non-matching DTSTART undefined, while
      §3.3.10 counts it as the first instance. This module follows
      python-dateutil and rrule.js; some clients (Google Calendar) show DTSTART
      as an extra instance.
  """

  use Gettext, backend: KilnCMSWeb.Gettext

  @default_max 200
  @hard_max 1_000

  @frequencies ~w(DAILY WEEKLY MONTHLY YEARLY)
  @weekdays %{"MO" => 1, "TU" => 2, "WE" => 3, "TH" => 4, "FR" => 5, "SA" => 6, "SU" => 7}

  @type t :: %__MODULE__{
          freq: :daily | :weekly | :monthly | :yearly,
          interval: pos_integer(),
          count: pos_integer() | nil,
          until: Date.t() | DateTime.t() | NaiveDateTime.t() | nil,
          by_day: [{integer() | nil, 1..7}],
          by_month_day: [integer()],
          by_month: [1..12],
          ex_dates: [Date.t()]
        }

  defstruct freq: :daily,
            interval: 1,
            count: nil,
            until: nil,
            by_day: [],
            by_month_day: [],
            by_month: [],
            ex_dates: []

  # See `engine_version/0`. Bump it with any change to what `expand/6` returns
  # for a rule `parse/1` accepts.
  @engine_version 4

  @doc "The default ceiling on how many occurrences a single expansion returns."
  @spec default_max() :: pos_integer()
  def default_max, do: @default_max

  @doc """
  The version of the expansion this module implements.

  `next_occurrence_at` is stored, and `KilnCMS.Events.Index` treats a stored
  future value (and a `nil`) as right by construction. That holds for one
  engine only: when expansion output changes for any rule `parse/1` accepts,
  every stored value computed by the old engine may be wrong, and nothing but
  a full pass revisits them. `KilnCMS.Events.BackfillWorker` keys its boot job
  on this number, so bumping it is what makes the first boot of a release
  recompute the archive.

  **Bump it whenever stored output can change:** an `expand/6` change for an
  accepted rule, and also a change to `KilnCMS.Events.Index`'s `@horizon_days`
  or `anchor/1`, which are the other inputs to the stored value. The golden
  checksum in `test/kiln_cms/events/recurrence_test.exs` fails when expansion
  output moves without a bump.
  """
  @spec engine_version() :: pos_integer()
  def engine_version, do: @engine_version

  @doc """
  Parse an RRULE string (optionally with a trailing `EXDATE=` part).

      "FREQ=WEEKLY;INTERVAL=2;BYDAY=TU;UNTIL=20260301"

  `{:ok, rule}` or `{:error, message}`. The message is shown to an editor, so it
  names what was wrong rather than saying "invalid", in the caller's locale.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(rrule) when is_binary(rrule) do
    rrule
    |> String.trim()
    |> String.upcase()
    |> String.replace_prefix("RRULE:", "")
    |> String.split(";", trim: true)
    |> Enum.reduce_while({:ok, %__MODULE__{}, false}, &apply_part/2)
    |> case do
      {:ok, _rule, false} ->
        {:error, dgettext("errors", "needs a FREQ (DAILY, WEEKLY, MONTHLY or YEARLY)")}

      {:ok, rule, true} ->
        validate(rule)

      {:error, message} ->
        {:error, message}
    end
  end

  def parse(_rrule), do: {:error, dgettext("errors", "must be a string")}

  @doc """
  Render a rule back to an RRULE string — what ICS and storage carry.

  `:until` picks `UNTIL`'s value type. Left out, `UNTIL` renders as it was
  parsed (a date as a date, a `Z` date-time in UTC, a floating date-time
  floating), which is what storage round-trips through `parse/1` (#2861).
  `:date` and `:datetime` force one type: RFC 5545 §3.3.10 requires `UNTIL` to
  match `DTSTART`'s value type, so a timed event's rule must render the
  datetime form (a date-only `UNTIL` against a DATE-TIME `DTSTART` is
  malformed) and an all-day event's rule the date form.

  The datetime form of a **date** `UNTIL` is the **last instant of that date in
  the event's zone**, in UTC, because that is how expansion reads it: an
  inclusive local date. A date-time `UNTIL` is already an instant and renders
  as that instant in UTC, a floating one resolved in the event's zone. So
  `until: :datetime` also needs `:time_zone`, a zone name, and raises
  `ArgumentError` without one (`nil` included) — a UTC default renders the end
  of the UTC day, which drops the last occurrence west of UTC and adds one east
  of it (#2751).

  The date form of a date-time `UNTIL` is the date that instant falls on in
  `:time_zone` (its UTC date without one): the last date whose local midnight,
  where an all-day occurrence starts, is inside the series.

  It is computed as local midnight of the next day, resolved by `to_utc/2`,
  minus one second. That is exact across DST: when midnight falls in a gap the
  result is the last real instant of the date, and when midnight repeats (a
  zone that falls back at 24:00) the first midnight is the end of the date —
  local 23:59:59 would be the first of two, and cut the second hour.

  A zone the database does not know falls back to the date form rather than
  raising (a `Z` date-time needs no zone and keeps its form): a public feed
  must not fail on one record, and a date `UNTIL` is what a lenient client
  reads best.
  """
  @spec to_rrule(t(), keyword()) :: String.t()
  def to_rrule(%__MODULE__{} = rule, opts \\ []) do
    [
      "FREQ=#{rule.freq |> to_string() |> String.upcase()}",
      rule.interval > 1 && "INTERVAL=#{rule.interval}",
      rule.count && "COUNT=#{rule.count}",
      rule.until && "UNTIL=#{render_until(rule.until, until_type(opts), opts)}",
      rule.by_month != [] && "BYMONTH=" <> Enum.join(rule.by_month, ","),
      rule.by_day != [] && "BYDAY=" <> Enum.map_join(rule.by_day, ",", &render_day/1),
      rule.by_month_day != [] && "BYMONTHDAY=" <> Enum.join(rule.by_month_day, ",")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(";")
  end

  defp until_type(opts) do
    case Keyword.get(opts, :until, :as_parsed) do
      # `is_binary/1`, not `Keyword.has_key?/2`: `time_zone: nil` (a record
      # whose zone was never set) would otherwise reach `to_utc/2`, fail to
      # resolve and fall back to the date form without a word.
      :datetime ->
        unless is_binary(Keyword.get(opts, :time_zone)),
          do: raise(ArgumentError, "to_rrule/2 with until: :datetime needs a :time_zone string")

        :datetime

      type ->
        type
    end
  end

  defp render_until(%Date{} = date, type, _opts) when type in [:as_parsed, :date],
    do: Calendar.strftime(date, "%Y%m%d")

  defp render_until(%Date{} = date, :datetime, opts) do
    midnight = date |> Date.add(1) |> NaiveDateTime.new!(~T[00:00:00])

    case to_utc(midnight, Keyword.fetch!(opts, :time_zone)) do
      {:ok, next_day} -> next_day |> DateTime.add(-1, :second) |> render_instant()
      :error -> render_until(date, :date, opts)
    end
  end

  defp render_until(%DateTime{} = instant, type, _opts) when type in [:as_parsed, :datetime],
    do: render_instant(instant)

  defp render_until(%NaiveDateTime{} = local, :as_parsed, _opts),
    do: Calendar.strftime(local, "%Y%m%dT%H%M%S")

  # Beside a TZID or UTC DTSTART, UNTIL must be UTC (RFC 5545 §3.3.10), so a
  # floating one is resolved in the event's zone exactly as expansion does.
  defp render_until(%NaiveDateTime{} = local, :datetime, opts) do
    case to_utc(local, Keyword.fetch!(opts, :time_zone)) do
      {:ok, instant} -> render_instant(instant)
      :error -> render_until(NaiveDateTime.to_date(local), :date, opts)
    end
  end

  defp render_until(%DateTime{} = instant, :date, opts) do
    with zone when is_binary(zone) <- Keyword.get(opts, :time_zone),
         {:ok, local} <- DateTime.shift_zone(instant, zone) do
      render_until(DateTime.to_date(local), :date, opts)
    else
      _no_zone -> render_until(DateTime.to_date(instant), :date, opts)
    end
  end

  defp render_until(%NaiveDateTime{} = local, :date, opts),
    do: render_until(NaiveDateTime.to_date(local), :date, opts)

  defp render_instant(instant),
    do: instant |> DateTime.truncate(:second) |> Calendar.strftime("%Y%m%dT%H%M%SZ")

  @doc """
  Occurrences of `rule` starting at `dtstart`, within `[from, until]`, in
  `time_zone`.

  `dtstart` is a `NaiveDateTime` — the event's *local* wall time, which is what
  a recurrence rule is written against. Returns UTC `DateTime`s, ascending.

  Options: `:max` (capped at #{@hard_max}), `:ex_dates`.

  The window and the cap are both real: expansion walks candidate dates from
  `dtstart` and stops at `until`, at `COUNT`, at the rule's own `UNTIL`, or at
  `:max`, whichever is reached first. A rule that would produce millions inside
  the window returns `:max` of them, not millions.
  """
  @spec expand(t(), NaiveDateTime.t(), String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          [DateTime.t()]
  def expand(%__MODULE__{} = rule, dtstart, time_zone, from, until, opts \\ []) do
    max = opts |> Keyword.get(:max, @default_max) |> min(@hard_max) |> max(0)
    ex_dates = MapSet.new(rule.ex_dates ++ Keyword.get(opts, :ex_dates, []))

    # The rule's own UNTIL and the caller's window are both ceilings; walking to
    # the earlier of them is what makes "until: 9999" cost nothing.
    # `+1` day on the window end, because candidate *dates* are local while
    # `until` is a UTC instant: in a zone ahead of UTC the local date can be a
    # day past the UTC date while the instant is still inside the window, and
    # the walk would stop one occurrence early. `in_window?/3` below does the
    # real filtering on instants, so the extra day costs one wasted candidate,
    # never an extra result. A date UNTIL is a local date already and needs no
    # such padding; a date-time one is padded the same way and cut on its
    # instant (`until_bound/2`).
    window_end = until |> DateTime.to_date() |> Date.add(1)
    {until_date, until_instant} = until_bound(rule.until, time_zone)
    stop_date = earliest_date(until_date, window_end)

    start_date = NaiveDateTime.to_date(dtstart)

    rule
    |> apply_defaults(start_date)
    |> candidate_dates(start_date, stop_date)
    # COUNT is counted from the series start, not from the window — an occurrence
    # before `from` still consumes one, or a window into the middle of a
    # `COUNT=10` series would report ten more.
    #
    # And it is counted BEFORE the exclusions: RFC 5545 §3.8.5.1 generates the
    # set from the RRULE, COUNT included, and subtracts EXDATE from *that*.
    # Rejecting first silently backfills each cancelled date with an extra one
    # at the tail, so `COUNT=10` with one EXDATE gave Kiln ten occurrences and
    # every subscribed client nine — a date the site advertises and the
    # calendar does not have.
    |> take_count(rule.count)
    |> Stream.reject(&MapSet.member?(ex_dates, &1))
    |> Stream.map(&at_local_time(&1, NaiveDateTime.to_time(dtstart), time_zone))
    |> Stream.reject(&is_nil/1)
    |> Stream.filter(&until_ok?(&1, until_instant))
    |> Stream.filter(&in_window?(&1, from, until))
    |> Enum.take(max)
  end

  @doc """
  The next occurrence at or after `from`, or `nil`.

  A one-call wrapper over `expand/6` with a bounded look-ahead, for "when is
  this on next?" — the question a listing sorts by.
  """
  @spec next_occurrence(t(), NaiveDateTime.t(), String.t(), DateTime.t(), keyword()) ::
          DateTime.t() | nil
  def next_occurrence(rule, dtstart, time_zone, from, opts \\ []) do
    horizon = Keyword.get(opts, :horizon_days, 400)
    until = DateTime.add(from, horizon * 86_400, :second)

    rule
    |> expand(dtstart, time_zone, from, until, max: 1)
    |> List.first()
  end

  # RFC 5545 defaults an unspecified BY* part from DTSTART (§3.3.10, and the
  # §3.8.5.3 notes): a WEEKLY rule with no BYDAY recurs on DTSTART's weekday; a
  # MONTHLY rule with neither BYDAY nor BYMONTHDAY on DTSTART's day of the
  # month; a YEARLY rule with no BYMONTH, BYMONTHDAY or BYDAY on DTSTART's
  # month and day, and one with BYMONTH alone on DTSTART's day of those months.
  #
  # A YEARLY rule with BYMONTHDAY or BYDAY but no BYMONTH gets NO month default:
  # it ranges over the whole year (`BYMONTHDAY=1` is twelve dates a year,
  # `BYDAY=TU` fifty-two), as python-dateutil, rrule.js and libical expand it.
  #
  # Applied here rather than at parse time because the rule alone does not know
  # its start — and a rule stored without those parts should keep meaning "the
  # same weekday/day as this event" if the event is later moved.
  defp apply_defaults(%{freq: :weekly, by_day: []} = rule, start_date),
    do: %{rule | by_day: [{nil, Date.day_of_week(start_date)}]}

  defp apply_defaults(%{freq: :monthly, by_day: [], by_month_day: []} = rule, start_date),
    do: %{rule | by_month_day: [start_date.day]}

  defp apply_defaults(
         %{freq: :yearly, by_month: [], by_day: [], by_month_day: []} = rule,
         start_date
       ),
       do: %{rule | by_month: [start_date.month], by_month_day: [start_date.day]}

  defp apply_defaults(%{freq: :yearly, by_day: [], by_month_day: []} = rule, start_date),
    do: %{rule | by_month_day: [start_date.day]}

  defp apply_defaults(rule, _start_date), do: rule

  # ── parsing ───────────────────────────────────────────────────────────────

  defp apply_part(part, {:ok, rule, seen_freq?}) do
    case String.split(part, "=", parts: 2) do
      [key, value] ->
        put_part(rule, seen_freq?, key, value)

      _other ->
        {:halt, {:error, dgettext("errors", "couldn't read %{part}", part: inspect(part))}}
    end
  end

  defp put_part(rule, _seen, "FREQ", value) when value in @frequencies,
    do:
      {:cont,
       {:ok, %{rule | freq: value |> String.downcase() |> String.to_existing_atom()}, true}}

  defp put_part(_rule, _seen, "FREQ", value),
    do:
      {:halt,
       {:error,
        dgettext("errors", "FREQ %{value} isn't supported — use DAILY, WEEKLY, MONTHLY or YEARLY",
          value: value
        )}}

  defp put_part(rule, seen, "INTERVAL", value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:cont, {:ok, %{rule | interval: n}, seen}}
      _other -> {:halt, {:error, dgettext("errors", "INTERVAL must be a positive whole number")}}
    end
  end

  defp put_part(rule, seen, "COUNT", value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:cont, {:ok, %{rule | count: n}, seen}}
      _other -> {:halt, {:error, dgettext("errors", "COUNT must be a positive whole number")}}
    end
  end

  defp put_part(rule, seen, "UNTIL", value) do
    case parse_until(value) do
      {:ok, until} -> {:cont, {:ok, %{rule | until: until}, seen}}
      :error -> {:halt, {:error, dgettext("errors", "UNTIL must be a date like 20260301")}}
    end
  end

  defp put_part(rule, seen, "BYDAY", value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn day, {:ok, acc} ->
      case parse_day(day) do
        {:ok, parsed} ->
          {:cont, {:ok, [parsed | acc]}}

        :error ->
          {:halt,
           {:error,
            dgettext("errors", "BYDAY %{value} isn't a weekday like TU or 2TU", value: day)}}
      end
    end)
    |> case do
      {:ok, days} -> {:cont, {:ok, %{rule | by_day: Enum.reverse(days)}, seen}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp put_part(rule, seen, "BYMONTHDAY", value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn day, {:ok, acc} ->
      case Integer.parse(day) do
        {n, ""} when n in -31..31 and n != 0 ->
          {:cont, {:ok, [n | acc]}}

        _other ->
          {:halt,
           {:error,
            dgettext("errors", "BYMONTHDAY %{value} must be 1..31 or -1..-31", value: day)}}
      end
    end)
    |> case do
      {:ok, days} -> {:cont, {:ok, %{rule | by_month_day: Enum.reverse(days)}, seen}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp put_part(rule, seen, "BYMONTH", value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn month, {:ok, acc} ->
      case Integer.parse(month) do
        {n, ""} when n in 1..12 ->
          {:cont, {:ok, [n | acc]}}

        _other ->
          {:halt, {:error, dgettext("errors", "BYMONTH %{value} must be 1..12", value: month)}}
      end
    end)
    |> case do
      {:ok, months} -> {:cont, {:ok, %{rule | by_month: Enum.reverse(months)}, seen}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp put_part(rule, seen, "EXDATE", value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn date, {:ok, acc} ->
      case parse_date(date) do
        {:ok, parsed} ->
          {:cont, {:ok, [parsed | acc]}}

        :error ->
          {:halt,
           {:error,
            dgettext("errors", "EXDATE %{value} must be a date like 20260301", value: date)}}
      end
    end)
    |> case do
      {:ok, dates} -> {:cont, {:ok, %{rule | ex_dates: Enum.reverse(dates)}, seen}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  # Rejected, not ignored. A rule quietly reinterpreted gives an editor a
  # calendar that is wrong in a way nothing surfaces — far worse than a form
  # error at the moment they typed it.
  defp put_part(_rule, _seen, key, _value)
       when key in ~w(BYSETPOS BYWEEKNO BYYEARDAY BYHOUR BYMINUTE BYSECOND),
       do: {:halt, {:error, dgettext("errors", "%{part} isn't supported", part: key)}}

  # Expansion walks Monday-start weeks (`Date.day_of_week/1`'s default), so MO is
  # the only week start this module actually honours. Any other value changes
  # which fortnight an `INTERVAL=2;BYDAY=SU` occurrence lands in, so it is
  # refused rather than accepted and ignored — the one part that was silently
  # reinterpreted in a module whose whole thesis is that none are.
  defp put_part(rule, seen, "WKST", "MO"), do: {:cont, {:ok, rule, seen}}

  defp put_part(_rule, _seen, "WKST", value),
    do:
      {:halt,
       {:error,
        dgettext("errors", "WKST=%{value} isn't supported — weeks start on Monday", value: value)}}

  defp put_part(_rule, _seen, key, _value),
    do: {:halt, {:error, dgettext("errors", "%{part} isn't a known rule part", part: key)}}

  defp validate(%{count: count, until: until}) when not is_nil(count) and not is_nil(until),
    do: {:error, dgettext("errors", "use COUNT or UNTIL, not both")}

  # `Enum.any?` over the whole list, not a match on its head: `BYDAY=MO,2TU`
  # slipped through a head-only check, then expanded as "every Tuesday" while
  # `to_rrule/1` re-emitted the ordinal a client would reject.
  defp validate(%{freq: freq, by_day: by_day} = rule)
       when freq not in [:monthly, :yearly] do
    if Enum.any?(by_day, fn {ordinal, _weekday} -> not is_nil(ordinal) end) do
      {:error, dgettext("errors", "an ordinal BYDAY like 2TU only works with MONTHLY or YEARLY")}
    else
      validate_ignored(rule)
    end
  end

  defp validate(rule) do
    with :ok <- validate_ordinals(rule), do: validate_ignored(rule)
  end

  # The ordinal's bound depends on its scope (`ordinal_scopes/2`): the nth
  # weekday of a month is at most the 5th, of a year the 53rd. It is checked
  # here, once the whole rule is read, because FREQ and BYMONTH can come
  # after BYDAY in the rule text. `0TU` has no meaning in any scope.
  #
  # The year scope widened from ±1..5 to ±1..53 with engine 4 (#2863). A rule
  # saved with such an ordinal does not parse on an older release, so rolling
  # back past it turns that event into a one-off (`FieldTypes.Recurrence.rule/1`
  # answers nil on a parse failure).
  defp validate_ordinals(%{by_day: by_day} = rule) do
    scope = ordinal_scope(rule)
    bound = if scope == :year, do: 53, else: 5

    case Enum.find(by_day, fn {n, _weekday} -> not is_nil(n) and (n == 0 or abs(n) > bound) end) do
      nil ->
        :ok

      day ->
        {:error, ordinal_message(scope, render_day(day))}
    end
  end

  defp ordinal_scope(%{freq: :yearly, by_month: []}), do: :year
  defp ordinal_scope(%{freq: :yearly}), do: :year_month
  defp ordinal_scope(_rule), do: :month

  defp ordinal_message(:year, day) do
    dgettext(
      "errors",
      "BYDAY %{value}: the number before the weekday must be 1..53 or -1..-53 in a yearly rule without BYMONTH",
      value: day
    )
  end

  defp ordinal_message(:year_month, day) do
    dgettext(
      "errors",
      "BYDAY %{value}: the number before the weekday must be 1..5 or -1..-5 in a yearly rule with BYMONTH",
      value: day
    )
  end

  defp ordinal_message(:month, day) do
    dgettext(
      "errors",
      "BYDAY %{value}: the number before the weekday must be 1..5 or -1..-5 in a monthly rule",
      value: day
    )
  end

  # A part the chosen frequency does not read is a part that would be *silently
  # reinterpreted*: `FREQ=DAILY;BYDAY=MO,WE,FR` expanded to every day here while
  # `to_rrule/1` handed the subscriber's client Mon/Wed/Fri. Two different
  # calendars from one saved rule, with nothing to tell an editor.
  defp validate_ignored(%{freq: :daily, by_day: [_ | _]}),
    do: {:error, dgettext("errors", "BYDAY isn't supported with FREQ=DAILY — use FREQ=WEEKLY")}

  defp validate_ignored(%{freq: :daily, by_month_day: [_ | _]}),
    do:
      {:error,
       dgettext("errors", "BYMONTHDAY isn't supported with FREQ=DAILY — use FREQ=MONTHLY")}

  defp validate_ignored(%{freq: :weekly, by_month_day: [_ | _]}),
    do:
      {:error,
       dgettext("errors", "BYMONTHDAY isn't supported with FREQ=WEEKLY — use FREQ=MONTHLY")}

  defp validate_ignored(rule), do: {:ok, rule}

  # The ordinal's range is checked in `validate_ordinals/1`, once FREQ and
  # BYMONTH are known. `0TU` and an out-of-range `-6TU` used to reach
  # `Enum.at/2`, whose *negative* indexing counts from the end — so `-6TU` in a
  # four-Tuesday month silently became the third Tuesday, and `0TU` made the
  # event vanish from every surface.
  defp parse_day(day) do
    case Regex.run(~r/\A(-?\d{1,2})?(MO|TU|WE|TH|FR|SA|SU)\z/, day) do
      [_, "", code] -> {:ok, {nil, @weekdays[code]}}
      [_, ordinal, code] -> {:ok, {String.to_integer(ordinal), @weekdays[code]}}
      [_, code] -> {:ok, {nil, @weekdays[code]}}
      _other -> :error
    end
  end

  # UNTIL keeps its value type (#2861): `20260301T120000Z` is a UTC instant and
  # `20260301T120000` a local time in the event's zone, read at expansion. Cut
  # to its date, a date-time UNTIL ended the series a day early east of UTC and
  # a day late west of it, against every client reading the same rule.
  #
  # Anything else with a date in front (`20260301T1200Z`) is still read as that
  # date, as it always was: refusing it now would turn a rule that saved before
  # into a form error.
  defp parse_until(value) do
    case Regex.run(~r/\A(\d{8})T(\d{2})(\d{2})(\d{2})(Z?)\z/, value) do
      [_, date, h, m, s, zulu] -> until_datetime(date, h, m, s, zulu) || parse_date(value)
      nil -> parse_date(value)
    end
  end

  defp until_datetime(date, h, m, s, zulu) do
    with {:ok, date} <- parse_date(date),
         {:ok, time} <-
           Time.new(String.to_integer(h), String.to_integer(m), String.to_integer(s)) do
      local = NaiveDateTime.new!(date, time)
      {:ok, if(zulu == "Z", do: DateTime.from_naive!(local, "Etc/UTC"), else: local)}
    else
      _invalid -> nil
    end
  end

  # `20260301` and `20260301T120000Z` both appear in the wild; for EXDATE only
  # the date part matters, since it is compared against candidate dates.
  defp parse_date(value) do
    case Regex.run(~r/\A(\d{4})(\d{2})(\d{2})/, value) do
      # `Date.new/3` answers `{:error, :invalid_date}`, not `:error`, so a real
      # calendar impossibility (`20260230`) has to be collapsed here. Leaving it
      # raw made every caller's `:error` clause miss and turned a named form
      # error into a `CaseClauseError` 500 — on a per-keystroke validate.
      [_, y, m, d] ->
        case Date.new(String.to_integer(y), String.to_integer(m), String.to_integer(d)) do
          {:ok, date} -> {:ok, date}
          {:error, _reason} -> :error
        end

      _other ->
        :error
    end
  end

  defp render_day({nil, weekday}), do: weekday_code(weekday)
  defp render_day({ordinal, weekday}), do: "#{ordinal}#{weekday_code(weekday)}"

  defp weekday_code(number) do
    Enum.find_value(@weekdays, fn {code, n} -> n == number && code end)
  end

  # ── expansion ─────────────────────────────────────────────────────────────

  # Candidate dates as a lazy stream. Each frequency steps by whole calendar
  # units — months and years via `Date.shift/2` so "the 31st, monthly" behaves
  # like a calendar rather than like 30-day arithmetic.
  #
  # `stop_date` is never nil: every entry point takes a window, and the rule's
  # own `UNTIL` can only bring that end *forward*. An unbounded stream here
  # would be an infinite one for `FREQ=DAILY` with no `UNTIL`, so the absence of
  # a nil case is the bound, not an oversight.
  defp candidate_dates(rule, start_date, stop_date) do
    rule
    |> period_starts(start_date)
    |> Stream.take_while(&(Date.compare(&1, stop_date) != :gt))
    |> Stream.flat_map(&dates_in_period(rule, &1))
    |> Stream.filter(&(Date.compare(&1, start_date) != :lt))
    |> Stream.take_while(&(Date.compare(&1, stop_date) != :gt))
  end

  defp period_starts(%{freq: :daily, interval: n}, start_date),
    do: Stream.iterate(start_date, &Date.add(&1, n))

  defp period_starts(%{freq: :weekly, interval: n}, start_date) do
    # From the start of the week containing dtstart, so BYDAY entries earlier in
    # the week than dtstart still fall in the right week.
    week_start = Date.add(start_date, -(Date.day_of_week(start_date) - 1))
    Stream.iterate(week_start, &Date.add(&1, 7 * n))
  end

  defp period_starts(%{freq: :monthly, interval: n}, start_date),
    do: Stream.iterate(Date.beginning_of_month(start_date), &Date.shift(&1, month: n))

  # A calendar year from DTSTART's year, not a month: BYMONTH, BYMONTHDAY and
  # BYDAY range over the whole year (#2750). Anchoring on DTSTART's month made
  # `BYMONTH=3,9` from March produce March only, and `BYMONTH=6` from January
  # produce nothing at all.
  defp period_starts(%{freq: :yearly, interval: n}, start_date),
    do: Stream.iterate(Date.new!(start_date.year, 1, 1), &Date.shift(&1, year: n))

  # BYMONTH limits every frequency. DAILY and WEEKLY used to ignore it while
  # `to_rrule/2` handed it to every subscribed client, so `FREQ=DAILY;BYMONTH=6`
  # was every day here and June only in a calendar.
  defp dates_in_period(%{freq: :daily} = rule, date),
    do: Enum.filter([date], &month_ok?(rule, &1))

  # `Enum.uniq/1`: `BYDAY=MO,MO` names one date a week, not two. Emitting it
  # twice made `COUNT=4` four instances on two Mondays, where a client (which
  # reads BYDAY as a set) shows four Mondays.
  defp dates_in_period(%{freq: :weekly, by_day: days} = rule, week_start) do
    days
    |> Enum.map(fn {_ordinal, weekday} -> Date.add(week_start, weekday - 1) end)
    |> Enum.uniq()
    |> Enum.filter(&month_ok?(rule, &1))
    |> Enum.sort(Date)
  end

  # MONTHLY and YEARLY: one filter over the days of the period (a month, or a
  # year), every BY* part a limit that a day must pass. That is RFC 5545's
  # reading for every combination this module accepts — in particular BYDAY
  # *limits* when BYMONTHDAY is present, so "Friday the 13th"
  # (`BYDAY=FR;BYMONTHDAY=13`) is the intersection, not every Friday plus every
  # 13th. The cost is bounded by the period: at most 366 checks a year.
  defp dates_in_period(%{freq: freq} = rule, period_start) when freq in [:monthly, :yearly] do
    days = period_days(freq, period_start)
    ordinals = ordinal_dates(rule, days)
    plain = for {nil, weekday} <- rule.by_day, into: MapSet.new(), do: weekday

    Enum.filter(days, fn date ->
      month_ok?(rule, date) and month_day_ok?(rule, date) and
        day_ok?(rule, date, plain, ordinals)
    end)
  end

  defp period_days(:monthly, start),
    do: Enum.to_list(Date.range(start, Date.end_of_month(start)))

  defp period_days(:yearly, start),
    do: Enum.to_list(Date.range(start, Date.new!(start.year, 12, 31)))

  defp month_ok?(%{by_month: []}, _date), do: true
  defp month_ok?(%{by_month: months}, date), do: date.month in months

  # A negative BYMONTHDAY counts from the end of the month: -1 is the last day.
  # A day a month does not have (`30` in February) simply matches nothing — RFC
  # 5545 ignores an invalid date rather than rolling it over.
  defp month_day_ok?(%{by_month_day: []}, _date), do: true

  defp month_day_ok?(%{by_month_day: month_days}, date) do
    from_end = date.day - Date.days_in_month(date) - 1
    date.day in month_days or from_end in month_days
  end

  defp day_ok?(%{by_day: []}, _date, _plain, _ordinals), do: true

  defp day_ok?(_rule, date, plain, ordinals),
    do: Date.day_of_week(date) in plain or MapSet.member?(ordinals, date)

  # The dates an ordinal BYDAY (`2TU`, `-1FR`) picks in this period. The nth
  # weekday is counted within each MONTH for MONTHLY, and for YEARLY with
  # BYMONTH; within the YEAR for YEARLY without BYMONTH (RFC 5545 §3.3.10), so
  # `FREQ=YEARLY;BYDAY=-1FR` is the last Friday of December, not of every month.
  defp ordinal_dates(rule, days) do
    case for {n, weekday} <- rule.by_day, not is_nil(n), do: {n, weekday} do
      [] ->
        MapSet.new()

      entries ->
        for scope <- ordinal_scopes(rule, days),
            {n, weekday} <- entries,
            date <- nth_weekday(scope, n, weekday),
            into: MapSet.new(),
            do: date
    end
  end

  defp ordinal_scopes(%{freq: :yearly, by_month: []}, days), do: [days]
  defp ordinal_scopes(_rule, days), do: Enum.chunk_by(days, & &1.month)

  # `Enum.at/2` only after the range check: the parser bounds the ordinal to
  # its scope's ±5 or ±53, and a fifth Tuesday a month does not have (or a
  # 53rd Monday a year does not have) is no date, not some other weekday
  # counted from the other end.
  defp nth_weekday(scope, n, weekday) do
    matching = Enum.filter(scope, &(Date.day_of_week(&1) == weekday))
    index = if n > 0, do: n - 1, else: length(matching) + n

    if index in 0..(length(matching) - 1)//1,
      do: [Enum.at(matching, index)],
      else: []
  end

  # The whole point of carrying a zone: build the local wall time, then convert.
  defp at_local_time(date, time, time_zone) do
    with {:ok, naive} <- NaiveDateTime.new(date, time),
         {:ok, utc} <- resolve_local(naive, time_zone) do
      utc
    else
      _other -> nil
    end
  end

  @doc """
  A local wall time in `time_zone`, as a UTC instant.

  Public because it is the **one** definition of how this codebase resolves a
  DST gap and a DST ambiguity — `KilnCMS.Events.to_utc/2` delegates here rather
  than keeping a second copy. A range and its recurrences disagreeing about what
  "01:30" meant is the bug that would cause.
  """
  @spec to_utc(NaiveDateTime.t(), String.t()) :: {:ok, DateTime.t()} | :error
  def to_utc(naive, time_zone), do: resolve_local(naive, time_zone)

  defp resolve_local(naive, time_zone) do
    case DateTime.from_naive(naive, time_zone) do
      {:ok, dt} ->
        {:ok, DateTime.shift_zone!(dt, "Etc/UTC")}

      # Autumn back: this local time happens twice. The FIRST is the event —
      # "the meeting is at 01:30" means the first one, and taking the later
      # silently moves it an hour.
      {:ambiguous, first, _second} ->
        {:ok, DateTime.shift_zone!(first, "Etc/UTC")}

      # Spring forward: this local time does not exist. Shift past the gap
      # rather than drop the occurrence — an editor with a weekly 01:30 slot
      # expects 52 of them, not 51.
      {:gap, _just_before, just_after} ->
        {:ok, DateTime.shift_zone!(just_after, "Etc/UTC")}

      {:error, _reason} ->
        :error
    end
  end

  defp take_count(stream, nil), do: stream
  defp take_count(stream, count), do: Stream.take(stream, count)

  defp in_window?(datetime, from, until) do
    DateTime.compare(datetime, from) != :lt and DateTime.compare(datetime, until) != :gt
  end

  # `{last candidate date, last instant}` for the rule's UNTIL. A date bounds
  # the walk and needs no instant. A date-time bounds the walk at the local
  # date it falls on, plus a day for the same reason the window end is padded,
  # and its instant makes the exact cut. A floating one that cannot be resolved
  # (a zone the database does not know) is only its date: `at_local_time/3`
  # resolves no occurrence in that zone either.
  defp until_bound(nil, _time_zone), do: {nil, nil}
  defp until_bound(%Date{} = date, _time_zone), do: {date, nil}

  defp until_bound(%NaiveDateTime{} = local, time_zone) do
    case resolve_local(local, time_zone) do
      {:ok, instant} -> until_bound(instant, time_zone)
      :error -> {NaiveDateTime.to_date(local), nil}
    end
  end

  defp until_bound(%DateTime{} = instant, time_zone) do
    local_date =
      case DateTime.shift_zone(instant, time_zone) do
        {:ok, local} -> DateTime.to_date(local)
        {:error, _reason} -> DateTime.to_date(instant)
      end

    {Date.add(local_date, 1), instant}
  end

  defp until_ok?(_datetime, nil), do: true
  defp until_ok?(datetime, until), do: DateTime.compare(datetime, until) != :gt

  defp earliest_date(nil, window_end), do: window_end

  defp earliest_date(rule_until, window_end) do
    if Date.compare(rule_until, window_end) == :lt, do: rule_until, else: window_end
  end
end
