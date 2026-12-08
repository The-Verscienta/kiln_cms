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
    * a custom field, from its definition: a single-valued `:string`, `:text`
      or `:url` field.

  A map or list in one of those becomes `nil`. Everything else is left
  exactly as posted: map-typed fields (`custom_fields` itself, a block's
  `:map` or `{:array, :map}` field), and a `multiple` custom field, whose
  inputs post a list.
  """

  @string_types [Ash.Type.String, Ash.Type.CiString]
  @string_field_types [:string, :text, :url]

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
      for %{name: name, field_type: type} = definition <- List.wrap(definitions),
          type in @string_field_types and Map.get(definition, :multiple) != true,
          do: to_string(name)

    Map.put(params, "custom_fields", blank_keys(custom, names))
  end

  defp normalize_custom_fields(params, _definitions), do: params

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
