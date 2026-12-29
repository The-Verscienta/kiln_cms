defmodule KilnCMS.CMS.FormattedValues do
  @moduledoc """
  Custom-field values read as today's formatted text.

  What a field holds may have been saved under another format: in a version
  always, and in a record written by a release that did not convert it. A field
  that is formatted text now is read as HTML, so every fired artifact
  (`KilnCMS.Firing.CustomFields.resolve/3`) puts each such value through
  the sanitizer a save would use (`KilnCMS.CMS.TextFormat.sanitize/1`), in
  groups, items, settings and link values too. One a save has sanitized
  already comes out as it went in.

  A value is found by the field's name or a former one (`former_names`). A
  former name that another field has now is that field's, except in a map
  stored before that field was created.
  """

  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.TextFormat

  @doc """
  `values`, keyed by field name, with the text of every field among
  `definitions` that is not plain sanitized. `stored_at` is when the map was
  written, for one from a version.

      iex> alias KilnCMS.CMS.FormattedValues
      iex> text = "<p>Hi<script>x</script></p>"
      iex> FormattedValues.sanitize(%{"body" => text}, [%{name: "body", field_type: :text, format: :plain}])
      %{"body" => "<p>Hi<script>x</script></p>"}
      iex> FormattedValues.sanitize(%{"body" => text}, [%{name: "body", field_type: :text, format: :rich}])["body"] =~ "script"
      false
  """
  @spec sanitize(term(), [map()], DateTime.t() | nil) :: term()
  def sanitize(values, definitions, stored_at \\ nil)

  def sanitize(%{} = values, definitions, stored_at) do
    taken = for definition <- definitions, there?(definition, stored_at), do: definition.name

    for definition <- definitions,
        name <- names(definition, taken),
        is_map_key(values, name),
        reduce: values do
      values -> Map.update!(values, name, &value(&1, definition, stored_at))
    end
  end

  def sanitize(values, _definitions, _stored_at), do: values

  defp names(definition, taken),
    do: [definition.name | (Map.get(definition, :former_names) || []) -- taken]

  defp there?(%{inserted_at: %DateTime{} = created}, %DateTime{} = stored_at),
    do: DateTime.compare(created, stored_at) != :gt

  defp there?(_definition, _stored_at), do: true

  defp value(value, %{field_type: :text} = definition, _stored_at) do
    if FieldDefinition.sanitized_text?(definition), do: text(value), else: value
  end

  defp value(value, %{field_type: :group} = definition, stored_at),
    do: each(value, &sanitize(&1, FieldDefinition.group_fields(definition), stored_at))

  defp value(value, %{field_type: :reference} = definition, stored_at) do
    each(value, fn
      %{"link" => %{} = link} = item ->
        %{item | "link" => sanitize(link, FieldDefinition.link_fields(definition), stored_at)}

      item ->
        item
    end)
  end

  defp value(value, %{field_type: :flexible} = definition, stored_at),
    do: each(value, &item(&1, FieldDefinition.item_types(definition), stored_at))

  defp value(value, _definition, _stored_at), do: value

  defp item(%{"_type" => name} = item, types, stored_at) do
    {settings, content} =
      types
      |> Enum.filter(&(name in names(&1, [])))
      |> Enum.flat_map(&FieldDefinition.group_fields/1)
      |> Enum.split_with(&(Map.get(&1, :item_setting) == true))

    case sanitize(item, content, stored_at) do
      %{"_settings" => %{} = held} = item ->
        %{item | "_settings" => sanitize(held, settings, stored_at)}

      item ->
        item
    end
  end

  defp item(item, _types, _stored_at), do: item

  @doc "One stored value of a formatted text field, as a save would store it."
  @spec text(term()) :: term()
  def text(value) when is_binary(value), do: TextFormat.sanitize(value)
  def text(value) when is_list(value), do: Enum.map(value, &text/1)
  def text(value), do: value

  defp each(value, fun) when is_list(value), do: Enum.map(value, fun)
  defp each(value, fun), do: fun.(value)
end
