defmodule KilnCMS.CMS.PrivateFields do
  @moduledoc """
  **Private** custom fields (#2044): values for the site's editors and admins
  only.

  A `FieldDefinition` with `private: true` is filled and read in the editor
  like any other field, and its value is stored in `custom_fields` with the
  rest. What changes is who sees it. It is left out of:

    * every fired artifact (`KilnCMS.Firing.CustomFields.resolve/3`), so the
      delivery API, `/api/sync`, `?expand=`, static export, webhooks and every
      other consumer of an artifact never carry it;
    * every content read by anyone below editor — anonymous callers, viewers,
      API keys without editor rights — through JSON:API, GraphQL and MCP
      (`KilnCMS.CMS.Preparations.MaskPrivateFields`);
    * what is derived from a document for the public: computed fields, slug
      and SEO patterns (`[field:<name>]` reads as empty).

  ## Declared or absent

  Those readers get the keys the type's current definitions **declare** and do
  not mark private (`public_names_for/2`), never "everything but the private
  names". A key no definition declares says nothing about whether its value was
  private, so it is left out like a private one. A field of a type this release
  does not know (#2605) is declared: its value stays readable unless it is
  private. Editors and admins read the map as stored.

  A history snapshot keeps the keys of its day, so for one
  (`drop_from_snapshot/4`) a field's former names (`former_names`, #3371) count
  as its own: a renamed public field stays readable under its old key, a
  renamed private one stays private. A name both kinds of field have carried is
  left out, and so is the value of a field deleted since, whose privacy nothing
  records any more.

  A name is a field's own only from the day the field was created: a map stored
  before that holds, under the same key, the value of an earlier field that is
  gone, and it is left out too. The day of a rename is not recorded, so:

    * a renamed field's **current** name is its own only from the definition's
      last change (`updated_at`), which is the rename or later. Any later edit
      of the definition, its label say, moves that day: what was saved under the
      current name before the edit is left out of history until the document's
      custom fields are saved again;
    * a **former** name is its own from the day the field was created, unless
      the map also holds another name of the same field: a field has one name at
      a time, so one of the two keys is another field's, and nothing says which.

  What this cannot tell: a private field that took a public field's former name
  and was deleted since. A map from its day is shown under that key if the
  public field was empty in it.

  Only top-level keys are judged. A group's sub-field, an item type's and a
  link field cannot be private, so the rows and items of a public field are
  served as stored.

  ## When the cached names are behind

  The names are cached (`all/1`). Between a field's commit and the bust, or
  until the TTL on a node that missed the broadcast, a reader below editor
  sees:

    * a field added, renamed or made public: its value missing, until the bust;
    * a field **made private**, or a private one given a name that was public
      until then: its value, until the bust. The cache still says that name is
      public.

  No such reader gets a value under a name the cache does not know, which is
  what a private field that was just renamed has.

  A non-editor cannot probe a value through `custom_filter` / `custom_sort`
  either: naming a private field there is refused as an unknown field.

  Only plain, top-level types can be private (`types/0`), and a private field
  cannot be searchable, a name of the record, or delivered as plain text —
  `KilnCMS.CMS.Validations.PrivateField` says why. A `:user` field (a console
  account) is always private.
  """

  alias KilnCMS.Cache
  alias KilnCMS.CMS.ContentTypes

  @ttl :timer.minutes(5)

  # The types whose stored value stays where it is put. See
  # `Validations.PrivateField` for why the others cannot be private — `:group`
  # and `:flexible` hold nested values the masking never looks inside.
  @types [:string, :text, :integer, :float, :boolean, :date, :datetime, :url, :select, :user]

  @doc "The field types a private field may have."
  @spec types() :: [atom()]
  def types, do: @types

  @doc "The names of the private fields among `definitions`."
  @spec names([struct()]) :: [String.t()]
  def names(definitions), do: for(%{private: true, name: name} <- definitions, do: name)

  @doc """
  The names a reader below editor may be given among `definitions`, a type's
  own. For what a write derives from the map and stores: it reads the
  definitions with the write, since a value stored from names the cache was
  behind on would outlast the cache.
  """
  @spec public_names([struct()]) :: [String.t()]
  def public_names(definitions),
    do: Enum.map(definitions, & &1.name) -- names(definitions)

  @doc """
  `values` without the private fields among `definitions`. A non-map (an
  unselected `%Ash.NotLoaded{}`, `nil`) passes through.
  """
  @spec drop(term(), [struct()]) :: term()
  def drop(values, definitions) when is_map(values) and not is_struct(values) do
    case names(definitions) do
      [] -> values
      names -> Map.drop(values, names)
    end
  end

  def drop(values, _definitions), do: values

  @doc """
  The private field names of `document`'s own type, from the site's cached
  map (`all/1`) rather than a definitions read — for the paths that run per
  record in a batch.

  The site is the document's `org_id`, else `tenant` (a read that did not
  select `org_id`), else the default org.
  """
  @spec names_for(struct(), term()) :: [String.t()]
  def names_for(document, tenant \\ nil),
    do: names_in(:private, org_id(document, tenant), scope(document))

  @doc """
  The names a reader below editor may be given on `document`: declared by its
  type and not private. Cached and resolved like `names_for/2`.
  """
  @spec public_names_for(struct(), term()) :: [String.t()]
  def public_names_for(document, tenant \\ nil),
    do: names_in(:public, org_id(document, tenant), scope(document))

  @doc """
  `values`, a history snapshot's custom fields stored at `stored_at`, as a
  reader below editor may be given them: the keys that were the names of public
  fields by then ("Declared or absent"). `scope` is the key `all/1` files a
  type's fields under.
  """
  @spec keep_snapshot(term(), Ash.UUID.t(), atom() | Ash.UUID.t(), DateTime.t()) :: term()
  def keep_snapshot(values, org_id, scope, %DateTime{} = stored_at)
      when is_map(values) and not is_struct(values) do
    keep(values, names_at(names_in(:snapshot, org_id, scope), values, stored_at))
  end

  def keep_snapshot(values, _org_id, _scope, _stored_at), do: values

  @doc """
  The names `keep_snapshot/4` keeps of `values`, by `definitions` read with a
  write rather than the cached ones.
  """
  @spec snapshot_names([struct()], map(), DateTime.t()) :: [String.t()]
  def snapshot_names(definitions, values, stored_at) do
    {private, public} = Enum.split_with(definitions, & &1.private)
    public |> names_by_day(private) |> names_at(values, stored_at)
  end

  defp names_at(names_by_day, values, stored_at) do
    held = held(values)

    for {name, since, other_names} <- names_by_day,
        by?(since, stored_at),
        not Enum.any?(other_names, &(&1 in held)),
        do: name
  end

  @doc """
  The keys of `values`, stored at `stored_at`, that may each be the value of a
  public field among `definitions` or of a field deleted since: the map holds
  more than one name of that field, and it did not certainly have its current
  one by then. A key that was another field's name by then is that field's.
  """
  @spec ambiguous_names([struct()], map(), DateTime.t()) :: [String.t()]
  def ambiguous_names(definitions, values, stored_at) do
    held = held(values)
    own = for %{name: name} = field <- definitions, by?(since(field), stored_at), do: name

    definitions
    |> Enum.reject(&(&1.private or &1.name in own))
    |> Enum.flat_map(fn field ->
      case Enum.filter([field.name | field.former_names || []], &(&1 in held and &1 not in own)) do
        [_, _ | _] = names -> names
        _one_or_none -> []
      end
    end)
    |> Enum.uniq()
  end

  defp held(values), do: Enum.map(Map.keys(values), &to_string/1)

  defp by?(since, stored_at), do: DateTime.compare(since, stored_at) != :gt

  @doc "`values` with only the keys in `names`, whether they are strings or atoms."
  @spec keep(term(), [String.t()]) :: term()
  def keep(values, names) when is_map(values) and not is_struct(values),
    do: Map.filter(values, fn {key, _value} -> to_string(key) in names end)

  def keep(values, _names), do: values

  @doc """
  `values` as a reader below editor may be given them: only `document`'s
  declared, non-private fields (`public_names_for/2`).
  """
  @spec drop_for(term(), struct(), term()) :: term()
  def drop_for(values, document, tenant \\ nil)

  # Nothing to drop, so nothing to look up: an empty map costs no read.
  def drop_for(values, _document, _tenant) when values == %{}, do: values

  def drop_for(values, document, tenant) when is_map(values) and not is_struct(values),
    do: keep(values, public_names_for(document, tenant))

  def drop_for(values, _document, _tenant), do: values

  @doc """
  `drop_for/3` for the values `document` held at some moment in the past, whose
  keys are the field names of that day (`keep_snapshot/4`). `stored_at` is when
  that map was written, not when the state holding it was published: a later
  write that left the map alone did not make its keys any younger.
  """
  @spec drop_from_snapshot(term(), struct(), DateTime.t(), term()) :: term()
  def drop_from_snapshot(values, document, stored_at, tenant \\ nil),
    do: keep_snapshot(values, org_id(document, tenant), scope(document), stored_at)

  @doc """
  Every private field on the site, keyed by its owner: a compiled type's atom,
  or a dynamic type's definition id.

  Cached per site like `KilnCMS.CMS.NameFields`, and busted with the type
  registry by the same hook (`KilnCMS.CMS.Changes.BustTypeRegistry`), after
  the write commits — so a read racing the write cannot re-cache "not
  private", and a field made private is private on the next read.
  """
  @spec all(Ash.UUID.t()) :: %{optional(atom() | Ash.UUID.t()) => [String.t()]}
  def all(org_id), do: registry(org_id).private

  defp names_in(kind, org_id, scope),
    do: org_id |> registry() |> Map.fetch!(kind) |> Map.get(scope, [])

  # Every kind of name in one entry, from one read: a second key could be a
  # definition write apart from the first.
  defp registry(org_id) do
    if ContentTypes.cache_registry?() do
      Cache.fetch(Cache.private_fields_key(org_id), @ttl, fn -> load(org_id) end)
    else
      load(org_id)
    end
  end

  # A field of a type this release does not know (#2605) is declared, and
  # private or not, all the same: `private` does not depend on the type, and
  # its value is still stored.
  defp load(org_id) do
    KilnCMS.CMS.list_field_definitions!(
      query: [
        filter: [
          link_of_id: [is_nil: true],
          group_of_id: [is_nil: true],
          flex_of_id: [is_nil: true]
        ],
        select: [
          :name,
          :former_names,
          :private,
          :content_type,
          :type_definition_id,
          :inserted_at,
          :updated_at
        ]
      ],
      actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
      authorize_with: :error,
      tenant: org_id,
      context: KilnCMS.CMS.FieldDefinition.all_types_context()
    )
    |> Enum.reject(&KilnCMS.CMS.FieldDefinition.orphaned?/1)
    |> Enum.group_by(&owner/1)
    |> Enum.reduce(%{private: %{}, public: %{}, snapshot: %{}}, &file/2)
  end

  defp file({owner, definitions}, registry) do
    {private, public} = Enum.split_with(definitions, & &1.private)
    private_names = private |> Enum.map(& &1.name) |> Enum.uniq()
    public_names = public |> Enum.map(& &1.name) |> Enum.uniq()

    # `all/1` lists only the types that have a private field.
    registry =
      if private_names == [],
        do: registry,
        else: put_in(registry, [:private, owner], private_names)

    registry
    |> put_in([:public, owner], public_names -- private_names)
    |> put_in([:snapshot, owner], names_by_day(public, private))
  end

  # Every name the public fields have carried and no private one has, as
  # `{name, since when it is the field's, the field's other names}`: see
  # "Declared or absent". Two public fields can share a name (the second took
  # one the first gave up), and either's value may be shown.
  defp names_by_day(public, private) do
    taken = MapSet.new(private, & &1.name) |> MapSet.union(MapSet.new(former_names(private)))

    for definition <- public,
        {name, since, other_names} <- names_over_time(definition),
        name not in taken,
        do: {name, since, other_names}
  end

  defp names_over_time(%{name: name} = definition) do
    names = [name | definition.former_names || []]
    former = for once <- tl(names), do: {once, definition.inserted_at, names -- [once]}

    [{name, since(definition), []} | former]
  end

  # Since when the current name is certainly the field's own.
  defp since(%{former_names: [_ | _], updated_at: updated_at}), do: updated_at
  defp since(%{inserted_at: inserted_at}), do: inserted_at

  defp former_names(definitions), do: Enum.flat_map(definitions, &(&1.former_names || []))

  defp owner(%{type_definition_id: nil, content_type: type}), do: type
  defp owner(%{type_definition_id: id}), do: id

  defp org_id(document, tenant) do
    case Map.get(document, :org_id) do
      id when is_binary(id) -> id
      _ -> KilnCMS.Accounts.org_id(tenant)
    end
  end

  # A dynamic entry's fields belong to its type definition; a compiled
  # document's to its type.
  defp scope(document) do
    case Map.get(document, :type_definition_id) do
      id when is_binary(id) -> id
      _ -> ContentTypes.type_atom(document.__struct__)
    end
  end
end
