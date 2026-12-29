defmodule KilnCMS.CMS.HiddenFields do
  @moduledoc """
  The read side of per-custom-field grants (#2281): which private custom fields
  an **editor** under a `field_read_grants` restriction may not see on a given
  document, and how to leave them out of a record, a working copy or a
  version's `changes`.

  `KilnCMS.CMS.Preparations.MaskPrivateFields` (reads),
  `KilnCMS.CMS.Changes.MaskHiddenFields` (mutation results) and
  `KilnCMS.CMS.Preparations.MaskVersionFields` (history) all decide through
  here, so the three cannot disagree. The grammar is `KilnCMS.CMS.FieldAccess`;
  a private field is always a top-level plain scalar
  (`KilnCMS.CMS.PrivateFields.types/0`), so only top-level keys are ever hidden
  and a group's rows carry nothing to drop.

  Callers decide WHEN to mask (skip `authorize?: false`, a system actor, an
  admin, a non-editor — who has a coarser rule of their own); this module
  answers WHAT, for an actor already known to be an editor of the org.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldAccess
  alias KilnCMS.CMS.PrivateFields

  @doc """
  The private custom field names `actor` may not see on `document` (a content
  record, selected with `org_id` and, for an entry, `type_definition_id`).
  `[]` for an editor with no read restriction for the document's type.
  """
  @spec names(map(), struct(), term()) :: [String.t()]
  def names(actor, %{} = document, tenant \\ nil) do
    org_id = org_id(document, tenant)
    type = ContentTypes.grant_key(document)

    case Scoping.field_read_grant(actor, org_id, type) do
      nil -> []
      read -> restricted(actor, org_id, type, read, PrivateFields.names_for(document, tenant))
    end
  end

  @doc """
  Like `names/3` for a document the caller can only name by its scope: `scope`
  is the key `PrivateFields.all/1` files its fields under (a type atom, or a
  dynamic type's definition id) and `type` its grant key (`ContentTypes`).
  """
  @spec names_for_scope(map(), Ash.UUID.t(), atom() | Ash.UUID.t(), String.t() | :unknown | nil) ::
          [String.t()]
  def names_for_scope(actor, org_id, scope, type) do
    case Scoping.field_read_grant(actor, org_id, type) do
      nil -> []
      read -> restricted(actor, org_id, type, read, Map.get(PrivateFields.all(org_id), scope, []))
    end
  end

  @doc """
  Like `names/3` among `definitions`, those of `document`'s type as read with a
  write: what it stores would outlast a cache that was behind. For any actor:
  `[]` for one who is not an editor.
  """
  @spec names_among(term(), struct(), [struct()]) :: [String.t()]
  def names_among(actor, %{org_id: org_id} = document, definitions) do
    if is_map(actor) and Scoping.effective_tier(actor, org_id) == :editor do
      type = ContentTypes.grant_key(document)
      read = Scoping.field_read_grant(actor, org_id, type)
      FieldAccess.hidden_names(definitions, read, Scoping.field_grant(actor, org_id, type))
    else
      []
    end
  end

  @doc """
  Does `query` filter or sort on the `custom_fields` attribute itself — the
  whole stored map, or a path its caller chose into it — in a way that could
  answer questions about a value the `actor` may not read (#2281)?

  `custom_fields` is a public attribute, so JSON:API and GraphQL derive
  `filter[custom_fields]` (an equality test against the whole map, hidden keys
  included, or with `at_path` a test of any one key) and `sort=custom_fields`
  from it. All are oracles for a hidden key. The per-field `custom_filter` /
  `custom_sort` arguments are not: they resolve against the definitions the
  actor may see (`Preparations.CustomFieldQuery`).

  `true` only for an actor a read restriction hides something from, on any type
  of the site: a filter can name the map of a related record
  (`filter[category][posts][custom_fields]`), so the query's own type does not
  bound what it asks about.
  """
  @spec probes_hidden?(map(), Ash.Query.t(), term()) :: boolean()
  def probes_hidden?(actor, %Ash.Query{} = query, tenant) do
    touches_custom_fields?(query) and restricted_somewhere?(actor, tenant)
  end

  # Only a type with a private field can have one hidden, and `all/1` lists
  # exactly those.
  defp restricted_somewhere?(actor, tenant) do
    org_id = Accounts.org_id(tenant)

    org_id
    |> PrivateFields.all()
    |> Enum.any?(fn {scope, names} ->
      type = if is_atom(scope), do: to_string(scope), else: ContentTypes.grant_key(scope, org_id)
      read = Scoping.field_read_grant(actor, org_id, type)
      read != nil and restricted(actor, org_id, type, read, names) != []
    end)
  end

  @doc """
  Does `query` filter, sort or deduplicate on `custom_fields` in a way its
  caller chose: on the whole map, or on anything read out of it? The syntactic
  half of `probes_hidden?/3`, for `Preparations.MaskPrivateFields`, which asks
  the same question of a reader below editor.

  Two things count:

    * the column as an operand of a comparison (`custom_fields == ^map`), or as
      a sort or distinct key, whoever wrote it;
    * a reference **taken from input** (`Ash.Query.Ref`'s `input?`, which
      `Ash.Filter.parse_input/2` sets and `Ash.Query.filter/2` does not), at any
      depth: inside a function call (`at_path` parses to
      `get_path(custom_fields, [...])`), a boolean group, a `not`, an `exists`
      through a relationship, a nested value. A calculation or aggregate named
      from input counts when anything it is made of reads the column.

  The expressions `Preparations.CustomFieldQuery` builds for `custom_filter` /
  `custom_sort` read the column too, but are not input: they name one field
  each, resolved against the definitions the caller may see.

  Where it fails closed:

    * a reference in the filter that does not say where it came from counts as
      input;
    * an `Ash.Query.*` / `Ash.Filter.*` struct with no clause here counts as
      touching;
    * under a calculation or aggregate named from input, every mention counts:
      the column's name as an atom, any text that holds it (a fragment's SQL),
      another calculation or aggregate named there (followed, on the resource
      the name is read on), and a calculation whose expression cannot be read
      or a relationship that cannot be followed.

  Where it does not: a struct outside those namespaces, a map, a list or a
  tuple is walked into and cannot hide a reference, and any other term (a
  value, a function, a pid) is a leaf. Outside input, a calculation written
  here is read only for references marked as input, so one that reads the
  column without such a mark is trusted: that is what `custom_sort` builds.
  """
  @spec touches_custom_fields?(Ash.Query.t()) :: boolean()
  def touches_custom_fields?(%Ash.Query{resource: resource} = query) do
    at = %{scope: :filter, resource: resource, parents: [], seen: %{}}
    mentions?(query.filter, at) or keyed?(query, at)
  end

  # A sort or distinct key: the column itself, a calculation or aggregate of
  # the resource, or an expression. An expression with no calculation name is
  # one `Ash.Sort.expr_sort/2` built here (`custom_sort`). How anything else got
  # into the sort is not recorded, so it is read as input.
  defp keyed?(%Ash.Query{} = query, at) do
    at = %{at | resource: query.resource}

    [query.sort, query.distinct, query.distinct_sort]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.any?(fn
      {key, _direction} -> key?(key, at)
      key -> key?(key, at)
    end)
  end

  defp key?(%Ash.Query.Calculation{calc_name: nil} = calculation, at),
    do: mentions?(calculation, %{at | scope: :body})

  defp key?(key, at), do: custom_fields?(key) or mentions?(key, %{at | scope: :input})

  # `at` is where the term sits. Its `scope`:
  #
  #   * `:input` — under something the caller named, where any mention of the
  #     column counts;
  #   * `:filter` — in a filter, whose references each say whether they came
  #     from input (one that does not say is read as if it did);
  #   * `:body` — in the expression of a calculation written here, whose
  #     references are not marked at all: only one marked as input counts.
  #
  # `resource` is the one names are read on (`parents` the ones outside an
  # `exists`), and `seen` the calculations and aggregates already followed
  # (a plain map: a `MapSet` handed through the recursion trips OTP 29's
  # Dialyzer, see `KilnCMS.Xml`).
  defp mentions?(%Ash.Query.Ref{} = ref, at) do
    scope = if from_input?(ref.input?, at.scope), do: :input, else: :body
    related = related(at.resource, ref.relationship_path) || ref.resource

    (scope == :input and is_nil(related)) or
      referenced?(ref.attribute, %{at | scope: scope, resource: related})
  end

  defp mentions?(%Ash.Query.Calculation{module: module, opts: opts, context: context}, at),
    do: calculation_mentions?(module, opts, context, body(at))

  defp mentions?(%Ash.Resource.Calculation{calculation: {module, opts}}, at),
    do: calculation_mentions?(module, opts, nil, body(at))

  defp mentions?(%Ash.Query.Aggregate{query: query} = aggregate, at) do
    related =
      if is_struct(query, Ash.Query),
        do: query.resource,
        else: related(at.resource, aggregate.relationship_path)

    aggregate_mentions?([aggregate.field, query, aggregate.join_filters], related, at)
  end

  defp mentions?(%Ash.Resource.Aggregate{} = aggregate, at) do
    related = related(at.resource, aggregate.relationship_path)

    aggregate_mentions?(
      [aggregate.field, aggregate.filter, aggregate.join_filters],
      related,
      at
    )
  end

  defp mentions?(%Ash.Query{} = query, at) do
    at = %{at | resource: query.resource}
    mentions?(query.filter, at) or (at.scope == :input and keyed?(query, at))
  end

  defp mentions?(%Ash.Filter{expression: expression}, at), do: mentions?(expression, at)

  defp mentions?(%Ash.Query.BooleanExpression{left: left, right: right}, at),
    do: mentions?(left, at) or mentions?(right, at)

  defp mentions?(%Ash.Query.Not{expression: expression}, at), do: mentions?(expression, at)

  defp mentions?(%Ash.Query.Exists{} = exists, at) do
    inside =
      if exists.related? == false,
        do: exists.resource,
        else: related(at.resource, List.wrap(exists.at_path) ++ List.wrap(exists.path))

    (at.scope == :input and is_nil(inside)) or
      mentions?(exists.expr, %{at | resource: inside, parents: [at.resource | at.parents]})
  end

  defp mentions?(%Ash.Query.Parent{expr: expression}, at) do
    case at.parents do
      [parent | parents] -> mentions?(expression, %{at | resource: parent, parents: parents})
      [] -> at.scope == :input or mentions?(expression, %{at | resource: nil})
    end
  end

  defp mentions?(%Ash.Query.Call{args: args} = call, at) do
    related = related(at.resource, call.relationship_path)

    (at.scope == :input and is_nil(related)) or
      mentions?([call.name | List.wrap(args)], %{at | resource: related})
  end

  # An operator or a function. As a comparison (`__predicate__?`) in a filter
  # it may not have the column as an operand, wherever it came from.
  defp mentions?(%{__struct__: _, arguments: _} = function, at), do: call?(function, at)
  defp mentions?(%{__struct__: _, left: _, right: _} = operator, at), do: call?(operator, at)

  defp mentions?(%module{} = struct, at) do
    if expression_node?(module),
      # Not a node known above: it may name the column in a way not read here.
      do: true,
      else: struct |> Map.from_struct() |> mentions?(at)
  end

  defp mentions?(%{} = map, at),
    do: Enum.any?(map, fn {key, value} -> mentions?(key, at) or mentions?(value, at) end)

  defp mentions?(list, at) when is_list(list), do: improper_any?(list, at)

  # A reference not yet resolved (`^ref(:name)` in an expression): its name is
  # read on the resource its path leads to.
  defp mentions?({:_ref, path, name}, %{scope: :input} = at) when is_list(path) do
    related = related(at.resource, path)
    is_nil(related) or mentions?(name, %{at | resource: related})
  end

  defp mentions?(tuple, at) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> mentions?(at)

  defp mentions?(name, %{scope: :input} = at) when is_atom(name),
    do: name == :custom_fields or named?(name, at)

  defp mentions?(text, %{scope: :input}) when is_binary(text),
    do: String.contains?(text, "custom_fields")

  # A leaf: a value, or a term no SQL is made from.
  defp mentions?(_leaf, _at), do: false

  defp from_input?(_marked, :input), do: true
  defp from_input?(true, _scope), do: true
  defp from_input?(false, _scope), do: false
  defp from_input?(_unmarked, scope), do: scope == :filter

  # What a reference points at: a column, by its attribute or only its name, or
  # a calculation or aggregate, read for what it is made of.
  defp referenced?(%Ash.Resource.Attribute{name: name}, at),
    do: at.scope == :input and name == :custom_fields

  defp referenced?(name, at) when is_binary(name),
    do: at.scope == :input and name == "custom_fields"

  defp referenced?(computed, at), do: mentions?(computed, at)

  # A calculation or aggregate of the resource, by its name, followed once.
  defp named?(name, %{resource: resource, seen: seen} = at) do
    with true <- is_atom(resource) and not is_nil(resource),
         false <- is_map_key(seen, {resource, name}),
         true <- Ash.Resource.Info.resource?(resource),
         %{} = computed <-
           Ash.Resource.Info.calculation(resource, name) ||
             Ash.Resource.Info.aggregate(resource, name) do
      mentions?(computed, %{at | seen: Map.put(seen, {resource, name}, true)})
    else
      _not_one -> false
    end
  end

  defp aggregate_mentions?(parts, related, at) do
    at = body(at)

    (at.scope == :input and is_nil(related)) or
      mentions?(parts, %{at | resource: related, parents: [at.resource | at.parents]})
  end

  defp related(nil, _path), do: nil
  defp related(resource, path) when path in [nil, []], do: resource

  defp related(resource, path) when is_list(path) do
    if Enum.all?(path, &is_atom/1) and Ash.Resource.Info.resource?(resource),
      do: Ash.Resource.Info.related(resource, path),
      else: nil
  end

  defp related(_resource, _path), do: nil

  defp call?(call, at) do
    operands =
      [Map.get(call, :left), Map.get(call, :right)] ++ List.wrap(Map.get(call, :arguments))

    (at.scope != :body and Map.get(call, :__predicate__?) == true and
       Enum.any?(operands, &custom_fields?/1)) or
      call |> Map.from_struct() |> mentions?(at)
  end

  # Where what a calculation or an aggregate is made of sits.
  defp body(%{scope: :input} = at), do: at
  defp body(at), do: %{at | scope: :body}

  defp improper_any?([head | tail], at), do: mentions?(head, at) or improper_any?(tail, at)
  defp improper_any?([], _at), do: false
  defp improper_any?(tail, at), do: mentions?(tail, at)

  defp expression_node?(module) do
    String.starts_with?(Atom.to_string(module), ["Elixir.Ash.Query.", "Elixir.Ash.Filter."])
  end

  # An expression calculation carries its expression in `opts`; a module one
  # may give it (`c:Ash.Resource.Calculation.expression/2`). One that gives none
  # is computed in Elixir from fields this walk cannot see.
  defp calculation_mentions?(Ash.Resource.Calculation.Expression, opts, _context, at),
    do: mentions?(opts, at)

  defp calculation_mentions?(module, opts, context, at) do
    cond do
      mentions?(opts, at) -> true
      at.scope != :input -> false
      is_nil(context) or not function_exported?(module, :expression, 2) -> true
      true -> mentions?(module.expression(opts, context), at)
    end
  end

  defp custom_fields?(:custom_fields), do: true
  defp custom_fields?(%Ash.Query.Ref{attribute: attribute}), do: custom_fields?(attribute)
  defp custom_fields?(%{name: :custom_fields}), do: true
  defp custom_fields?(_other), do: false

  @doc """
  Does a read restriction hide any private field from `actor` on `resource`?
  Any dynamic type's counts for the shared entry tier.
  """
  @spec restricted?(map(), module(), term()) :: boolean()
  def restricted?(actor, resource, tenant) do
    org_id = Accounts.org_id(tenant)

    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      org_id
      |> PrivateFields.all()
      |> Map.keys()
      |> Enum.filter(&is_binary/1)
      |> Enum.any?(
        &(names_for_scope(actor, org_id, &1, ContentTypes.grant_key(&1, org_id)) != [])
      )
    else
      names_for_scope(
        actor,
        org_id,
        ContentTypes.type_atom(resource),
        ContentTypes.type_name(resource)
      ) != []
    end
  end

  @doc """
  What the console shows `actor` of a type's custom field `definitions`, given
  the type's `descriptor` (as `ContentTypes` lists it) on `org`:
  `{visible, read_only}` — `visible` is `definitions` without the private
  fields a read restriction hides, `read_only` the names of the top-level
  fields the editor's write grant does not cover (a group is read-only unless
  the whole group is granted). Admins and non-editors see everything as is.
  """
  @spec console_access(map() | nil, term(), map(), [struct()]) :: {[struct()], [String.t()]}
  def console_access(actor, org, descriptor, definitions) do
    org_id = Accounts.org_id(org)

    if is_map(actor) and Scoping.effective_tier(actor, org_id) == :editor do
      type = to_string(descriptor.type)
      read = Scoping.field_read_grant(actor, org_id, type)
      write = Scoping.field_grant(actor, org_id, type)
      hidden = FieldAccess.hidden_names(definitions, read, write)

      visible = Enum.reject(definitions, &(&1.name in hidden and top_level?(&1)))

      read_only =
        for definition <- visible,
            top_level?(definition),
            not FieldAccess.writable?(write, [definition.name]),
            do: definition.name

      {visible, read_only}
    else
      {definitions, []}
    end
  end

  @doc "The definitions `console_access/4` leaves visible."
  @spec visible_definitions(map() | nil, term(), map(), [struct()]) :: [struct()]
  def visible_definitions(actor, org, descriptor, definitions),
    do: actor |> console_access(org, descriptor, definitions) |> elem(0)

  defp top_level?(definition), do: KilnCMS.CMS.FieldDefinition.top_level?(definition)

  defp restricted(actor, org_id, type, read, private_names) do
    write = Scoping.field_grant(actor, org_id, type)
    definitions = for name <- private_names, do: %{private: true, name: name}
    FieldAccess.hidden_names(definitions, read, write)
  end

  defp org_id(document, tenant) do
    case Map.get(document, :org_id) do
      id when is_binary(id) -> id
      _ -> Accounts.org_id(tenant)
    end
  end

  @doc """
  `document` without the `hidden` names: in `custom_fields`, and in the
  `"custom_fields"` map a held working copy keeps in `working_fields`. Anything
  not loaded (`%Ash.NotLoaded{}`) passes through.
  """
  @spec drop(struct(), [String.t()]) :: struct()
  def drop(document, []), do: document

  def drop(document, hidden) do
    document
    |> put_if_map(:custom_fields, &drop_keys(&1, hidden))
    |> put_if_map(:working_fields, &drop_working(&1, hidden))
  end

  defp drop_working(%{"custom_fields" => %{} = held} = fields, hidden),
    do: %{fields | "custom_fields" => drop_keys(held, hidden)}

  defp drop_working(fields, _hidden), do: fields

  @doc """
  A version's dumped `changes` map without the `hidden` names, in both places a
  snapshot keeps custom fields (`custom_fields`, and `working_fields`'
  `"custom_fields"`).
  """
  @spec drop_changes(term(), [String.t()]) :: term()
  def drop_changes(changes, []), do: changes

  def drop_changes(%{} = changes, hidden) when not is_struct(changes) do
    changes
    |> map_value("custom_fields", &drop_keys(&1, hidden))
    |> map_value("working_fields", &drop_working(&1, hidden))
  end

  def drop_changes(changes, _hidden), do: changes

  @doc "A version's dumped `changes` map without any custom fields, in either place."
  @spec drop_all_changes(term()) :: term()
  def drop_all_changes(%{} = changes) when not is_struct(changes) do
    changes
    |> Map.delete("custom_fields")
    |> map_value("working_fields", &Map.delete(&1, "custom_fields"))
  end

  def drop_all_changes(changes), do: changes

  @doc """
  A version's `changes` with `keep` applied to each custom fields map in it, the
  same two places as `drop_changes/2`. One at a time: which names a snapshot may
  show depends on what else it holds (`PrivateFields.keep_snapshot/4`).
  """
  @spec keep_changes(term(), (map() -> map())) :: term()
  def keep_changes(%{} = changes, keep) when not is_struct(changes) do
    changes
    |> map_value("custom_fields", keep)
    |> map_value("working_fields", &map_value(&1, "custom_fields", keep))
  end

  def keep_changes(changes, _keep), do: changes

  defp map_value(map, key, fun) do
    case Map.get(map, key) do
      %{} = value when not is_struct(value) -> Map.put(map, key, fun.(value))
      _other -> map
    end
  end

  # Keys are strings in a dumped snapshot and a stored map; a map built in
  # memory may spell them as atoms.
  defp drop_keys(map, hidden), do: Map.reject(map, fn {key, _} -> to_string(key) in hidden end)

  defp put_if_map(document, key, fun) do
    case Map.get(document, key) do
      %{} = value when not is_struct(value) -> Map.put(document, key, fun.(value))
      _other -> document
    end
  end
end
