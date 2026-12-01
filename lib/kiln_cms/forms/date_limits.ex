defmodule KilnCMS.Forms.DateLimits do
  @moduledoc """
  The optional limits on a form's `:date`, `:time` and `:datetime` fields: no
  past dates, an earliest and latest date, an earliest and latest time of day,
  and a slot length in minutes.

  | Limit | `:date` | `:time` | `:datetime` |
  | --- | --- | --- | --- |
  | `no_past`, `earliest_date`, `latest_date` | yes | no | yes |
  | `earliest_time`, `latest_time`, `slot_minutes` | no | yes | yes |

  `KilnCMS.CMS.Validations.FormFieldConfig` refuses a limit its type doesn't
  take. Both ends of a range are allowed values. A datetime meets its date and
  time limits separately, so its hours apply every day.

  `check/3` decides, whatever the client sent. `input_attrs/2` gives the
  browser's own input what HTML can express of the same limits, and never
  less room than `check/3` does.

  ## "The past"

  A form value has no time zone, so "now" needs one: the form's `time_zone`,
  else the deployment's (`KilnCMS.Events.default_time_zone/0`). Only `no_past`
  uses it. A date must be today or later, and a datetime the current minute or
  later. A time alone has no day, so it can't be in the past.

  ## Slots

  Slots count from `earliest_time` (midnight when unset) and start again each
  day. A slot length must divide a day (`valid_slot?/1`): the browser counts a
  datetime's steps across midnight, so with any other length its slots would
  drift from the server's. The browser counts from the input's `min`, or its
  `value` when it has no `min`, so an input with slots always has a `min`.
  """

  alias KilnCMS.Events

  @date_attrs [:no_past, :earliest_date, :latest_date]
  @time_attrs [:earliest_time, :latest_time, :slot_minutes]
  @attributes @date_attrs ++ @time_attrs
  @types [:date, :time, :datetime]

  @day_minutes 24 * 60
  @midnight ~T[00:00:00]
  @last_minute ~T[23:59:00]

  # The first date a browser's date inputs can hold, for an input that needs
  # a `min` only to count its slots from.
  @first_date ~D[0001-01-01]

  # `check/3` builds the refusals from these and `error_detail/1` parses them
  # back, so the translated sentence can't drift from the JSON API's English.
  @in_past "must not be in the past"
  @date_min "must be on or after "
  @date_max "must be on or before "
  @time_min "must be no earlier than "
  @time_max "must be no later than "
  @slot "must be a time every "
  @slot_from " minutes from "

  @typedoc "A refusal `error_detail/1` recognizes."
  @type detail ::
          :in_past
          | {:date_min | :date_max | :time_min | :time_max, String.t()}
          | {:slot, minutes :: String.t(), from :: String.t()}

  @doc "Every limit's attribute on `KilnCMS.CMS.FormField`."
  @spec attributes() :: [atom()]
  def attributes, do: @attributes

  @doc "The limits a field of `type` can have."
  @spec attributes(atom()) :: [atom()]
  def attributes(:date), do: @date_attrs
  def attributes(:time), do: @time_attrs
  def attributes(:datetime), do: @attributes
  def attributes(_type), do: []

  @doc "Whether `minutes` can be a slot length: a whole part of a day."
  @spec valid_slot?(term()) :: boolean()
  def valid_slot?(minutes),
    do:
      is_integer(minutes) and minutes in 1..@day_minutes and
        rem(@day_minutes, minutes) == 0

  @doc "The time zone `no_past` uses on `form`."
  @spec time_zone(map() | nil) :: String.t()
  def time_zone(%{time_zone: zone}) when is_binary(zone) do
    # A zone the database has since lost can't decide what day it is.
    if Events.known_time_zone?(zone), do: zone, else: Events.default_time_zone()
  end

  def time_zone(_form), do: Events.default_time_zone()

  @doc "The wall-clock time at `now` in `form`'s time zone, to the minute."
  @spec local_now(map() | nil, DateTime.t()) :: NaiveDateTime.t()
  def local_now(form, now \\ DateTime.utc_now()) do
    local =
      case DateTime.shift_zone(now, time_zone(form)) do
        {:ok, local} -> local
        {:error, _reason} -> now
      end

    %{DateTime.to_naive(local) | second: 0, microsecond: {0, 0}}
  end

  @doc """
  Check `value`, already in the form `KilnCMS.Forms.submit/3` stores it in
  (`2026-12-01`, `14:30`, `2026-12-01T14:30`), against `field`'s limits at
  `now` (`local_now/2`). Any other type passes.
  """
  @spec check(map(), term(), NaiveDateTime.t()) :: :ok | {:error, String.t()}
  def check(%{field_type: :date} = field, value, now) do
    date = Date.from_iso8601!(value)

    with :ok <- check_date(field, date) do
      check_past(field, Date.compare(date, NaiveDateTime.to_date(now)))
    end
  end

  def check(%{field_type: :time} = field, value, _now),
    do: check_time(field, Time.from_iso8601!(value <> ":00"))

  def check(%{field_type: :datetime} = field, value, now) do
    datetime = NaiveDateTime.from_iso8601!(value <> ":00")

    with :ok <- check_date(field, NaiveDateTime.to_date(datetime)),
         :ok <- check_time(field, NaiveDateTime.to_time(datetime)) do
      check_past(field, NaiveDateTime.compare(datetime, now))
    end
  end

  def check(_field, _value, _now), do: :ok

  defp check_past(field, :lt) do
    if no_past?(field), do: {:error, @in_past}, else: :ok
  end

  defp check_past(_field, _order), do: :ok

  defp check_date(field, date) do
    earliest = limit(field, :earliest_date)
    latest = limit(field, :latest_date)

    cond do
      earliest && Date.before?(date, earliest) -> {:error, @date_min <> text(earliest)}
      latest && Date.after?(date, latest) -> {:error, @date_max <> text(latest)}
      true -> :ok
    end
  end

  defp check_time(field, time) do
    earliest = limit(field, :earliest_time)
    latest = limit(field, :latest_time)

    cond do
      earliest && Time.before?(time, earliest) -> {:error, @time_min <> text(earliest)}
      latest && Time.after?(time, latest) -> {:error, @time_max <> text(latest)}
      true -> check_slot(limit(field, :slot_minutes), earliest || @midnight, time)
    end
  end

  defp check_slot(nil, _from, _time), do: :ok

  defp check_slot(minutes, from, time) do
    if rem(Time.diff(time, from, :minute), minutes) == 0,
      do: :ok,
      else: {:error, @slot <> "#{minutes}" <> @slot_from <> text(from)}
  end

  @doc """
  Parse a refusal from `check/3` back into its kind and values, or `nil` for
  any other message. `KilnCMS.Forms.error_detail/1` is the caller to use.
  """
  @spec error_detail(String.t()) :: detail() | nil
  def error_detail(@in_past), do: :in_past
  def error_detail(@date_min <> date) when date != "", do: {:date_min, date}
  def error_detail(@date_max <> date) when date != "", do: {:date_max, date}
  def error_detail(@time_min <> time) when time != "", do: {:time_min, time}
  def error_detail(@time_max <> time) when time != "", do: {:time_max, time}

  def error_detail(@slot <> rest) do
    case String.split(rest, @slot_from) do
      [minutes, from] when minutes != "" and from != "" -> {:slot, minutes, from}
      _other -> nil
    end
  end

  def error_detail(_message), do: nil

  @doc """
  The `min`, `max` and `step` of `field`'s native input at `now`, `nil` for
  each one it doesn't need, and for every other type.

  A `datetime-local` input has no daily hours, so it gets the outer edges:
  the first day's earliest time and the last day's latest. With `no_past`,
  `min` is the start of today and never the current minute, which would shift
  its slots. So a page kept in a cache has a `min` that is at most too early.
  """
  @spec input_attrs(map(), NaiveDateTime.t()) :: %{
          min: String.t() | nil,
          max: String.t() | nil,
          step: pos_integer() | nil
        }
  def input_attrs(%{field_type: type} = field, now) when type in @types do
    slot = type != :date && limit(field, :slot_minutes)

    %{
      min: input_min(type, field, first_date(field, now), slot),
      max: input_max(type, field),
      step: if(slot, do: slot * 60)
    }
  end

  def input_attrs(_field, _now), do: %{min: nil, max: nil, step: nil}

  defp input_min(:date, _field, first, _slot), do: first && text(first)

  defp input_min(:time, field, _first, slot) do
    time = limit(field, :earliest_time) || (slot && @midnight)
    if time, do: text(time)
  end

  defp input_min(:datetime, field, first, slot) do
    date = first || (slot && @first_date)
    if date, do: text(date) <> "T" <> text(limit(field, :earliest_time) || @midnight)
  end

  defp input_max(:date, field), do: field |> limit(:latest_date) |> optional_text()
  defp input_max(:time, field), do: field |> limit(:latest_time) |> optional_text()

  defp input_max(:datetime, field) do
    if date = limit(field, :latest_date),
      do: text(date) <> "T" <> text(limit(field, :latest_time) || @last_minute)
  end

  # The later of `earliest_date` and, with `no_past`, today.
  defp first_date(field, now) do
    today = if no_past?(field), do: NaiveDateTime.to_date(now)

    [limit(field, :earliest_date), today]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(Date, fn -> nil end)
  end

  @doc """
  `field`'s limits for the headless schema, with the time zone `no_past` uses
  on `form`, or `nil` when it has none. Today's date is left out, so a cached
  schema can't go stale.
  """
  @spec schema(map(), map()) :: map() | nil
  def schema(%{field_type: type} = field, form) when type in @types do
    if limited?(field) do
      %{
        no_past: no_past?(field),
        earliest_date: field |> limit(:earliest_date) |> optional_text(),
        latest_date: field |> limit(:latest_date) |> optional_text(),
        earliest_time: field |> limit(:earliest_time) |> optional_text(),
        latest_time: field |> limit(:latest_time) |> optional_text(),
        slot_minutes: limit(field, :slot_minutes),
        time_zone: time_zone(form)
      }
    end
  end

  def schema(_field, _form), do: nil

  @doc "Whether `field` refuses past dates."
  @spec no_past?(map()) :: boolean()
  def no_past?(%{field_type: type} = field) when type in [:date, :datetime],
    do: Map.get(field, :no_past) == true

  def no_past?(_field), do: false

  defp limited?(field),
    do: no_past?(field) or Enum.any?(@attributes -- [:no_past], &limit(field, &1))

  # Only a limit the type takes counts, whatever the row holds.
  defp limit(%{field_type: type} = field, name) do
    if name in attributes(type), do: Map.get(field, name)
  end

  @doc "A limit as text, as the browser's inputs write it: `2026-12-01`, `09:00`."
  @spec text(Date.t() | Time.t()) :: String.t()
  def text(%Date{} = date), do: Date.to_iso8601(date)
  def text(%Time{} = time), do: Calendar.strftime(time, "%H:%M")

  defp optional_text(nil), do: nil
  defp optional_text(value), do: text(value)
end
