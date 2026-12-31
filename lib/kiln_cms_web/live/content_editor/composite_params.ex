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
  """

  alias KilnCMS.CMS.FieldTypes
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
      do: Map.reject(value, fn {key, _marker} -> marker?(key) end),
      else: value
  end

  def clean(value, _definition), do: value

  @doc """
  The fields whose posted value holds business hours with breaks a save moves
  (`BusinessHours.moves_breaks?/2`), in a row or an item included, as
  `%{name => value}`. An autosave puts them back on the rebuilt form, as it does
  a blank row (`GroupRows.pending/2`): a break just added would vanish, and one
  still being typed would change places under the caret.
  """
  @spec pending(map(), [map()]) :: map()
  def pending(%{"custom_fields" => %{} = custom}, definitions) do
    for %{field_type: type, name: name} <- definitions,
        type in [:business_hours, :group, :flexible],
        value = Map.get(custom, name),
        moves_breaks?(value),
        into: %{},
        do: {name, value}
  end

  def pending(_params, _definitions), do: %{}

  defp moves_breaks?(values) when is_list(values), do: Enum.any?(values, &moves_breaks?/1)

  defp moves_breaks?(%{} = value) when not is_struct(value),
    do: BusinessHours.moves_breaks?(value) or value |> Map.values() |> moves_breaks?()

  defp moves_breaks?(_value), do: false

  defp marker?(key), do: String.starts_with?(to_string(key), "_unused_")
end
