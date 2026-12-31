defmodule KilnCMS.CMS.FieldTypes.BusinessHours do
  @moduledoc """
  A **business hours** custom field: a place's weekly opening hours, with up to
  three breaks a day, a "by appointment only" mark and a note.

      %{
        "mon_opens" => "09:00", "mon_closes" => "17:00",
        "mon_break_from" => "12:00", "mon_break_to" => "13:00",
        "mon_break_2_from" => "15:00", "mon_break_2_to" => "15:15",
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
    * A break lies strictly between opening and closing. A day has at most
      three (`break_*`, `break_2_*`, `break_3_*`), given in any order and stored
      in the order they come after opening, with no number left out. Between two
      breaks the place is open, so they neither overlap nor touch. A break with
      neither time is no break.
    * `by_appointment` is present only when true, `note` (at most 200
      characters, one line) only when set. Either is a value on its own, with no
      times.
    * Any other key is refused, so an API client's `mon_open` is an error and
      not a day silently closed.

  Accepted input is the editor's part map, or a map from an API client with atom
  or string keys.

  The value is served through GraphQL as the generic JSON value. It is neither
  filterable (other than for presence) nor sortable. A `searchable` flag indexes
  the note only. Schema.org `openingHoursSpecification` output and dated
  exceptions are not implemented.
  """
  use Kiln.FieldType
  use Gettext, backend: KilnCMSWeb.Gettext

  @days ~w(mon tue wed thu fri sat sun)
  @break_parts [
    {"break_from", "break_to"},
    {"break_2_from", "break_2_to"},
    {"break_3_from", "break_3_to"}
  ]
  @time_parts ~w(opens closes) ++ Enum.flat_map(@break_parts, &Tuple.to_list/1)
  @time_keys for day <- @days, part <- @time_parts, do: "#{day}_#{part}"
  @keys @time_keys ++ ~w(by_appointment note)
  @note_max 200
  @truthy ~w(true 1 on yes)
  @falsy ~w(false 0 off no)

  @typedoc """
  Whose times to look at in a map: a day of `days/0`, whose keys start with it
  (`mon_opens`), or nil for a map that holds one day's times alone (`opens`).
  """
  @type day :: String.t() | nil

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

  for {{from, to}, number} <- Enum.with_index(@break_parts, 1), number > 1 do
    defp part_label(unquote(from), day),
      do: gettext("%{day} break %{number} starts", day: day, number: unquote(number))

    defp part_label(unquote(to), day),
      do: gettext("%{day} break %{number} ends", day: day, number: unquote(number))
  end

  @doc """
  What the times of `day` in `value` (as stored, or as typed so far) amount to:
  `:closed`, `:open`, `:overnight` (it closes the next day), `:all_day`, or
  `:incomplete` when they are not a whole day's hours.
  """
  @spec day_state(term(), day()) :: :closed | :open | :overnight | :all_day | :incomplete
  def day_state(value, day) when is_map(value) and not is_struct(value) do
    case times(value, day) do
      {:ok, {nil, nil, []}} -> :closed
      {:ok, times} -> if check(times, "") == :ok, do: open_state(times), else: :incomplete
      :error -> :incomplete
    end
  end

  def day_state(_value, _day), do: :closed

  defp open_state({0, 0, _breaks}), do: :all_day
  defp open_state({opens, closes, _}) when closes != 0 and closes < opens, do: :overnight
  defp open_state(_times), do: :open

  @doc "`value` with the times of `from` copied to each of `days`, blanks included."
  @spec copy_day(term(), String.t(), [String.t()]) :: map()
  def copy_day(value, from, days) do
    value = to_map(value)
    breaks = value |> typed_breaks(from) |> Enum.reject(&blank_break?/1)

    for day <- days, reduce: value do
      acc ->
        acc
        |> Map.put(key(day, "opens"), typed(value, from, "opens"))
        |> Map.put(key(day, "closes"), typed(value, from, "closes"))
        |> put_breaks(day, breaks)
    end
  end

  @doc "`value` with no times on `day`: closed."
  @spec clear_day(term(), day()) :: map()
  def clear_day(value, day) do
    value
    |> to_map()
    |> Map.put(key(day, "opens"), "")
    |> Map.put(key(day, "closes"), "")
    |> put_breaks(day, [])
  end

  @doc """
  The numbers of the breaks `day` has a place for in `value`, as stored or as
  typed so far. The first is always there; the others are while their keys are,
  so one just added counts before it has a time.
  """
  @spec break_numbers(term(), day()) :: [1..3, ...]
  def break_numbers(value, day) do
    value = to_map(value)

    for {{from, to}, number} <- Enum.with_index(@break_parts, 1),
        number == 1 or is_map_key(value, key(day, from)) or is_map_key(value, key(day, to)),
        do: number
  end

  @doc "`value` with one more, blank break on `day`, unless it has three."
  @spec add_break(term(), day()) :: map()
  def add_break(value, day) do
    value = to_map(value)
    breaks = typed_breaks(value, day)

    if length(breaks) < length(@break_parts),
      do: put_breaks(value, day, breaks ++ [{"", ""}]),
      else: value
  end

  @doc "`value` without break `number` of `day`; the later ones move up."
  @spec remove_break(term(), day(), pos_integer()) :: map()
  def remove_break(value, day, number) do
    value = to_map(value)

    case Enum.find_index(break_numbers(value, day), &(&1 == number)) do
      nil -> value
      index -> put_breaks(value, day, value |> typed_breaks(day) |> List.delete_at(index))
    end
  end

  @doc """
  Whether saving `value` moves the breaks of one of `days`: a blank one is
  dropped, and the rest are put in order.
  """
  @spec moves_breaks?(term(), [day()]) :: boolean()
  def moves_breaks?(value, days \\ @days) do
    value = to_map(value)

    Enum.any?(days, fn day ->
      breaks = for {from, to} <- typed_breaks(value, day), do: {minute(from), minute(to)}

      case times(value, day) do
        {:ok, {opens, _closes, set}} -> breaks not in [[{nil, nil}], in_order(set, opens)]
        :error -> false
      end
    end)
  end

  defp to_map(value) when is_map(value) and not is_struct(value), do: value
  defp to_map(_value), do: %{}

  defp key(nil, part), do: part
  defp key(day, part), do: "#{day}_#{part}"

  defp typed(value, day, part), do: Map.get(value, key(day, part)) || ""

  defp typed_breaks(value, day) do
    for number <- break_numbers(value, day) do
      {from, to} = Enum.at(@break_parts, number - 1)
      {typed(value, day, from), typed(value, day, to)}
    end
  end

  defp blank_break?({from, to}), do: minute(from) == nil and minute(to) == nil

  # The first break keeps its keys when there is none, as its inputs are always
  # there; the others only have them while they have a place.
  defp put_breaks(value, day, breaks) do
    breaks = if breaks == [], do: [{"", ""}], else: breaks
    keys = for {from, to} <- @break_parts, part <- [from, to], do: key(day, part)

    for {{from, to}, {starts, ends}} <- Enum.zip(@break_parts, breaks),
        reduce: Map.drop(value, keys) do
      acc -> acc |> Map.put(key(day, from), starts) |> Map.put(key(day, to), ends)
    end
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
           "may only have opens, closes and up to three breaks (break_from, break_to, break_2_from to break_3_to) for each day (mon_opens to sun_break_3_to), by_appointment and note"
         )}
  end

  defp key_name(key) when is_binary(key), do: key
  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(_key), do: :invalid

  defp hours(parts) do
    Enum.reduce_while(@days, {:ok, %{}}, fn day, {:ok, acc} ->
      case day_hours(parts, day, day_name(day)) do
        {:ok, hours} -> {:cont, {:ok, Map.merge(acc, hours)}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  # One day's times in `parts`, checked and as they are stored, under the keys
  # they came under. `name` is what an error calls the day.
  defp day_hours(parts, day, name) do
    with {:ok, times} <- times(parts, day),
         :ok <- check(times, name) do
      {:ok, stored(times, day)}
    else
      :error ->
        {:error,
         dgettext("errors", "%{day}: times must be a time of day such as 09:30", day: name)}

      {:error, _message} = error ->
        error
    end
  end

  defp stored({opens, closes, breaks}, day) do
    breaks = breaks |> in_order(opens) |> Enum.flat_map(&Tuple.to_list/1)

    for {part, minute} <- Enum.zip(@time_parts, [opens, closes | breaks]),
        minute != nil,
        into: %{},
        do: {key(day, part), format(minute)}
  end

  # A day's opening and closing time and its breaks as given, in minutes after
  # midnight, nil for a blank time. A break with neither time is left out.
  defp times(parts, day) do
    times = Enum.map(@time_parts, &minute(Map.get(parts, key(day, &1))))

    if :error in times do
      :error
    else
      [opens, closes | breaks] = times

      breaks =
        for [from, to] <- Enum.chunk_every(breaks, 2), from != nil or to != nil, do: {from, to}

      {:ok, {opens, closes, breaks}}
    end
  end

  defp check({nil, nil, []}, _day), do: :ok

  defp check({nil, nil, _breaks}, day),
    do:
      {:error,
       dgettext("errors", "%{day}: a break needs an opening and a closing time", day: day)}

  defp check({opens, closes, _breaks}, day) when is_nil(opens) or is_nil(closes),
    do: {:error, dgettext("errors", "%{day}: needs both an opening and a closing time", day: day)}

  defp check({same, same, _breaks}, day) when same != 0,
    do:
      {:error,
       dgettext("errors", "%{day}: opening and closing time must not be the same", day: day)}

  defp check({opens, closes, breaks}, day) do
    length = if closes == opens, do: 1440, else: since(closes, opens)

    cond do
      Enum.any?(breaks, fn {from, to} -> from == nil or to == nil end) ->
        {:error, dgettext("errors", "%{day}: a break needs both a start and an end", day: day)}

      not Enum.all?(breaks, &within?(&1, opens, length)) ->
        {:error,
         dgettext("errors", "%{day}: the break must be between opening and closing time",
           day: day
         )}

      not apart?(in_order(breaks, opens), opens) ->
        {:error,
         dgettext("errors", "%{day}: breaks must not overlap or follow on from each other",
           day: day
         )}

      true ->
        :ok
    end
  end

  defp within?({from, to}, opens, length) do
    0 < since(from, opens) and since(from, opens) < since(to, opens) and since(to, opens) < length
  end

  defp apart?(breaks, opens) do
    breaks
    |> Enum.zip(Enum.drop(breaks, 1))
    |> Enum.all?(fn {{_from, to}, {next, _to}} -> since(to, opens) < since(next, opens) end)
  end

  # The times on one line from the opening on, so a day that closes after
  # midnight is checked, and its breaks ordered, as any other's.
  defp since(minute, opens), do: Integer.mod(minute - opens, 1440)

  defp in_order(breaks, opens) when is_integer(opens),
    do: Enum.sort_by(breaks, fn {from, _to} -> from && since(from, opens) end)

  defp in_order(breaks, _no_opening), do: breaks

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
