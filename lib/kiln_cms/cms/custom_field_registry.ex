defmodule KilnCMS.CMS.CustomFieldRegistry do
  @moduledoc """
  The custom-field definitions a `custom_filter` / `custom_sort` /
  `custom_where` read resolves its names against
  (`KilnCMS.CMS.Preparations.CustomFieldQuery`), cached per site and owner
  (#2357).

  Without it every such read paid one or two registry reads before it did
  anything else, an anonymous `filter[zzz]=1` included (it is rewritten to
  `custom_filter` and answered 400 only after the read).

  ## What is cached

  The exact reads the preparation made before: `CMS.field_definitions_for/2`
  for a compiled type, `CMS.field_definitions_for_definition/2` for one
  dynamic type, and every dynamic type's fields for an Entry read that names
  no type. All run as the system (`Housekeeping.system(:cms_registry)`) with
  `authorize_with: :error`, so the value is the same for every caller: what
  a caller may see of it (private and hidden fields) is still decided per
  request, after the lookup. A refusal raises and caches nothing.

  ## Keys

  `KilnCMS.Cache.field_definitions_key/2`: the site's org id and an owner
  segment this module builds, never a caller's string. A dynamic type's id
  comes from the caller (`filter[type_definition_id]`), so it is cached only
  when it is one of the site's live dynamic types (`ContentTypes.dynamic_all/1`,
  itself cached); any other id reads uncached, as before, rather than letting
  an anonymous caller fill the shared delivery cache with random ids (an
  archived type's entries stay readable by id, so such an id still has to be
  read). A `filter[type_name]` is resolved to its type's id through the same
  registry, and a name it does not hold costs no read (`for_type_name/2`).

  ## Freshness

  `KilnCMS.Cache.bust_type_registry/1` drops every key of the site on every
  node, after the write commits. It runs on every `FieldDefinition` and
  `TypeDefinition` create, update and destroy
  (`KilnCMS.CMS.Changes.BustTypeRegistry`), so a field added, renamed, retyped,
  made private or deleted is what the next request resolves against. The
  five-minute TTL is a backstop only.

  Cached only where the type registry is (`ContentTypes.cache_registry?/0`,
  off in tests), and only for a query with a tenant: a tenant-less read keeps
  reading. Called while the caller holds a database connection, a miss is read
  in the caller and not stored (`KilnCMS.Cache.fetch/3`).
  """

  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  @ttl :timer.minutes(5)

  @doc "A compiled type's definitions (`CMS.field_definitions_for/2`)."
  @spec for_type(atom(), term()) :: [struct()]
  def for_type(type, tenant) when is_atom(type) do
    cached(tenant, "type:#{type}", fn -> CMS.field_definitions_for!(type, opts(tenant)) end)
  end

  @doc """
  One dynamic type's definitions (`CMS.field_definitions_for_definition/2`).
  Cached only when `definition_id` is one of the site's live dynamic types.
  """
  @spec for_definition(term(), term()) :: [struct()]
  def for_definition(definition_id, tenant) do
    read = fn -> CMS.field_definitions_for_definition!(definition_id, opts(tenant)) end

    case live_definition_id(definition_id, tenant) do
      {:ok, id} -> cached(tenant, "definition:#{id}", read)
      :error -> read.()
    end
  end

  @doc """
  The definitions of the dynamic type named `name`; `[]` when the site has no
  such type.

  Where this module caches, the name is resolved through the cached type
  registry first, and a name it holds costs no read. A name it does not hold
  is read by name, as uncached: the type registry is busted only on the node
  that took the write, so a type just created on another node is still found
  here at once. The registry and the `:by_name` read leave out the same
  archived types.
  """
  @spec for_type_name(String.t(), term()) :: [struct()]
  def for_type_name(name, tenant) do
    case cache_org_id(tenant) do
      {:ok, org_id} ->
        case org_id |> ContentTypes.dynamic_all() |> Enum.find(&(&1.type == name)) do
          %{definition: %{id: id}} -> for_definition(id, tenant)
          nil -> read_type_name(name, tenant)
        end

      :error ->
        read_type_name(name, tenant)
    end
  end

  defp read_type_name(name, tenant) do
    case CMS.get_type_definition_by_name(name, opts(tenant)) do
      {:ok, definition} -> for_definition(definition.id, tenant)
      {:error, %Ash.Error.Forbidden{} = error} -> raise error
      _not_found -> []
    end
  end

  @doc "Every dynamic type's definitions: an Entry read that names no type."
  @spec for_all_dynamic(term()) :: [struct()]
  def for_all_dynamic(tenant) do
    cached(tenant, "all_dynamic", fn ->
      CMS.list_field_definitions!(
        [query: [filter: [type_definition_id: [is_nil: false]]]] ++ opts(tenant)
      )
    end)
  end

  # As the system, with `authorize_with: :error`: a refusal is an error, never
  # an empty registry (`CustomFieldQuery`'s moduledoc).
  defp opts(tenant) do
    [
      actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
      authorize_with: :error,
      tenant: tenant
    ]
  end

  defp cached(tenant, owner, read) do
    case cache_org_id(tenant) do
      {:ok, org_id} -> Cache.fetch(Cache.field_definitions_key(org_id, owner), @ttl, read)
      :error -> read.()
    end
  end

  # The org a key is built for: only a query that names its site. A
  # tenant-less read resolves the default org downstream; it is not worth a
  # second guess at which one here.
  defp cache_org_id(tenant) do
    with true <- ContentTypes.cache_registry?(),
         false <- is_nil(tenant),
         {:ok, org_id} <- Ecto.UUID.cast(KilnCMS.Accounts.org_id(tenant)) do
      {:ok, org_id}
    else
      _ -> :error
    end
  end

  defp live_definition_id(definition_id, tenant) do
    with {:ok, id} <- Ecto.UUID.cast(definition_id),
         %{} <- registry_entry(tenant, &(&1.definition.id == id)) do
      {:ok, id}
    else
      _ -> :error
    end
  end

  # The cached dynamic-type registry is consulted only when this module would
  # cache: without a cache it is one more read, not one fewer.
  defp registry_entry(tenant, match) do
    case cache_org_id(tenant) do
      {:ok, org_id} -> org_id |> ContentTypes.dynamic_all() |> Enum.find(match)
      :error -> nil
    end
  end
end
