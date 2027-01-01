defmodule KilnCMS.CMS.FieldTypes.BusinessHours.Summary do
  @moduledoc """
  Business hours as one line, in the reader's language: "Mon–Fri 9–5, closed
  Sat–Sun". The content editor shows it above the days, as they are typed, and
  the version history shows it for a saved value.

  Days that follow each other with the same hours are read together. English
  uses a 12-hour clock and leaves out "am" and "pm" only for a day that runs
  from morning, 7 or later, to an earlier-looking afternoon hour ("9–5"), where
  nothing else can be meant ("6–2" could be a bar's evening), and says them once
  for hours in one half of the day ("1–5 pm") unless they start at 7 pm or later
  ("8–10 pm" could open in the morning); other languages use
  the 24-hour clock. `BusinessHours.Parser` reads these lines back, so the two
  keep the same rule.

  It reads whatever it is given, a half-typed value included: a day whose times
  do not add up reads "check Tue".

  Core internals, not part of the overlay contract.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpenNow

  @doc "The line for `value`, or `nil` when it says nothing yet."
  @spec line(term()) :: String.t() | nil
  def line(value) when is_map(value) and not is_struct(value) do
    case days(value) ++ extras(value) do
      [] -> nil
      parts -> parts |> Enum.join(", ") |> capitalize()
    end
  end

  def line(_value), do: nil

  @doc "What `value` says of `day` alone, worded as in the line: `closed Mon`."
  @spec day_line(map(), String.t()) :: String.t()
  def day_line(value, day), do: phrase(day_hours(value, day), short(day))

  # `String.capitalize/1` would lower the rest, day names included.
  defp capitalize(line) do
    {first, rest} = String.split_at(line, 1)
    String.upcase(first) <> rest
  end

  defp days(value) do
    hours = Enum.map(BusinessHours.days(), &{&1, day_hours(value, &1)})

    # A week with no times at all is nobody's opening hours yet, not a place
    # that never opens.
    if Enum.all?(hours, fn {_day, hours} -> hours == :closed end) do
      []
    else
      hours
      |> Enum.chunk_by(&elem(&1, 1))
      |> Enum.map(fn [{_day, hours} | _] = run -> phrase(hours, days_text(run)) end)
    end
  end

  defp day_hours(value, day) do
    case BusinessHours.day_state(value, day) do
      state when state in [:closed, :incomplete] ->
        state

      state ->
        {opens, closes, breaks} = BusinessHours.day_times(value, day)
        {state, opens, closes, breaks}
    end
  end

  defp phrase(:closed, days), do: gettext("closed %{days}", days: days)
  defp phrase(:incomplete, days), do: gettext("check %{days}", days: days)

  defp phrase({state, opens, closes, breaks}, days) do
    times =
      if state == :all_day,
        do: gettext("open all day"),
        else: period(opens, closes)

    case breaks do
      [] ->
        gettext("%{days} %{times}", days: days, times: times)

      breaks ->
        # The closed times inside a day, after its opening hours.
        gettext("%{days} %{times} (closed %{breaks})",
          days: days,
          times: times,
          breaks: Enum.map_join(breaks, ", ", fn {from, to} -> period(from, to) end)
        )
    end
  end

  defp days_text(run) when length(run) == 7, do: gettext("every day")
  defp days_text([{day, _hours}]), do: short(day)

  defp days_text([{first, _hours} | _] = run) do
    {last, _hours} = List.last(run)
    "#{short(first)}–#{short(last)}"
  end

  defp short("mon"), do: gettext("Mon")
  defp short("tue"), do: gettext("Tue")
  defp short("wed"), do: gettext("Wed")
  defp short("thu"), do: gettext("Thu")
  defp short("fri"), do: gettext("Fri")
  defp short("sat"), do: gettext("Sat")
  defp short("sun"), do: gettext("Sun")

  defp extras(value) do
    appointment =
      if value["by_appointment"] in [true, "true"],
        do: [gettext("by appointment only")],
        else: []

    appointment ++ special(value)
  end

  # One just added and still blank is not a date yet.
  defp special(value) do
    case Enum.count(BusinessHours.special(value), &(BusinessHours.special_state(&1) != :blank)) do
      0 -> []
      count -> [ngettext("%{count} special date", "%{count} special dates", count)]
    end
  end

  @doc """
  A special date or range and its hours: "closed 2026-12-25 (Christmas Day)".
  The dates are as stored, so they read the same in every language.
  """
  @spec special_text(map()) :: String.t()
  def special_text(%{} = entry) do
    dates =
      ["date", "through"]
      |> Enum.map(&entry[&1])
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.join(" – ")

    hours =
      case BusinessHours.special_state(entry) do
        :closed -> :closed
        state when state in [:blank, :incomplete] -> :incomplete
        _open -> day_hours(entry, nil)
      end

    note = entry["note"]
    phrase(hours, dates) <> if(is_binary(note) and note != "", do: " (#{note})", else: "")
  end

  @doc """
  What `OpenNow.at/2` said of `now`, for a reader: "Open now, until 5 pm", "On a
  break, reopens 1 pm", "Closed now, opens Mon 9 am". `nil` when it is not known.
  """
  @spec open_now(OpenNow.t(), DateTime.t()) :: String.t() | nil
  def open_now(%OpenNow{changes_at: nil} = answer, _now) do
    case answer do
      %{status: :unknown} -> nil
      %{status: :open} -> gettext("Open now")
      %{status: :by_appointment} -> gettext("Open now by appointment only")
      %{reason: :special_date} -> gettext("Closed today, a special date")
      %{status: :closed} -> gettext("Closed now")
    end
  end

  def open_now(%OpenNow{changes_at: changes_at} = answer, now) do
    time = moment(changes_at, now)

    case answer do
      %{closing_soon: true} ->
        gettext("Closing soon, at %{time}", time: time)

      %{status: :open} ->
        gettext("Open now, until %{time}", time: time)

      %{status: :by_appointment} ->
        gettext("Open now by appointment only, until %{time}", time: time)

      %{reason: :break} ->
        gettext("On a break, reopens %{time}", time: time)

      %{reason: :special_date} ->
        gettext("Closed today, a special date, opens %{time}", time: time)

      %{status: :closed} ->
        gettext("Closed now, opens %{time}", time: time)
    end
  end

  # The day is said only when it is not today, and as a date once a weekday
  # could be either of two.
  defp moment(then, now) do
    today = now |> DateTime.shift_zone!(then.time_zone) |> DateTime.to_date()
    date = DateTime.to_date(then)
    minute = then.hour * 60 + then.minute

    case Date.diff(date, today) do
      0 -> time(minute)
      1 when minute == 0 -> gettext("midnight")
      days when days in 1..6 -> "#{weekday(date)} #{time(minute)}"
      _later -> "#{Date.to_iso8601(date)} #{time(minute)}"
    end
  end

  defp weekday(date), do: BusinessHours.days() |> Enum.at(Date.day_of_week(date) - 1) |> short()

  defp time(minute),
    do: if(twelve_hour?(), do: "#{clock(minute)} #{half(minute)}", else: clock24(minute))

  # "9–5", "1–5 pm", "9 pm–5 am".
  defp period(from, to) do
    if twelve_hour?() do
      case {half(from), half(to)} do
        {:am, :pm} when rem(to, 720) < from and from >= 420 and to >= 780 ->
          "#{clock(from)}–#{clock(to)}"

        {same, same} when from < to and (same == :am or from < 1140) ->
          "#{clock(from)}–#{clock(to)} #{same}"

        {first, last} ->
          "#{clock(from)} #{first}–#{clock(to)} #{last}"
      end
    else
      "#{clock24(from)}–#{clock24(to)}"
    end
  end

  defp twelve_hour?, do: Gettext.get_locale(KilnCMSWeb.Gettext) == "en"

  defp half(minute), do: if(minute < 720, do: :am, else: :pm)

  defp clock(minute) do
    hour = if rem(div(minute, 60), 12) == 0, do: 12, else: rem(div(minute, 60), 12)

    case rem(minute, 60) do
      0 -> "#{hour}"
      rest -> "#{hour}:#{pad(rest)}"
    end
  end

  defp clock24(minute), do: "#{pad(div(minute, 60))}:#{pad(rem(minute, 60))}"

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
