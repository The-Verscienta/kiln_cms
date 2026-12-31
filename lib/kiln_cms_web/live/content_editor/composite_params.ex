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
  it.
  """

  alias KilnCMS.CMS.FieldTypes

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

  defp marker?(key), do: String.starts_with?(to_string(key), "_unused_")
end
