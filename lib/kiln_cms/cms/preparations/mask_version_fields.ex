defmodule KilnCMS.CMS.Preparations.MaskVersionFields do
  @moduledoc """
  Leaves the private custom fields an editor's read restriction hides
  (`field_read_grants`, #2281) out of a version's `changes` snapshot.

  A version row carries the dumped attributes one write changed, so history
  would hand a restricted editor the very values the document's own read
  withholds (`Preparations.MaskPrivateFields`) — in `custom_fields` and in the
  held working copy's `"custom_fields"`. This masks them, so the version list,
  the compare modal, the restore preview and a revision download all agree
  with the document: both sides of a diff are missing the same keys.

  Mixed into every version resource by `KilnCMS.CMS.VersionPolicies`. Skipped
  for `authorize?: false` reads (the governance chain, point-in-time, workers),
  a system actor and admins.

  ## Below editor

  The one reader below editor that reaches a version is a `:draft_write` key,
  on its own drafts (`Checks.DraftWriteOwnDrafts`, #3341 serves it over
  `/mcp`). It gets what `Preparations.MaskPrivateFields` and
  `Preparations.MaskUnreadableReferences` leave it on the document itself:
  only the public fields kept in `changes`, under the names they have or once
  had when the version was written (`PrivateFields.keep_snapshot/4`), and each
  `:reference` snapshot shown only when the key may read its target
  (`Checks.LinkEndsReadable.readable_labels/4`). It also does not learn
  other people's account ids: `user_id` is kept only when it is the key's own
  owner.

  A read that is going to be WRITTEN BACK carries
  `context: %{kiln_raw_versions: true}` and is returned whole
  (`Changes.CoalesceAutosaveVersions` merges and rewrites the rows it reads: a
  masked read would erase the hidden values from history for good). The flag is
  set by Elixir callers only; no API can send query context.

  The type of a version's document is not on the row (history is changes-only),
  so it comes from the source: the version module's parent resource, but for a
  promoted document's versions from before it had the promoted type; and for
  the shared entry tier the `type_definition_id` the entry had when the version
  was written, read from its history: an entry can change type, and a name both
  types share can be private in the first. Grants go by a type's name, so where
  the type then can't be named, an editor under any read restriction gets
  the version without its custom fields.
  """
  use Ash.Resource.Preparation

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.Checks.LinkEndsReadable
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.PrivateFields
  alias KilnCMS.CMS.ReferenceSnapshots

  import Ecto.Query, only: [from: 2]

  @impl true
  def prepare(query, _opts, context) do
    case mode(query, context) do
      {:editor, actor} ->
        query
        |> Ash.Query.ensure_selected([
          :org_id,
          :version_source_id,
          :version_inserted_at,
          :changes
        ])
        |> Ash.Query.after_action(fn query, versions ->
          {:ok, mask(versions, actor, query.resource)}
        end)

      {:private, actor} ->
        query
        |> Ash.Query.ensure_selected([
          :org_id,
          :version_source_id,
          :version_inserted_at,
          :changes
        ])
        |> Ash.Query.after_action(fn query, versions ->
          {:ok, mask_private(versions, actor, query.resource)}
        end)

      :skip ->
        query
    end
  end

  # authorize?: false — a match on the read's own flag, not a bypass: such a
  # read is internal plumbing.
  defp mode(_query, %{authorize?: false}), do: :skip
  defp mode(_query, %{actor: %KilnCMS.SystemActor{}}), do: :skip

  defp mode(query, %{actor: actor}) do
    if query.context[:kiln_raw_versions] == true,
      do: :skip,
      else: tier_mode(Scoping.effective_tier(actor, query), actor)
  end

  defp mode(_query, _context), do: :skip

  defp tier_mode(:admin, _actor), do: :skip
  defp tier_mode(:editor, actor), do: {:editor, actor}
  # The version read policy admits nobody else below editor today but a
  # draft-write key; a reader added later is masked too rather than served
  # whole.
  defp tier_mode(_below_editor, actor), do: {:private, actor}

  defp mask_private([], _actor, _version_module), do: []

  defp mask_private(versions, actor, version_module) do
    org_id = versions |> List.first() |> Map.get(:org_id)
    scopes = scopes(versions, version_module)

    versions =
      Enum.map(versions, fn version ->
        {scope, _type} = Map.fetch!(scopes, version.id)
        keep = &PrivateFields.keep_snapshot(&1, org_id, scope, version.version_inserted_at)

        %{
          version
          | changes: HiddenFields.keep_changes(version.changes, keep),
            user_id: own_user_id(version.user_id, actor)
        }
      end)

    present_references(versions, actor, org_id)
  end

  defp own_user_id(user_id, %{id: user_id}) when is_binary(user_id), do: user_id
  defp own_user_id(user_id, _actor) when is_binary(user_id), do: nil
  defp own_user_id(other, _actor), do: other

  # One read for the whole batch, as `MaskUnreadableReferences` does: the
  # targets the actor may read, with their current labels.
  defp present_references(versions, actor, org_id) do
    case versions |> Enum.flat_map(&snapshot_ids(&1.changes)) |> Enum.uniq() do
      [] ->
        versions

      ids ->
        labels = LinkEndsReadable.readable_labels(actor, Accounts.org_id(org_id), ids)
        Enum.map(versions, &%{&1 | changes: present_changes(&1.changes, labels)})
    end
  end

  defp snapshot_ids(%{} = changes) when not is_struct(changes) do
    Enum.flat_map(custom_field_maps(changes), &ReferenceSnapshots.ids/1)
  end

  defp snapshot_ids(_changes), do: []

  defp custom_field_maps(changes) do
    [
      Map.get(changes, "custom_fields"),
      get_in_map(changes, ["working_fields", "custom_fields"])
    ]
    |> Enum.filter(&(is_map(&1) and not is_struct(&1)))
  end

  defp get_in_map(map, [key | rest]) do
    case Map.get(map, key) do
      %{} = value when not is_struct(value) and rest != [] -> get_in_map(value, rest)
      value when rest == [] -> value
      _other -> nil
    end
  end

  defp present_changes(%{} = changes, labels) when not is_struct(changes) do
    changes
    |> update_map("custom_fields", &ReferenceSnapshots.present(&1, labels))
    |> update_map("working_fields", fn working ->
      update_map(working, "custom_fields", &ReferenceSnapshots.present(&1, labels))
    end)
  end

  defp present_changes(changes, _labels), do: changes

  defp update_map(map, key, fun) do
    case Map.get(map, key) do
      %{} = value when not is_struct(value) -> Map.put(map, key, fun.(value))
      _other -> map
    end
  end

  defp mask([], _actor, _version_module), do: []

  defp mask([%{org_id: org_id} | _] = versions, actor, version_module) do
    # Most editors have no read restriction at all, and nothing to look up.
    if Scoping.field_read_restricted?(actor, org_id),
      do: mask_hidden(versions, actor, version_module, org_id),
      else: versions
  end

  defp mask_hidden(versions, actor, version_module, org_id) do
    scopes = scopes(versions, version_module)

    {masked, _memo} =
      Enum.map_reduce(versions, %{}, fn version, memo ->
        {scope, type} = Map.fetch!(scopes, version.id)
        memo = Map.put_new_lazy(memo, {scope, type}, fn -> hidden(actor, org_id, scope, type) end)

        {%{version | changes: drop(version.changes, memo[{scope, type}])}, memo}
      end)

    masked
  end

  # Grants are filed under a type's name: without it nothing says which fields a
  # restricted editor may read.
  defp hidden(actor, org_id, _scope, :unknown),
    do: if(Scoping.field_read_restricted?(actor, org_id), do: :all, else: [])

  defp hidden(actor, org_id, scope, type),
    do: HiddenFields.names_for_scope(actor, org_id, scope, type)

  defp drop(changes, :all), do: HiddenFields.drop_all_changes(changes)
  defp drop(changes, hidden), do: HiddenFields.drop_changes(changes, hidden)

  # Drops the last segment of a module that already exists, so the result is an existing atom.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp source_resource(version_module) do
    version_module |> Module.split() |> Enum.drop(-1) |> Module.concat()
  end

  # `{private-field scope, grant key}` per version, the grant key `:unknown` where
  # the type then can't be named. An entry's depends on the type it had then.
  defp scopes(versions, version_module) do
    source = source_resource(version_module)

    if function_exported?(source, :__kiln_dynamic_entry__, 0) do
      entry_scopes(versions, version_module)
    else
      compiled_scopes(versions, version_module, source)
    end
  end

  # A document promoted from a dynamic type (`KilnCMS.CMS.Promotion`) brought its
  # history along. The last type it had there is the one that became this type;
  # versions from before that belong to another.
  defp compiled_scopes(versions, version_module, source) do
    org_id = versions |> List.first() |> Map.get(:org_id)
    fixed = {ContentTypes.type_atom(source), ContentTypes.type_name(source)}

    types =
      if ContentTypes.any_dynamic?(org_id),
        do: types_over_time(versions, version_module, org_id),
        else: %{}

    {own, earlier} =
      Enum.split_with(versions, fn version ->
        case types[version.version_source_id] do
          nil -> true
          [{_since, promoted} | _] -> type_at(types, version) == promoted
        end
      end)

    earlier
    |> scopes_by_type(types, org_id)
    |> Map.merge(Map.new(own, &{&1.id, fixed}))
  end

  defp entry_scopes(versions, version_module) do
    org_id = versions |> List.first() |> Map.get(:org_id)
    types = types_over_time(versions, version_module, org_id)
    scopes_by_type(versions, types, org_id)
  end

  defp scopes_by_type(versions, types, org_id) do
    definition_ids = Map.new(versions, &{&1.id, type_at(types, &1)})

    scopes =
      definition_ids
      |> Map.values()
      |> Enum.uniq()
      |> Map.new(fn
        nil -> {nil, {nil, :unknown}}
        id -> {id, {id, ContentTypes.grant_key(id, org_id)}}
      end)

    Map.new(definition_ids, fn {id, definition_id} -> {id, Map.fetch!(scopes, definition_id)} end)
  end

  # Each document's types, latest first, with when it got them. Creation records
  # the first one, so a document has as many rows as types.
  #
  # Read as it is, below the policies: a lookup of which type each document was,
  # three columns that never leave this module, and the reader was already
  # authorized to read these documents' history. A query of its own, as Ash
  # selects `changes` whole, block trees included.
  defp types_over_time(versions, version_module, org_id) do
    ids = versions |> Enum.map(& &1.version_source_id) |> Enum.uniq()

    from(v in version_module,
      where: v.org_id == ^org_id and v.version_source_id in ^ids,
      where: fragment("jsonb_exists(?, 'type_definition_id')", v.changes),
      order_by: [desc: v.version_inserted_at, desc: v.id],
      select:
        {v.version_source_id, v.version_inserted_at,
         fragment("? ->> 'type_definition_id'", v.changes)}
    )
    |> KilnCMS.Repo.all()
    |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
  end

  # `nil`, a type that declares nothing, when history does not say.
  defp type_at(types, version) do
    types
    |> Map.get(version.version_source_id, [])
    |> Enum.find_value(fn {since, definition_id} ->
      if DateTime.compare(since, version.version_inserted_at) != :gt, do: definition_id
    end)
  end
end
