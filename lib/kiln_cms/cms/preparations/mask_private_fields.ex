defmodule KilnCMS.CMS.Preparations.MaskPrivateFields do
  @moduledoc """
  Leaves the **private** custom fields (#2044, `KilnCMS.CMS.PrivateFields`)
  out of every content record a read returns to someone below editor.

  `custom_fields` is a public attribute, so JSON:API, GraphQL and MCP serve
  it as read. A private field's value is for the site's editors and admins,
  so for anyone else — an anonymous caller, a viewer, an API key without
  editor rights — the key is simply not there. Such a reader gets only the
  keys the type's definitions declare and do not mark private, so a key no
  definition declares is not there either.

  Nor may they filter or sort on the map, whole or by a path into it
  (`filter[custom_fields][at_path]`): the answer would depend on the keys left
  out (`Preparations.RefuseCustomFieldsProbe` refuses the same through a
  taxonomy term or a media item). The per-field `custom_filter` / `custom_sort`
  resolve against the same definitions, so an undeclared key is unknown there.

  Declared beside `MaskUnreadableReferences` on the resource's top-level
  `preparations`, so it runs on every read action and on a load of a record
  already read (`Preparations.ReturnedRecords`), and skipped by the same rule, for the same reason: a value that could feed a write is returned
  whole.

    * `authorize?: false` reads (firing, workers, internal plumbing) — the
      fired artifacts drop private fields themselves
      (`KilnCMS.Firing.CustomFields`);
    * a `KilnCMS.SystemActor`;
    * an editor or admin of the org (`Scoping.effective_tier/2`).

  An **editor** under a read restriction for the record's type
  (`field_read_grants`, #2281) is served the record without the private fields
  that restriction hides (`KilnCMS.CMS.HiddenFields`), in `custom_fields` and in
  the held working copy's `"custom_fields"`. A write built on such a record
  puts them back (`Changes.RestoreHiddenFields`), as it does for the one writer
  below editor, a `:draft_write` API key. Admins and the skips above still see
  everything.

  The stored value is never changed. The names come from the site's
  cached map (`PrivateFields.all/1`), so a read costs no definitions query.
  """
  use Ash.Resource.Preparation

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.Preparations.RefuseCustomFieldsProbe
  alias KilnCMS.CMS.Preparations.ReturnedRecords
  alias KilnCMS.CMS.PrivateFields

  @impl true
  def prepare(query, _opts, context) do
    case mode(query, context) do
      :skip ->
        query

      mode ->
        # The definitions are found by the record's org and (for an entry) its
        # type definition, which a read that names its fields — GraphQL's — may
        # not select: two keys more on such a read.
        query
        |> ensure_keys()
        |> refuse_probe(mode)
        |> keep_loaded(mode)
        |> ReturnedRecords.mask(fn records, query -> mask(records, mode, query.tenant) end)
    end
  end

  # authorize?: false — a match on the read's own flag, not a bypass: such a
  # read is internal plumbing whose result may be written back.
  defp mode(_query, %{authorize?: false}), do: :skip
  defp mode(_query, %{actor: %KilnCMS.SystemActor{}}), do: :skip

  defp mode(query, %{actor: actor}) do
    case Scoping.effective_tier(actor, query) do
      :admin -> :skip
      :editor -> {:editor, actor}
      _below_editor -> :private
    end
  end

  defp ensure_keys(query) do
    keys =
      Enum.filter(
        [:org_id, :type_definition_id],
        &Ash.Resource.Info.attribute(query.resource, &1)
      )

    query |> ReturnedRecords.only_loaded() |> Ash.Query.ensure_selected(keys)
  end

  # An editor's restriction is decided per record type; one that hides nothing
  # here leaves their loads as they are.
  defp keep_loaded(query, {:editor, actor}) do
    if ReturnedRecords.load?(query) and
         HiddenFields.restricted?(actor, query.resource, query.tenant),
       do: ReturnedRecords.keep_loaded(query),
       else: query
  end

  defp keep_loaded(query, :private), do: ReturnedRecords.keep_loaded(query)

  @hidden_refusal "cannot be filtered or sorted as a whole: some of its fields are hidden from you"

  # Checked as the query is now and once it is final
  # (`RefuseCustomFieldsProbe.checked/3`).
  defp refuse_probe(query, mode) do
    {probe?, refuse} = probe(mode)
    RefuseCustomFieldsProbe.checked(query, probe?, refuse)
  end

  # A filter or sort the caller chose on `custom_fields`, the whole map or a
  # path into it (`HiddenFields.touches_custom_fields?/1`), would answer
  # questions about the keys an editor's read restriction hides.
  defp probe({:editor, actor}) do
    {&HiddenFields.probes_hidden?(actor, &1, &1.tenant),
     &RefuseCustomFieldsProbe.refuse(&1, @hidden_refusal)}
  end

  # Below editor the same are oracles for a key the response leaves out:
  # whether the row matched a guess, or where it sorted, still depends on its
  # value. Always refused, whatever the site declares and whichever key is
  # named: a stored key no definition declares is known only from the rows, and
  # an answer that varied with the site's fields would itself say something
  # about them.
  defp probe(:private),
    do: {&HiddenFields.touches_custom_fields?/1, &RefuseCustomFieldsProbe.refuse/1}

  @doc """
  `query` refused if what it holds by now probes `custom_fields` for its reader
  (see `prepare/3`). For `Preparations.CustomFieldQuery`, which runs after this
  preparation and adds the caller's `_native` conditions: on a read that is
  never run (a GraphQL subscription's) nothing else would look at them.
  """
  @spec refuse_built(Ash.Query.t(), map()) :: Ash.Query.t()
  def refuse_built(query, context) do
    with mode when mode != :skip <- mode(query, context),
         {probe?, refuse} = probe(mode),
         true <- probe?.(query) do
      refuse.(query)
    else
      _no_probe -> query
    end
  end

  defp mask(records, :private, tenant), do: keep_public(records, tenant)

  defp mask(records, {:editor, actor}, tenant) do
    hidden = per_type(records, &HiddenFields.names(actor, &1, tenant))
    Enum.map(records, &HiddenFields.drop(&1, Map.fetch!(hidden, type_key(&1))))
  end

  @doc """
  `records` as a reader below editor may be given them: `custom_fields` with only
  the keys the record's type publicly declares. Shared with
  `Changes.MaskHiddenFields`, for the record a write returns.
  """
  @spec keep_public([struct()], term()) :: [struct()]
  def keep_public(records, tenant) do
    # A record with nothing in its map, or whose map was not read, costs no
    # lookup.
    public =
      records
      |> Enum.filter(&custom_values?/1)
      |> per_type(&PrivateFields.public_names_for(&1, tenant))

    Enum.map(records, fn record ->
      if custom_values?(record) do
        names = Map.fetch!(public, type_key(record))
        %{record | custom_fields: PrivateFields.keep(record.custom_fields, names)}
      else
        record
      end
    end)
  end

  # What a reader may see depends on the record's type, not the record: decided
  # once per `{org, type definition}` in the batch, so a page of rows costs the
  # lookups of one (an editor's grant resolution reads the actor's membership,
  # and a lookup made inside a transaction may miss the cache every time).
  defp per_type(records, names) do
    records
    |> Enum.uniq_by(&type_key/1)
    |> Map.new(&{type_key(&1), names.(&1)})
  end

  defp type_key(record),
    do: {Map.get(record, :org_id), Map.get(record, :type_definition_id)}

  defp custom_values?(%{custom_fields: %{} = values}),
    do: not is_struct(values) and values != %{}

  defp custom_values?(_record), do: false
end
