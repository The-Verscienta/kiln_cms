defmodule KilnCMSWeb.ContentEditor.StringParams do
  @moduledoc """
  Reads a map or list posted into a string field as no value (#3643).

  The editor's own inputs only post strings, but a hand-crafted change event
  (or a client that sends JSON values) can put `%{"en" => "x"}` where the page
  title or a block's text belongs. AshPhoenix keeps that raw param as the
  field's value, so `<.input>` then tried to render a map as its `value=` and
  a block's preview render tried to escape one; either crashed the editor.

  `normalize/3` runs on the `validate` and `save` params before anything else
  reads them, and `normalize_block/1` on a columns child as its field is
  staged (`KilnCMSWeb.ContentEditor.BlockParams`). The type of each field
  decides:

    * a page attribute, from the form resource's attribute types;
    * a block field, from its block type (`_union_type`, or `_type`);
    * a custom field, from the input the editor draws for it (#3687): a
      single-valued field whose input is one scalar control — a text, number,
      date, time or color box, a select, a checkbox, a people picker, or the
      one `<input>` a `Kiln.FieldType` declares (plugin types included).

  A map or list in one of those becomes `nil`. Everything else is left
  exactly as posted: map-typed fields (`custom_fields` itself, a block's
  `:map` or `{:array, :map}` field), a `multiple` custom field, whose inputs
  post a list, and a custom field whose input posts or reads a structure —
  `:media`, `:reference`, `:group`, `:flexible`, `:json`, `:key_value`, and a
  composite `Kiln.FieldType` (one whose `input_parts/1` names parts).
  """

  @string_types [Ash.Type.String, Ash.Type.CiString]

  # The core types the editor draws as one scalar control.
  @scalar_core_types [
    :string,
    :text,
    :url,
    :integer,
    :float,
    :boolean,
    :date,
    :datetime,
    :select,
    :user
  ]

  # `Kiln.FieldType`s with no parts whose editor input still reads a
  # structure: each renders its stored map or list as text.
  @structured_module_types [:json, :key_value]

  @doc """
  `params` with every map or list in a string attribute of `form`'s resource,
  a block entry's resource, or a string custom field in `definitions`,
  replaced by `nil`.
  """
  @spec normalize(map(), Phoenix.HTML.Form.t() | AshPhoenix.Form.t(), [map()]) :: map()
  def normalize(params, form, definitions) when is_map(params) do
    params
    |> blank_non_strings(resource_of(form))
    |> normalize_blocks()
    |> normalize_custom_fields(definitions)
  end

  defp normalize_custom_fields(%{"custom_fields" => %{} = custom} = params, definitions)
       when not is_struct(custom) do
    names =
      for %{name: name} = definition <- List.wrap(definitions),
          scalar_input?(definition),
          do: to_string(name)

    Map.put(params, "custom_fields", blank_keys(custom, names))
  end

  defp normalize_custom_fields(params, _definitions), do: params

  @doc """
  Whether the editor draws `definition`'s value as one scalar control, so a
  map or list posted for it can only be read as no value: a single-valued
  core scalar type, or a `Kiln.FieldType` (built-in or plugin) with no
  composite parts whose input does not render a structure.
  """
  @spec scalar_input?(map()) :: boolean()
  def scalar_input?(%{multiple: true}), do: false
  def scalar_input?(%{field_type: type}) when type in @scalar_core_types, do: true
  def scalar_input?(%{field_type: type}) when type in @structured_module_types, do: false

  def scalar_input?(%{field_type: type} = definition) do
    case KilnCMS.CMS.FieldTypes.get(type) do
      nil -> false
      module -> not composite?(module, definition)
    end
  end

  def scalar_input?(_definition), do: false

  @doc """
  `value` as `definition`'s editor input may draw it: a map or list (not a
  struct) in a field with a scalar input (`scalar_input?/1`) is `nil`.

  `normalize/3` cleans what is posted; this covers what is stored. A record
  can hold such a value without passing `Changes.ApplyCustomFields` — raw
  SQL, an old backup, a field whose type changed from `:json` — and the
  editor would otherwise crash rendering it (#3687). The stored value is
  untouched until the record is saved.
  """
  @spec input_value(map(), term()) :: term()
  def input_value(definition, value)
      when is_list(value) or (is_map(value) and not is_struct(value)) do
    if scalar_input?(definition), do: nil, else: value
  end

  def input_value(_definition, value), do: value

  # Probed as the editor probes it (`input_parts/1` is optional on the
  # contract). A raise counts as composite: the value is then left as posted,
  # which is what happened before #3687.
  defp composite?(module, definition) do
    Code.ensure_loaded?(module) and function_exported?(module, :input_parts, 1) and
      module.input_parts(definition) != []
  rescue
    _exception -> true
  end

  defp resource_of(%Phoenix.HTML.Form{source: source}), do: resource_of(source)
  defp resource_of(%AshPhoenix.Form{resource: resource}), do: resource
  defp resource_of(_form), do: nil

  # The `blocks` param arrives as the DOM's index-keyed map or, from
  # `AshPhoenix.Form.params/1`, a list. Any other shape is left to the form.
  defp normalize_blocks(%{"blocks" => blocks} = params) when is_map(blocks),
    do: Map.put(params, "blocks", Map.new(blocks, fn {k, b} -> {k, normalize_block(b)} end))

  defp normalize_blocks(%{"blocks" => blocks} = params) when is_list(blocks),
    do: Map.put(params, "blocks", Enum.map(blocks, &normalize_block/1))

  defp normalize_blocks(params), do: params

  @doc """
  One block (or columns child) param map with every map or list in a string
  field of its block type replaced by `nil`. The type is the map's
  `_union_type`, or `_type`; a map naming no known block comes back as is.
  """
  @spec normalize_block(term()) :: term()
  def normalize_block(%{} = block) do
    case block["_union_type"] || block["_type"] do
      type when is_binary(type) ->
        blank_non_strings(block, KilnCMS.Blocks.module_for_tagged_map(%{"_type" => type}))

      _other ->
        block
    end
  end

  def normalize_block(other), do: other

  defp blank_non_strings(params, nil), do: params

  defp blank_non_strings(params, resource),
    do: blank_keys(params, string_attributes(resource))

  # Each of `names` in `params` holding a map or list (a struct included) set to nil.
  defp blank_keys(params, names) do
    Enum.reduce(names, params, fn name, acc ->
      case acc do
        %{^name => value} when is_map(value) or is_list(value) -> Map.put(acc, name, nil)
        _ -> acc
      end
    end)
  end

  defp string_attributes(resource) do
    for %{name: name, type: type} <- Ash.Resource.Info.public_attributes(resource),
        string_type?(type),
        do: to_string(name)
  end

  defp string_type?(type) do
    type = Ash.Type.get_type(type)

    type =
      if Ash.Type.NewType.new_type?(type), do: Ash.Type.NewType.subtype_of(type), else: type

    type in @string_types
  end
end
