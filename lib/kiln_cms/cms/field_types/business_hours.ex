defmodule KilnCMS.CMS.FieldTypes.BusinessHours do
  @moduledoc """
  A **business hours** custom field: a place's weekly opening hours, with one
  break a day, a "by appointment only" mark and a note.

      %{
        "mon_opens" => "09:00", "mon_closes" => "17:00",
        "mon_break_from" => "12:00", "mon_break_to" => "13:00",
        "fri_opens" => "18:00", "fri_closes" => "02:00",
        "by_appointment" => true,
        "note" => "Closed on public holidays"
      }

  The value is one flat object keyed by part, as every composite type's is,
  with only the parts that are set. A field of any content type may hold it, and
  so may a row of a repeating group or an item of a flexible field, so a list of
  locations can each have their own hours.

  ## Rules

    * Days are `mon` to `sun`. A day with no times is **closed**.
    * Times are `"HH:MM"` on a 24-hour clock, in the place's own local time.
      The value names no time zone. `H:MM` and `HH:MM:SS` are accepted; seconds
      are dropped.
    * A closing time **earlier than** the opening time is on the next day
      (`18:00` to `02:00`). The editor says so beside the day, because it is
      also what a mistyped closing time looks like.
    * A closing time of `"00:00"` is midnight at the end of the day, and `00:00`
      to `00:00` is open all day. `"24:00"` is accepted and stored as `"00:00"`
      (`<input type="time">` cannot hold `24:00`). Any other pair of equal times
      is refused.
    * A break splits the day in two, and lies strictly between opening and
      closing.
    * `by_appointment` is present only when true, `note` (at most 200
      characters, one line) only when set. Either is a value on its own, with no
      times.
    * Any other key is refused, so an API client's `mon_open` is an error and
      not a day silently closed.

  Accepted input is the editor's part map, or a map from an API client with atom
  or string keys.

  The value is served through GraphQL as the generic JSON value. It is neither
  filterable (other than for presence) nor sortable. A `searchable` flag indexes
  the note only. Schema.org `openingHoursSpecification` output, more than one
  break a day and dated exceptions are not implemented.
  """
  use Kiln.FieldType
  use Gettext, backend: KilnCMSWeb.Gettext

  @days ~w(mon tue wed thu fri sat sun)
  @time_parts ~w(opens closes break_from break_to)
  @time_keys for day <- @days, part <- @time_parts, do: "#{day}_#{part}"
  @keys @time_keys ++ ~w(by_appointment note)
  @note_max 200
  @truthy ~w(true 1 on yes)
  @falsy ~w(false 0 off no)

  @doc "The days' key prefixes, Monday first."
  @spec days() :: [String.t()]
  def days, do: @days

  @doc "A day's name, in the reader's language."
  @spec day_name(String.t()) :: String.t()
  def day_name("mon"), do: gettext("Monday")
  def day_name("tue"), do: gettext("Tuesday")
  def day_name("wed"), do: gettext("Wednesday")
  def day_name("thu"), do: gettext("Thursday")
  def day_name("fri"), do: gettext("Friday")
  def day_name("sat"), do: gettext("Saturday")
  def day_name("sun"), do: gettext("Sunday")

  @impl Kiln.FieldType
  def label, do: "Business hours"

  @impl Kiln.FieldType
  def description do
    gettext(
      "Opening and closing times for each day of the week, with a break, a note and a by-appointment mark. For a shop, an office or a clinic, or for each location in a repeating group. Cannot be filtered or sorted."
    )
  end

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :json

  @impl Kiln.FieldType
  def json_schema(_definition) do
    time = %{
      "type" => "string",
      "pattern" => "^([01][0-9]|2[0-3]):[0-5][0-9]$",
      "description" => "Local time, HH:MM on a 24-hour clock."
    }

    %{
      "type" => ["object", "null"],
      "description" =>
        "Weekly opening hours. A day with no times is closed; a closing time not after the opening time is on the next day.",
      "properties" =>
        @time_keys
        |> Map.new(&{&1, time})
        |> Map.put("by_appointment", %{"type" => "boolean"})
        |> Map.put("note", %{"type" => "string", "minLength" => 1, "maxLength" => @note_max}),
      "additionalProperties" => false
    }
  end

  # Every label names its day: it is the control's accessible name, where the
  # editor's grid shows the day and the column once.
  @impl Kiln.FieldType
  def input_parts(_definition) do
    times =
      for day <- @days, part <- @time_parts do
        %{
          key: "#{day}_#{part}",
          label: part_label(part, day_name(day)),
          type: "time",
          required?: false
        }
      end

    times ++
      [
        %{
          key: "by_appointment",
          label: gettext("By appointment only"),
          type: "checkbox",
          required?: false
        },
        %{
          key: "note",
          label: gettext("Note"),
          type: "text",
          required?: false,
          attrs: %{maxlength: @note_max},
          help: gettext("For example: closed on public holidays.")
        }
      ]
  end

  defp part_label("opens", day), do: gettext("%{day} opens", day: day)
  defp part_label("closes", day), do: gettext("%{day} closes", day: day)
  defp part_label("break_from", day), do: gettext("%{day} break starts", day: day)
  defp part_label("break_to", day), do: gettext("%{day} break ends", day: day)

  @doc """
  What the times of `day` in `value` (as stored, or as typed so far) amount to:
  `:closed`, `:open`, `:overnight` (it closes the next day), `:all_day`, or
  `:incomplete` when they are not a whole day's hours.
  """
  @spec day_state(term(), String.t()) :: :closed | :open | :overnight | :all_day | :incomplete
  def day_state(value, day) when is_map(value) and not is_struct(value) do
    case times(value, day) do
      {:ok, [nil, nil, nil, nil]} -> :closed
      {:ok, times} -> if check(times, day) == :ok, do: open_state(times), else: :incomplete
      :error -> :incomplete
    end
  end

  def day_state(_value, _day), do: :closed

  defp open_state([0, 0 | _break]), do: :all_day
  defp open_state([opens, closes | _]) when closes != 0 and closes < opens, do: :overnight
  defp open_state(_times), do: :open

  @doc "`value` with the four times of `from` copied to each of `days`, blanks included."
  @spec copy_day(term(), String.t(), [String.t()]) :: map()
  def copy_day(value, from, days) do
    value = if is_map(value) and not is_struct(value), do: value, else: %{}

    for day <- days, part <- @time_parts, reduce: value do
      acc -> Map.put(acc, "#{day}_#{part}", Map.get(value, "#{from}_#{part}") || "")
    end
  end

  @doc "`value` with no times on `day`: closed."
  @spec clear_day(term(), String.t()) :: map()
  def clear_day(value, day) do
    value = if is_map(value) and not is_struct(value), do: value, else: %{}
    Enum.reduce(@time_parts, value, &Map.put(&2, "#{day}_#{&1}", ""))
  end

  @impl Kiln.FieldType
  def cast(value, _definition) when is_map(value) and not is_struct(value) do
    with {:ok, parts} <- parts(value),
         {:ok, hours} <- hours(parts),
         {:ok, by_appointment} <- by_appointment(Map.get(parts, "by_appointment")),
         {:ok, note} <- note(Map.get(parts, "note")) do
      case hours |> Map.merge(by_appointment) |> Map.merge(note) do
        empty when empty == %{} -> {:error, dgettext("errors", "needs the hours of a day")}
        hours -> {:ok, hours}
      end
    end
  end

  def cast(_value, _definition),
    do: {:error, dgettext("errors", "must be opening hours by day, such as mon_opens")}

  defp parts(map) do
    parts = Map.new(map, fn {key, value} -> {key_name(key), value} end)

    if Map.keys(parts) -- @keys == [],
      do: {:ok, parts},
      else:
        {:error,
         dgettext(
           "errors",
           "may only have opens, closes, break_from and break_to for each day (mon_opens to sun_break_to), by_appointment and note"
         )}
  end

  defp key_name(key) when is_binary(key), do: key
  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(_key), do: :invalid

  defp hours(parts) do
    Enum.reduce_while(@days, {:ok, %{}}, fn day, {:ok, acc} ->
      with {:ok, times} <- day_times(parts, day),
           :ok <- check(times, day_name(day)) do
        {:cont, {:ok, Map.merge(acc, stored(day, times))}}
      else
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp stored(day, times) do
    for {part, minute} <- Enum.zip(@time_parts, times),
        minute != nil,
        into: %{},
        do: {"#{day}_#{part}", format(minute)}
  end

  defp day_times(parts, day) do
    with :error <- times(parts, day) do
      {:error,
       dgettext("errors", "%{day}: times must be a time of day such as 09:30", day: day_name(day))}
    end
  end

  # A day's four times in `@time_parts` order, in minutes after midnight, nil
  # for a blank one.
  defp times(parts, day) do
    times = Enum.map(@time_parts, &minute(Map.get(parts, "#{day}_#{&1}")))
    if :error in times, do: :error, else: {:ok, times}
  end

  defp check([nil, nil, nil, nil], _day), do: :ok

  defp check([nil, nil, _from, _to], day),
    do:
      {:error,
       dgettext("errors", "%{day}: a break needs an opening and a closing time", day: day)}

  defp check([opens, closes, _from, _to], day) when is_nil(opens) or is_nil(closes),
    do: {:error, dgettext("errors", "%{day}: needs both an opening and a closing time", day: day)}

  defp check([same, same, _from, _to], day) when same != 0,
    do:
      {:error,
       dgettext("errors", "%{day}: opening and closing time must not be the same", day: day)}

  defp check([_opens, _closes, nil, nil], _day), do: :ok

  defp check([_opens, _closes, from, to], day) when is_nil(from) or is_nil(to),
    do: {:error, dgettext("errors", "%{day}: a break needs both a start and an end", day: day)}

  # The times on one line from the opening on, so a day that closes after
  # midnight is checked as any other.
  defp check([opens, closes, from, to], day) do
    after_opening = fn minute -> Integer.mod(minute - opens, 1440) end
    length = if closes == opens, do: 1440, else: after_opening.(closes)

    if 0 < after_opening.(from) and after_opening.(from) < after_opening.(to) and
         after_opening.(to) < length,
       do: :ok,
       else:
         {:error,
          dgettext("errors", "%{day}: the break must be between opening and closing time",
            day: day
          )}
  end

  defp minute(nil), do: nil

  defp minute(value) when is_binary(value) do
    case {String.trim(value),
          Regex.run(~r/\A([0-9]{1,2}):([0-5][0-9])(?::[0-5][0-9])?\z/, String.trim(value))} do
      {"", _none} -> nil
      {_text, [_, "24", "00"]} -> 0
      {_text, [_, hour, minute]} -> minute(String.to_integer(hour), String.to_integer(minute))
      {_text, nil} -> :error
    end
  end

  defp minute(_value), do: :error

  defp minute(hour, minute) when hour < 24, do: hour * 60 + minute
  defp minute(_hour, _minute), do: :error

  defp format(minute), do: pad(div(minute, 60)) <> ":" <> pad(rem(minute, 60))
  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  defp by_appointment(value) when value in [nil, false], do: {:ok, %{}}
  defp by_appointment(true), do: {:ok, %{"by_appointment" => true}}

  defp by_appointment(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      yes when yes in @truthy -> by_appointment(true)
      no when no in ["" | @falsy] -> {:ok, %{}}
      _other -> by_appointment(:invalid)
    end
  end

  defp by_appointment(_value),
    do: {:error, dgettext("errors", "by appointment must be true or false")}

  defp note(nil), do: {:ok, %{}}

  defp note(value) when is_binary(value) do
    note = String.trim(value)

    cond do
      note == "" ->
        {:ok, %{}}

      # Bytes first, so a huge string is not walked to be refused.
      byte_size(note) > @note_max * 16 or String.length(note) > @note_max ->
        {:error, dgettext("errors", "note is too long (at most %{max})", max: @note_max)}

      Regex.match?(~r/[[:cntrl:]\x{2028}\x{2029}]/u, note) ->
        {:error, dgettext("errors", "note must be a single line")}

      true ->
        {:ok, %{"note" => note}}
    end
  end

  defp note(_value), do: {:error, dgettext("errors", "note must be text")}
end
