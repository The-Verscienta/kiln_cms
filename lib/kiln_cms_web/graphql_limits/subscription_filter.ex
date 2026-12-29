defmodule KilnCMSWeb.GraphqlLimits.SubscriptionFilter do
  @moduledoc """
  Checks a subscription's filter and sort when the client subscribes, so a
  subscription it refuses is never registered.

  A list query pays for its conditions in complexity
  (`KilnCMSWeb.GraphqlLimits.custom_where_complexity/3`) and has them checked by
  the read it runs. A subscription has neither: ash_graphql sets no complexity
  on a subscription field, and its `config/2` authorizes the read without the
  action's arguments. The filter is first read when a write is published, and
  again for every later write, for as long as the socket stays open. So this
  phase does both at subscribe time, for the root field and for every field of
  its selection that takes a filter or a custom sort. A relationship list
  there (`updated { relatedPages(customFilter: …) }`) takes its destination
  read's arguments and is resolved again on every push, so it is checked
  against that read, and the budgets below are the document's: every such
  field draws on the same ones, an aliased field included.

    * It holds everything the subscription filters by to one budget of
      `:max_conditions`:

        * the custom field conditions of `customWhere` and `customFilter`,
          counted as the complexity price counts them (groups included, however
          deep);
        * the built-in column predicates under `customFilter`'s `_native`,
          wherever a group puts one;
        * the predicates of the derived `filter` argument.

      Built-in predicates are counted on the filter Ash parses them into, which
      is the one a push applies, so `and` / `or` / `not` hide nothing. The custom
      conditions are counted on the arguments the read has cast.
    * It holds the values those conditions carry to the custom field caps. One
      condition on a built-in column takes at most `:max_values`, as one `in`
      of a `customWhere` does: an `in` list, or a list or map under any other
      operator. So does one `in` of a `customFilter` condition, which the read
      holds only to a total. A list of ids there (`has`, `has_all`, `has_none`,
      a link filter's `target`) takes the `Relations.max_ids/0` the read takes
      on every surface, and a list where the read takes one value no more
      than an `in`. The subscription takes at most `:max_values_in_all`
      between its built-in conditions, its `customWhere` `in` lists and every
      list of its `customFilter` conditions. A list query pays for none of
      this and is not held to it.
    * It charges a condition on a related record one more condition for each
      relationship it crosses, so a long path is not one condition.
    * It holds the strings of the three filter arguments to `:max_bytes`
      between them.
    * Before any of that it counts the arguments as the document spells them,
      and refuses one far over a cap without parsing it.
    * It refuses more than `:max_sort_keys` `customSort` keys.
    * It builds each field's read with the arguments given, as a push
      will, and refuses what the read refuses: an unknown field, a condition of
      the wrong kind, a malformed group. The errors are the ones the list query
      answers with.

  A field of the selection that is no relationship of an Ash resource has no
  read to be checked against. It is held to everything counted without one,
  and each leaf of its built-in column filters counts as a condition. The
  `sort` argument of a relationship list is not a filter and is not counted.

  The caps hold for every caller, an editor or admin included, as the complexity
  cap does.

  It runs once per subscription. A push re-runs the phases recorded when the
  document was first run (`Absinthe.Subscription.Local.pipeline/2`), and this
  phase takes itself out of that record: the resolver builds the same read on
  every push anyway, and a second copy would add to the cost this phase limits.
  """
  use Absinthe.Phase

  alias Absinthe.Blueprint
  alias Absinthe.Blueprint.Document.{Field, Fragment}
  alias Ash.Error.Query.InvalidArgument
  alias AshGraphql.Graphql.FilterHandlers
  alias KilnCMS.Accounts.Scoping.LookupError
  alias KilnCMS.CMS.Preparations.CustomFieldQuery
  alias KilnCMS.CMS.Preparations.CustomFieldQuery.Relations
  alias KilnCMSWeb.GraphqlLimits

  require Logger

  @domains Application.compile_env(:kiln_cms, :content_domains, [KilnCMS.CMS])

  # The size of no filter (`size/1`).
  @nothing %{predicates: 0, values: 0, largest: 0}

  @impl Absinthe.Phase
  def run(%Blueprint{} = blueprint, opts) do
    limits = %{
      conditions: Keyword.fetch!(opts, :max_conditions),
      sort_keys: Keyword.fetch!(opts, :max_sort_keys),
      values: Keyword.fetch!(opts, :max_values),
      values_in_all: Keyword.fetch!(opts, :max_values_in_all),
      bytes: Keyword.fetch!(opts, :max_bytes)
    }

    with %{type: :subscription} = operation <- Blueprint.current_operation(blueprint),
         [_ | _] = errors <- operation_errors(operation, blueprint, limits) do
      # Past the validation result phase nothing collects errors, so the phase
      # ends the document itself, as the complexity result phase does.
      {:jump, put_in(blueprint.execution.validation_errors, errors),
       Absinthe.Phase.Document.Result}
    else
      _query_or_accepted -> {:ok, run_once(blueprint)}
    end
  end

  defp run_once(blueprint) do
    %{blueprint | initial_phases: Absinthe.Pipeline.without(blueprint.initial_phases, __MODULE__)}
  end

  defp operation_errors(operation, blueprint, limits) do
    fragments = Map.new(blueprint.fragments, &{&1.name, &1})

    operation.selections
    |> root_fields(fragments, %{})
    |> Enum.flat_map(&checks(&1, fragments, blueprint.execution.context, limits))
    |> document_errors(limits)
  end

  # A root field can sit inside a fragment. `seen` is a plain map, here and in
  # `selected/4`: a `MapSet` handed through the recursion trips OTP 29's
  # Dialyzer (`call_without_opaque`, see `KilnCMS.Xml`).
  defp root_fields(selections, fragments, seen) do
    Enum.flat_map(selections, fn
      %Field{} = field ->
        [field]

      %Fragment.Inline{selections: selections} ->
        root_fields(selections, fragments, seen)

      %Fragment.Spread{name: name} ->
        # A spread already walked is a cycle, which Absinthe has reported.
        case {is_map_key(seen, name), fragments} do
          {false, %{^name => fragment}} ->
            root_fields(fragment.selections, fragments, Map.put(seen, name, true))

          _cycle_or_unknown ->
            []
        end

      _other ->
        []
    end)
  end

  # What is checked: the root field, and every field of its selection that
  # takes a filter or a custom sort. A relationship list takes its destination
  # read's arguments, and a push resolves the selection again, so a filter
  # there costs what the root field's does. Each is checked against the read
  # it belongs to, and the document's budgets are counted over all of them:
  # an alias is one more field, not one more allowance.
  defp checks(%Field{schema_node: %{identifier: name}} = root, fragments, context, limits) do
    check =
      &%{field: &1, args: &1.argument_data, subscription: &2, context: context, limits: limits}

    nested =
      root.selections
      |> selected(type_identifier(root.schema_node), fragments, %{})
      |> Enum.filter(fn {_parent, field} -> filtered?(field) end)

    resources = if nested == [], do: %{}, else: type_resources()

    root_check = if is_map(root.argument_data), do: [check.(root, subscription(name))], else: []

    root_check ++
      Enum.map(nested, fn {parent, field} ->
        check.(field, relationship_read(Map.get(resources, parent), field))
      end)
  end

  defp checks(_field, _fragments, _context, _limits), do: []

  # Every field under a selection, with the type it is a field of. A fragment
  # spread twice is walked twice, as it is resolved twice: the complexity cap,
  # which has passed by now, bounds how many fields a document expands to.
  defp selected(selections, parent, fragments, seen) do
    Enum.flat_map(selections, fn
      %Field{schema_node: %{} = node} = field ->
        [{parent, field} | selected(field.selections, type_identifier(node), fragments, seen)]

      %Fragment.Inline{schema_node: node, selections: selections} ->
        selected(selections, condition_type(node, parent), fragments, seen)

      %Fragment.Spread{name: name} ->
        case {is_map_key(seen, name), fragments} do
          {false, %{^name => fragment}} ->
            selected(
              fragment.selections,
              condition_type(fragment.schema_node, parent),
              fragments,
              Map.put(seen, name, true)
            )

          _cycle_or_unknown ->
            []
        end

      _other ->
        []
    end)
  end

  # The object type a field returns, under any list or non-null wrapper.
  defp type_identifier(%Absinthe.Type.Field{type: type}), do: Absinthe.Type.unwrap(type)
  defp type_identifier(_node), do: nil

  # A fragment's type condition, or the enclosing type when it has none.
  defp condition_type(%{identifier: identifier}, _parent), do: identifier
  defp condition_type(_no_condition, parent), do: parent

  @filter_arguments [:custom_where, :custom_filter, :custom_sort, :filter]

  defp filtered?(%Field{argument_data: args}) when is_map(args),
    do: Enum.any?(@filter_arguments, &(Map.get(args, &1) != nil))

  defp filtered?(_field), do: false

  defp type_resources do
    for domain <- @domains,
        resource <- Ash.Domain.Info.resources(domain),
        type = AshGraphql.Resource.Info.type(resource),
        into: %{},
        do: {type, resource}
  end

  # The read behind a relationship field: the destination's, as the load of
  # the selection runs it. `nil` for a field that is no relationship of an
  # Ash resource, which is then held to what can be counted without a read.
  defp relationship_read(nil, _field), do: nil

  defp relationship_read(resource, %Field{schema_node: %{identifier: name}}) do
    names = AshGraphql.Resource.Info.field_names(resource)

    resource
    |> Ash.Resource.Info.public_relationships()
    |> Enum.find(&(Keyword.get(names, &1.name, &1.name) == name))
    |> case do
      %{destination: destination, read_action: read_action} ->
        action = read_action || Ash.Resource.Info.primary_action!(destination, :read).name
        {Ash.Resource.Info.domain(destination), destination, action}

      nil ->
        nil
    end
  end

  # Counted first as the document spells them, in one pass over the arguments
  # of every field, so a filter or sort far over a cap is refused before Ash
  # parses it: its parse of a wide `or` takes worse than linear time, and the
  # socket's frame limit leaves room for a very wide one.
  defp document_errors([], _limits), do: []

  defp document_errors(checks, limits) do
    custom = counted(checks, &custom_counts(&1.args))
    sort_keys = counted(checks, &[custom_sort: sort_key_count(&1.args)])
    leaves = counted(checks, &raw_sizes(&1.args).leaves)
    bytes = counted(checks, &raw_sizes(&1.args).bytes)

    cond do
      total(custom.counts) > limits.conditions ->
        [too_many(custom.check, custom.counts)]

      total(sort_keys.counts) > limits.sort_keys ->
        [too_many_sort_keys(sort_keys.check, total(sort_keys.counts))]

      total(leaves.counts) > limits.conditions + limits.values_in_all ->
        [too_large(leaves.check, leaves.counts)]

      total(bytes.counts) > limits.bytes ->
        [too_long(bytes.check, bytes.counts)]

      true ->
        measured_errors(checks, limits)
    end
  end

  # One count over every field, per argument, and the field a refusal on it
  # is reported at: the last that added to it.
  defp counted(checks, count) do
    Enum.reduce(checks, %{counts: [], check: hd(checks)}, fn check, counted ->
      counts = count.(check)

      %{
        counts: Keyword.merge(counted.counts, counts, fn _argument, sum, more -> sum + more end),
        check: if(total(counts) > 0, do: check, else: counted.check)
      }
    end)
  end

  # Each field against its read, in turn, stopping at the first refused. The
  # conditions and the values of the fields so far are held to the budgets as
  # each is added.
  defp measured_errors(checks, limits) do
    checks
    |> Enum.reduce_while({:ok, [], []}, &add_measured(&1, &2, limits))
    |> case do
      {:ok, _conditions, _values} -> []
      errors -> errors
    end
  end

  defp add_measured(check, {:ok, conditions, values}, limits) do
    with {:ok, measured} <- guarded(check, fn -> measure(check) end),
         conditions = sum(conditions, measured.conditions),
         values = sum(values, measured.values),
         [] <- budget_errors(check, conditions, values, limits) do
      {:cont, {:ok, conditions, values}}
    else
      {:error, errors} -> {:halt, errors}
      [_ | _] = errors -> {:halt, errors}
    end
  end

  defp sum(counts, more),
    do: Keyword.merge(counts, more, fn _argument, sum, more -> sum + more end)

  defp budget_errors(check, conditions, values, limits) do
    cond do
      total(conditions) > limits.conditions -> [too_many(check, conditions)]
      total(values) > limits.values_in_all -> [too_many_values_in_all(check, values)]
      true -> []
    end
  end

  # A count per argument, so a refusal can name the arguments that made it up.
  defp total(counts), do: counts |> Keyword.values() |> Enum.sum()

  defp custom_counts(args) do
    [
      custom_where: GraphqlLimits.custom_condition_count(Map.take(args, [:custom_where])),
      custom_filter: GraphqlLimits.custom_condition_count(Map.take(args, [:custom_filter]))
    ]
  end

  # What the arguments hold before anything is parsed. The leaves are those of
  # the built-in column filters, which Ash parses: no filter inside the
  # condition and value caps has more of them than the two caps together. The
  # bytes are those of every string in the three arguments.
  defp raw_sizes(args) do
    where = GraphqlLimits.raw_size(Map.get(args, :custom_where))
    custom = GraphqlLimits.raw_size(GraphqlLimits.custom_filter(args))
    natives = args |> GraphqlLimits.custom_native_filters() |> Enum.map(&GraphqlLimits.raw_size/1)
    filter = GraphqlLimits.raw_size(Map.get(args, :filter))

    %{
      leaves: [
        custom_filter: natives |> Enum.map(& &1.leaves) |> Enum.sum(),
        filter: filter.leaves
      ],
      bytes: [custom_where: where.bytes, custom_filter: custom.bytes, filter: filter.bytes]
    }
  end

  # A raise here would take the channel, and every subscription on it, down
  # with it. The arguments are a client's, so whatever they make Ash's filter
  # parser or a preparation raise is answered as a refusal. It is logged as an
  # error: a raise on every subscription means this phase no longer fits
  # ash_graphql (`FilterHandlers` is not its public API), not a bad client.
  # The log names the exception and where it was raised, never its message or a
  # call's arguments: both can quote the client's filter.
  #
  # A membership that could not be read is no fault of the arguments. It is
  # answered as `KilnCMSWeb.Graphql.MembershipCheck` answers a query, which
  # runs too late for a subscription: `temporarily_unavailable`, so the client
  # subscribes again.
  defp guarded(check, fun) do
    fun.()
  rescue
    error in LookupError ->
      {:error, [phase_error(check.field, AshGraphql.Error.to_error(error))]}

    exception ->
      Logger.error(
        "subscription #{check.field.name} refused, checking its arguments raised " <>
          "#{inspect(exception.__struct__)}\n" <>
          Exception.format_stacktrace(without_arguments(__STACKTRACE__))
      )

      {:error,
       [phase_error(check.field, %{message: "the subscription's arguments could not be checked"})]}
  end

  # A stack entry for a call that matched no clause holds the call's arguments
  # where the others hold an arity.
  defp without_arguments(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, arguments, location} when is_list(arguments) ->
        {module, function, length(arguments), location}

      {function, arguments, location} when is_list(arguments) ->
        {function, length(arguments), location}

      entry ->
        entry
    end)
  end

  # What one field's arguments cost the document's budgets, or the errors
  # that refuse it.
  #
  # A field with no read behind it has nothing to parse its built-in column
  # filters with, so each of their leaves is counted as a condition: a filter
  # has no more conditions than leaves.
  defp measure(%{subscription: nil, args: args} = check) do
    case list_errors(check, args) do
      [] ->
        {:ok,
         %{
           conditions: sum(custom_counts(args), raw_sizes(args).leaves),
           values: custom_values(args)
         }}

      errors ->
        {:error, errors}
    end
  end

  defp measure(%{subscription: {domain, resource, action}, args: args} = check) do
    derived = derived_filter(resource, args, check.context)
    natives = GraphqlLimits.custom_native_filters(args)

    sizes = %{
      derived: size(derived.filter),
      natives: natives,
      native: native_size(resource, natives)
    }

    case size_errors(check, args, sizes) do
      [] when not derived.valid? ->
        {:error, to_errors(derived.errors, check.field, check.context, domain, resource, action)}

      [] ->
        read_measure(check, sizes)

      errors ->
        {:error, errors}
    end
  end

  defp conditions(args, sizes) do
    [custom_where: where, custom_filter: filter] = custom_counts(args)

    [
      custom_where: where,
      custom_filter: filter + sizes.native.predicates,
      filter: sizes.derived.predicates
    ]
  end

  # One field's conditions against the budget, the values of each built-in
  # predicate, and each list of a `customFilter` condition.
  defp size_errors(check, args, sizes) do
    conditions = conditions(args, sizes)

    cond do
      total(conditions) > check.limits.conditions ->
        [too_many(check, conditions)]

      sizes.derived.largest > check.limits.values ->
        [too_many_values(check, :filter, sizes.derived.largest)]

      sizes.native.largest > check.limits.values ->
        [too_many_values(check, :custom_filter, sizes.native.largest)]

      true ->
        list_errors(check, args)
    end
  end

  # The lists of ids the read itself takes `Relations.max_ids/0` of, on every
  # surface: the relationship operators' and a link filter's `target`.
  @id_lists ~w(has has_all has_none target)

  # The first list of a `customFilter` condition over its cap. `in` takes what
  # a `customWhere` `in` does; a list of ids what the read takes; and a list
  # under anything else, where the read takes one value, no more than `in`.
  defp list_errors(check, args) do
    args
    |> GraphqlLimits.custom_filter_lists()
    |> Enum.find(fn {key, count} -> count > list_cap(key, check.limits) end)
    |> case do
      nil -> []
      {key, count} -> [too_long_a_list(check, key, count)]
    end
  end

  defp list_cap(key, _limits) when key in @id_lists, do: Relations.max_ids()
  defp list_cap(_key, limits), do: limits.values

  # The read a push builds (`AshGraphql.Graphql.Resolver.resolve/2`), built
  # once here. Building it casts the arguments and runs the action's
  # preparations, which is where the custom filter is checked; the read itself
  # is not run. The conditions are counted again on the cast arguments, which
  # are what every push will apply, whatever spelling the document gave them.
  # The values in all are counted there only.
  defp read_measure(%{subscription: {domain, resource, action}, args: args} = check, sizes) do
    case read_arguments(resource, action, args) do
      read_args when read_args == %{} ->
        measured(check, args, sizes, [])

      read_args ->
        query = read(resource, action, read_args, check.context)
        sizes = cast_sizes(resource, query.arguments, sizes)

        case size_errors(check, query.arguments, sizes) do
          [] ->
            errors = to_errors(query.errors, check.field, check.context, domain, resource, action)
            measured(check, query.arguments, sizes, errors)

          errors ->
            {:error, errors}
        end
    end
  end

  # The field's own values are held to the total before the read's errors are
  # answered, so one field over it reads as it always has.
  defp measured(check, args, sizes, read_errors) do
    values = value_counts(args, sizes)

    cond do
      total(values) > check.limits.values_in_all ->
        {:error, [too_many_values_in_all(check, values)]}

      read_errors != [] ->
        {:error, read_errors}

      true ->
        {:ok, %{conditions: conditions(args, sizes), values: values}}
    end
  end

  # The `_native` maps of the cast arguments are the ones already parsed,
  # unless the cast read the argument another way than this phase did.
  defp cast_sizes(resource, arguments, sizes) do
    case GraphqlLimits.custom_native_filters(arguments) do
      natives when natives == sizes.natives -> sizes
      natives -> %{sizes | natives: natives, native: native_size(resource, natives)}
    end
  end

  defp value_counts(arguments, sizes) do
    sum(custom_values(arguments),
      custom_filter: sizes.native.values,
      filter: sizes.derived.values
    )
  end

  # The values of the custom field conditions: a `customWhere`'s `in` lists,
  # as the read's own cap counts them, and every list of a `customFilter`
  # condition, whatever it sits under. A condition can carry `in`, `has`,
  # `has_all` and `has_none` at once, and a link filter a `target` beside
  # them, so `in` alone would leave most of what it holds uncounted.
  defp custom_values(arguments) do
    [
      custom_where: CustomFieldQuery.in_value_count(Map.take(arguments, [:custom_where])),
      custom_filter:
        arguments
        |> GraphqlLimits.custom_filter_lists()
        |> Enum.map(fn {_key, count} -> count end)
        |> Enum.sum()
    ]
  end

  defp read(resource, action, args, context) do
    Ash.Query.for_read(resource, action, args,
      actor: Map.get(context, :actor),
      tenant: Map.get(context, :tenant),
      context: Map.put(Map.get(context, :context) || %{}, :kiln_api_surface, :graphql)
    )
  end

  # The derived `filter` argument as ash_graphql applies it, in `config/2` and
  # on every push: a query on the resource carrying only that filter. With no
  # `filter` there is nothing to ask ash_graphql for.
  defp derived_filter(resource, args, context) do
    case Map.get(args, :filter) do
      nil ->
        %{filter: nil, valid?: true, errors: []}

      filter ->
        FilterHandlers.apply_filter_to_resource(resource, filter, %{
          relay_ids?: false,
          actor: Map.get(context, :actor),
          tenant: Map.get(context, :tenant)
        })
    end
  end

  # Each `_native` map is parsed as `CustomFieldQuery` parses it. One Ash
  # refuses counts nothing here: the read refuses it with its own error.
  defp native_size(resource, natives) do
    natives
    |> Enum.map(fn
      native when is_map(native) and not is_struct(native) ->
        case Ash.Filter.parse_input(resource, native) do
          {:ok, filter} -> size(filter)
          {:error, _refused_by_the_read} -> @nothing
        end

      _not_a_map ->
        @nothing
    end)
    |> Enum.reduce(@nothing, &add/2)
  end

  # What a parsed filter holds: what its predicates cost the condition budget,
  # the values they carry between them, and the most any one of them carries.
  # `Ash.Filter.list_predicates/1` is not used: it returns an `exists` bare,
  # which breaks the list it is appended to. An expression this does not know
  # counts as one predicate, so nothing is free. `true` and `false`, which an
  # empty filter parses to, are no predicate.
  defp size(nil), do: @nothing
  defp size(boolean) when is_boolean(boolean), do: @nothing
  defp size(%Ash.Filter{expression: expression}), do: size(expression)

  defp size(%Ash.Query.BooleanExpression{left: left, right: right}),
    do: add(size(left), size(right))

  defp size(%Ash.Query.Not{expression: expression}), do: size(expression)

  defp size(%Ash.Query.Exists{path: path, at_path: at_path, expr: expression}),
    do: add(predicate(0, length(List.wrap(at_path)) + length(List.wrap(path))), size(expression))

  defp size(predicate), do: predicate(value_count(predicate), hops(predicate))

  # A predicate costs one condition, and one more for each relationship it
  # crosses to reach its column. A column of the record itself is compared in
  # memory on a push; one behind a relationship sends the push to the database
  # with a join per hop, and nothing else bounds how many a path names.
  defp predicate(values, hops), do: %{predicates: 1 + hops, values: values, largest: values}

  defp add(left, right) do
    %{
      predicates: left.predicates + right.predicates,
      values: left.values + right.values,
      largest: max(left.largest, right.largest)
    }
  end

  defp hops(%Ash.Query.Ref{relationship_path: path}), do: length(List.wrap(path))
  defp hops(%{__operator__?: true, left: left, right: right}), do: max(hops(left), hops(right))

  defp hops(%{__function__?: true, arguments: arguments}) when is_list(arguments),
    do: arguments |> Enum.map(&hops/1) |> Enum.max(fn -> 0 end)

  defp hops(_value), do: 0

  # The values one predicate carries: the members of every list, set or map
  # among its operands, however nested. Ash parses `in`'s list into a set, so
  # a value repeated is one value, as it is in the filter a push applies. A
  # single operand (`eq: "a"`) carries none: the predicate is already counted.
  defp value_count(%{__operator__?: true, left: left, right: right}),
    do: value_count(left) + value_count(right)

  defp value_count(%{__function__?: true, arguments: arguments}) when is_list(arguments),
    do: arguments |> Enum.map(&value_count/1) |> Enum.sum()

  defp value_count(%MapSet{} = set), do: set |> MapSet.to_list() |> value_count()

  defp value_count(list) when is_list(list),
    do: list |> Enum.map(&max(value_count(&1), 1)) |> Enum.sum()

  defp value_count(map) when is_map(map) and not is_struct(map),
    do: map |> Map.values() |> value_count()

  defp value_count(_ref_or_single_value), do: 0

  # `customSort` is a comma-separated string, split as `CustomFieldQuery` does.
  defp sort_key_count(%{custom_sort: sort}) when is_binary(sort),
    do: sort |> String.split(",", trim: true) |> length()

  defp sort_key_count(_args), do: 0

  defp too_many(check, counts) do
    refusal(
      check,
      counts,
      "a subscription takes at most #{check.limits.conditions} conditions in all, across " <>
        "customWhere, customFilter (its groups and _native included) and filter, and a " <>
        "condition on a related record counts once more for each relationship it crosses " <>
        "(got #{total(counts)})"
    )
  end

  defp too_many_values(check, argument, count) do
    refusal(
      check,
      [{argument, count}],
      "a subscription's condition on a built-in column takes at most " <>
        "#{check.limits.values} values (got #{count})"
    )
  end

  defp too_long_a_list(check, key, count) do
    cap = list_cap(key, check.limits)

    refusal(
      check,
      [custom_filter: count],
      case key do
        "target" ->
          "a link filter's target in a subscription's customFilter takes at most " <>
            "#{cap} ids (got #{count})"

        key when key == "in" or key in @id_lists ->
          "#{article(key)} `#{key}` list in a subscription's customFilter takes at most " <>
            "#{cap} values (got #{count})"

        _a_list_where_one_value_belongs ->
          "a list in a subscription's customFilter takes at most #{cap} values (got #{count})"
      end
    )
  end

  defp article("in"), do: "an"
  defp article(_key), do: "a"

  defp too_many_values_in_all(check, counts) do
    refusal(
      check,
      counts,
      "a subscription takes at most #{check.limits.values_in_all} values in all, across the " <>
        "conditions of customWhere, customFilter (its _native included) and filter " <>
        "(got #{total(counts)})"
    )
  end

  defp too_large(check, counts) do
    refusal(
      check,
      counts,
      "a subscription's conditions on built-in columns hold at most " <>
        "#{check.limits.conditions + check.limits.values_in_all} conditions and values " <>
        "between them (got #{total(counts)})"
    )
  end

  defp too_long(check, counts) do
    refusal(
      check,
      counts,
      "a subscription's customWhere, customFilter and filter hold at most " <>
        "#{check.limits.bytes} bytes of text in all (got #{total(counts)})"
    )
  end

  defp too_many_sort_keys(check, count) do
    refusal(
      check,
      [custom_sort: count],
      "a subscription's customSort takes at most #{check.limits.sort_keys} keys (got #{count})"
    )
  end

  # `counts` is a count per argument. The error names the arguments that
  # counted something, in `fields`.
  defp refusal(check, counts, message) do
    arguments = for {argument, count} <- counts, count > 0, do: argument
    error = InvalidArgument.exception(field: hd(arguments), message: message)

    case check.subscription do
      {domain, resource, action} ->
        [error]
        |> AshGraphql.Errors.to_errors(check.context, domain, resource, action)
        |> hd()
        |> Map.put(:fields, arguments)
        |> then(&phase_error(check.field, &1))

      nil ->
        phase_error(check.field, %{message: message})
    end
  end

  # The action's own arguments. `filter` is not one: ash_graphql applies it
  # apart from them.
  defp read_arguments(resource, action, args) do
    names =
      resource
      |> Ash.Resource.Info.action(action)
      |> Map.fetch!(:arguments)
      |> Enum.map(& &1.name)

    args |> Map.take(names) |> Map.reject(fn {_name, value} -> is_nil(value) end)
  end

  # The resource and read action behind a subscription field, or `nil` for a
  # field ash_graphql did not build.
  defp subscription(name) do
    Enum.find_value(@domains, fn domain ->
      domain
      |> Ash.Domain.Info.resources()
      |> Enum.find_value(&resource_subscription(domain, &1, name))
    end)
  end

  defp resource_subscription(domain, resource, name) do
    resource
    |> AshGraphql.Resource.Info.subscriptions(domain)
    |> Enum.find_value(fn
      %{name: ^name, read_action: read_action} ->
        action = read_action || Ash.Resource.Info.primary_action!(resource, :read).name
        {domain, resource, action}

      _other ->
        nil
    end)
  end

  defp to_errors(errors, field, context, domain, resource, action) do
    errors
    |> AshGraphql.Errors.to_errors(context, domain, resource, action)
    |> Enum.map(&phase_error(field, &1))
  end

  defp phase_error(field, %{message: message} = error) do
    %Absinthe.Phase.Error{
      phase: __MODULE__,
      message: message,
      locations: [field.source_location],
      extra: Map.drop(error, [:message, :locations])
    }
  end
end
