defmodule KilnCMSWeb.ContentEditor.CompositeParams do
  @moduledoc """
  Takes LiveView's `_unused_<part>` companions out of a composite field's posted
  value.

  The browser posts one beside every input nobody has focused yet, so a
  composite value (`c:Kiln.FieldType.input_parts/1`) arrives as its parts and a
  marker for each untouched one. They are not parts: a type that refuses a key it
  does not know (`:address`, `:business_hours`) would refuse the whole value, and
  one that keeps what it is given would store them.

  `normalize/2` cleans the record's own fields; a cell in a group's row or a
  flexible item is cleaned by `clean/2` as `GroupRows` and `FlexibleItems` read
  it. `pending/2` is what an autosave has to put back on the screen.

  A `:business_hours` value also holds a list, its special dates, posted as a map
  keyed by position with its own markers in each entry (`…[special][0][date]`).
  `clean/2` folds it into the list the type takes, in order, and takes the times
  off an entry marked closed: the page hides their inputs, but the post that
  brings the mark still has them.
  """

  alias KilnCMS.CMS.{FieldDefinition, FieldTypes}
  alias KilnCMS.CMS.FieldTypes.BusinessHours

  @doc "`params` with every composite field in `definitions` cleaned."
  @spec normalize(map(), [map()]) :: map()
  def normalize(%{"custom_fields" => %{} = custom} = params, definitions) do
    custom =
      Enum.reduce(definitions, custom, fn %{name: name} = definition, custom ->
        case custom do
          %{^name => %{} = value} -> Map.put(custom, name, clean(value, definition))
          _no_map -> custom
        end
      end)

    Map.put(params, "custom_fields", custom)
  end

  def normalize(params, _definitions), do: params

  @doc """
  `value` without its markers, when `definition` is of a `Kiln.FieldType`;
  anything else as it is.
  """
  @spec clean(term(), map()) :: term()
  def clean(%{} = value, %{field_type: type}) when not is_struct(value) do
    if FieldTypes.get(type),
      do: value |> drop_markers() |> clean_lists(type),
      else: value
  end

  def clean(value, _definition), do: value

  defp drop_markers(value), do: Map.reject(value, fn {key, _marker} -> marker?(key) end)

  defp clean_lists(%{"special" => special} = value, :business_hours),
    do: Map.put(value, "special", special |> entries() |> Enum.map(&clean_special/1))

  defp clean_lists(value, _type), do: value

  # The posted entries in order. Anything else is left for the type to refuse.
  defp entries(entries) when is_list(entries), do: entries

  defp entries(%{} = posted) do
    posted
    |> Enum.flat_map(fn {key, entry} ->
      case Integer.parse(to_string(key)) do
        {index, ""} -> [{index, entry}]
        _marker -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp entries(_other), do: []

  defp clean_special(%{} = entry) when not is_struct(entry) do
    entry = drop_markers(entry)

    if entry["closed"] in [true, "true"],
      do: Map.take(entry, ~w(date through closed note)),
      else: entry
  end

  defp clean_special(entry), do: entry

  @doc """
  The fields whose posted business hours a save would store with fewer special
  dates or breaks, or with them in another order
  (`BusinessHours.unsettled?/1`), at the top level, in a group's rows or in a
  flexible item, as `%{name => value}`.

  An autosave rebuilds the form from the saved record, so an entry added and not
  filled in would vanish, and one that moved would leave the caret, and what
  the browser keeps under it, in another date's input. The editor validates
  these back onto the rebuilt form, as it does a group's blank rows
  (`GroupRows.pending/2`).
  """
  @spec pending(map(), [map()]) :: map()
  def pending(%{"custom_fields" => %{} = custom}, definitions) do
    for %{name: name} = definition <- definitions,
        value = Map.get(custom, name),
        unsettled?(definition, value),
        into: %{},
        do: {name, value}
  end

  def pending(_params, _definitions), do: %{}

  defp unsettled?(%{field_type: :business_hours}, value), do: BusinessHours.unsettled?(value)

  defp unsettled?(%{field_type: :group} = definition, value) do
    subs = FieldDefinition.group_fields(definition)

    Enum.any?(maps(value), fn row ->
      Enum.any?(subs, &unsettled?(&1, Map.get(row, &1.name)))
    end)
  end

  # An item's settings sit under `_settings`, its other sub-fields on the item.
  defp unsettled?(%{field_type: :flexible} = definition, items) do
    types = Map.new(FieldDefinition.item_types(definition), &{&1.name, &1})

    Enum.any?(maps(items), fn item ->
      case types[item["_type"]] do
        nil -> false
        type -> unsettled?(type, [item | maps(item["_settings"])])
      end
    end)
  end

  defp unsettled?(_definition, _value), do: false

  defp maps(value), do: value |> List.wrap() |> Enum.filter(&(is_map(&1) and not is_struct(&1)))

  defp marker?(key), do: String.starts_with?(to_string(key), "_unused_")
end
