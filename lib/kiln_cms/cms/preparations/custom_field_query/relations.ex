defmodule KilnCMS.CMS.Preparations.CustomFieldQuery.Relations do
  @moduledoc """
  The relationship operators of `custom_filter` (workstream R6 of
  `docs/relationships-plan.md`): `has` (any of), `has_all`, `has_none` and
  `count`, on a `:reference` custom field and on the built-in `tags` and
  `related_<type>s` relationships.

  A reference field's operators compile to `exists` (or a `count`) over the
  record's outgoing `content_links` edges — `kind: :reference`, the field's
  name, the target id — which the `(org_id, source_id, target_id, kind,
  field)` identity index serves. They never scan the jsonb snapshot. `eq` and
  `in` keep their snapshot meaning (`CustomFieldQuery`).

  `count` is an unrelated aggregate on `ContentLink` since Ash 3.42 (see
  `edge_count/1`), about 3x the cost of the old related one because ash_sql's
  lateral path applies its filter three times; a count that means "none"
  (`eq 0`, `lte 0`, `lt 1`) is a `not exists` probe instead.

  ## Who may see a match

  An edge is only visible to a reader who may read both of its ends
  (`KilnCMS.CMS.Checks.LinkEndsReadable`). The source is the record being
  filtered, which the read policy already gates. The target is gated here:
  every edge condition carries `exists(<target resource>, id ==
  parent(target_id) and <the reader's read filter on it>)`, the filter
  being the one `Ash.can/3` derives from the target resource's own read
  policy for this actor — so it cannot drift from it, and a filter cannot be
  used to learn that a draft target exists. A draft-only match returns
  nothing to an anonymous reader and the record to an editor; `count` counts
  only the targets the reader could open; `has_none` of a target the reader
  cannot see is true, as if it were not there.

  The filter is built from the query's actor whether or not the read itself
  is authorized: a delivery read that runs `authorize?: false` and carries no
  actor is gated as an anonymous reader, never as nobody-checked.

  Tags are world-readable taxonomy (D7) and need no gate.
  """

  import Ash.Expr

  alias KilnCMS.CMS.ContentTypes

  @operators ~w(has has_all has_none count)
  @count_operators ~w(eq gt gte lt lte)

  # A bound on the ids one operator takes: each id of `has_all` is its own
  # `exists`, and a query string is no place for an unbounded list.
  @max_ids 100

  @uuid_pattern "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

  @doc "The operators this module answers."
  @spec operators() :: [String.t()]
  def operators, do: @operators

  @doc "The most ids one `has` / `has_all` / `has_none` accepts."
  @spec max_ids() :: pos_integer()
  def max_ids, do: @max_ids

  @doc """
  The built-in relationship `name` names on `resource` that these operators
  apply to, or nil: `"tags"`, or the resource's own `"related_<type>s"`.
  """
  @spec builtin(module(), String.t()) :: {:tags | :related, atom()} | nil
  def builtin(resource, name) do
    with %{type: :many_to_many, name: rel} <- relationship(resource, name) do
      cond do
        rel == :tags -> {:tags, rel}
        String.starts_with?(name, "related_") -> {:related, rel}
        true -> nil
      end
    end
  end

  defp relationship(resource, name) do
    resource
    |> Ash.Resource.Info.relationships()
    |> Enum.find(&(Atom.to_string(&1.name) == name))
  end

  @doc """
  The expression for one relationship operator on a `:reference` field
  definition, or `{:error, message}`. `ctx` carries `:resource`, `:actor` and
  `:tenant`.
  """
  @spec reference(map(), String.t(), term(), map()) :: {:ok, term()} | {:error, String.t()}
  def reference(%{name: name} = definition, op, raw, ctx) do
    edge = fn extra ->
      readable = readable_target(target_resources(definition, ctx), ctx)
      expr(kind == :reference and field == ^name and ^readable and ^extra)
    end

    operator(op, raw, name, edge)
  end

  @doc """
  The expression for a link-field filter (R3): the record has **some**
  `:reference` edge of `definition`'s field whose target the reader may read
  and whose `metadata` satisfies `condition` (built over the edge by
  `CustomFieldQuery`). The same edge and the same gate as `has`.

  `targets` ties the condition to the edges pointing at those ids (#2044):
  "this person is the photographer", rather than "someone is". `nil` — any
  edge of the field — is what a link filter always meant.
  """
  @spec link(map(), term(), map(), [Ash.UUID.t()] | nil) :: term()
  def link(%{name: name} = definition, condition, ctx, targets \\ nil) do
    readable = readable_target(target_resources(definition, ctx), ctx)
    on_targets = if targets, do: expr(target_id in ^targets), else: expr(true)

    expr(
      exists(
        content_links,
        kind == :reference and field == ^name and ^on_targets and ^readable and ^condition
      )
    )
  end

  @doc """
  The sort key of a single-valued `:reference` or `:media` field (#2444): the
  target's **current** title (a media item's current filename) when the
  caller may read the target, SQL `NULL` otherwise.

  Two properties make it safe to order by:

    * It is read from the target, not from the snapshot stored in
      `custom_fields`, so a renamed target sorts under its new name. (An
      editor's list still shows the stored label until the referrer is saved
      again; masking and relabeling apply to non-editor reads only.)
    * The same read filter that gates `has` / `count` (`readable_target/2`,
      derived from the target resource's own policy for this actor) is inside
      the key, so a target the caller cannot read has no key: it sorts with
      the unset records and its title, and where it would have sorted, never
      leave the database. The order never rises above what the caller may
      read. The target must also be in the query's own organization, whatever
      id the stored snapshot names. A preview grant (shared draft) is not
      honored here: that target sorts as unreadable.

  A reference may point at several types (`target_types`): each is its own
  correlated subquery on its primary key and they are `coalesce`d, since an
  id lives in one table. A field whose target type no longer resolves probes
  every content resource, like `LinkEndsReadable`. `ctx` carries `:actor` and
  `:tenant`.

  ## Cost, and the cap

  Measured at 100,000 referrers (`custom_sort_target_key_benchmark_test.exs`,
  `docs/json-api.md`): the whole table costs about 1 s with one probed type
  and about 1 s more per added type, and the same read narrowed to 1,000
  rows costs 10-60 ms at any of them. The cost is linear in the number of
  probed resources, so the sort is refused (`{:error, message}`) for a field
  that would probe more than `max_sort_targets/0`, instead of letting an
  overlay with many content types turn one request into a multi-second scan.
  Not a refusal of the unresolved-type fallback as such: on a default build
  that is three resources, the same as a declared three-type field.
  """
  @spec sort_key(map(), map()) :: {:ok, term()} | {:error, String.t()}
  def sort_key(%{field_type: :media, name: name}, ctx),
    do: {:ok, target_key([KilnCMS.CMS.MediaItem], :filename, name, ctx)}

  def sort_key(%{field_type: :reference, name: name} = definition, ctx) do
    resources = target_resources(definition, ctx)
    max = max_sort_targets()

    if length(resources) > max do
      {:error,
       "custom field #{inspect(name)} (reference) targets #{length(resources)} content types " <>
         "and is not sortable: a sort looks the target up in each, at most #{max} are allowed; " <>
         "narrow the field's target types or sort by a built-in"}
    else
      {:ok, target_key(resources, :title, name, ctx)}
    end
  end

  @default_max_sort_targets 8

  @doc """
  The most content resources a reference sort probes per row. Settable with
  `config :kiln_cms, :reference_sort_max_targets` (the tests lower it).
  """
  @spec max_sort_targets() :: pos_integer()
  def max_sort_targets,
    do: Application.get_env(:kiln_cms, :reference_sort_max_targets, @default_max_sort_targets)

  # The snapshot's id as a uuid, or NULL for anything else a row may hold
  # under the name (a retyped field, a list, a seeded string).
  defp target_key(resources, label, name, ctx) do
    # The snapshot id is data an editor wrote: the target must also be in the
    # query's own organization, whatever its read filter says.
    org_id = KilnCMS.Accounts.org_id(ctx.tenant)

    id =
      expr(
        fragment(
          "(CASE WHEN jsonb_typeof(? -> ?::text) = 'object' AND (? -> ?::text ->> 'id') ~* ? THEN (? -> ?::text ->> 'id')::uuid END)",
          ^ref(:custom_fields),
          ^name,
          ^ref(:custom_fields),
          ^name,
          ^@uuid_pattern,
          ^ref(:custom_fields),
          ^name
        )
      )

    resources
    |> Enum.map(fn resource ->
      case read_filter(resource, ctx) do
        false ->
          expr(type(nil, :string))

        filter ->
          unrelated_first(
            resource,
            label,
            expr(id == parent(^id) and org_id == ^org_id and ^filter)
          )
      end
    end)
    |> Enum.reduce(fn key, acc -> expr(fragment("COALESCE(?, ?)", ^acc, ^key)) end)
  end

  # `first(Resource, field: label, query: [filter: filter])` with the
  # resource known only at runtime.
  # authorize?: false — the filter carries the reader's gate (`read_filter/2`), as `count` does above
  defp unrelated_first(resource, label, filter),
    do: expr(first(^resource, field: ^label, query: [filter: ^filter], authorize?: false))

  @doc """
  The ids of a link filter's `target` (#2044): one id or a list, at most
  `max_ids/0`, each a UUID. `label` names the filter in the error.
  """
  @spec link_targets(term(), String.t()) :: {:ok, [Ash.UUID.t()]} | {:error, String.t()}
  def link_targets(raw, label), do: ids(raw, label, "target")

  @doc """
  The expression for one relationship operator on a built-in relationship
  (`builtin/2`'s result), or `{:error, message}`.
  """
  @spec builtin_condition({:tags | :related, atom()}, String.t(), term(), map()) ::
          {:ok, term()} | {:error, String.t()}
  def builtin_condition({:tags, _rel}, op, raw, _ctx) when op in ~w(has has_all has_none) do
    with {:ok, ids} <- ids(raw, "tags", op) do
      {:ok, tags_condition(op, ids)}
    end
  end

  # `related_<type>s` is the `kind: :related` rows with no `field`
  # (`KilnCMS.CMS.RelatedLink`'s base filter), so the same rule applies here.
  # Its destination is the resource itself.
  def builtin_condition({:related, rel}, op, raw, ctx) when op in ~w(has has_all has_none) do
    edge = fn extra ->
      readable = readable_target([ctx.resource], ctx)
      expr(kind == :related and is_nil(field) and ^readable and ^extra)
    end

    operator(op, raw, Atom.to_string(rel), edge)
  end

  def builtin_condition({_kind, rel}, op, _raw, _ctx) do
    {:error, "#{rel} only supports has/has_all/has_none (got #{inspect(op)})"}
  end

  # --- operators ----------------------------------------------------------------

  # `edge.(extra)` is the condition on one `content_links` row: its kind and
  # field, the reader's gate on the target, and `extra`.
  defp operator(op, raw, name, edge) when op in ~w(has has_all has_none) do
    with {:ok, ids} <- ids(raw, name, op) do
      {:ok, edge_condition(op, ids, edge)}
    end
  end

  defp operator("count", raw, name, edge) do
    with {:ok, comparisons} <- count_comparisons(raw, name) do
      linked = edge.(true)

      comparisons
      |> Enum.map(fn
        # "No readable edge" needs no count: an index probe, like `has_none`.
        {cmp, n} when {cmp, n} in [{"eq", 0}, {"lte", 0}, {"lt", 1}] ->
          expr(not exists(content_links, ^linked))

        {cmp, n} ->
          compare(cmp, edge_count(linked), n)
      end)
      |> Enum.reduce(&expr(^&2 and ^&1))
      |> then(&{:ok, &1})
    end
  end

  # The number of the record's outgoing edges that satisfy `linked`.
  #
  # An unrelated aggregate on `ContentLink`, tied to the record by
  # `source_id`, the attribute the `content_links` relationship joins on. Not
  # `count(content_links, ...)`: since Ash 3.41 the refs in a related
  # aggregate's filter are treated as the caller's input, so the read
  # authorizes the `content_links` path against `ContentLink`'s read policy
  # whatever the aggregate's `authorize?` says. That policy's both-ends check
  # is a runtime one, which no filter can express, and the read is refused.
  # An unrelated aggregate is authorized by its own `authorize?` alone.
  #
  # It costs more than the related aggregate did: ash_sql's lateral path for
  # an unrelated aggregate applies its filter three times, so each edge
  # probes the target gate three times (about 3x on the R6 benchmark, Ash
  # 3.42.1). A comparison that means "none" avoids it (`operator/4`).
  defp edge_count(linked) do
    filter = expr(source_id == parent(id) and ^linked)

    # `linked` gates the target; the source is the record being read (moduledoc).
    # authorize?: false — both ends of every counted edge are already gated
    expr(count(KilnCMS.CMS.ContentLink, query: [filter: ^filter], authorize?: false))
  end

  defp edge_condition("has", ids, edge) do
    linked = edge.(expr(target_id in ^ids))
    expr(exists(content_links, ^linked))
  end

  defp edge_condition("has_none", ids, edge) do
    expr(not (^edge_condition("has", ids, edge)))
  end

  # One `exists` per id: each is an index probe, where a `count(DISTINCT
  # target_id) = n` would aggregate every matching edge.
  defp edge_condition("has_all", ids, edge) do
    ids
    |> Enum.map(fn id ->
      linked = edge.(expr(target_id == ^id))
      expr(exists(content_links, ^linked))
    end)
    |> Enum.reduce(&expr(^&2 and ^&1))
  end

  defp tags_condition("has", ids), do: expr(exists(tags, id in ^ids))
  defp tags_condition("has_none", ids), do: expr(not exists(tags, id in ^ids))

  defp tags_condition("has_all", ids) do
    ids
    |> Enum.map(&expr(exists(tags, id == ^&1)))
    |> Enum.reduce(&expr(^&2 and ^&1))
  end

  defp compare("eq", count, n), do: expr(^count == ^n)
  defp compare("gt", count, n), do: expr(^count > ^n)
  defp compare("gte", count, n), do: expr(^count >= ^n)
  defp compare("lt", count, n), do: expr(^count < ^n)
  defp compare("lte", count, n), do: expr(^count <= ^n)

  # --- the reader's gate on the target --------------------------------------------

  # The resources a field's targets live in. One type today (`target_type`);
  # `target_types` (R2) lists several. A name that no longer resolves falls
  # back to every content resource, like `LinkEndsReadable`.
  defp target_resources(definition, ctx) do
    names =
      case Map.get(definition, :target_types) do
        [_ | _] = names -> names
        _ -> List.wrap(Map.get(definition, :target_type))
      end

    resolved = Enum.map(names, &resource_for(&1, ctx.tenant))

    if names == [] or Enum.any?(resolved, &is_nil/1),
      do: all_resources(),
      else: Enum.uniq(resolved)
  end

  defp resource_for(name, tenant) do
    case ContentTypes.get(name, tenant) do
      %{source: :dynamic} -> KilnCMS.CMS.Entry
      %{resource: resource} when is_atom(resource) and not is_nil(resource) -> resource
      _ -> nil
    end
  end

  defp all_resources do
    ContentTypes.blocks_resources() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
  end

  # True when the edge's target is a row of one of `resources` the reader may
  # read: an unrelated `exists` carrying the read filter `Ash.can/3` derives
  # from that resource's policy for this actor (what Ash itself applies to an
  # unrelated `exists` written in a caller's filter).
  #
  # `IS TRUE` changes nothing about the value (it is never NULL) and
  # everything about the plan. A bare `EXISTS` in the edge condition is
  # pulled up into a join, and inside `count`'s per-record LATERAL Postgres
  # then re-hashed every readable target once per record: 5.3 s to scan
  # 20,000 posts over 600k edges. Wrapped, it stays a subplan, which
  # Postgres hashes once per query and probes per edge: 135 ms for the same
  # scan (R6 in `docs/relationships-plan.md`).
  defp readable_target(resources, ctx) do
    resources
    |> Enum.map(fn resource ->
      case read_filter(resource, ctx) do
        false -> expr(false)
        filter -> unrelated_exists(resource, expr(id == parent(target_id) and ^filter))
      end
    end)
    |> Enum.reduce(&expr(^&2 or ^&1))
    |> then(&expr(fragment("(?) IS TRUE", ^&1)))
  end

  # `exists(Resource, …)` with the resource known only at runtime: the struct
  # the `expr` macro builds for a literal module.
  defp unrelated_exists(resource, condition) do
    %Ash.Query.Exists{path: [], resource: resource, expr: condition, at_path: [], related?: false}
  end

  # In-memory (`run_queries?: false`): one policy evaluation per target
  # resource and condition, no query.
  defp read_filter(resource, %{actor: actor, tenant: tenant}) do
    action = Ash.Resource.Info.primary_action!(resource, :read)

    query =
      Ash.Query.for_read(resource, action.name, %{},
        actor: actor,
        tenant: tenant,
        authorize?: true
      )

    case Ash.can(query, actor,
           run_queries?: false,
           pre_flight?: false,
           alter_source?: true,
           no_check?: true,
           return_forbidden_error?: true,
           maybe_is: false
         ) do
      {:ok, true, %{filter: nil}} -> true
      {:ok, true, %{filter: %Ash.Filter{expression: expression}}} -> expression
      {:ok, true} -> true
      # Refused outright, or not decidable as a filter: no target is
      # readable. Denying is the safe direction for a read.
      _ -> false
    end
  end

  # --- input ------------------------------------------------------------------------

  defp ids(raw, name, op) do
    raw = if is_binary(raw), do: [raw], else: raw

    cond do
      not is_list(raw) ->
        {:error, "#{op} for #{inspect(name)} takes an id or a list of ids"}

      raw == [] ->
        {:error, "#{op} for #{inspect(name)} needs at least one id"}

      length(raw) > @max_ids ->
        {:error, "#{op} for #{inspect(name)} takes at most #{@max_ids} ids"}

      true ->
        cast_ids(raw, name, op)
    end
  end

  defp cast_ids(raw, name, op) do
    raw
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case Ash.Type.cast_input(:uuid, item) do
        {:ok, id} when is_binary(id) -> {:cont, {:ok, [id | acc]}}
        _ -> {:halt, {:error, "#{op} for #{inspect(name)}: #{inspect(item)} is not an id"}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  # A bare number is `eq`; a map holds `eq`/`gt`/`gte`/`lt`/`lte`. Public for
  # the `count` of a scalar list (`CustomFieldQuery.Lists`).
  @doc false
  def count_comparisons(raw, name) when not is_map(raw),
    do: count_comparisons(%{"eq" => raw}, name)

  def count_comparisons(raw, name) when map_size(raw) == 0,
    do: {:error, "count for #{inspect(name)} needs a comparison (eq/gt/gte/lt/lte)"}

  def count_comparisons(raw, name) do
    Enum.reduce_while(raw, {:ok, []}, fn {cmp, value}, {:ok, acc} ->
      case count_comparison(to_string(cmp), value, name) do
        {:ok, comparison} -> {:cont, {:ok, [comparison | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp count_comparison(cmp, _value, name) when cmp not in @count_operators do
    {:error, "unknown count comparison #{inspect(cmp)} for #{inspect(name)} (eq/gt/gte/lt/lte)"}
  end

  defp count_comparison(cmp, value, name) do
    case count_value(value) do
      {:ok, n} -> {:ok, {cmp, n}}
      :error -> {:error, "count for #{inspect(name)} takes a whole number ≥ 0"}
    end
  end

  defp count_value(n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp count_value(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp count_value(_raw), do: :error
end
