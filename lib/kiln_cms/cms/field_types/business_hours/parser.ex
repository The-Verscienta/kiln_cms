defmodule KilnCMS.CMS.FieldTypes.BusinessHours.Parser do
  @moduledoc """
  Reads opening hours out of text an editor pastes, "Mon-Fri 9-5, Sat 10am-2pm,
  closed Sunday", for the content editor's "Paste opening hours".

  It reads day names, lists and ranges, 12- and 24-hour times, split hours
  ("9-12, 1-5"), breaks ("9-5 (closed 12-1)"), "closed", "24 hours" and "by
  appointment only", in English, Spanish and French, and what
  `BusinessHours.Summary` prints in each.

  Nothing is guessed. A piece of the text it cannot read for certain is
  reported in `unread` with the reason, and **no day named in such a piece is
  read**, even where another piece gives it hours: "Mon-Fri 9-5, except Wed"
  says nothing about Wednesday that can be relied on. The same goes for a day
  given two different sets of hours.

  ## Headings

  Words it does not know may say when hours apply: "Christmas week:", "Summer
  hours", "Sat 10-2, every other week". It does not try to tell those from a
  name. Hours under such a heading, or on a line with such words, are in `held`
  and not in `days`, with the words that hold them, for the editor to decide.

  A heading holds what follows it up to the next heading. A neutral one
  ("Opening hours:") ends it, but not directly under it with nothing between:
  "Christmas week / Opening hours / Mon 10-2" is one heading of two lines. A
  heading with no hours under it is only reported.

  ## Times with no am or pm

  A period that starts from 7 to 11 and ends at an earlier number runs from the
  morning to the afternoon ("9-5"); so does a day in parts ("9-12, 1-5"). This
  is also where the summary leaves "am" and "pm" out. "9-12", "1-5" and "6-2"
  could each be a morning or an evening and are not read, nor is "8-10pm", which
  may open at 8 in the morning. A 24-hour time anywhere in a day's hours ("9-17")
  makes them all 24-hour ones.

  Core internals, not part of the overlay contract.
  """

  alias KilnCMS.CMS.FieldTypes.BusinessHours

  @max_length 2000

  @typedoc """
  Why a piece was not read: `:unknown` words, days with `:no_hours`, an
  `:unclear` morning or evening, `:invalid` hours (they do not add up), a day
  given hours `:twice`, a break that could be several days' (`:whose`), hours
  written before their days (`:order`), `:special` dates, or text that is
  `:too_long`.
  """
  @type reason ::
          :unknown
          | :no_hours
          | :unclear
          | :invalid
          | :twice
          | :whose
          | :order
          | :special
          | :too_long

  @type unread :: %{text: String.t(), reason: reason(), days: [String.t()]}

  @typedoc "A day's times by part (`opens`, `break_from`), none for a closed day."
  @type times :: %{String.t() => String.t()}

  @typedoc "Hours that the words in `headings` may limit. `fill/3` takes one as it takes a `t`."
  @type held :: %{
          headings: [String.t()],
          days: %{String.t() => times()},
          by_appointment: boolean()
        }

  @type t :: %{
          days: %{String.t() => times()},
          by_appointment: boolean(),
          held: [held()],
          unread: [unread()]
        }

  @day_words %{
    "mon" => ~w(mon monday mondays lun lunes lundi lundis),
    "tue" => ~w(tue tues tuesday tuesdays mar martes mardi mardis),
    "wed" => ~w(wed weds wednesday wednesdays mie miercoles mer mercredi mercredis),
    "thu" => ~w(thu thur thurs thursday thursdays jue jueves jeu jeudi jeudis),
    "fri" => ~w(fri friday fridays vie viernes ven vendredi vendredis),
    "sat" => ~w(sat saturday saturdays sab sabado sabados sam samedi samedis),
    "sun" => ~w(sun sunday sundays dom domingo domingos dim dimanche dimanches)
  }

  @words @day_words
         |> Enum.flat_map(fn {day, words} -> Enum.map(words, &{&1, {:days, [day]}}) end)
         |> Map.new()
         |> Map.merge(Map.new(~w(to til till until thru through a al au hasta), &{&1, :dash}))
         |> Map.merge(Map.new(~w(and y et), &{&1, :and}))
         |> Map.merge(Map.new(~w(closed cerrado ferme fermee), &{&1, :closed}))
         |> Map.merge(Map.new(~w(break pausa pause), &{&1, :break}))
         |> Map.put("lunch", :lunch)
         |> Map.merge(Map.new(~w(noon midday mediodia midi), &{&1, {:time, {:at, 720}}}))
         |> Map.merge(Map.new(~w(midnight medianoche minuit), &{&1, {:time, {:at, 0}}}))
         |> Map.merge(
           Map.new(
             ~w(open opening business from on abierto ouvert de del du el los le les),
             &{&1, :skip}
           )
         )

  # Words that say a text is in Spanish or French.
  @not_english "lun(?:es|di)?|martes|mardi|mie(?:rcoles)?|mercredi|jue(?:ves)?|jeu(?:di)?|vie(?:rnes)?|ven(?:dredi)?|sab(?:ado)?|samedi|domingo|dimanche"

  # Tried in order on text already folded to lower case without accents.
  @phrases [
    {:colon, " *:[ :]*"},
    {:skip, " +"},
    {:line, "[\\n•]"},
    {:stop, ";"},
    {:bar, "[|\\t]"},
    {:comma, ","},
    {:paren_open, "\\("},
    {:paren_close, "\\)"},
    {:dash, "[-‐‑‒–—−]"},
    {:and, "[&+]"},
    {:all_week, "24/7(?!\\d)"},
    {:and, "/"},
    {{:days, ~w(mon tue wed thu fri sat sun)},
     "(?:every ?day|daily|7 days(?: a week)?|todos los dias|tous les jours)\\b"},
    {{:days, ~w(mon tue wed thu fri)}, "weekdays?\\b"},
    {{:days, ~w(sat sun)}, "(?:week-?ends?|fin(?:es)? de semana)\\b"},
    {:all_day,
     "(?:24 ?(?:hours|hrs)(?: a day)?|(?:open )?all day|(?:abierto )?todo el dia|(?:ouvert )?toute la journee)\\b"},
    {:appointment,
     "(?:by appointment(?: only)?|(?:solo )?con cita previa|sur rendez-vous(?: uniquement)?)\\b"},
    {:special, "[0-9]+ (?:special dates?|fechas? especial(?:es)?|dates? particulieres?)\\b"},
    {:break, "(?:closed for (?:a )?lunch|lunch break)\\b"},
    # The summary's own words for a day whose times do not add up.
    {:check, "a verifier\\b"},
    # A day under "Exceptions" is no part of the week above it.
    {:except,
     "(?:except(?:ing|ions?)?|excluding|but|not|salvo|excepto|excepcion(?:es)?|menos|no|sauf|hormis|pas)\\b"},
    # Headings that limit nothing.
    {:title,
     "(?:(?:our|the|regular|normal|usual|standard|weekly|store|shop|opening|business|trading) +)*(?:hours|times)(?: of (?:operation|business))?\\b"},
    {:title, "(?:regular|normal|usual|standard) week\\b"},
    {:title,
     "(?:nuestros? +)?horarios?(?: +(?:de apertura|de atencion(?: al (?:publico|cliente))?|comercial(?:es)?|habitual(?:es)?|normal(?:es)?|regular(?:es)?))*\\b"},
    {:title, "(?:nos +)?horaires?(?: +(?:d.ouverture|habituels?|normaux|normal))*\\b"},
    {:title, "(?:nos +)?heures d.ouverture\\b"},
    # Over the first column of a table: "Day | Hours".
    {:title, "(?:days?|dias?|jours?)(?= *[|\\t])"}
  ]

  # "9", "9:30", "9.30", "9h30", "9 h 30", "17h", "9am", "9 a.m.", "9a".
  @time "([0-9]{1,2})(?:([:.h]| h ?)([0-5][0-9]))?(?![0-9])( ?h(?!\\p{L}))?(?: ?([ap])\\.? ?m\\b\\.?|([ap])(?!\\p{L}))?(?![\\p{L}0-9:]|\\.[0-9])"
  # "0900", "1730".
  @military "([01][0-9]|2[0-4])([0-5][0-9])(?![0-9:.])(?! ?[ap]\\.? ?m\\b)"

  # What `chunk/2` starts from; see "Statements".
  @start %{
    pending: [],
    last: nil,
    before: :line,
    sentence?: false,
    line: 0,
    said: [],
    unread: [],
    # Where "by appointment" was said, as a statement's `section` and `lines`.
    appointments: [],
    # The heading the text is under, by its place, and the words of each; see
    # "Headings".
    section: nil,
    headings: %{},
    # Something was said since that heading.
    under?: false,
    # "By appointment" was the last thing said.
    appointment_last?: false,
    # The days waiting follow "closed Sat" on its line, by commas alone.
    after_closed?: false
  }

  @doc """
  What `text` says. `locale` (the reader's own, by default) decides one thing:
  whether `10:00–02:00` is on a 24-hour clock, as it is outside English.
  """
  @spec parse(String.t(), String.t()) :: t()
  def parse(text, locale \\ Gettext.get_locale(KilnCMSWeb.Gettext)) when is_binary(text) do
    cond do
      # Bytes first, so a huge string is not walked to be refused.
      byte_size(text) > @max_length * 4 or not String.valid?(text) or
          String.length(text) > @max_length ->
        result([%{text: "", reason: :too_long, days: []}])

      String.trim(text) == "" ->
        result([])

      true ->
        read(String.graphemes(text), locale)
    end
  end

  @doc "The most characters `parse/2` reads."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc """
  `value` with the days of `read` filled in, and the days left as they were
  because they already have other times: `{value, kept}`, `kept` holding the
  times each has now.

  A kept day is replaced when `replace` holds it with exactly those times, so
  only what the editor was shown is ever written over.
  """
  @spec fill(term(), t(), %{String.t() => times()}) :: {map(), %{String.t() => times()}}
  def fill(value, read, replace \\ %{}) do
    value = if is_map(value) and not is_struct(value), do: value, else: %{}

    value = if read.by_appointment, do: put_appointment(value), else: value

    Enum.reduce(read.days, {value, %{}}, fn {day, times}, {value, kept} ->
      now = day_times(value, day)

      cond do
        same?(now, times) -> {value, kept}
        now == %{} or replace[day] == now -> {put_day(value, day, times), kept}
        true -> {value, Map.put(kept, day, now)}
      end
    end)
  end

  defp put_appointment(%{"by_appointment" => mark} = value) when mark in [true, "true"], do: value
  defp put_appointment(value), do: Map.put(value, "by_appointment", "true")

  # The times typed for a day so far, whatever they amount to.
  defp day_times(value, day) do
    for {key, time} <- value,
        is_binary(key),
        String.starts_with?(key, day <> "_"),
        time not in [nil, ""],
        into: %{},
        do: {String.replace_prefix(key, day <> "_", ""), time}
  end

  # "9:00" and "09:00" are one time.
  defp same?(now, times), do: now == times or (now != %{} and canonical(now) == {:ok, times})

  defp put_day(value, day, times) do
    value = BusinessHours.clear_day(value, day)
    Enum.reduce(times, value, fn {part, time}, acc -> Map.put(acc, "#{day}_#{part}", time) end)
  end

  # A day's times as the type stores them, or an error when they do not add up.
  defp canonical(times) do
    with {:ok, hours} <- BusinessHours.cast(put_day(%{}, "mon", times), %{}),
         do: {:ok, day_times(hours, "mon")}
  end

  defp result(unread, days \\ %{}, by_appointment \\ false, held \\ []),
    do: %{days: days, by_appointment: by_appointment, held: held, unread: unread}

  ## Tokens: `{token, from, to}`, its place in the text in characters.

  defp read(graphemes, locale) do
    tokens = graphemes |> Enum.map_join(&fold/1) |> tokens(locale) |> group_parens()
    text = fn from, to -> graphemes |> Enum.slice(from, to - from) |> Enum.join() end

    state =
      tokens
      |> chunks()
      |> Enum.reject(&decoration?/1)
      |> Enum.flat_map(&split_heading/1)
      |> Enum.reduce_while(@start, &chunk/2)

    case state do
      :order ->
        result([%{text: text.(0, length(graphemes)), reason: :order, days: []}])

      state ->
        state = state |> flush() |> close()
        finish(state, text, locale)
    end
  end

  # Lower case without accents, one code point for each character, so that a
  # place in the folded text is the same place in the original.
  defp fold(grapheme) do
    folded =
      grapheme
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{Mn}/u, "")

    cond do
      grapheme in ["\r\n", "\r", "\u2028", "\u2029"] -> "\n"
      Regex.match?(~r/\A\p{Zs}\z/u, grapheme) -> " "
      folded == "" -> "?"
      true -> folded |> String.codepoints() |> hd()
    end
  end

  # The patterns are compiled once for a text, not once for each word of it.
  defp tokens(text, locale) do
    patterns = %{
      mar?: locale != "en" or Regex.match?(compile(".*\\b(?:#{@not_english})\\b"), text),
      phrases: Enum.map(@phrases, fn {token, pattern} -> {token, compile(pattern)} end),
      time: compile(@time),
      military: compile(@military),
      word: compile("\\p{L}+"),
      other: compile("(?:\\d+|.)")
    }

    tokens(text, patterns, 0, [])
  end

  # Only ever this module's own patterns, never the pasted text.
  # sobelow_skip ["DOS.Regex"]
  defp compile(pattern), do: Regex.compile!("\\A" <> pattern, "us")

  defp tokens("", _patterns, _at, acc), do: Enum.reverse(acc)

  defp tokens(text, patterns, at, acc) do
    {token, matched} =
      phrase(text, patterns) || time(text, patterns) || military(text, patterns) ||
        word(text, patterns)

    to = at + length(String.codepoints(matched))
    rest = binary_part(text, byte_size(matched), byte_size(text) - byte_size(matched))

    case token do
      :skip ->
        tokens(rest, patterns, to, acc)

      :all_week ->
        tokens(rest, patterns, to, [{:all_day, at, to}, {{:days, all_days()}, at, to} | acc])

      token ->
        tokens(rest, patterns, to, [{token, at, to} | acc])
    end
  end

  defp all_days, do: BusinessHours.days()

  defp phrase(text, patterns) do
    Enum.find_value(patterns.phrases, fn {token, pattern} ->
      case Regex.run(pattern, text) do
        [matched | _] -> {token, matched}
        nil -> nil
      end
    end)
  end

  defp time(text, patterns) do
    with [matched, hour | rest] <- Regex.run(patterns.time, text) do
      [separator, minute, h, mark, short] = Enum.take(rest ++ ["", "", "", "", ""], 5)
      number = String.to_integer(hour)
      minutes = if minute == "", do: 0, else: String.to_integer(minute)
      h24? = String.trim(separator) == "h" or h != ""
      style = if h24?, do: :h24, else: style(hour, minute)

      case clock(number, minutes, mark <> short, style) do
        :error -> {:unknown, matched}
        time -> {{:time, time}, matched}
      end
    end
  end

  # How much an hour looks like a 24-hour one: "09", "10:00" or "9".
  defp style("0" <> _, _minute), do: :zero
  defp style(hour, minute) when byte_size(hour) == 2 and minute != "", do: :padded
  defp style(_hour, _minute), do: :plain

  # `{:at, minute}` is a time of day; `{:h24, minute}` one that shows its clock
  # is a 24-hour one; `{:clock, minute, style}` may be either half of the day.
  defp clock(hour, minute, mark, _style) when mark in ["a", "p"] and hour in 1..12,
    do: {:at, rem(hour, 12) * 60 + minute + if(mark == "p", do: 720, else: 0)}

  defp clock(_hour, _minute, mark, _style) when mark != "", do: :error
  defp clock(24, 0, _mark, _style), do: {:h24, 0}
  defp clock(hour, _minute, _mark, _style) when hour > 23, do: :error

  defp clock(hour, minute, _mark, style) when hour == 0 or hour > 12 or style == :h24,
    do: {:h24, hour * 60 + minute}

  defp clock(hour, minute, _mark, style), do: {:clock, hour * 60 + minute, style}

  defp military(text, patterns) do
    with [matched, hour, minute] <- Regex.run(patterns.military, text) do
      case clock(String.to_integer(hour), String.to_integer(minute), "", :h24) do
        :error -> {:unknown, matched}
        time -> {{:time, time}, matched}
      end
    end
  end

  # An abbreviated day takes the dot after it: "lun.–ven." "Mar" is March as
  # well, unless the text is in a language where it is Tuesday.
  defp word(text, patterns) do
    case Regex.run(patterns.word, text) do
      [word] ->
        token =
          if word == "mar" and not patterns.mar?,
            do: :unknown,
            else: Map.get(@words, word, :unknown)

        if match?({:days, _}, token) and String.length(word) <= 5 and
             String.starts_with?(text, word <> "."),
           do: {token, word <> "."},
           else: {token, word}

      nil ->
        [matched] = Regex.run(patterns.other, text)
        {sign(matched), matched}
    end
  end

  defp sign("."), do: :stop
  defp sign(other), do: if(other =~ ~r/[\p{L}\p{N}]/u, do: :unknown, else: :mark)

  # A comma inside brackets separates breaks, not days, and "lunch" there is
  # one. Elsewhere it may as well be a service: "Lunch 12-3".
  defp group_parens(tokens) do
    {tokens, _inside?} =
      Enum.map_reduce(tokens, false, fn
        {:paren_open, _, _} = token, _inside? ->
          {token, true}

        {:paren_close, _, _} = token, _inside? ->
          {token, false}

        {separator, _, _} = token, _inside? when separator in [:line, :stop] ->
          {token, false}

        {:comma, from, to}, true ->
          {{:and, from, to}, true}

        {:lunch, from, to}, inside? ->
          {{if(inside?, do: :break, else: :unknown), from, to}, inside?}

        token, inside? ->
          {token, inside?}
      end)

    tokens
  end

  # What stands between commas, cells and line ends, each with what is before
  # it: the widest of the separators there.
  defp chunks(tokens) do
    {chunks, current, before} =
      Enum.reduce(tokens, {[], [], :line}, fn
        {separator, _, _}, {chunks, [], before} when separator in [:comma, :bar, :stop, :line] ->
          {chunks, [], widest(before, separator)}

        {separator, _, _}, {chunks, current, before}
        when separator in [:comma, :bar, :stop, :line] ->
          {[{Enum.reverse(current), before} | chunks], [], separator}

        token, {chunks, current, before} ->
          {chunks, [token | current], before}
      end)

    chunks = if current == [], do: chunks, else: [{Enum.reverse(current), before} | chunks]
    Enum.reverse(chunks)
  end

  defp widest(one, other), do: Enum.find([:line, :stop, :bar, :comma], &(&1 in [one, other]))

  # A rule or an emoji between the days says nothing of them.
  defp decoration?({tokens, _before}),
    do: Enum.all?(tokens, fn {token, _, _} -> token in [:mark, :dash, :and, :colon] end)

  # "Christmas week: Mon-Fri 10-2" is a heading and what is under it. Not so
  # "Lunch: 12-1", which says something of the days before it.
  defp split_heading({tokens, before}) do
    {ahead, days} = Enum.split_while(tokens, &(not match?({{:days, _}, _, _}, &1)))
    {tail, head} = ahead |> Enum.reverse() |> Enum.split_while(&(not parts?(&1, days)))
    body = plain(Enum.reverse(tail) ++ days)
    # After a dash, "Mon 9-5, term time only - Sat 10-2", they may be about
    # either side.
    kind = if match?([{:dash, _, _} | _], head), do: :aside, else: :heading
    head = head |> Enum.reverse() |> plain() |> without_dash()

    cond do
      # "From Monday 24 December:" on a line of its own.
      match?({:colon, _, _}, List.last(tokens)) and limits?(plain(tokens)) ->
        [{{:heading, plain(tokens)}, before}]

      # "Mar : lun-ven 9h-17h" is March.
      match?([{{:days, _}, _, _}, {:colon, _, _}, {{:days, _}, _, _} | _], tokens) ->
        [{{:heading, [hd(tokens)]}, before} | chunk_of(tl(tl(tokens)), :stop)]

      limits?(head) and about_days?(untitled(body)) ->
        [{{kind, head}, before} | chunk_of(body, :stop)]

      true ->
        chunk_of(tokens, before)
    end
  end

  # A colon, or the dash in "Christmas week - Mon-Fri 10-2".
  defp parts?({:colon, _, _}, _days), do: true
  defp parts?({:dash, _, to}, [{_, from, _} | _]), do: from - to <= 1
  defp parts?(_token, _days), do: false

  defp without_dash(tokens) do
    case List.last(tokens) do
      {:dash, _, _} -> Enum.drop(tokens, -1)
      _other -> tokens
    end
  end

  defp limits?([{:check, _, _}]), do: false
  defp limits?(tokens), do: items(untitled(tokens), []) == :error

  defp chunk_of([], _before), do: []
  defp chunk_of(tokens, before), do: [{plain(tokens), before}]

  defp plain(tokens), do: Enum.reject(tokens, &match?({:colon, _, _}, &1))

  # Without the neutral headings, and the dash or the marks beside one.
  defp untitled(tokens) do
    case Enum.reject(tokens, &match?({:title, _, _}, &1)) do
      ^tokens -> tokens
      rest -> drop_marks(rest)
    end
  end

  defp drop_marks(tokens) do
    if Enum.all?(tokens, &mark?/1), do: [], else: Enum.drop_while(tokens, &mark?/1)
  end

  defp mark?({token, _, _}), do: token in [:mark, :dash]

  defp about_days?([]), do: true
  defp about_days?([{{:days, _}, _, _} | _]), do: true
  defp about_days?([{word, _, _} | _]), do: word in [:closed, :all_day, :appointment]

  ## Items: what a chunk's tokens say, `{item, from, to}`.

  defp items([], acc), do: {:ok, Enum.reverse(acc)}

  defp items([{{:days, _}, _, _} | _] = tokens, acc) do
    {days, from, to, rest} = day_list(tokens)
    # "Monday - 9am": a dash between a day and its hours means nothing.
    rest =
      case rest do
        [{:dash, _, _}, {{:days, _}, _, _} | _] -> rest
        [{:dash, _, _}, next | rest] -> [next | rest]
        rest -> rest
      end

    items(rest, [{{:days, days}, from, to} | acc])
  end

  defp items([{{:time, _}, _, _} | _] = tokens, acc) do
    with {periods, from, to, rest} <- period_list(tokens),
         do: items(rest, [{{:hours, periods}, from, to} | acc])
  end

  defp items([{:paren_open, from, _} | rest], acc) do
    case break_list(rest) do
      {breaks, _, _, [{:paren_close, _, to} | rest]} ->
        items(rest, [{{:breaks, breaks}, from, to} | acc])

      _no_break_or_more_than_one ->
        :error
    end
  end

  defp items([{word, _, _}, {next, _, _} | _] = tokens, acc)
       when word == :break or (word == :closed and (next == :break or elem(next, 0) == :time)) do
    with {breaks, from, to, rest} <- break_list(tokens),
         do: items(rest, [{{:breaks, breaks}, from, to} | acc])
  end

  defp items([{word, from, to} | rest], acc)
       when word in [:closed, :all_day, :appointment, :special],
       do: items(rest, [{word, from, to} | acc])

  defp items([{:and, _, _}, next | rest], [_ | _] = acc) when elem(next, 0) != :and,
    do: items([next | rest], acc)

  defp items(_tokens, _acc), do: :error

  # "Mon", "Mon-Fri", "Sat and Sun", "Mon/Wed/Fri".
  defp day_list(tokens) do
    {days, from, to, rest} = day_range(tokens)

    case rest do
      [{:and, _, _}, {{:days, _}, _, _} = next | rest] ->
        {more, _from, to, rest} = day_list([next | rest])
        {Enum.uniq(days ++ more), from, to, rest}

      rest ->
        {days, from, to, rest}
    end
  end

  defp day_range([{{:days, [first]}, from, _}, {:dash, _, _}, {{:days, [last]}, _, to} | rest])
       when first != last,
       do: {range(first, last), from, to, rest}

  defp day_range([{{:days, days}, from, to} | rest]), do: {days, from, to, rest}

  # Round the end of the week if need be: "Sat-Mon".
  defp range(first, last) do
    days = all_days()
    from = Enum.find_index(days, &(&1 == first))
    to = Enum.find_index(days, &(&1 == last))
    for step <- 0..Integer.mod(to - from, 7), do: Enum.at(days, rem(from + step, 7))
  end

  defp period_list([
         {{:time, opens}, from, _},
         {:dash, _, _},
         {{:time, closes}, _, to} | rest
       ]) do
    next =
      case rest do
        [{:and, _, _}, {{:time, _}, _, _} = time | rest] -> [time | rest]
        [{{:time, _}, _, _} | _] -> rest
        _no_more -> nil
      end

    if next do
      with {more, _from, to, rest} <- period_list(next),
           do: {[{opens, closes} | more], from, to, rest}
    else
      {[{opens, closes}], from, to, rest}
    end
  end

  defp period_list(_tokens), do: :error

  defp break_list([{:closed, from, _}, {:break, _, to} | rest]),
    do: break_list([{:break, from, to} | rest])

  defp break_list([{word, from, _} | rest]) when word in [:closed, :break] do
    with {periods, _from, to, rest} <- period_list(rest), do: {periods, from, to, rest}
  end

  defp break_list(_tokens), do: :error

  ## Statements: days and what is said of them, across chunks.
  #
  # `pending` holds the days still waiting for their hours, by comma; `last` is
  # the statement that more hours or a break would belong to. `before` is what
  # stands before the chunk being read (`:comma`, `:bar` or `:line`), and
  # `line` counts the lines.

  defp chunk({tokens, before}, state) do
    line = if before == :line, do: state.line + 1, else: state.line
    # A sentence starts as a line does, but is on the line of the one before it.
    sentence? = before == :stop
    before = if sentence?, do: :line, else: before
    read_chunk(tokens, %{state | before: before, sentence?: sentence?, line: line})
  end

  defp read_chunk({:aside, tokens}, state),
    do: {:cont, state |> flush(false) |> aside(tokens)}

  defp read_chunk({:heading, tokens}, state) do
    state = flush(state, false)

    case named_days(tokens) do
      [] ->
        {:cont, heading(state, tokens, false)}

      days ->
        {from, to} = ends(tokens)
        {:cont, state |> unread(days, :unknown, from, to) |> heading(tokens, true)}
    end
  end

  defp read_chunk(tokens, state) do
    case items(untitled(tokens), []) do
      {:ok, items} ->
        state =
          if Enum.any?(tokens, &match?({:title, _, _}, &1)) and not label?(items, state),
            do: neutral_heading(state),
            else: state

        cond do
          hours_first?(items, state) -> {:halt, :order}
          part_appointment?(items) -> unread_chunk(%{state | under?: true}, tokens)
          true -> {:cont, say(items, %{state | under?: state.under? or items != []}, true)}
        end

      :error ->
        unread_chunk(state, tokens)
    end
  end

  # In "Monday / Hours: 10-2 / Tuesday / Hours: 10-2" it is no heading, nor is
  # one in the middle of a line.
  defp label?([{{:days, _}, _, _} | _], state), do: state.before != :line
  defp label?([], state), do: state.before != :line or state.pending != []
  defp label?(_hours, _state), do: true

  # Days waiting under the last heading do not get hours from under this one.
  defp neutral_heading(%{section: section, under?: true} = state) when section != nil,
    do: %{(state |> flush() |> close()) | section: nil}

  defp neutral_heading(state), do: state

  # Starts a heading, or adds a line to the one just above. `reported?` is
  # whether its words are in `unread` already.
  defp heading(state, [{_, from, _} | _] = tokens, reported?) do
    {_, _, to} = List.last(tokens)
    # "Exceptions", and not "Except in August", is about the week above.
    exception? =
      Enum.any?(tokens, &except?/1) and not Enum.any?(tokens, &match?({:unknown, _, _}, &1))

    piece = %{
      from: from,
      to: to,
      line: state.line,
      reported?: reported?,
      exception?: exception?
    }

    state = close(state)

    if state.section != nil and not state.under? do
      update_in(state.headings[state.section], &[piece | &1])
    else
      headings = Map.put(state.headings, from, [piece])
      %{state | section: from, headings: headings, under?: false}
    end
  end

  # "9-5 Mon-Fri, 10-2 Sat": read the other way round, Monday would get
  # Saturday's hours. Nothing in such a text can be relied on.
  defp hours_first?([], _state), do: false

  defp hours_first?([{first, _, _} | _] = items, state) do
    {last, _, _} = List.last(items)

    case first do
      {:hours, _} ->
        match?({:days, _}, last) or no_day_yet?(state)

      :all_day ->
        match?({:days, _}, last) or no_day_yet?(state)

      :closed ->
        not match?({:days, _}, items |> Enum.at(1, {nil, 0, 0}) |> elem(0)) and no_day_yet?(state)

      _other ->
        false
    end
  end

  defp no_day_yet?(state) do
    state.pending == [] and state.last == nil and state.said == [] and
      Enum.all?(state.unread, &(&1.days == []))
  end

  # The mark is for the whole field, so not "Sat 9-1 by appointment only".
  defp part_appointment?(items),
    do: length(items) > 1 and Enum.any?(items, &match?({:appointment, _, _}, &1))

  defp say([], state, _first?), do: state

  defp say([{{:days, days}, from, to} | rest], state, first?) do
    # Days on another line, or with no comma between, are not one list.
    listed? = first? and state.before == :comma
    state = if listed?, do: state, else: flush(state)

    after_closed? =
      listed? and match?(%{hours: :closed_before}, state.last) and
        (state.pending == [] or state.after_closed?)

    state = %{
      state
      | pending: state.pending ++ [{days, from, to}],
        after_closed?: after_closed?
    }

    say(rest, state, false)
  end

  defp say([{:closed, from, until}, {{:days, days}, _, to} = next | rest], state, first?)
       when first? or state.pending == [] do
    # "Mon 1-5pm closed Tue 9-5": with more said of Tuesday, the word may be
    # Monday's.
    if first? or rest == [] or match?([{{:days, _}, _, _} | _], rest),
      do: say(rest, state |> flush() |> add(days, :closed_before, from, to), false),
      else: say([next | rest], refuse(state, from, until), false)
  end

  # "Mon 1-5pm closed" may be the hours it is closed.
  defp say([{:closed, from, to} | rest], %{pending: []} = state, _first?),
    do: say(rest, refuse(state, from, to), false)

  defp say([{:closed, _, to} | rest], state, _first?) do
    {days, from, _} = joined(state.pending)
    say(rest, add(%{state | pending: []}, days, :closed, from, to), false)
  end

  defp say([{{:breaks, breaks}, from, to} | rest], state, first?) do
    case state do
      %{pending: [], last: %{hours: hours} = last} when hours not in [:closed, :closed_before] ->
        # "Mon-Fri 9-5, Sat 10-2, closed 12-1": Saturday's break, or the week's?
        others = if first?, do: Enum.take_while(state.said, &no_break?/1), else: []

        if Enum.any?(others, &open?/1) do
          days = [last | others] |> Enum.filter(&open?/1) |> Enum.flat_map(& &1.days)
          say(rest, unread(state, Enum.uniq(days), :whose, from, to), false)
        else
          last = %{last | breaks: last.breaks ++ breaks, lines: [state.line | last.lines], to: to}
          say(rest, %{state | last: last}, false)
        end

      state ->
        say(rest, refuse(state, from, to), false)
    end
  end

  defp say([{{:hours, periods}, from, to} | rest], %{pending: []} = state, _first?) do
    case state.last do
      # Cells of a table, or a line of hours under a line of days, may each
      # belong to another day.
      %{hours: hours, breaks: [], columns?: false} = last
      when is_list(hours) and state.before != :bar ->
        last = %{last | hours: hours ++ periods, lines: [state.line | last.lines], to: to}
        say(rest, %{state | last: last}, false)

      _other ->
        say(rest, refuse(state, from, to), false)
    end
  end

  defp say([{:all_day, from, to} | rest], %{pending: []} = state, _first?),
    do: say(rest, refuse(state, from, to), false)

  defp say([{hours, _, to} | rest], state, first?)
       when hours == :all_day or elem(hours, 0) == :hours do
    {state, pending} = settle_unsure(state)
    {days, from, _} = joined(pending)
    hours = if hours == :all_day, do: [], else: elem(hours, 1)

    state =
      add(%{state | pending: []}, days, if(hours == [], do: :all_day, else: hours), from, to)

    columns? = first? and state.before != :comma and match?([_, _ | _], pending)

    if columns? and match?([_, _ | _], hours),
      do: say(rest, refuse(state, from, to), false),
      else: say(rest, put_in(state.last.columns?, columns?), false)
  end

  defp say([{:appointment, from, _} | rest], %{pending: []} = state, _first?) do
    said = %{section: state.section, lines: [state.line], from: from}

    state = %{close(state) | appointments: [said | state.appointments], appointment_last?: true}
    say(rest, state, false)
  end

  defp say([{:appointment, from, to} | rest], state, _first?),
    do: say(rest, refuse(state, from, to), false)

  defp say([{:special, from, to} | rest], state, _first?),
    do: say(rest, state |> flush() |> unread([], :special, from, to), false)

  # "Closed Sat, Sun, Mon-Fri 9-5": Sunday may belong to either side.
  defp settle_unsure(%{last: %{hours: :closed_before}, pending: [_, _ | _] = pending} = state) do
    {unsure, mine} = Enum.split(pending, -1)
    {days, from, to} = joined(unsure)
    {unread(state, days, :no_hours, from, to), mine}
  end

  defp settle_unsure(state), do: {state, state.pending}

  defp open?(%{hours: hours}), do: hours not in [:closed, :closed_before]
  defp no_break?(statement), do: not open?(statement) or statement.breaks == []

  defp add(state, days, hours, from, to) do
    last = %{
      days: days,
      hours: hours,
      breaks: [],
      columns?: false,
      section: state.section,
      lines: [state.line],
      from: from,
      to: to
    }

    %{close(state) | last: last, appointment_last?: false}
  end

  defp close(%{last: nil} = state), do: state
  defp close(%{last: last} = state), do: %{state | said: [last | state.said], last: nil}

  # Something that fits neither the days waiting nor the statement before it:
  # all of it is in doubt.
  defp refuse(state, from, to) do
    {days, start} =
      case state do
        %{pending: [_ | _] = pending} ->
          {days, start, _} = joined(pending)
          {days, start}

        %{last: %{} = last} ->
          {last.days, last.from}

        _nothing ->
          {[], from}
      end

    # With no day to it, it is about its line: "Mon 9-5, by chance, closed 12-1".
    last = if state.pending == [], do: nil, else: state.last
    unread(%{state | pending: [], last: last}, days, :unknown, start, to, days == [])
  end

  defp unread(state, days, reason, from, to, whole_line? \\ false) do
    piece = %{
      days: days,
      reason: reason,
      line: if(whole_line?, do: state.line),
      from: from,
      to: to
    }

    %{close(state) | unread: [piece | state.unread]}
  end

  # Days nothing was said of. In "closed Sat, Sun" they are closed as well.
  defp flush(state, certain? \\ true)
  defp flush(%{pending: []} = state, _certain?), do: state

  defp flush(%{last: %{} = last, after_closed?: true} = state, true) do
    {days, _from, to} = joined(state.pending)
    %{state | pending: [], last: %{last | days: Enum.uniq(last.days ++ days), to: to}}
  end

  defp flush(state, _certain?) do
    {days, from, to} = joined(state.pending)

    # "By appointment only / Sat": perhaps only Saturday is.
    state =
      if state.appointment_last?,
        do: %{state | appointments: tl(state.appointments), appointment_last?: false},
        else: state

    unread(%{state | pending: []}, days, :no_hours, from, to)
  end

  defp joined([{_, from, _} | _] = pending) do
    {_, _, to} = List.last(pending)
    {pending |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq(), from, to}
  end

  # A chunk with something unknown in it is not read at all. One that names no
  # day is about others: the ones before it when it has hours ("10-4 in
  # winter"), or else every day on its line ("…, every other week"). At the
  # start of a line it is a heading, whatever else it is.
  defp unread_chunk(state, tokens) do
    words = untitled(tokens)
    days = named_days(words)

    cond do
      heading?(words, state) and not (days == [] and order?(words, state)) ->
        {:cont, unread_heading(state, tokens, words, days)}

      days != [] ->
        {from, to} = ends(words)

        {:cont, %{(state |> flush(false) |> unread(days, :unknown, from, to)) | under?: true}}

      order?(words, state) ->
        {:halt, :order}

      true ->
        {:cont, unread_words(state, tokens, words)}
    end
  end

  defp ends([{_, from, _} | _] = tokens) do
    {_, _, to} = List.last(tokens)
    {from, to}
  end

  defp order?(words, state), do: period?(words) and no_day_yet?(state)

  defp about_last?(words, state),
    do: more_hours?(words) and {state.pending, state.last} != {[], nil}

  # "Summer hours", "Summer Mon-Fri 9-5", "Until Friday", and with a number and
  # no hours "Monday 24" or "Fri 1/5", which may be dates. Not "Mon by chance"
  # or "except Wed", which are about that day.
  defp heading?(_words, %{before: before}) when before != :line, do: false
  defp heading?([{:except, _, _}, {{:days, _}, _, _} | _], _state), do: false

  defp heading?([{{:days, _}, _, _} | _] = words, _state),
    do: Enum.any?(words, &time?/1) and not period?(words)

  defp heading?(words, _state) do
    {ahead, days} = Enum.split_while(words, &(not match?({{:days, _}, _, _}, &1)))
    days == [] or Enum.any?(ahead, &unknown?/1) or not period?(days)
  end

  defp unknown?({token, _, _}), do: token in [:unknown, :mark]
  defp except?({token, _, _}), do: token == :except
  defp time?({token, _, _}), do: match?({:time, _}, token)

  defp unread_heading(state, tokens, words, []) do
    {from, to} = ends(words)

    if about_last?(words, state),
      do: state |> refuse(from, to) |> heading(tokens, true),
      else: state |> flush(false) |> unread_sentence(tokens)
  end

  defp unread_heading(state, tokens, words, days) do
    {from, to} = ends(words)
    state = state |> flush(false) |> unread(days, :unknown, from, to) |> heading(tokens, true)
    %{state | under?: period?(words)}
  end

  # "Sat 10-2. Every other week." may as well be about the line it is on.
  defp unread_sentence(%{sentence?: true} = state, tokens), do: aside(state, tokens)
  defp unread_sentence(state, tokens), do: heading(state, tokens, false)

  # Words about the line before them, or what follows, or both.
  defp aside(state, tokens) do
    state = close(state)

    if Enum.any?(state.said, &(state.line in &1.lines)) do
      {from, to} = ends(tokens)
      state |> unread([], :unknown, from, to, true) |> heading(tokens, true)
    else
      heading(state, tokens, false)
    end
  end

  defp unread_words(state, tokens, words) do
    {from, to} = ends(words)

    cond do
      about_last?(words, state) -> refuse(state, from, to)
      heading_goes_on?(state) -> longer_heading(state, tokens)
      true -> state |> flush(false) |> unread([], :unknown, from, to, true)
    end
  end

  # "Acme, 12 High Street" is one heading.
  defp heading_goes_on?(%{section: nil}), do: false
  defp heading_goes_on?(%{under?: true}), do: false
  defp heading_goes_on?(state), do: hd(state.headings[state.section]).line == state.line

  defp longer_heading(state, tokens) do
    {_, to} = ends(tokens)
    update_in(state.headings[state.section], fn [piece | rest] -> [%{piece | to: to} | rest] end)
  end

  defp more_hours?([{{:time, _}, _, _} | _]), do: true
  defp more_hours?([{word, _, _} | _]) when word in [:closed, :break], do: true
  defp more_hours?(tokens), do: period?(tokens)

  defp period?([{{:time, _}, _, _}, {:dash, _, _}, {{:time, _}, _, _} | _]), do: true
  defp period?([_token | rest]), do: period?(rest)
  defp period?([]), do: false

  defp named_days([{{:days, _}, _, _} | _] = tokens) do
    {days, _from, _to, rest} = day_range(tokens)
    Enum.uniq(days ++ named_days(rest))
  end

  defp named_days([_token | rest]), do: named_days(rest)
  defp named_days([]), do: []

  ## The result

  # Statements are read in groups: those that nothing limits, and those under
  # each heading or on each line with words that may limit them.
  defp finish(state, text, locale) do
    {qualifiers, unread} = Enum.split_with(state.unread, & &1.line)
    lines = MapSet.new(qualifiers, & &1.line)
    doubtful = Enum.flat_map(unread, & &1.days)
    said = state.said |> Enum.reverse() |> Enum.group_by(&group(&1, lines))
    appointments = Enum.group_by(state.appointments, &group(&1, lines))

    groups =
      for {key, [first | _]} <- Map.merge(appointments, said), into: %{} do
        doubtful = if key == {nil, nil}, do: doubtful ++ exceptions(state), else: doubtful
        {days, doubts} = said |> Map.get(key, []) |> group_days(doubtful, locale)

        {key,
         %{
           days: days,
           by_appointment: is_map_key(appointments, key),
           unread: doubts,
           from: first.from
         }}
      end

    nothing = %{days: %{}, by_appointment: false, unread: []}
    {week, limited} = Map.pop(groups, {nil, nil}, nothing)

    held =
      limited
      |> Enum.reject(fn {_, group} -> empty?(group) end)
      |> Enum.sort_by(fn {_, group} -> group.from end)

    unread =
      unread ++
        week.unread ++
        Enum.flat_map(limited, fn {_, group} -> beside(group.unread, week.days) end) ++
        holding_nothing(state.headings, qualifiers, Enum.map(held, &elem(&1, 0)))

    unread
    |> Enum.sort_by(& &1.from)
    |> Enum.map(&%{text: text.(&1.from, &1.to), reason: &1.reason, days: &1.days})
    |> result(
      week.days,
      week.by_appointment,
      for {key, group} <- held do
        words =
          for piece <- limits(key, state.headings, qualifiers), do: text.(piece.from, piece.to)

        %{headings: words, days: group.days, by_appointment: group.by_appointment}
      end
    )
  end

  defp group(%{section: section, lines: lines}, limited),
    do: {section, lines |> Enum.reverse() |> Enum.find(&(&1 in limited))}

  # The days under "Exceptions" are not what the week above says of them.
  defp exceptions(state) do
    for %{section: section, days: days} <- state.said,
        Enum.any?(Map.get(state.headings, section, []), & &1.exception?),
        day <- days,
        do: day
  end

  defp empty?(group), do: group.days == %{} and not group.by_appointment

  # Hours that could not be read under a heading leave the week outside it alone.
  defp beside(unread, days),
    do: Enum.map(unread, &%{&1 | days: Enum.reject(&1.days, fn day -> is_map_key(days, day) end)})

  # The words that limit a group, in the order of the text.
  defp limits({section, line}, headings, qualifiers) do
    headings
    |> Map.get(section, [])
    |> Enum.concat(Enum.filter(qualifiers, &(line != nil and &1.line == line)))
    |> Enum.sort_by(& &1.from)
  end

  defp holding_nothing(headings, qualifiers, held) do
    sections = MapSet.new(held, &elem(&1, 0))
    lines = MapSet.new(held, &elem(&1, 1))

    idle =
      for {section, pieces} <- headings,
          section not in sections,
          piece <- pieces,
          not piece.reported?,
          do: piece

    for piece <- idle ++ Enum.reject(qualifiers, &(&1.line in lines)),
        do: %{from: piece.from, to: piece.to, reason: :unknown, days: []}
  end

  # The days of one group, without the `doubtful` ones, and what is not read of
  # its statements.
  defp group_days(statements, doubtful, locale) do
    {said, unread} =
      Enum.reduce(statements, {[], []}, fn statement, {said, unread} ->
        case times(statement, locale) do
          {:ok, times} -> {[{statement, times} | said], unread}
          {:error, reason} -> {said, [in_doubt(statement, statement.days, reason) | unread]}
        end
      end)

    {said, unread} = said |> Enum.reverse() |> once_each(unread)
    doubtful = doubtful ++ Enum.flat_map(unread, & &1.days)

    days =
      for {%{days: days}, times} <- said,
          day <- days,
          day not in doubtful,
          into: %{},
          do: {day, times}

    {days, unread}
  end

  defp in_doubt(statement, days, reason),
    do: %{days: days, reason: reason, from: statement.from, to: statement.to}

  # A day given other hours than it had is in doubt, whichever came first.
  defp once_each(said, unread) do
    {_seen, unread} =
      Enum.reduce(said, {%{}, unread}, fn {statement, times}, {seen, unread} ->
        twice = Enum.filter(statement.days, &(Map.get(seen, &1, times) != times))
        seen = Enum.reduce(statement.days, seen, &Map.put_new(&2, &1, times))
        doubts = if twice == [], do: [], else: [in_doubt(statement, twice, :twice)]
        {seen, doubts ++ unread}
      end)

    {said, unread}
  end

  defp times(%{hours: closed}, _locale) when closed in [:closed, :closed_before], do: {:ok, %{}}

  defp times(%{hours: hours, breaks: breaks}, locale) do
    with {:ok, [{opens, _} | _] = periods} <- periods(hours, locale),
         {_, closes} = List.last(periods),
         {:ok, breaks} <- breaks(breaks, opens, closes, locale) do
      stored(opens, closes, gaps(periods), breaks)
    end
  end

  # What lies between the parts of a day is a break.
  defp gaps(periods),
    do: Enum.zip_with(periods, Enum.drop(periods, 1), fn {_, to}, {from, _} -> {to, from} end)

  # The type itself decides whether the times add up, and orders the breaks.
  # "5pm-9pm, 11am-2pm" is no day of 21 hours, so no gap goes past midnight.
  defp stored(opens, closes, gaps, breaks) when length(gaps) + length(breaks) <= 3 do
    breaks =
      for {{from, to}, number} <- Enum.with_index(gaps ++ breaks, 1),
          prefix = if(number == 1, do: "break", else: "break_#{number}"),
          part <- [{"#{prefix}_from", format(from)}, {"#{prefix}_to", format(to)}],
          do: part

    with true <- Enum.all?(gaps, fn {from, to} -> from < to end),
         {:ok, times} <-
           canonical(Map.new([{"opens", format(opens)}, {"closes", format(closes)} | breaks])) do
      {:ok, times}
    else
      _does_not_add_up -> {:error, :invalid}
    end
  end

  defp stored(_opens, _closes, _gaps, _too_many), do: {:error, :invalid}

  defp format(minute) do
    [div(minute, 60), rem(minute, 60)]
    |> Enum.map_join(":", &(&1 |> Integer.to_string() |> String.pad_leading(2, "0")))
  end

  ## Which half of the day

  defp periods(:all_day, _locale), do: {:ok, [{0, 0}]}

  defp periods(periods, locale) do
    times = Enum.flat_map(periods, &Tuple.to_list/1)
    clocks = for {:clock, minute, style} <- times, do: {minute, style}

    cond do
      Enum.any?(times, &match?({:h24, _}, &1)) ->
        {:ok, as_written(periods)}

      length(clocks) == length(times) and Enum.any?(clocks, &(elem(&1, 1) == :zero)) ->
        as_zero_padded(periods, clocks, locale)

      length(clocks) == length(times) and locale != "en" and
          Enum.all?(clocks, &(elem(&1, 1) == :padded)) ->
        {:ok, as_written(periods)}

      true ->
        twelve_hour(periods)
    end
  end

  defp as_written(periods), do: Enum.map(periods, fn {a, b} -> {minute(a), minute(b)} end)

  defp minute({:clock, minute, _style}), do: minute
  defp minute({_kind, minute}), do: minute

  # "09:00-12:00" is a 24-hour clock, but "09:00-05:00" and "01:00-05:00" are as
  # likely a 12-hour one, except in a language that does not use it.
  defp as_zero_padded(periods, clocks, locale) do
    minutes = Enum.map(clocks, &elem(&1, 0))
    ascending? = minutes == minutes |> Enum.sort() |> Enum.dedup()
    written_out? = Enum.all?(periods, fn {a, b} -> written_out?(a) and written_out?(b) end)

    if (ascending? and (locale != "en" or hd(minutes) >= 420)) or
         (locale != "en" and written_out?),
       do: {:ok, as_written(periods)},
       else: {:error, :unclear}
  end

  defp written_out?({:clock, _minute, style}), do: style in [:zero, :padded]

  defp twelve_hour([period]) do
    with {opens, _} = read when is_integer(opens) <- single(period), do: {:ok, [read]}
  end

  defp twelve_hour(periods) do
    with :error <- through_the_day(periods) do
      singles = Enum.map(periods, &single/1)

      if Enum.any?(singles, &match?({:error, _}, &1)),
        do: {:error, :unclear},
        else: {:ok, singles}
    end
  end

  # A day in parts, each time the next one of its name after the last, in less
  # than twelve hours: "9-12, 1-5", "11-2, 5-10pm".
  defp through_the_day([{first, _} | _] = periods) do
    [_ | later] = Enum.flat_map(periods, &Tuple.to_list/1)

    with start when start != nil <- day_start(first),
         walked = Enum.scan([start | later], &next_time/2),
         true <- one_day?(walked, List.last(later)) do
      {:ok,
       walked |> Enum.map(&rem(&1, 1440)) |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)}
    else
      _unclear -> :error
    end
  end

  defp day_start({:at, minute}), do: minute
  defp day_start({:clock, minute, _style}) when minute in 420..719, do: minute
  defp day_start(_morning_or_evening), do: nil

  # Unless its end is marked, a day that starts in the morning has to reach the
  # afternoon: "7-9, 10-11" may be an evening.
  defp one_day?([start | _] = walked, last) do
    finish = List.last(walked)

    finish - start < 720 and ascending?(walked) and
      (match?({:at, _}, last) or start >= 720 or finish >= 780)
  end

  defp next_time({:clock, minute, _style}, last), do: last + Integer.mod(minute - last, 720)
  defp next_time({:at, minute}, last), do: last + Integer.mod(minute - last, 1440)

  defp ascending?(minutes), do: minutes == minutes |> Enum.sort() |> Enum.dedup()

  defp single({{:at, opens}, {:at, closes}}), do: {opens, closes}

  defp single({{:clock, opens, _}, {:clock, closes, _}}) do
    closes = rem(closes, 720)

    if opens in 420..719 and closes >= 60 and closes < opens,
      do: {opens, closes + 720},
      else: {:error, :unclear}
  end

  # "1-5pm" is one half of the day; "9-5pm" starts in the other. "8-10pm" is an
  # evening or a shop's whole day.
  defp single({{:clock, opens, _}, {:at, closes}}) do
    opens = rem(opens, 720)
    same_half = if closes >= 720, do: opens + 720, else: opens

    cond do
      same_half in 1140..1439 and same_half < closes -> {:error, :unclear}
      same_half < closes -> {same_half, closes}
      closes >= 720 and opens > 0 -> {opens, closes}
      true -> {:error, :unclear}
    end
  end

  # "9am-5" and "6pm-2", but not "6am-11" or "11am-2", which may close at night.
  defp single({{:at, opens}, {:clock, closes, _}}) do
    length = Integer.mod(closes - opens, 720)

    past_noon? = rem(closes, 720) >= 60 and rem(closes, 720) < opens

    if length > 0 and (opens >= 720 or (past_noon? and length >= 300)),
      do: {opens, rem(opens + length, 1440)},
      else: {:error, :unclear}
  end

  # A break with no am or pm is the one that falls in the day's hours.
  defp breaks(breaks, opens, closes, locale) do
    Enum.reduce_while(breaks, {:ok, []}, fn break, {:ok, acc} ->
      case break_period(break, opens, closes, locale) do
        {:ok, period} -> {:cont, {:ok, acc ++ [period]}}
        error -> {:halt, error}
      end
    end)
  end

  defp break_period({from, to} = break, opens, closes, locale) do
    with {:error, :unclear} <- single_period(break, locale) do
      length = if opens == closes, do: 1440, else: Integer.mod(closes - opens, 1440)

      inside =
        for from <- halves(from),
            to <- halves(to),
            start = Integer.mod(from - opens, 1440),
            finish = Integer.mod(to - opens, 1440),
            start > 0 and start < finish and finish < length,
            do: {from, to}

      case inside do
        [period] -> {:ok, period}
        _none_or_several -> {:error, :unclear}
      end
    end
  end

  defp single_period(period, locale) do
    with {:ok, [period]} <- periods([period], locale), do: {:ok, period}
  end

  defp halves({:clock, minute, _style}), do: [rem(minute, 720), rem(minute, 720) + 720]
  defp halves({_kind, minute}), do: [minute]
end
