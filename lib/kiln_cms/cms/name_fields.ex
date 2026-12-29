defmodule KilnCMS.CMS.NameFields do
  @moduledoc """
  The custom fields that *name* a record — `names_record: true` on their
  `KilnCMS.CMS.FieldDefinition` — per content type, for one site.

  A content type's title is not always the only name its records answer
  to: an herb has a Latin binomial and a pinyin spelling, a product a trade
  name, a person a former name. Those live in `custom_fields`, which the
  keyword leg did not index unless the field was flagged `searchable`
  (`KilnCMS.CMS.SearchableFields`), and which nothing treated as a *name* — so
  "astragalus membranaceus" found nothing that "Huang Qi" found, although
  both name one record. A flagged field's value is now weighted `A` in
  `search_vector`, like the title, whether or not it is also `searchable`
  (#2175 A3, `KilnCMS.CMS.Changes.SetSearchText`). The alias leg of `KilnCMS.Search.hybrid/3` runs the
  title leg's phrase match over every field flagged here, and the per-type
  semantic routes exempt a record so named from the relevance floor, as
  they do for its title (the "Why Shen Beat Huang Qi" report's entity case,
  generalized past the title column).

  Read per search, so cached per site the way the dynamic-type registry is,
  under the same TTL and busted by the same write hook
  (`KilnCMS.CMS.Changes.BustTypeRegistry` runs on every field-definition
  write) — a flag flipped in the editor is read by the next search. The
  alias and compound legs prefilter on the names each row was indexed with
  (`name_lexemes`, generated from `search_weighted`), so the flip reaches a
  document as it is indexed again: the type's published documents are
  re-fired on the flip, and a draft catches up on its next save.
  """

  import Ash.Expr, only: [expr: 1]

  alias KilnCMS.Cache
  alias KilnCMS.CMS.ContentTypes

  @ttl :timer.minutes(5)

  @doc """
  The flagged field names for `resource` on the site `tenant` (an org, an id,
  or nil for the default org) — `[]` when none is flagged, which is what
  keeps the alias leg free for every type that has no aliases.

  A compiled type's fields are keyed by its type atom. The shared entry tier
  answers with every flagged field of every dynamic type on the site: the
  names some row of the table may answer to, not the names of any one row.
  `Entry` rows of every type share one table, and a field one type flags is
  not a name on a row of another type, where the same field name may hold a
  private value — so nothing may match a row on this list alone. Match
  through `row_names/2` and `row_fields/3`, which hold each row to its own
  type's flags.
  """
  @spec for_resource(module(), KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          [String.t()]
  def for_resource(resource, tenant) do
    case ContentTypes.type_atom(resource) do
      nil -> []
      type -> Map.get(all(KilnCMS.Accounts.org_id(tenant)), type, [])
    end
  end

  @doc """
  The names flagged on a row's own type, as an expression over a row of
  `resource` that yields a `text[]` — or `nil` when the site flags none for
  the resource.

  A compiled type's rows are all of one type, so it is the list itself. A
  row of the shared entry tier looks its own `type_definition_id` up among
  the site's dynamic types, and a row of a type that flags nothing gets the
  empty array.

  The lookup names nothing but the row, so inside the legs' per-field
  `EXISTS` Postgres runs it once per row, not once per field of the row, and
  the map itself, in a scalar subselect that names nothing at all, is parsed
  once per statement.
  """
  @spec row_names(module(), KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          Ash.Expr.t() | nil
  def row_names(resource, tenant) do
    case {for_resource(resource, tenant), entry_tier?(resource)} do
      {[], _entry?} ->
        nil

      {names, false} ->
        names

      {_names, true} ->
        by_type = tenant |> KilnCMS.Accounts.org_id() |> by_entry_type() |> Jason.encode!()

        expr(
          fragment(
            "ARRAY(SELECT jsonb_array_elements_text((SELECT (?::text)::jsonb) -> (?)::text))",
            ^by_type,
            type_definition_id
          )
        )
    end
  end

  @doc """
  The `custom_fields` the flagged field `name` may be read from on a row of
  `resource`, as an expression: the row's own where its type flags `name`,
  SQL `NULL` on a row of a dynamic type that does not.
  """
  @spec row_fields(module(), KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil, String.t()) ::
          Ash.Expr.t()
  def row_fields(resource, tenant, name) do
    if entry_tier?(resource) do
      types =
        for {type_id, names} <- by_entry_type(KilnCMS.Accounts.org_id(tenant)),
            name in names,
            do: type_id

      expr(
        fragment(
          "CASE WHEN (?)::text = ANY(?::text[]) THEN ? END",
          type_definition_id,
          ^types,
          custom_fields
        )
      )
    else
      expr(custom_fields)
    end
  end

  @doc """
  The same scoping for a record already read: a function from a record of
  `resource` to the names its own type flags. A record of the shared entry
  tier read without its `type_definition_id` has none.
  """
  @spec record_names(module(), KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          (struct() -> [String.t()])
  def record_names(resource, tenant) do
    if entry_tier?(resource) do
      by_type = by_entry_type(KilnCMS.Accounts.org_id(tenant))
      fn record -> Map.get(by_type, Map.get(record, :type_definition_id), []) end
    else
      names = for_resource(resource, tenant)
      fn _record -> names end
    end
  end

  defp entry_tier?(resource), do: ContentTypes.type_atom(resource) == :entry

  @doc "Every flagged field on the site, grouped by content type atom (`:entry` for dynamic types)."
  @spec all(Ash.UUID.t()) :: %{optional(atom()) => [String.t()]}
  def all(org_id), do: flagged(org_id).by_type

  @doc "The site's dynamic types that flag a field, each `type_definition_id` with its flagged names."
  @spec by_entry_type(Ash.UUID.t()) :: %{optional(Ash.UUID.t()) => [String.t()]}
  def by_entry_type(org_id), do: flagged(org_id).by_entry_type

  defp flagged(org_id) do
    if ContentTypes.cache_registry?() do
      Cache.fetch(Cache.name_fields_key(org_id), @ttl, fn -> load(org_id) end)
    else
      load(org_id)
    end
  end

  # System read: this is the schema of the site's fields, not content, and
  # the search legs that consult it run under their own read policies. Run as
  # the system actor (`FieldDefinition` admits it for reads), failing closed:
  # a refused read raises rather than caching "no name fields".
  defp load(org_id) do
    definitions =
      KilnCMS.CMS.list_field_definitions!(
        query: [filter: [names_record: true]],
        actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
        authorize_with: :error,
        tenant: org_id
      )
      # A definition whose content type is gone (#1770) names no record.
      |> Enum.reject(&KilnCMS.CMS.FieldDefinition.orphaned?/1)

    %{
      by_type: names_by(definitions, &owner/1),
      by_entry_type:
        definitions
        |> Enum.reject(&is_nil(&1.type_definition_id))
        |> names_by(& &1.type_definition_id)
    }
  end

  defp names_by(definitions, key) do
    definitions
    |> Enum.group_by(key, & &1.name)
    |> Map.new(fn {type, names} -> {type, Enum.uniq(names)} end)
  end

  defp owner(%{type_definition_id: nil, content_type: type}), do: type
  defp owner(_dynamic), do: :entry
end
