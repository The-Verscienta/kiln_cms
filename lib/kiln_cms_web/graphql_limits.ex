defmodule KilnCMSWeb.GraphqlLimits do
  @moduledoc """
  What any one GraphQL document may cost. Every transport that runs a document
  uses the same limits: `POST`/`GET /gql` through `Absinthe.Plug` (`plug_pipeline/2`)
  and `/ws/gql` through `Absinthe.Phoenix` (`socket_pipeline/2`).

  Before this module the limits were Absinthe.Plug options on the `/gql` forward.
  The socket never saw them, so an anonymous `/ws/gql` client could send any
  document it liked. The limits are enforced where the document pipeline is built,
  not passed in as options, because both transports can lose the options:

    * Absinthe.Phoenix.Channel replaces a socket's options with `[context: …]`
      after it runs the first document. A cap set with `put_options/2` at connect
      would stop applying from the second document on.
    * A plug that calls `Absinthe.Plug.put_options/2` can override the
      transport's raw options for a single request.

  Each pipeline builder therefore pins the options (`options/0`) over whatever
  it receives. It also adds three phases that Absinthe does not have:

    * `KilnCMSWeb.GraphqlLimits.MaxDepth` limits how deeply fields may nest.
      Complexity cannot catch deep nesting on its own, because a chain of
      to-one fields (`featuredImage`) or of fields on a hand-written object (a
      menu's `children`) costs one per level.
      Nesting through to-many relationships is priced per row by
      `list_complexity/3`.
    * `KilnCMSWeb.GraphqlLimits.OneFieldPerKey` refuses one response key used for
      two fields, or for one field with two sets of arguments. Execution merges
      such fields into one, so pricing them one by one would price something
      other than what runs.
    * `KilnCMSWeb.GraphqlLimits.SubscriptionFilter` caps and checks a
      subscription's `customFilter` / `customWhere` / `filter` conditions, the
      values they carry and its `customSort` keys when the client subscribes,
      on the root field and on the relationship lists of its selection.
      A subscription field has no complexity, and its filter is otherwise first
      read when a write is published.
    * `KilnCMSWeb.GraphqlLimits.NoIntrospection` refuses `__schema` and `__type`
      where introspection is disabled (production). It checks the parsed
      document, so it covers every way a document can arrive. The regex plug it
      replaced only read `params["query"]`, and a batched body (`_json`) or a
      socket document got past it.

  How many documents a client may send is the rate limit's job, not a cost cap.
  Over HTTP the `:gql` bucket is charged per request by `KilnCMSWeb.Plugs.RateLimit`.
  On the socket, where the connection is charged once and the documents arrive
  as frames on it, `KilnCMSWeb.GraphqlLimits.SocketDocumentBudget` charges the
  same bucket once per document, as the socket pipeline's first phase.

  HTTP batching (a JSON array body, one document per element) is limited
  separately by `KilnCMSWeb.Plugs.GraphqlBatchLimit`. Each document in a batch
  goes through this pipeline on its own, so no phase here can see the size of
  the batch.
  """

  alias Absinthe.Blueprint.Document.Fragment.Inline
  alias Absinthe.Phase
  alias Absinthe.Type
  alias AshGraphql.Graphql.FilterHandlers
  alias KilnCMS.CMS.Preparations.CustomFieldQuery
  alias KilnCMSWeb.GraphqlLimits.SocketDocumentBudget

  require Logger

  @domains Application.compile_env(:kiln_cms, :content_domains, [KilnCMS.CMS])

  # The cost cap the `/gql` forward has always had. Only the documents it covers
  # have changed (the socket, now).
  @max_complexity 200

  # The GraphiQL introspection query is the deepest legitimate document here: 13
  # levels (`__schema > types > fields > args > type`, then seven `ofType`s and a
  # leaf). The playground depends on it in dev, so the limit leaves it some room.
  # No documented delivery query goes past 4.
  @max_depth 15

  # Parsing is the one step that runs before any other check, so its cost is
  # limited by counting tokens. By the lexer's count the introspection query is
  # about 150 tokens and the largest documented delivery query about 60, so 2,000
  # is roomy for a real client. It still refuses a multi-megabyte document before
  # that document is parsed into a blueprint.
  @token_limit 2_000

  # Ash does not cap a relationship list that is loaded without a `limit`, and
  # ash_graphql prices that list as `child + 1`, the cost of one row. So
  # `relatedPosts { relatedPosts { … } }` cost about 2 per level while returning
  # k^depth rows. This is the number of rows assumed instead. It is a price, not
  # a cap: the load still returns every row. What it bounds is nesting, since two
  # unlimited list levels cost 5 × 5 = 25 × child and four cost 625, over the cap.
  # A client that passes `limit` pays for that many rows, so small lists stay cheap.
  #
  # Inside a page the price is multiplied by the page size, which is 25 by
  # default. `publishedPosts { results { title tags { name } } }` costs
  # 25 × (1 + 1 + 5) = 175. Add a second list per row and a client has to ask for
  # a smaller page or pass `limit` on the lists.
  @unlimited_list_rows 5

  # `fields(names:)` lists at most this many custom fields (#2290).
  @max_custom_field_names 50

  # `customWhere` (#2290): conditions per query, values in one `in`, and what
  # each condition adds to the list's price. A subscription, which pays no
  # price, may hold `@max_custom_conditions` in all, its built-in column
  # predicates (`_native`, the `filter` argument) included (`SubscriptionFilter`).
  # There one built-in predicate takes `@max_custom_in_values` values too, as
  # does one `in` of a `customFilter` condition, and the subscription
  # `CustomFieldQuery.max_in_values/0` in all.
  @max_custom_conditions 10
  @max_custom_in_values 50
  @custom_condition_cost 5

  # What one predicate on a built-in column adds to a list's price, in the
  # derived `filter` argument or under `customFilter`'s `_native`. It is a
  # comparison on a typed column, often an indexed one, so it costs a fifth of a
  # custom field condition. It is not free: a filter is evaluated for every row
  # the read scans, and before this price a single list took hundreds of `or`-ed
  # predicates for the price of none. Nothing caps the count outright; the
  # complexity cap does, so a list of one row can hold about
  # `@max_complexity` of them and a full page far fewer.
  @native_predicate_cost 1

  # What else a built-in filter pays for, since the predicate count alone
  # leaves each of these free:
  #
  #   * an `in` list: its first `@native_in_values_per_point` values come with
  #     the predicate, and every further `@native_in_values_per_point` add 1;
  #   * its operands' size: 1 per `@native_bytes_per_point` bytes of strings
  #     (and JSON keys) in the whole filter, so `contains` cannot be handed
  #     megabytes;
  #   * a relationship it filters through: each distinct hop is a join, priced
  #     as a custom field condition is. A path of more than
  #     `@max_native_path_depth` hops puts the list over the cap whatever else
  #     it holds: a filter type names its relationships recursively, so a
  #     document can chain one inside itself to any depth.
  @native_in_values_per_point 50
  @native_bytes_per_point 1_000
  @native_hop_cost 5
  @max_native_path_depth 3

  # Ash's parse of a wide filter is worse than linear (an `or` of 40,000
  # members takes seconds), so a filter is sized as it is spelt first, in one
  # linear pass, and one this large is priced on that size and never parsed. A
  # filter the cap would accept has a few entries per predicate; this is five
  # times the cap.
  @max_parsed_filter_nodes 1_000

  # What a key of a filter can be other than a field or a relationship, for
  # reading relationship paths from a filter's spelling (`spelt_paths/2`).
  @filter_logic_keys ~w(and or not)
  @filter_operator_names Enum.flat_map(
                           Ash.Filter.builtin_operators(),
                           &[&1.name(), &1.operator()]
                         )
                         |> Enum.concat(Enum.map(Ash.Filter.builtin_functions(), & &1.name()))
                         |> Enum.map(&to_string/1)
                         |> Enum.uniq()
                         # A map that holds a group is a relationship's.
                         |> Kernel.--(@filter_logic_keys)
  @no_size %{values: 0, nodes: 0, in_points: 0, bytes: 0}

  # The keys a subscription's `customSort` may name (`SubscriptionFilter`),
  # where the sort is built again for every push and nothing else bounds it. A
  # list takes as many for nothing and pays for each one after.
  @max_custom_sort_keys 5

  # The text a subscription's `customWhere`, `customFilter` and `filter` may
  # hold between them, in bytes (`SubscriptionFilter`). No other limit bounds an
  # operand's length, and a `contains` or an `in` compares its operand with
  # every record written. It is room for the `CustomFieldQuery.max_in_values/0`
  # values a subscription may carry at 64 bytes each (a UUID is 36), and four
  # times the longest value a built-in column stores (4,000 characters, at most
  # 16,000 bytes).
  @max_subscription_filter_bytes 64_000

  @doc "The complexity cap, enforced by Absinthe's complexity result phase."
  @spec max_complexity() :: pos_integer()
  def max_complexity, do: @max_complexity

  @doc "The deepest field nesting a document may have (`KilnCMSWeb.GraphqlLimits.MaxDepth`)."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The token limit Absinthe's parse phase applies."
  @spec token_limit() :: pos_integer()
  def token_limit, do: @token_limit

  @doc """
  The Absinthe options every document runs with. They are merged *over* the
  options a transport passes, so no caller can loosen them.
  """
  @spec options() :: keyword()
  def options do
    [analyze_complexity: true, max_complexity: @max_complexity, token_limit: @token_limit]
  end

  @doc "`Absinthe.Plug`'s `:pipeline` callback for `/gql` (see `KilnCMSWeb.Router.graphql_opts/0`)."
  @spec plug_pipeline(map(), keyword()) :: Absinthe.Pipeline.t()
  def plug_pipeline(config, pipeline_opts) do
    config
    |> Absinthe.Plug.default_pipeline(pin(pipeline_opts))
    |> add_phases()
  end

  @doc "`Absinthe.Phoenix.Socket`'s `:pipeline` callback for `/ws/gql` (see `KilnCMSWeb.GraphqlSocket`)."
  @spec socket_pipeline(Absinthe.Schema.t(), keyword()) :: Absinthe.Pipeline.t()
  def socket_pipeline(schema, pipeline_opts) do
    # The same pipeline `Absinthe.Phoenix.Channel.default_pipeline/2` builds,
    # charged to the rate limit first. The budget goes before `Phase.Init` so a
    # subscription's pushes, which re-run the phases Init recorded, never pay it.
    #
    # After the budget, an account its site now holds for a second factor is
    # refused (`SocketSecondFactor`, #2247): the actor was fixed at connect.
    # Then a socket whose bearer JWT has since been signed out
    # (`SocketSession`, #2490): its eviction broadcast may never have arrived.
    context = Keyword.get(pipeline_opts, :context, %{})

    schema
    |> Absinthe.Pipeline.for_document(pin(pipeline_opts))
    |> add_phases()
    |> Absinthe.Pipeline.insert_before(Phase.Init, [
      {SocketDocumentBudget, context: context},
      {KilnCMSWeb.GraphqlLimits.SocketSecondFactor, context: context},
      {KilnCMSWeb.GraphqlLimits.SocketSession, context: context}
    ])
  end

  defp pin(pipeline_opts), do: Keyword.merge(pipeline_opts, options())

  # The first three phases add their errors before the validation result phase, so
  # a refused document is answered like any other invalid document, with `errors`
  # and no `data`. Its resolvers never run.
  #
  # A subscription's custom-field filter is checked just before the document is
  # registered (`SubscriptionFilter`): its arguments only have their values
  # once validation has passed.
  defp add_phases(pipeline) do
    pipeline
    |> Absinthe.Pipeline.insert_before(Phase.Document.Validation.Result, [
      {KilnCMSWeb.GraphqlLimits.MaxDepth, max_depth: @max_depth},
      KilnCMSWeb.GraphqlLimits.OneFieldPerKey,
      KilnCMSWeb.GraphqlLimits.NoIntrospection
    ])
    |> Absinthe.Pipeline.insert_before(Phase.Subscription.SubscribeSelf, [
      {KilnCMSWeb.GraphqlLimits.SubscriptionFilter,
       max_conditions: @max_custom_conditions,
       max_sort_keys: @max_custom_sort_keys,
       max_values: @max_custom_in_values,
       max_values_in_all: CustomFieldQuery.max_in_values(),
       max_bytes: @max_subscription_filter_bytes}
    ])
  end

  @doc """
  Whether a document may use `__schema` and `__type`. The value is
  `config :kiln_cms, :graphql_introspection`: `true` by default and `false` in
  `config/prod.exs`. It is read on every document so a test can change it.
  """
  @spec introspection_enabled?() :: boolean()
  def introspection_enabled?, do: Application.get_env(:kiln_cms, :graphql_introspection, true)

  @doc """
  The complexity of a relationship list field. Set as the `graphql` `complexity`
  of every resource that is the destination of a to-many relationship on the
  GraphQL surface. ash_graphql reads that option for the relationship fields
  that point *at* the resource.

  With a row count — `limit`, or relay's `first`/`last` — the list is priced at
  that many rows, as ash_graphql prices it. Without one it is priced at
  `#{@unlimited_list_rows}` rows, not 1. The price never drops to 0: `limit: 0`
  still costs a row, so an empty limit cannot make its subtree free (ash_graphql
  prices that at 0, which would make the whole subtree free).

  A relationship list takes its destination read's arguments, `filter`,
  `customFilter` and `customWhere` among them, so it pays for their conditions
  and predicates as the root list queries do (`query_complexity/3`, #2446).
  Inside a page of parents it pays once per parent row, as the rest of its
  price does.
  """
  @spec list_complexity(map(), non_neg_integer(), term()) :: pos_integer()
  def list_complexity(args, child_complexity, info) do
    rows =
      case args do
        %{limit: limit} when is_integer(limit) -> max(limit, 1)
        %{first: first} when is_integer(first) -> max(first, 1)
        %{last: last} when is_integer(last) -> max(last, 1)
        _no_row_count -> @unlimited_list_rows
      end

    rows * max(child_complexity, 1) + filter_price(args, info)
  end

  @doc """
  The complexity of `fields(names:)` (#2290): one, plus the price of one value
  per name. The price cannot see which kind each name is, so every name pays
  for the most expensive kind the selection covers (`value_price/2`, below). A
  list longer than `max_custom_field_names/0` is refused by the resolver, and a
  list that long is already over the cap.
  """
  @spec custom_fields_complexity(map(), non_neg_integer(), term()) :: pos_integer()
  def custom_fields_complexity(args, child_complexity, info) do
    names = Map.get(args, :names)
    count = if is_list(names), do: length(names), else: 0
    1 + count * max(value_price(child_complexity, info), 1)
  end

  @doc """
  The complexity of a list of `CustomFieldValue`s inside another one: a
  `ListValue`'s `items`, a `GroupValue`'s `fields`, a `FlexibleItemValue`'s
  `settings` and `fields`. The rows are priced as `list_complexity/3` prices
  them, each at the most expensive kind the selection covers.
  """
  @spec custom_values_complexity(map(), non_neg_integer(), term()) :: pos_integer()
  def custom_values_complexity(args, child_complexity, info),
    do: list_complexity(args, value_price(child_complexity, info), info)

  # What one `CustomFieldValue` costs at most (#3346). Absinthe adds up every
  # `... on X { }` in a selection, but a value has exactly one object type, so
  # only one type's fragments ever run for it. This keeps what every value
  # resolves and, of the fragments on an object type, the dearest type's: no
  # less than this selection resolves for a value of any type, and never more
  # than Absinthe's sum.
  #
  # Only an inline fragment on an object type, directly in the selection, is
  # set apart. A named spread and a fragment on the interface itself stay in
  # the sum, even where they could be told apart: that errs on the dear side.
  #
  # It must not look the names up instead. That would read the definitions
  # before the document is accepted, and the price in the error message would
  # tell a stranger the kind of a private field.
  defp value_price(child_complexity, %{definition: %{selections: selections}}) do
    by_type =
      Enum.reduce(selections, %{}, fn
        %Inline{type_condition: %{schema_node: %Type.Object{identifier: type}}} = branch, acc ->
          Map.update(acc, type, branch.complexity, &(&1 + branch.complexity))

        _runs_for_every_value, acc ->
          acc
      end)

    case Map.values(by_type) do
      [] -> child_complexity
      prices -> child_complexity - Enum.sum(prices) + Enum.max(prices)
    end
  end

  defp value_price(child_complexity, _no_definition), do: child_complexity

  @doc "The most names one `fields(names:)` may ask for."
  @spec max_custom_field_names() :: pos_integer()
  def max_custom_field_names, do: @max_custom_field_names

  @doc """
  The complexity of a root list query: what ash_graphql charges for it, plus
  what it filters by. Every list query on the schema is priced by this function
  or, for a relationship list, by `list_complexity/3`; a list left on
  ash_graphql's own price takes any number of predicates for nothing.

    * `#{@custom_condition_cost}` per custom field condition in `customWhere`
      (#2290) and `customFilter`, because each one is a predicate over the whole
      `custom_fields` column that no index backs. More than
      `max_custom_conditions/0` in a `customWhere` is refused by the read.

      A `customFilter` condition is one key other than `_or` / `_and` / `_not` /
      `_native` — a custom field, a `field.link.name` edge or a relationship
      name — at the top level or inside a group (#2355, #2446), however deep. A
      key pays once whatever operators it holds, as a `customWhere` condition
      does.

    * What its built-in column filters cost (`native_filter_cost/2`): the
      derived `filter` argument, and `customFilter`'s `_native` wherever a
      group puts one. That is `#{@native_predicate_cost}` per predicate, plus
      what its relationship hops, long `in` lists and long operands add.

    * 1 per `#{@native_bytes_per_point}` bytes of text in the custom field
      conditions, and as much for `customSort`.

    * `#{@custom_condition_cost}` per `customSort` key past the first
      `#{@max_custom_sort_keys}`: each is an expression every matching row is
      sorted by.
  """
  @spec query_complexity(map(), non_neg_integer(), term()) :: non_neg_integer()
  def query_complexity(args, child_complexity, info) do
    AshGraphql.Graphql.Resolver.query_complexity(args, child_complexity, info) +
      filter_price(args, info)
  end

  @doc "`query_complexity/3`, under the name the lists that take `customWhere` set."
  @spec custom_where_complexity(map(), non_neg_integer(), term()) :: non_neg_integer()
  def custom_where_complexity(args, child_complexity, info),
    do: query_complexity(args, child_complexity, info)

  defp filter_price(args, source) do
    native_filter_cost(args, source) + custom_arguments_cost(args)
  end

  @doc """
  What `custom_where`, `custom_filter` and `custom_sort` add to a list's price
  for the custom fields they name: `#{@custom_condition_cost}` per condition, 1
  per `#{@native_bytes_per_point}` bytes of their text, and
  `#{@custom_condition_cost}` per sort key past the first
  `#{@max_custom_sort_keys}`, a `_native:` key included. A `_native` map of
  `custom_filter` is left to `native_filter_cost/2` or `built_in_filter_cost/2`.
  """
  @spec custom_arguments_cost(map()) :: non_neg_integer()
  def custom_arguments_cost(args) when is_map(args) do
    custom_condition_count(args) * @custom_condition_cost + custom_text_cost(args) +
      custom_sort_cost(args)
  end

  # The text of the custom field conditions, at the built-in filters' rate.
  # `_native`'s is left out: `native_filter_cost/2` has charged for it.
  defp custom_text_cost(args) do
    filter = raw_size(custom_filter(args)).bytes
    natives = args |> custom_native_filters() |> Enum.map(&raw_size(&1).bytes) |> Enum.sum()
    where = raw_size(Map.get(args, :custom_where)).bytes

    div(max(filter - natives, 0) + where, @native_bytes_per_point)
  end

  # Split as `CustomFieldQuery` splits it.
  defp custom_sort_cost(%{custom_sort: sort}) when is_binary(sort) do
    keys = sort |> String.split(",", trim: true) |> length()

    max(keys - @max_custom_sort_keys, 0) * @custom_condition_cost +
      div(byte_size(sort), @native_bytes_per_point)
  end

  defp custom_sort_cost(_args), do: 0

  @doc """
  The complexity of a mutation that takes a list's filter arguments
  (`KilnCMSWeb.GraphqlLimits.MutationPrice` sets it): what Absinthe charges a
  field with no price of its own, plus what `query_complexity/3` adds for
  `customWhere`, `customFilter` and a long `customSort`. A mutation with none
  of them costs what it did.

  A mutation has no derived `filter` argument to name its resource, so the
  resource is the one whose `graphql` block declares the mutation, and
  `_native` is priced on the filter Ash parses it into for that resource. A
  mutation no resource declares is priced as its `_native` is spelt.
  """
  @spec mutation_complexity(map(), non_neg_integer(), term()) :: pos_integer()
  def mutation_complexity(args, child_complexity, info) do
    1 + child_complexity + filter_price(args, mutation_resource(info) || info)
  end

  defp mutation_resource(%{definition: %{schema_node: %{identifier: name}}}) when is_atom(name) do
    Enum.find_value(@domains, fn domain ->
      domain
      |> Ash.Domain.Info.resources()
      |> Enum.find(fn resource ->
        resource |> AshGraphql.Resource.Info.mutations() |> Enum.any?(&(&1.name == name))
      end)
    end)
  end

  defp mutation_resource(_info), do: nil

  @doc """
  What a list field's built-in column filters add to its price: the derived
  `filter` argument and `customFilter`'s `_native`, wherever a group puts one.
  It is the sum of

    * `#{@native_predicate_cost}` per predicate (`native_predicate_count/2`);
    * `#{@native_hop_cost}` per distinct relationship hop the predicates filter
      through (`filter_relationship_paths/1`), and more than the whole cap for
      a path over `#{@max_native_path_depth}` hops deep;
    * 1 per `#{@native_in_values_per_point}` values an `in` list holds past its
      first `#{@native_in_values_per_point}`, and 1 per
      `#{@native_bytes_per_point}` bytes of strings in the filter
      (`raw_filter_size/1`).

  `source` is as `native_predicate_count/2` takes it.
  """
  @spec native_filter_cost(term(), term()) :: non_neg_integer()
  def native_filter_cost(args, source) when is_map(args),
    do: args |> native_measure(source) |> measure_cost()

  def native_filter_cost(_args, _source), do: 0

  @doc """
  What built-in column filters cost when no GraphQL field holds them: each of
  `filters` is a map as `Ash.Filter.parse_input/2` takes one for `resource` (a
  JSON:API `filter[...]`, or a `custom_filter`'s `_native`). Priced as
  `native_filter_cost/2` prices a list's, so the two surfaces count alike. With
  no `resource`, or for a filter Ash refuses, the filters are priced as they
  are spelt.
  """
  @spec built_in_filter_cost([term()], module() | nil) :: non_neg_integer()
  def built_in_filter_cost(filters, resource) when is_list(filters) do
    # A list is a filter too: Ash reads one as an `and` of its members.
    filters = Enum.filter(filters, &((is_map(&1) and not is_struct(&1)) or is_list(&1)))
    nil |> measure(filters, resource) |> measure_cost()
  end

  @doc "The relationships a built-in filter may reach through, one inside the other."
  @spec max_native_path_depth() :: pos_integer()
  def max_native_path_depth, do: @max_native_path_depth

  defp measure_cost(measure) do
    hops = length(measure.paths)
    deepest = measure.paths |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)
    too_deep = if deepest > @max_native_path_depth, do: @max_complexity + 1, else: 0

    measure.predicates * @native_predicate_cost + hops * @native_hop_cost + too_deep +
      raw_size_points(measure.size)
  end

  @doc """
  How many predicates on built-in columns a list field's arguments hold: those
  of the derived `filter` argument plus those under `customFilter`'s `_native`.

  `source` says which resource the field reads: the `Absinthe.Complexity` a
  complexity function is given, or the resource itself. With it the predicates
  are counted on the filter Ash parses the arguments into (`predicate_count/1`),
  which is the filter the read applies, so `and` / `or` / `not`, a relationship
  and a filter handler hide nothing. A filter Ash refuses, or one counted with
  no resource to parse it for, is counted as it is spelt: one for every value
  that is not itself a map, at any depth.

  The spelling is sized first (`raw_filter_size/1`). A filter that is over the
  complexity cap on that size alone, or too large to parse cheaply, is not
  parsed at all.
  """
  @spec native_predicate_count(term(), term()) :: non_neg_integer()
  def native_predicate_count(args, source) when is_map(args),
    do: native_measure(args, source).predicates

  def native_predicate_count(_args, _source), do: 0

  # The predicates, the relationship paths and the spelt size of a field's
  # built-in filters.
  defp native_measure(args, source),
    do: measure(Map.get(args, :filter), custom_native_filters(args), source)

  defp measure(derived, natives, source) do
    # Each filter is sized on its own: a list of them would read as an `in`.
    size = [derived | natives] |> Enum.reject(&is_nil/1) |> Enum.reduce(@no_size, &raw_size/2)
    spelt = %{predicates: size.values, paths: [], size: size}
    resource = filter_resource(source)

    # With no parsed filter to read the relationship paths from, they are read
    # from the spelling, so the hop price and the depth bound hold whether or
    # not a resource was found for the filter and whether or not Ash takes it.
    spelt_paths = fn ->
      %{spelt | paths: [derived | natives] |> Enum.flat_map(&spelt_paths(&1, [])) |> Enum.uniq()}
    end

    cond do
      size.values + raw_size_points(size) > @max_complexity ->
        spelt

      size.nodes > @max_parsed_filter_nodes ->
        # Under the cap as spelt and still this large: empty groups, mostly.
        # Priced on its entries, which puts it over the cap.
        %{spelt | predicates: max(size.values, size.nodes)}

      resource == nil ->
        spelt_paths.()

      true ->
        case parsed_filters(resource, derived, natives, source) do
          nil ->
            spelt_paths.()

          filters ->
            %{
              predicates: filters |> Enum.map(&predicate_count/1) |> Enum.sum(),
              paths: filters |> Enum.flat_map(&filter_relationship_paths/1) |> Enum.uniq(),
              size: size
            }
        end
    end
  end

  # The arguments are a client's. Whatever they make Ash's filter parser raise
  # is priced as it is spelt, and the read answers for it.
  defp parsed_filters(resource, derived, natives, source) do
    with {:ok, derived_filter} <- derived_filter(resource, derived, source),
         {:ok, native_filters} <- native_filters(resource, natives) do
      [derived_filter | native_filters]
    else
      :error -> nil
    end
  rescue
    exception ->
      # The exception's name only: its message can quote the client's filter,
      # and a trace per request is a way to flood the log.
      Logger.warning("filter priced as spelt: parsing it raised #{inspect(exception.__struct__)}")

      nil
  end

  # The relationship paths a filter spells, every prefix of each: a key that is
  # not `and` / `or` / `not` and whose map holds something other than
  # operators is read as a relationship. A name Ash would refuse counts as one,
  # so a spelling can only cost more than its parse.
  defp spelt_paths(map, prefix) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {key, value} ->
      key = to_string(key)

      cond do
        key in @filter_logic_keys ->
          spelt_paths(value, prefix)

        spelt_relationship?(value) ->
          path = prefix ++ [key]
          [path | spelt_paths(value, path)]

        true ->
          []
      end
    end)
  end

  defp spelt_paths(list, prefix) when is_list(list),
    do: Enum.flat_map(list, &spelt_paths(&1, prefix))

  defp spelt_paths(_value, _prefix), do: []

  defp spelt_relationship?(map) when is_map(map) and not is_struct(map),
    do: Enum.any?(map, fn {key, _value} -> to_string(key) not in @filter_operator_names end)

  defp spelt_relationship?(_value), do: false

  # The derived `filter` argument as ash_graphql applies it: a query on the
  # resource that carries only that filter.
  defp derived_filter(_resource, nil, _source), do: {:ok, nil}

  defp derived_filter(resource, filter, source) do
    context = complexity_context(source)

    query =
      FilterHandlers.apply_filter_to_resource(resource, filter, %{
        relay_ids?: false,
        actor: Map.get(context, :actor),
        tenant: Map.get(context, :tenant)
      })

    if query.valid?, do: {:ok, query.filter}, else: :error
  end

  # Each `_native` map, parsed as `CustomFieldQuery` parses it.
  defp native_filters(resource, natives) do
    natives
    |> Enum.reduce_while({:ok, []}, fn native, {:ok, filters} ->
      with true <- is_map(native) and not is_struct(native),
           {:ok, filter} <- Ash.Filter.parse_input(resource, native) do
        {:cont, {:ok, [filter | filters]}}
      else
        _refused_by_the_read -> {:halt, :error}
      end
    end)
  end

  @doc """
  The predicates of a parsed Ash filter, however `and` / `or` / `not` nest
  them. A relationship filter is one predicate per condition on the related
  row, and an `exists` is one more than the predicates inside it.

  `Ash.Filter.list_predicates/1` is not used: it returns an `exists` bare,
  which breaks the list it is appended to. An expression this does not know
  counts as one, so nothing is free.
  """
  @spec predicate_count(term()) :: non_neg_integer()
  def predicate_count(nil), do: 0
  def predicate_count(%Ash.Filter{expression: expression}), do: predicate_count(expression)

  def predicate_count(%Ash.Query.BooleanExpression{left: left, right: right}),
    do: predicate_count(left) + predicate_count(right)

  def predicate_count(%Ash.Query.Not{expression: expression}), do: predicate_count(expression)
  def predicate_count(%Ash.Query.Exists{expr: expression}), do: 1 + predicate_count(expression)
  def predicate_count(_predicate), do: 1

  @doc """
  Every distinct relationship path a parsed Ash filter reaches through, each
  prefix included: a predicate on `category.parent.name` gives `[:category]`
  and `[:category, :parent]`. An `exists` gives the path it tests and those
  inside it. Each one is a join the read makes.
  """
  @spec filter_relationship_paths(term()) :: [[atom()]]
  def filter_relationship_paths(filter) do
    filter
    |> reference_paths([])
    |> Enum.flat_map(fn path -> for hops <- 1..length(path)//1, do: Enum.take(path, hops) end)
    |> Enum.uniq()
  end

  defp reference_paths(%Ash.Filter{expression: expression}, prefix),
    do: reference_paths(expression, prefix)

  defp reference_paths(%Ash.Query.BooleanExpression{left: left, right: right}, prefix),
    do: reference_paths(left, prefix) ++ reference_paths(right, prefix)

  defp reference_paths(%Ash.Query.Not{expression: expression}, prefix),
    do: reference_paths(expression, prefix)

  defp reference_paths(%Ash.Query.Exists{at_path: at_path, path: path, expr: expression}, prefix) do
    tested = prefix ++ List.wrap(at_path) ++ List.wrap(path)
    [tested | reference_paths(expression, tested)]
  end

  defp reference_paths(%Ash.Query.Ref{relationship_path: path}, prefix) when is_list(path),
    do: [prefix ++ path]

  # An operator's two sides and a function's arguments. A list operand (an
  # `in`) holds values, not references, and is not walked.
  defp reference_paths(%{__struct__: _, left: left, right: right}, prefix),
    do: reference_paths(left, prefix) ++ reference_paths(right, prefix)

  defp reference_paths(%{__struct__: _, arguments: arguments}, prefix) when is_list(arguments),
    do: Enum.flat_map(arguments, &reference_paths(&1, prefix))

  defp reference_paths(_other, _prefix), do: []

  @doc """
  The size of a built-in filter, or of a list of them, as it is spelt and
  before anything parses it. One linear pass, whatever the filter holds:

    * `:values` — the values that are not themselves maps, at any depth: the
      operands. A list with no map in it (an `in`) is one value, and so is a
      `null`. Without a resource to parse the filter for, this is its predicate
      count.
    * `:nodes` — the entries of every map and the members of every group, so
      an `or` of empty members has a size too.
    * `:in_points` — 1 per `#{@native_in_values_per_point}` values an `in` list
      holds past its first `#{@native_in_values_per_point}`.
    * `:bytes` — the bytes of every string value and string key.
  """
  @spec raw_filter_size(term()) :: %{
          values: non_neg_integer(),
          nodes: non_neg_integer(),
          in_points: non_neg_integer(),
          bytes: non_neg_integer()
        }
  def raw_filter_size(filter), do: raw_size(filter, @no_size)

  # A map keyed by position is a list, as a query string spells one
  # (`in[0]=a&in[1]=b`), and is sized as the list it is read as. Its keys are
  # text like any other's: a position can be written with a million zeros.
  defp raw_size(map, size) when is_map(map) and not is_struct(map) do
    if indexed_values?(map) do
      keys = map |> Map.keys() |> Enum.map(&key_bytes/1) |> Enum.sum()
      map |> Map.values() |> raw_size(%{size | bytes: size.bytes + keys})
    else
      Enum.reduce(map, %{size | nodes: size.nodes + map_size(map)}, fn {key, value}, size ->
        raw_size(value, %{size | bytes: size.bytes + key_bytes(key)})
      end)
    end
  end

  # A list is an `in` operand only when it holds neither a map nor a list.
  # Ash reads any other list as an `and` of its members, so one that wraps a
  # group is walked as a group; counted as one value, it hid what it wrapped.
  defp raw_size(list, size) when is_list(list) do
    if Enum.any?(list, &(is_map(&1) or is_list(&1))) do
      Enum.reduce(list, %{size | nodes: size.nodes + length(list)}, &raw_size/2)
    else
      count = length(list)
      bytes = list |> Enum.map(&value_bytes/1) |> Enum.sum()

      %{
        size
        | values: size.values + 1,
          in_points: size.in_points + div(max(count - 1, 0), @native_in_values_per_point),
          bytes: size.bytes + bytes
      }
    end
  end

  defp raw_size(value, size),
    do: %{size | values: size.values + 1, bytes: size.bytes + value_bytes(value)}

  defp indexed_values?(map) do
    map_size(map) > 0 and
      Enum.all?(map, fn {key, value} ->
        not is_map(value) and not is_list(value) and CustomFieldQuery.position?(key)
      end)
  end

  defp key_bytes(key) when is_binary(key), do: byte_size(key)
  defp key_bytes(_key), do: 0

  defp value_bytes(value) when is_binary(value), do: byte_size(value)
  defp value_bytes(_value), do: 0

  defp raw_size_points(size), do: size.in_points + div(size.bytes, @native_bytes_per_point)

  # The resource a list field reads, from its `filter` argument's type, which
  # ash_graphql names after the resource's GraphQL type. A field with no such
  # argument (or a caller with no field at all) has no resource.
  defp filter_resource(resource) when is_atom(resource) and not is_nil(resource), do: resource

  defp filter_resource(%{definition: %{schema_node: %{args: %{filter: %{type: type}}}}})
       when is_atom(type) do
    Enum.find_value(@domains, fn domain ->
      domain
      |> Ash.Domain.Info.resources()
      |> Enum.find(&(filter_input_type(&1) == Atom.to_string(type)))
    end)
  end

  defp filter_resource(_source), do: nil

  defp filter_input_type(resource) do
    case AshGraphql.Resource.Info.type(resource) do
      nil -> nil
      type -> "#{type}_filter_input"
    end
  end

  defp complexity_context(%{context: context}) when is_map(context), do: context
  defp complexity_context(_source), do: %{}

  @doc """
  How many conditions a field's `customWhere` and `customFilter` hold between
  them, inside groups included. It is the count `custom_where_complexity/3`
  prices and the one `KilnCMSWeb.GraphqlLimits.SubscriptionFilter` caps.
  """
  @spec custom_condition_count(term()) :: non_neg_integer()
  def custom_condition_count(args) when is_map(args) do
    condition_count(Map.get(args, :custom_where)) +
      filter_condition_count(args |> Map.get(:custom_filter) |> decoded_filter())
  end

  def custom_condition_count(_args), do: 0

  @doc """
  Every `_native` map a `customFilter` holds, at the top or inside a group: the
  built-in column filters `KilnCMS.CMS.Preparations.CustomFieldQuery` hands to
  Ash. `custom_condition_count/1` counts none of them; their predicates are
  counted apart, by `native_predicate_count/2` for a list's price and by
  `KilnCMSWeb.GraphqlLimits.SubscriptionFilter` for a subscription's cap.
  """
  @spec custom_native_filters(term()) :: [term()]
  def custom_native_filters(args) when is_map(args),
    do: args |> Map.get(:custom_filter) |> decoded_filter() |> native_filters()

  def custom_native_filters(_args), do: []

  @doc """
  A field's `customFilter` as the read will decode it (a filter encoded twice
  is decoded twice), or `nil` when it has none or it is not JSON.
  """
  @spec custom_filter(term()) :: term()
  def custom_filter(args) when is_map(args),
    do: args |> Map.get(:custom_filter) |> decoded_filter()

  def custom_filter(_args), do: nil

  @doc """
  Every list a `customFilter`'s conditions carry, at the top or inside a
  group, as `{key, length}`: the key is the operator the list sits under
  (`"in"`, `"has"`, one the read will refuse), `"target"` for a link filter's
  ids, or `nil` for a list where the read takes one value or a map of
  operators. An `in` given one value is a list of one. `_native` is not among
  them.

  The read holds a `customWhere` `in` to `max_custom_in_values/0` on every
  surface, and a `customFilter` one only to a total.
  `KilnCMSWeb.GraphqlLimits.SubscriptionFilter` caps each of these lists and
  counts them all toward a subscription's values.
  """
  @spec custom_filter_lists(term()) :: [{String.t() | nil, non_neg_integer()}]
  def custom_filter_lists(args) when is_map(args),
    do: args |> Map.get(:custom_filter) |> decoded_filter() |> filter_lists()

  def custom_filter_lists(_args), do: []

  defp filter_lists(map) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {key, value} ->
      case to_string(key) do
        group when group in ~w(_or _and) ->
          value |> group_members() |> Enum.flat_map(&filter_lists/1)

        "_not" ->
          filter_lists(value)

        "_native" ->
          []

        _field ->
          condition_lists(value)
      end
    end)
  end

  defp filter_lists(_other), do: []

  # A condition is a map of operators, with a link filter's `target` beside
  # them. A bare value stands for `eq`, so a bare list is a list out of place.
  defp condition_lists(list) when is_list(list), do: [{nil, length(list)}]

  defp condition_lists(map) when is_map(map) and not is_struct(map),
    do: Enum.flat_map(map, fn {key, operand} -> operand_lists(to_string(key), operand) end)

  defp condition_lists(_single_value), do: []

  defp operand_lists(key, list) when is_list(list), do: [{key, length(list)}]

  # An operand that is a map (`count`'s comparisons) takes no list.
  defp operand_lists(_key, map) when is_map(map) and not is_struct(map),
    do: map |> Map.values() |> Enum.flat_map(&operand_lists(nil, &1))

  defp operand_lists("in", value) when not is_nil(value), do: [{"in", 1}]
  defp operand_lists(_key, _single_value), do: []

  @doc """
  What an argument holds as the document spells it, in one pass and without
  parsing it as a filter: its `leaves` (every value that is not a list or a
  map, a `null` among them, and every empty list or map) and the `bytes` of
  its strings, a map's string keys included. A list is walked wherever it
  sits, inside another list included, as Ash reads one. No argument at all
  holds nothing.

  A filter's conditions and the values they carry are never more than its
  leaves, so `KilnCMSWeb.GraphqlLimits.SubscriptionFilter` refuses on this
  count what is far over its caps before Ash parses it.
  """
  @spec raw_size(term()) :: %{leaves: non_neg_integer(), bytes: non_neg_integer()}
  def raw_size(nil), do: %{leaves: 0, bytes: 0}
  def raw_size(term), do: leaf_size(term, %{leaves: 0, bytes: 0})

  defp leaf_size(map, size) when is_map(map) and not is_struct(map) and map_size(map) > 0 do
    Enum.reduce(map, size, fn {key, value}, size ->
      leaf_size(value, %{size | bytes: size.bytes + key_bytes(key)})
    end)
  end

  defp leaf_size([_ | _] = list, size), do: Enum.reduce(list, size, &leaf_size/2)

  defp leaf_size(string, size) when is_binary(string),
    do: %{leaves: size.leaves + 1, bytes: size.bytes + byte_size(string)}

  # A `null` operand is a leaf: `{eq: null}` is a predicate like any other, and
  # one that holds no string, so nothing else here would count it.
  defp leaf_size(_value, size), do: %{size | leaves: size.leaves + 1}

  defp native_filters(map) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {key, value} ->
      case to_string(key) do
        group when group in ~w(_or _and) ->
          value |> group_members() |> Enum.flat_map(&native_filters/1)

        "_not" ->
          native_filters(value)

        "_native" ->
          [value]

        _field ->
          []
      end
    end)
  end

  defp native_filters(_other), do: []

  # The custom field names in a `customFilter` (#2446), groups included. The
  # keys arrive as strings (a `JsonString` variable or literal is decoded by
  # Jason); atom keys are counted too, as `CustomFieldQuery` reads them. A group
  # takes a list or, as a query string spells one, a position-keyed map.
  defp filter_condition_count(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.map(fn {key, value} ->
      case to_string(key) do
        group when group in ~w(_or _and) -> value |> group_members() |> filter_members_count()
        "_not" -> filter_condition_count(value)
        "_native" -> 0
        _field -> 1
      end
    end)
    |> Enum.sum()
  end

  defp filter_condition_count(_other), do: 0

  # `JsonString` decodes one layer of JSON. A filter encoded twice is still a
  # string after it, and the read's `:map` argument decodes a string until a
  # map is left (`Ash.Type.Map.cast_input/2`), so the read applies it whole. It
  # is counted as the read will see it, or it would cost nothing.
  defp decoded_filter(filter) when is_binary(filter) do
    case Jason.decode(filter) do
      {:ok, decoded} -> decoded_filter(decoded)
      {:error, _not_json} -> nil
    end
  end

  defp decoded_filter(filter), do: filter

  defp filter_members_count(members),
    do: members |> Enum.map(&filter_condition_count/1) |> Enum.sum()

  defp group_members(list) when is_list(list), do: list
  defp group_members(map) when is_map(map) and not is_struct(map), do: Map.values(map)
  defp group_members(_other), do: []

  # Every leaf condition prices alike, however deep a group (#2445) nests it.
  # GraphQL's input keys are atoms, an `/mcp` tool call's are strings.
  defp condition_count(nodes) when is_list(nodes),
    do: nodes |> Enum.map(&condition_count/1) |> Enum.sum()

  defp condition_count(node) when is_map(node) do
    # A group's members may be a map keyed by position, as the read takes one.
    members =
      for key <- [:_or, :_and, "_or", "_and"],
          group = Map.get(node, key),
          do: group_members(group)

    negated = for key <- [:_not, "_not"], group = Map.get(node, key), do: group
    groups = members ++ negated

    if groups == [],
      do: 1,
      else: groups |> Enum.map(&condition_count/1) |> Enum.sum()
  end

  defp condition_count(_other), do: 0

  @doc "The most conditions one `customWhere` may hold."
  @spec max_custom_conditions() :: pos_integer()
  def max_custom_conditions, do: @max_custom_conditions

  @doc """
  The most bytes of text a subscription's `customWhere`, `customFilter` and
  `filter` may hold between them.
  """
  @spec max_subscription_filter_bytes() :: pos_integer()
  def max_subscription_filter_bytes, do: @max_subscription_filter_bytes

  @doc "The most keys a subscription's `customSort` may name."
  @spec max_custom_sort_keys() :: pos_integer()
  def max_custom_sort_keys, do: @max_custom_sort_keys

  @doc """
  The most values one `in` operator of a `customWhere` condition may hold, and
  on a subscription one condition on a built-in column and one `in` of a
  `customFilter` condition.
  """
  @spec max_custom_in_values() :: pos_integer()
  def max_custom_in_values, do: @max_custom_in_values
end
