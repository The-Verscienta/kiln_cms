defmodule KilnCMS.CMS.FieldRetype do
  @moduledoc """
  What one stored custom-field value becomes when its field's type changes
  (#3881): the conversion `KilnCMS.CMS.FieldRetype.Store` applies to every
  record of the type.

  Pure: no database, no tenant. `convert/3` takes the value as stored and the
  definition before and after the change, and answers what to store instead,
  with a tally of what the change loses:

    * **removed** values the new type cannot hold (`"five"` as an integer), or
      that never convert: to or from a media, reference, group or user field,
      whose values name or embed records, and into a computed field, whose
      formula replaces them. A list's items count one by one, and so do the
      lines of a text that becomes a list.
    * **rewritten** values that convert, but whose old form cannot be read back
      from the new one: the markup of rich text, the leading zero of `"02134"`,
      the plus sign of `"+15550100"`, a date-time's time of day or UTC offset,
      a phrase made a slug. A few come back as `examples`.

  A value that only changes its representation is neither: `"5"` and `5.0`
  become `5`, a date becomes its midnight, surrounding space is trimmed. Nor is
  a blank one, which is left out as a save leaves it out.

  Each value goes through the cast a save of the new field would use
  (`KilnCMS.CMS.FieldValue.coerce/2`), so a converted value is one a save would
  have stored: rich text is sanitized like a saved one. The rules that judge a
  whole field (`min_items`, value constraints, `required`) are not applied:
  they bind the next write of the field, as they do when they are tightened.

  A plugin type's `c:Kiln.FieldType.cast/2` that raises, throws, exits or
  breaks its contract is an error, never a lost value: a bug in a plugin must
  not delete content. The error names the module and the exception, not the
  value.
  """

  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes
  alias KilnCMS.CMS.FieldValue
  alias KilnCMS.CMS.ScalarLists
  alias KilnCMS.CMS.TextFormat
  alias KilnCMS.PlainText

  @typedoc "What a conversion loses, and up to three rewritten values."
  @type tally :: %{
          removed: non_neg_integer(),
          rewritten: non_neg_integer(),
          examples: [%{from: String.t(), to: String.t()}]
        }

  @typedoc "What to store: the value as it is, another one, or no value."
  @type outcome :: :keep | {:put, term()} | :remove

  # Their values name or embed other records (or hold rows and items of their
  # own), so a cast would read an id or a snapshot as if it were text.
  @never_cast [:media, :reference, :group, :flexible, :user]

  @core_single [:text, :boolean]

  @examples 3
  @example_length 80

  @none %{removed: 0, rewritten: 0, examples: []}

  @markup ~r{<!--|</?[A-Za-z][^>]*>}u
  @empty_markup ~r{</?(?:p|br)(?:\s[^>]*)?/?>|&nbsp;}iu

  @doc "The tally of a conversion that loses nothing."
  @spec none() :: tally()
  def none, do: @none

  @doc "Two tallies as one, with the first examples kept."
  @spec merge(tally(), tally()) :: tally()
  def merge(left, right) do
    %{
      removed: left.removed + right.removed,
      rewritten: left.rewritten + right.rewritten,
      examples: Enum.take(left.examples ++ right.examples, @examples)
    }
  end

  @doc """
  `value`, stored under the definition `from`, as the definition `to` stores
  it. `{:error, reason}` when the new type's cast is broken: a sentence with no
  part of the value in it.

      iex> from = %{field_type: :string, multiple: false}
      iex> KilnCMS.CMS.FieldRetype.convert("5", from, %{field_type: :integer, multiple: false})
      {:ok, {:put, 5}, %{removed: 0, rewritten: 0, examples: []}}
      iex> KilnCMS.CMS.FieldRetype.convert("five", from, %{field_type: :integer, multiple: false})
      {:ok, :remove, %{removed: 1, rewritten: 0, examples: []}}
  """
  @spec convert(term(), map(), map()) :: {:ok, outcome(), tally()} | {:error, String.t()}
  def convert(value, from, to) do
    items = items(value, from)

    cond do
      items == [] -> {:ok, :remove, @none}
      never_cast?(from, to) -> {:ok, :remove, removed(length(items))}
      Map.get(to, :multiple) == true -> to_list(items, value, from, to)
      true -> to_single(items, value, from, to)
    end
  end

  defp never_cast?(from, to) do
    from.field_type in @never_cast or to.field_type in @never_cast or to.field_type == :computed
  end

  # The values a stored one holds, blanks left out. A list is several only
  # where the field held several: a `:json` value may be an array itself. A
  # scalar field cannot hold one, so a list under it (a leftover of an earlier
  # change) is several as well.
  defp items(value, from) when is_list(value) do
    if Map.get(from, :multiple) == true or scalar?(from.field_type),
      do: Enum.reject(value, &blank?(&1, from)),
      else: single_item(value, from)
  end

  defp items(value, from), do: single_item(value, from)

  defp single_item(value, from), do: if(blank?(value, from), do: [], else: [value])

  # One value per record from here on: a list keeps its first item, as a field
  # that stops being a list does.
  defp to_single([first | rest], value, from, to) do
    case cast_one(first, from, to) do
      {:ok, cast, tally} -> {:ok, outcome(cast, value), merge(tally, removed(length(rest)))}
      :lost -> {:ok, :remove, removed(1 + length(rest))}
      {:error, _reason} = error -> error
    end
  end

  # Each item, and each line of a text, is cast on its own: a save refuses the
  # whole list for one bad item, but here the others are still good.
  defp to_list(items, value, from, to) do
    distinct? = ScalarLists.distinct?(to.field_type)

    items
    |> Enum.flat_map(&lines(&1, from))
    |> Enum.reduce_while({:ok, [], MapSet.new(), @none}, fn line, {:ok, kept, seen, tally} ->
      case cast_line(line, to) do
        {:ok, cast, found} -> {:cont, keep(cast, found, {kept, seen, tally}, distinct?)}
        :lost -> {:cont, {:ok, kept, seen, merge(tally, removed(1))}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, [], _seen, tally} -> {:ok, :remove, tally}
      {:ok, kept, _seen, tally} -> {:ok, kept |> Enum.reverse() |> outcome(value), tally}
      {:error, _reason} = error -> error
    end
  end

  # A repeat a distinct list drops is a value the record no longer holds.
  defp keep(cast, found, {kept, seen, tally}, distinct?) do
    if distinct? and MapSet.member?(seen, cast),
      do: {:ok, kept, seen, merge(tally, removed(1))},
      else: {:ok, [cast | kept], MapSet.put(seen, cast), merge(tally, found)}
  end

  # An item as the lines it becomes. The markup of a rich text is lost once,
  # however many lines it holds, so only its first line carries the source.
  defp lines(item, from) when is_binary(item) do
    cond do
      # One value, and lost as one: a list cannot take it apart.
      json_list?(item) -> [:lost]
      rich?(item, from) -> item |> PlainText.from_html_paragraphs() |> split() |> rich_lines(item)
      true -> item |> split() |> Enum.map(&{&1, nil, from})
    end
  end

  defp lines(item, from), do: [{item, nil, from}]

  # Markup around no text at all, such as a lone image.
  defp rich_lines([], _item), do: [:lost]

  defp rich_lines([first | rest], item) do
    source = if markup?(item), do: item
    plain = %{field_type: :string}
    [{first, source, plain} | Enum.map(rest, &{&1, nil, plain})]
  end

  # `\R` needs the `u` flag; see `ApplyCustomFields.coerce_phrases/1`.
  defp split(text) do
    text |> String.split(~r/\R/u) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp json_list?(text) do
    case String.trim_leading(text) do
      "[" <> _rest = text -> match?({:ok, list} when is_list(list), Jason.decode(text))
      _other -> false
    end
  end

  defp cast_line(:lost, _to), do: :lost

  defp cast_line({line, source, from}, to) do
    with {:ok, cast, tally} <- cast_one(line, from, to) do
      cond do
        not list_item?(cast, to) ->
          {:error, broken(to, "answered something a list can't hold")}

        source && tally.rewritten == 0 ->
          {:ok, cast, rewritten(source, cast)}

        true ->
          {:ok, cast, tally}
      end
    end
  end

  defp list_item?(cast, to) do
    is_binary(cast) or is_number(cast) or
      (is_boolean(cast) and to.field_type not in ScalarLists.types())
  end

  # ── One value ─────────────────────────────────────────────────────────────

  defp cast_one(value, from, to) do
    prepared = prepare(value, from, to)

    with false <- blank?(prepared, to),
         {:ok, cast} <- cast(prepared, to),
         false <- blank?(cast, to) do
      if reversible?(value, prepared, cast, from, to),
        do: {:ok, cast, @none},
        else: {:ok, cast, rewritten(value, cast)}
    else
      {:broken, reason} -> {:error, broken(to, reason)}
      _refused_or_blank -> :lost
    end
  end

  # The forms a cast alone would refuse although nothing is wrong with them.
  defp prepare(value, from, to) when is_binary(value) do
    text = if rich?(value, from), do: PlainText.from_html(value), else: String.trim(value)

    case {from.field_type, to.field_type} do
      {:date, :datetime} -> midnight(text)
      {:datetime, :date} -> day(text)
      _others -> text
    end
  end

  # `"5.0"` is no whole number to the cast, but the number 5.0 is.
  defp prepare(value, _from, %{field_type: :integer}) when is_float(value),
    do: if(value == trunc(value), do: trunc(value), else: value)

  defp prepare(value, _from, _to), do: value

  defp midnight(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> Date.to_iso8601(date) <> "T00:00:00"
      {:error, _reason} -> text
    end
  end

  defp day(text) do
    case NaiveDateTime.from_iso8601(text) do
      {:ok, at} -> at |> NaiveDateTime.to_date() |> Date.to_iso8601()
      {:error, _reason} -> text
    end
  end

  # An object or a list is no single value (#2743). Said here rather than by
  # the cast, which a plugin type is only promised to be asked with a scalar.
  defp cast(value, %{field_type: type} = to) when is_map(value) or is_list(value) do
    if scalar?(type), do: :lost, else: guarded(fn -> coerce(value, to) end)
  end

  defp cast(value, to), do: guarded(fn -> coerce(value, to) end)

  # A term of an open vocabulary (`allow_custom`) need not be an option. The
  # single field's cast has no such vocabulary, so it is read here.
  defp coerce(value, %{field_type: :select, allow_custom: true} = to) do
    with {:ok, text} <- FieldValue.text(value) do
      term = FieldDefinition.option_value(to, String.trim(text))
      if String.length(term) <= KilnCMS.Limits.line(), do: {:ok, term}, else: :error
    end
  end

  defp coerce(value, to) do
    with {:ok, cast} <- FieldValue.coerce(value, Map.put(to, :multiple, false)),
         do: {:ok, json_native(cast)}
  end

  # As it will read back from the column. It raises on what JSON cannot hold.
  defp json_native(value) when is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp json_native(value), do: value |> Jason.encode!() |> Jason.decode!()

  # A boundary: `cast/2` is plugin code, and what it raises may quote the
  # value. Only the exception's name leaves here.
  defp guarded(fun) do
    fun.()
  rescue
    exception -> {:broken, "raised #{inspect(exception.__struct__)}"}
  catch
    :throw, _value -> {:broken, "threw a value"}
    :exit, _reason -> {:broken, "exited"}
  end

  defp broken(%{field_type: type}, what) do
    module = FieldTypes.get(type)
    "the field type #{type} (#{inspect(module || FieldValue)}) #{what}"
  end

  # ── What a conversion loses ───────────────────────────────────────────────

  defp reversible?(value, prepared, cast, from, to) do
    cond do
      from.field_type == :datetime and to.field_type == :date -> false
      rich?(value, from) and (markup?(value) or multiline?(value)) -> false
      true -> same?(prepared, cast, to.field_type)
    end
  end

  # Whether `new` still says all that `old` did.
  defp same?(old, new, _type) when old == new, do: true

  defp same?(%{} = old, %{} = new, type) do
    Enum.all?(old, fn {key, value} ->
      is_nil(value) or (is_map_key(new, key) and same?(value, new[key], type))
    end)
  end

  defp same?(old, new, type) when is_list(old) and is_list(new) do
    length(old) == length(new) and
      old |> Enum.zip(new) |> Enum.all?(fn {old, new} -> same?(old, new, type) end)
  end

  defp same?(old, new, :datetime) when is_binary(old) and is_binary(new),
    do: new in [String.replace(old, " ", "T"), String.replace(old, " ", "T") <> ":00"]

  defp same?(old, new, _type) when is_binary(old) and is_number(new), do: plain_number?(old, new)

  defp same?(old, new, _type) when is_binary(old) and (is_map(new) or is_list(new)),
    do: Jason.decode(old) == {:ok, new}

  defp same?(old, new, _type) do
    case {FieldValue.text(old), FieldValue.text(new)} do
      {{:ok, text}, {:ok, text}} -> true
      _different -> false
    end
  end

  # Written the way a number is, and no digit of it lost: not a postcode, a
  # phone number or more digits than a float holds.
  defp plain_number?(text, number) do
    Regex.match?(~r/\A-?(0|[1-9][0-9]*)(\.[0-9]+)?\z/, text) and
      Decimal.equal?(Decimal.new(text), decimal(number))
  end

  defp decimal(number) when is_integer(number), do: Decimal.new(number)
  defp decimal(number), do: Decimal.from_float(number)

  defp removed(count), do: %{@none | removed: count}

  defp rewritten(from, to),
    do: %{@none | rewritten: 1, examples: [%{from: display(from), to: display(to)}]}

  defp display(value) when is_binary(value), do: String.slice(value, 0, @example_length)
  defp display(value), do: value |> Jason.encode!() |> display()

  defp outcome(value, value), do: :keep
  defp outcome(cast, _value), do: {:put, cast}

  # ── Shapes ────────────────────────────────────────────────────────────────

  defp scalar?(type), do: type in @core_single or type in ScalarLists.types()

  # Markup is only read as such under a rich `:text` field, and a JSON list or
  # object kept in one is data, not prose (`TextFormat`).
  defp rich?(value, %{field_type: :text} = definition) when is_binary(value),
    do: Map.get(definition, :format, :rich) == :rich and not TextFormat.json_data?(value)

  defp rich?(_value, _definition), do: false

  defp markup?(value), do: Regex.match?(@markup, value)
  defp multiline?(value), do: value |> String.trim() |> String.contains?("\n")

  defp blank?(value, _definition) when value in [nil, "", [], %{}], do: true

  defp blank?(value, definition) when is_binary(value) do
    String.trim(value) == "" or
      (rich?(value, definition) and
         @empty_markup |> Regex.replace(value, "") |> String.trim() == "")
  end

  defp blank?(_value, _definition), do: false
end
