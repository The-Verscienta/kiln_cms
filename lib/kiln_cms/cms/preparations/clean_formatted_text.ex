defmodule KilnCMS.CMS.Preparations.CleanFormattedText do
  @moduledoc """
  Serves the formatted text of every content record as a save would store it
  (`KilnCMS.CMS.TextFormat.sanitize/1`), whatever the row still holds.

  `custom_fields` is a public attribute, so JSON:API, GraphQL and MCP serve it
  as read, and a site prints a formatted text field as HTML. A row written by an
  earlier release can hold text that a save would store differently, until
  `KilnCMS.CMS.FormattedValuesRepair` has reached it. This closes the time in
  between, in `custom_fields` and in a held working copy's.

  Applied to what is served, not to what feeds a write:

    * a read or write made through JSON:API, GraphQL or MCP, for every actor
      (`mark/1`, set where each of them builds its Ash context), records loaded
      through a relationship and those a subscription pushes included;
    * any other read by someone below editor.

  The connections between records are served the same way: a `ContentLink` a
  reference field wrote carries that field's link values as its `metadata`.

  The records an API's update or destroy works on are read as stored, and only
  its answer is cleaned (`KilnCMS.CMS.Changes.MaskHiddenFields`): the write
  compares what it was given with the row.

  Left as stored: `authorize?: false` reads and a `KilnCMS.SystemActor`'s
  (firing sanitizes for itself, `KilnCMS.Firing.CustomFields`), and the console's
  own reads by an editor or admin, which an edit form and the lost-update guard
  of the working copy are built from.

  Text without a `<` costs nothing, not even a look at the definitions. Those
  come from the site's cache (`KilnCMS.CMS.CustomFieldRegistry`), once per type
  in a batch.
  """
  use Ash.Resource.Preparation

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentLink
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.CustomFieldRegistry
  alias KilnCMS.CMS.FormattedValues
  alias KilnCMS.CMS.Preparations.ReturnedRecords

  @mark :kiln_serves_api

  @doc """
  The Ash context of an API request, marked as one. In `shared`, the part Ash
  hands on to the records loaded through a relationship.
  """
  @spec mark(map()) :: map()
  def mark(context),
    do: Map.update(context, :shared, %{@mark => true}, &Map.put(&1, @mark, true))

  @impl true
  def prepare(query, _opts, context) do
    cond do
      internal?(context) or writes?(query) ->
        query

      served?(query, context) ->
        query
        |> ReturnedRecords.only_loaded()
        |> ensure_keys()
        |> ReturnedRecords.keep_loaded()
        |> ReturnedRecords.mask(&serve(&1, &2, context))

      # An editor's or admin's read with no mark yet. A subscription's is put on
      # the query after this, so it is asked again when the read runs. Until
      # then the console's own reads are left as they are, their loads too.
      true ->
        query = if ReturnedRecords.load?(query), do: query, else: ensure_keys(query)
        ReturnedRecords.mask(query, &serve(&1, &2, context))
    end
  end

  # What the definitions are found by.
  defp ensure_keys(query) do
    keys =
      Enum.filter(
        [:org_id, :type_definition_id, :kind, :field, :source_type],
        &Ash.Resource.Info.attribute(query.resource, &1)
      )

    Ash.Query.ensure_selected(query, keys)
  end

  # Asked when the read runs, not only in `prepare/3`: by then the query's
  # context is complete. A bulk write given a query that is already built says
  # what it is for only then, too.
  defp serve(records, query, context) do
    if not writes?(query) and served?(query, context),
      do: clean(records, query.tenant),
      else: records
  end

  defp writes?(query), do: query.context[:query_for] in [:bulk_update, :bulk_destroy]

  # authorize?: false — a match on the read's own flag, not a bypass: such a
  # read is internal plumbing whose result may be written back.
  defp internal?(%{authorize?: false}), do: true
  defp internal?(%{actor: %KilnCMS.SystemActor{}}), do: true
  defp internal?(_context), do: false

  @doc """
  Whether what `subject`, a query or a changeset, returns to its actor is served
  rather than edited.
  """
  @spec served?(Ash.Query.t() | Ash.Changeset.t(), map()) :: boolean()
  def served?(subject, context) do
    cond do
      internal?(context) -> false
      match?(%{context: %{shared: %{@mark => true}}}, subject) -> true
      true -> Scoping.effective_tier(context.actor, subject) not in [:editor, :admin]
    end
  end

  @doc """
  `records`, content records or `KilnCMS.CMS.ContentLink`s, with the text of
  their formatted fields sanitized.
  """
  @spec clean([struct()], term()) :: [struct()]
  def clean([%ContentLink{} | _] = links, tenant), do: Enum.map(links, &clean_link(&1, tenant))

  def clean(records, tenant) do
    definitions =
      records
      |> Enum.filter(&(markup?(live(&1)) or markup?(held(&1))))
      |> Enum.uniq_by(&scope/1)
      |> Map.new(&{scope(&1), definitions(&1, tenant)})

    if definitions == %{},
      do: records,
      else: Enum.map(records, &clean_record(&1, Map.get(definitions, scope(&1), [])))
  end

  # Read as the field's own value would hold them, `"link"` of a reference.
  defp clean_link(%{kind: :reference, field: field, metadata: %{} = values} = link, tenant)
       when is_binary(field) and not is_struct(values) do
    if markup?(values) do
      definitions = source_definitions(link.source_type, Map.get(link, :org_id) || tenant)

      %{^field => %{"link" => values}} =
        FormattedValues.sanitize(%{field => %{"link" => values}}, definitions)

      %{link | metadata: values}
    else
      link
    end
  end

  defp clean_link(link, _tenant), do: link

  defp source_definitions(name, tenant) when is_binary(name) do
    case ContentTypes.get(name, tenant) do
      %{source: :compiled, type: type} -> CustomFieldRegistry.for_type(type, tenant)
      _dynamic -> CustomFieldRegistry.for_type_name(name, tenant)
    end
  end

  defp source_definitions(_name, _tenant), do: []

  defp clean_record(record, []), do: record

  defp clean_record(record, definitions) do
    record =
      if live(record),
        do: %{record | custom_fields: FormattedValues.sanitize(live(record), definitions)},
        else: record

    case held(record) do
      nil ->
        record

      held ->
        fields = record.working_fields
        held = FormattedValues.sanitize(held, definitions)
        %{record | working_fields: Map.put(fields, "custom_fields", held)}
    end
  end

  defp scope(record), do: {Map.get(record, :org_id), Map.get(record, :type_definition_id)}

  defp definitions(%resource{} = record, tenant) do
    tenant = Map.get(record, :org_id) || tenant

    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      case Map.get(record, :type_definition_id) do
        id when is_binary(id) -> CustomFieldRegistry.for_definition(id, tenant)
        _none -> []
      end
    else
      CustomFieldRegistry.for_type(resource.__kiln_content_type__(), tenant)
    end
  end

  defp live(%{custom_fields: %{} = values}) when not is_struct(values), do: values
  defp live(_record), do: nil

  defp held(%{working_fields: %{"custom_fields" => %{} = values}}), do: values
  defp held(_record), do: nil

  defp markup?(value) when is_binary(value), do: String.contains?(value, "<")
  defp markup?(value) when is_list(value), do: Enum.any?(value, &markup?/1)

  defp markup?(value) when is_map(value) and not is_struct(value),
    do: Enum.any?(value, fn {_key, value} -> markup?(value) end)

  defp markup?(_value), do: false
end
