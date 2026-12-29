defmodule KilnCMS.CMS.PlainFields do
  @moduledoc """
  The plain-text rendition of a record's `:text` custom fields that opt in
  with `deliver_plain` (`KilnCMS.CMS.FieldDefinition`).

  A `:text` field is a plain textarea, but importers put HTML fragments in
  it, and delivery passes the stored value through untouched. A web client
  renders that; a native one has to run a browser engine's HTML parser to
  show a paragraph. So delivery carries a sibling map,
  `custom_fields_plain`, holding each flagged field's value through
  `KilnCMS.PlainText.from_html/1`, beside `custom_fields` — which is never
  rewritten.

  One rule, three surfaces: the fired `:json` artifact
  (`KilnCMS.Firing.Engine`, so `/api/content` and `/api/sync`), the
  `custom_fields_plain` calculation (JSON:API and GraphQL, on request), and
  the schema (`KilnCMS.SchemaExport`).

  Every flagged field has a key, `nil` when the record holds no string for
  it, so a client reads one shape per type.

  A field that also sets `plain_breaks` keeps its paragraph and line breaks
  (`KilnCMS.PlainText.from_html_paragraphs/1`) instead of reading as one
  line — the same key and type, so a client that ignores the breaks still
  reads text.
  """

  alias KilnCMS.CMS.TextFormat
  alias KilnCMS.PlainText

  @doc "The names of the fields among `definitions` that deliver a plain rendition."
  @spec names([KilnCMS.CMS.FieldDefinition.t()]) :: [String.t()]
  def names(definitions), do: Enum.map(flagged(definitions), & &1.name)

  defp flagged(definitions) do
    for %{deliver_plain: true, field_type: :text} = definition <- definitions,
        KilnCMS.CMS.FieldDefinition.top_level?(definition),
        do: definition
  end

  @doc ~S"""
  The `custom_fields_plain` map for `values` under `definitions`, or `nil`
  when no definition opts in — the caller leaves the key out then.

      iex> defs = [%{name: "body", field_type: :text, deliver_plain: true}]
      iex> KilnCMS.CMS.PlainFields.project(%{"body" => "<p>A &amp; B</p>"}, defs)
      %{"body" => "A & B"}
      iex> KilnCMS.CMS.PlainFields.project(%{}, defs)
      %{"body" => nil}
      iex> KilnCMS.CMS.PlainFields.project(%{"body" => "x"}, [])
      nil
      iex> defs = [%{name: "body", field_type: :text, deliver_plain: true, plain_breaks: true}]
      iex> KilnCMS.CMS.PlainFields.project(%{"body" => "<p>A</p><p>B<br>C</p>"}, defs)
      %{"body" => "A\n\nB\nC"}
  """
  @spec project(map() | nil, [KilnCMS.CMS.FieldDefinition.t()]) :: map() | nil
  def project(values, definitions) do
    case flagged(definitions) do
      [] ->
        nil

      flagged ->
        Map.new(flagged, &{&1.name, plain(Map.get(values || %{}, &1.name), &1)})
    end
  end

  defp plain(value, definition) when is_binary(value) do
    value = TextFormat.readable(value)

    if Map.get(definition, :plain_breaks) == true,
      do: PlainText.from_html_paragraphs(value),
      else: PlainText.from_html(value)
  end

  defp plain(_value, _definition), do: nil
end
