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
        "note" => "Ring the bell",
        "special" => [
          %{"date" => "2026-12-31", "opens" => "09:00", "closes" => "13:00"},
          %{"date" => "2027-08-02", "through" => "2027-08-15", "closed" => true}
        ],
        "time_zone" => "Europe/London"
      }

  The value is one object keyed by part, as every composite type's is, with only
  the parts that are set. A field of any content type may hold it, and
  so may a row of a repeating group or an item of a flexible field, so a list of
  locations can each have their own hours.

  ## Rules

    * Days are `mon` to `sun`. A day with no times is **closed**.
    * Times are `"HH:MM"` on a 24-hour clock, in the place's own local time.
      `H:MM` and `HH:MM:SS` are accepted; seconds are dropped.
    * `time_zone` is the place's IANA time zone, present only when set. Nothing
      fills it in: without one, what the time is there is not known. It is no
      value on its own.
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
    * `special` holds the dates with hours of their own, such as a public
      holiday: at most 60, each date once, stored in date order. An entry has a
      `date` (`"YYYY-MM-DD"`) and either `closed` (true) or `opens` and `closes`
      with up to three breaks, by the same rules as a day's. It may have a
      `note`. Those hours replace the weekday's completely. An entry with
      nothing in it is dropped, a date that has passed is kept, and the list is
      absent when empty.
    * An entry with `through`, a later date, is a range: it holds for each day
      from `date` to `through`, both included, at most 366 days on. Ranges do not
      overlap. A single date inside one, its first day included, wins for that
      day. A blank `through` is refused, and only nil or no key makes an entry one
      day.
    * Any other key is refused, so an API client's `mon_open` is an error and
      not a day silently closed.

  Accepted input is the editor's part map, or a map from an API client with atom
  or string keys.

  The value is served through GraphQL as the generic JSON value. It is neither
  filterable (other than for presence) nor sortable. A `searchable` flag indexes
  the notes only. Public pages carry the hours as schema.org
  `openingHoursSpecification` (`KilnCMS.Firing.Places`).
  """
  use Kiln.FieldType
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Events

  @days ~w(mon tue wed thu fri sat sun)
  @break_parts [
    {"break_from", "break_to"},
    {"break_2_from", "break_2_to"},
    {"break_3_from", "break_3_to"}
  ]
  @time_parts ~w(opens closes) ++ Enum.flat_map(@break_parts, &Tuple.to_list/1)
  @time_keys for day <- @days, part <- @time_parts, do: "#{day}_#{part}"
  @keys @time_keys ++ ~w(by_appointment note special time_zone)
  @special_keys ~w(date through closed note) ++ @time_parts
  @special_max 60
  @range_max 366
  # The longest zone name there is has 32 characters.
  @time_zone_max 64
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
      "Opening and closing times for each day of the week, with breaks, special dates such as public holidays, a note and a by-appointment mark. For a shop, an office or a clinic, or for each location in a repeating group. Cannot be filtered or sorted."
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
        |> Map.put("note", note_schema())
        |> Map.put("special", special_schema(time))
        |> Map.put("time_zone", %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => @time_zone_max,
          "description" =>
            "The place's IANA time zone, such as Europe/London. Without it, the zone is not known."
        }),
      "additionalProperties" => false
    }
  end

  defp note_schema, do: %{"type" => "string", "minLength" => 1, "maxLength" => @note_max}

  # One object, and not a `oneOf` of a closed and an open date: the Swift export
  # has no type for a union of plain objects, and would give raw JSON.
  defp special_schema(time) do
    date = %{
      "type" => "string",
      "format" => "date",
      "pattern" => "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"
    }

    %{
      "type" => "array",
      "description" =>
        "Dates and ranges of dates with hours of their own, in date order. They replace the weekday's hours; a single date wins over a range it is in.",
      "minItems" => 1,
      "maxItems" => @special_max,
      "items" => %{
        "type" => "object",
        "description" =>
          "Either closed is true and there are no times, or opens and closes are set.",
        "properties" =>
          @time_parts
          |> Map.new(&{&1, time})
          |> Map.put("date", date)
          |> Map.put(
            "through",
            Map.put(date, "description", "The last day of a range that starts on date.")
          )
          |> Map.put("closed", %{"type" => "boolean", "description" => "Closed all day."})
          |> Map.put("note", note_schema()),
        "required" => ["date"],
        "additionalProperties" => false
      }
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
          help: gettext("For example: ring the bell for the first floor.")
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

  @doc """
  The times of `day` in `value` in minutes after midnight, its breaks in order,
  or nil for a day that is closed or does not add up (`day_state/2`).
  """
  @spec day_times(term(), day()) ::
          {non_neg_integer(), non_neg_integer(), [{non_neg_integer(), non_neg_integer()}]} | nil
  def day_times(value, day) do
    if day_state(value, day) not in [:closed, :incomplete] do
      {:ok, {opens, closes, breaks}} = times(value, day)
      {opens, closes, in_order(breaks, opens)}
    end
  end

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

  @doc """
  Whether every key of `value`, and of its special dates, is one this release
  knows. A reader that is not sure must not state the hours: a key it cannot
  read may say the place is closed.
  """
  @spec known_keys?(map()) :: boolean()
  def known_keys?(value) do
    Map.keys(value) -- @keys == [] and
      Enum.all?(special(value), &(Map.keys(&1) -- @special_keys == []))
  end

  @doc "The most special dates a value holds."
  @spec special_max() :: pos_integer()
  def special_max, do: @special_max

  @doc "The most characters a note holds."
  @spec note_max() :: pos_integer()
  def note_max, do: @note_max

  @doc "The special dates of `value`, as stored or as typed so far."
  @spec special(term()) :: [map()]
  def special(%{"special" => entries}) when is_list(entries),
    do: Enum.map(entries, &if(is_map(&1) and not is_struct(&1), do: &1, else: %{}))

  def special(_value), do: []

  @doc "`value` with a blank special date at the end, or `:error` when it is full."
  @spec add_special(term()) :: {:ok, map()} | :error
  def add_special(value) do
    entries = special(value)

    if length(entries) < @special_max,
      do: {:ok, Map.put(to_map(value), "special", entries ++ [%{"date" => ""}])},
      else: :error
  end

  @doc "`value` without the special date at `index`, or `:error` when there is none."
  @spec remove_special(term(), integer()) :: {:ok, map()} | :error
  def remove_special(value, index) do
    entries = special(value)

    if index in 0..(length(entries) - 1)//1,
      do: {:ok, Map.put(value, "special", List.delete_at(entries, index))},
      else: :error
  end

  @doc "`value` with the special date at `index` changed by `fun`, or `:error` when there is none."
  @spec update_special(term(), integer(), (map() -> map())) :: {:ok, map()} | :error
  def update_special(value, index, fun) do
    entries = special(value)

    if index in 0..(length(entries) - 1)//1,
      do: {:ok, Map.put(value, "special", List.update_at(entries, index, fun))},
      else: :error
  end

  @doc """
  `value` with a place for the last day of the special date at `index`, blank,
  or `:error` when there is no such date or it has one.

  Blank is not stored (`cast/2` refuses it): a range is one only once its last
  day is known.
  """
  @spec add_through(term(), integer()) :: {:ok, map()} | :error
  def add_through(value, index),
    do: change_through(value, index, false, &Map.put(&1, "through", ""))

  @doc """
  `value` with the special date at `index` on its first day alone, or `:error`
  when there is no such date or it has no last day.
  """
  @spec remove_through(term(), integer()) :: {:ok, map()} | :error
  def remove_through(value, index),
    do: change_through(value, index, true, &Map.delete(&1, "through"))

  defp change_through(value, index, has?, fun) do
    with true <- index >= 0,
         %{} = entry <- value |> special() |> Enum.at(index),
         ^has? <- is_map_key(entry, "through") do
      update_special(value, index, fun)
    else
      _no_change -> :error
    end
  end

  @doc """
  One special date on its own, as a value stores it, by the rules `cast/2` has
  for an entry of `special`.
  """
  @spec cast_special(term()) :: {:ok, map()} | {:error, String.t()}
  def cast_special(entry), do: special_entry(entry, 1)

  @doc """
  `value` with the special date `entry` (from `cast_special/1`) in its place in
  the list, and whether that added one or replaced the one for its date.

  Nothing changes, and the answer says why, when `value` holds no hours at all
  (`:no_hours`: one date would make a place that gives no hours look like one
  that does), when it already has that date (`:present`, unless `replace?` and
  the two differ, and always when a form being filled in has it twice) and when
  it is full (`:full`).

  Only an entry for that one day is the same date. One that runs `through` a
  later day stays as it is beside it, as does everything else in `value`.
  """
  @spec put_special(term(), map(), boolean()) ::
          {:ok, :added | :replaced, map()} | {:error, :no_hours | :present | :full}
  def put_special(value, %{"date" => date} = entry, replace?) do
    {same, others} = split_special(value, date)

    cond do
      no_hours?(value) ->
        {:error, :no_hours}

      same == [] and length(others) >= @special_max ->
        {:error, :full}

      same == [] ->
        {:ok, :added, put_entry(value, others, entry)}

      replace? and length(same) == 1 and same != [entry] ->
        {:ok, :replaced, put_entry(value, others, entry)}

      true ->
        {:error, :present}
    end
  end

  @doc "The entry `value` has for that one day, or nil."
  @spec special_on(term(), String.t()) :: map() | nil
  def special_on(value, date), do: value |> split_special(date) |> elem(0) |> List.first()

  @doc """
  Undoes `put_special/3`: `value` with `was`, the entry from before, in the
  place of `entry`, or with neither when there was none. `:error` when `entry`
  is not what it has for that date any more.
  """
  @spec take_special(term(), map(), map() | nil) :: {:ok, map()} | :error
  def take_special(value, %{"date" => date} = entry, was) do
    with {[now], others} <- split_special(value, date),
         {:ok, ^entry} <- cast_special(now) do
      cond do
        was -> {:ok, put_entry(value, others, was)}
        others == [] -> {:ok, Map.delete(value, "special")}
        true -> {:ok, Map.put(value, "special", others)}
      end
    else
      _changed -> :error
    end
  end

  defp split_special(value, date),
    do: Enum.split_with(special(value), &(typed_date(&1) == date and one_day?(&1)))

  # Entries with no date yet, in a form being filled in, stay at the end.
  defp put_entry(value, others, entry) do
    {blank, dated} = Enum.split_with(others, &(typed_date(&1) == ""))
    Map.put(value, "special", Enum.sort_by([entry | dated], &typed_date/1) ++ blank)
  end

  # As `cast/2` has it: with its last day still to be filled in, it is a range.
  defp one_day?(entry), do: Map.get(entry, "through") == nil

  defp typed_date(entry) do
    case Map.get(entry, "date") do
      date when is_binary(date) -> String.trim(date)
      _no_date -> ""
    end
  end

  @doc """
  Whether `value`, as stored or as typed so far, gives no hours at all. A
  `time_zone` alone gives none.
  """
  @spec no_hours?(term()) :: boolean()
  def no_hours?(value) when is_map(value) and not is_struct(value) do
    value
    |> drop_blank_special()
    |> Enum.all?(fn {key, part} ->
      blank_text?(part) or key_name(key) == "time_zone" or
        (key_name(key) == "by_appointment" and truth(part) == {:ok, false})
    end)
  end

  def no_hours?(_value), do: true

  @doc """
  What a special date amounts to: `:blank` with nothing in it, else as
  `day_state/2`. One with neither times nor `closed` is `:incomplete`, since it
  does not say which it is.
  """
  @spec special_state(map()) ::
          :blank | :closed | :open | :overnight | :all_day | :incomplete
  def special_state(entry) do
    if blank_special?(entry) do
      :blank
    else
      case {truth(Map.get(entry, "closed")), day_state(entry, nil)} do
        {{:ok, true}, :closed} -> :closed
        {{:ok, false}, state} when state != :closed -> state
        _not_a_day -> :incomplete
      end
    end
  end

  @doc """
  `value` without its `special` list when that holds only blank entries: what
  tells an untouched widget from a value.
  """
  @spec drop_blank_special(map()) :: map()
  def drop_blank_special(value) do
    Map.reject(value, fn {key, part} ->
      key_name(key) == "special" and is_list(part) and Enum.all?(part, &blank_special?/1)
    end)
  end

  @doc """
  Whether saving `value` would drop or move something the editor shows: a
  special date that is blank or out of date order, or a break of a day or of a
  special date (`moves_breaks?/2`).
  """
  @spec unsettled?(term()) :: boolean()
  def unsettled?(value) do
    entries = special(value)
    dates = for %{"date" => date} = entry when is_binary(date) <- entries, do: place(entry)

    Enum.any?(entries, &blank_special?/1) or dates != Enum.sort(dates) or
      moves_breaks?(value) or Enum.any?(entries, &moves_breaks?(&1, [nil]))
  end

  # A single date before a range that starts on it.
  defp place(%{"date" => date} = entry), do: {date, entry["through"] || ""}

  defp blank_special?(%{} = entry) when not is_struct(entry),
    do: entry |> Map.values() |> Enum.all?(&blank_text?/1)

  defp blank_special?(entry), do: blank_text?(entry)

  defp blank_text?(nil), do: true
  defp blank_text?(value), do: is_binary(value) and String.trim(value) == ""

  @impl Kiln.FieldType
  def cast(value, _definition) when is_map(value) and not is_struct(value) do
    with {:ok, parts} <- parts(value),
         {:ok, hours} <- hours(parts),
         {:ok, by_appointment} <- by_appointment(Map.get(parts, "by_appointment")),
         {:ok, note} <- note(Map.get(parts, "note")),
         {:ok, special} <- special_dates(Map.get(parts, "special")),
         {:ok, time_zone} <- time_zone(Map.get(parts, "time_zone")) do
      case hours |> Map.merge(by_appointment) |> Map.merge(note) |> Map.merge(special) do
        empty when empty == %{} and time_zone != %{} ->
          {:error, dgettext("errors", "has a time zone but no hours: add hours or clear it")}

        empty when empty == %{} ->
          {:error, dgettext("errors", "needs the hours of a day")}

        hours ->
          {:ok, Map.merge(hours, time_zone)}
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
           "may only have opens, closes and up to three breaks (break_from, break_to, break_2_from to break_3_to) for each day (mon_opens to sun_break_3_to), by_appointment, note, special and time_zone"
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

  defp by_appointment(value) do
    case truth(value) do
      {:ok, true} -> {:ok, %{"by_appointment" => true}}
      {:ok, false} -> {:ok, %{}}
      :error -> {:error, dgettext("errors", "by appointment must be true or false")}
    end
  end

  defp truth(nil), do: {:ok, false}
  defp truth(value) when is_boolean(value), do: {:ok, value}

  defp truth(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      yes when yes in @truthy -> {:ok, true}
      no when no in ["" | @falsy] -> {:ok, false}
      _other -> :error
    end
  end

  defp truth(_value), do: :error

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

  defp time_zone(value) do
    zone = if is_binary(value), do: String.trim(value), else: value

    cond do
      zone in [nil, ""] ->
        {:ok, %{}}

      is_binary(zone) and byte_size(zone) <= @time_zone_max and Events.known_time_zone?(zone) ->
        {:ok, %{"time_zone" => zone}}

      true ->
        {:error, dgettext("errors", "time zone must be a known name such as Europe/London")}
    end
  end

  defp special_dates(nil), do: {:ok, %{}}

  defp special_dates(entries) when is_list(entries) do
    entries = entries |> Enum.with_index(1) |> Enum.reject(&blank_special?(elem(&1, 0)))

    if length(entries) > @special_max,
      do:
        {:error,
         dgettext("errors", "has too many special dates (at most %{max})", max: @special_max)},
      else: special_entries(entries)
  end

  defp special_dates(value) do
    if blank_text?(value),
      do: {:ok, %{}},
      else: {:error, dgettext("errors", "special dates must be a list")}
  end

  defp special_entries([]), do: {:ok, %{}}

  defp special_entries(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn {entry, position}, {:ok, read} ->
      case special_entry(entry, position) do
        {:ok, entry} -> {:cont, {:ok, [entry | read]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, read} ->
        entries = Enum.sort_by(read, &place/1)
        with :ok <- distinct(entries), do: {:ok, %{"special" => entries}}

      error ->
        error
    end
  end

  # In order, so only neighbours can share a day: single dates with single
  # dates, and ranges with ranges. A single date in a range is its exception.
  defp distinct(entries) do
    {ranges, singles} = Enum.split_with(entries, &is_map_key(&1, "through"))

    with :ok <-
           apart(singles, &(&1["date"] == &2["date"]), fn date ->
             dgettext("errors", "%{day}: is in the special dates twice", day: date)
           end) do
      apart(ranges, &(&1["through"] >= &2["date"]), fn date ->
        dgettext("errors", "%{day}: overlaps another range of special dates", day: date)
      end)
    end
  end

  defp apart(entries, clash?, message) do
    entries
    |> Enum.zip(Enum.drop(entries, 1))
    |> Enum.find(fn {one, next} -> clash?.(one, next) end)
    |> case do
      nil -> :ok
      {_one, next} -> {:error, message.(next["date"])}
    end
  end

  # An entry is named by its date in what is wrong with it, or by its place in
  # the list while it has none.
  defp special_entry(entry, position) when is_map(entry) and not is_struct(entry) do
    entry = Map.new(entry, fn {key, value} -> {key_name(key), value} end)

    with {:ok, date} <- special_date(Map.get(entry, "date"), position),
         :ok <- special_parts(entry, date),
         {:ok, through} <- through(Map.get(entry, "through"), date),
         {:ok, hours} <- special_hours(entry, date),
         {:ok, note} <- special_note(entry, date) do
      {:ok, hours |> Map.merge(note) |> Map.merge(through) |> Map.put("date", date)}
    end
  end

  defp special_entry(_entry, position), do: special_date(:invalid, position)

  defp special_date(value, position) do
    case date(value) do
      {:ok, date} ->
        {:ok, Date.to_iso8601(date)}

      :error ->
        {:error,
         dgettext("errors", "special date %{position}: needs a date such as 2026-12-25",
           position: position
         )}
    end
  end

  # Blank is refused and not taken for a single date: a date input is blank
  # while it is retyped, and an autosave would reopen the rest of a closure.
  defp through(nil, _first), do: {:ok, %{}}

  defp through(value, first) do
    with false <- blank_text?(value),
         {:ok, last} <- date(value),
         true <- Date.diff(last, Date.from_iso8601!(first)) in 1..@range_max do
      {:ok, %{"through" => Date.to_iso8601(last)}}
    else
      true ->
        {:error,
         dgettext(
           "errors",
           "%{day}: the last day is blank: add it, or remove it for a single day",
           day: first
         )}

      _no_range ->
        {:error,
         dgettext(
           "errors",
           "%{day}: the last day must be a date after it, at most %{max} days later",
           day: first,
           max: @range_max
         )}
    end
  end

  defp date(value) do
    text = if is_binary(value), do: String.trim(value), else: ""

    with true <- Regex.match?(~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/, text),
         # A year nobody means, 0026 or 9999, is a slip of the keyboard.
         {:ok, %Date{year: year} = date} when year in 1900..2999 <- Date.from_iso8601(text) do
      {:ok, date}
    else
      _no_date -> :error
    end
  end

  defp special_parts(entry, date) do
    if Map.keys(entry) -- @special_keys == [],
      do: :ok,
      else:
        {:error,
         dgettext(
           "errors",
           "%{day}: may only have date, through, closed, opens, closes, up to three breaks (break_from to break_3_to) and note",
           day: date
         )}
  end

  defp special_hours(entry, date) do
    case {truth(Map.get(entry, "closed")), day_state(entry, nil)} do
      {:error, _state} ->
        {:error, dgettext("errors", "%{day}: closed must be true or false", day: date)}

      {{:ok, true}, :closed} ->
        {:ok, %{"closed" => true}}

      {{:ok, true}, _state} ->
        {:error, dgettext("errors", "%{day}: a day that is closed cannot have times", day: date)}

      {{:ok, false}, :closed} ->
        {:error,
         dgettext(
           "errors",
           "%{day}: needs an opening and a closing time, or to be closed all day",
           day: date
         )}

      {{:ok, false}, _state} ->
        day_hours(entry, nil, date)
    end
  end

  defp special_note(entry, date) do
    with {:error, message} <- note(Map.get(entry, "note")), do: {:error, "#{date}: #{message}"}
  end
end
