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
  it receives. It also adds two phases that Absinthe does not have:

    * `KilnCMSWeb.GraphqlLimits.MaxDepth` limits how deeply fields may nest.
      Complexity cannot catch deep nesting on its own, because a chain of
      to-one fields (`featuredImage`) or of fields on a hand-written object (a
      menu's `children`) costs one per level.
      Nesting through to-many relationships is priced per row by
      `list_complexity/3`.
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
  alias KilnCMSWeb.GraphqlLimits.SocketDocumentBudget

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
  # each condition adds to the query's price.
  @max_custom_conditions 10
  @max_custom_in_values 50
  @custom_condition_cost 5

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

  # Both phases add their errors before the validation result phase, so a refused
  # document is answered like any other invalid document, with `errors` and no
  # `data`. Its resolvers never run.
  defp add_phases(pipeline) do
    Absinthe.Pipeline.insert_before(pipeline, Phase.Document.Validation.Result, [
      {KilnCMSWeb.GraphqlLimits.MaxDepth, max_depth: @max_depth},
      KilnCMSWeb.GraphqlLimits.NoIntrospection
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

  A relationship list takes its destination read's arguments, `customFilter`
  and `customWhere` among them, so it pays for their conditions as the root
  list queries do (`custom_where_complexity/3`, #2446).
  """
  @spec list_complexity(map(), non_neg_integer(), term()) :: pos_integer()
  def list_complexity(args, child_complexity, _info) do
    rows =
      case args do
        %{limit: limit} when is_integer(limit) -> max(limit, 1)
        %{first: first} when is_integer(first) -> max(first, 1)
        %{last: last} when is_integer(last) -> max(last, 1)
        _no_row_count -> @unlimited_list_rows
      end

    rows * max(child_complexity, 1) + custom_condition_price(args)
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
  The complexity of a list query that takes `customWhere` (#2290) and
  `customFilter`: what ash_graphql charges for it, plus
  `#{@custom_condition_cost}` per condition, because each one is a predicate
  over the whole `custom_fields` column that no index backs. More than
  `max_custom_conditions/0` in a `customWhere` is refused by the read.

  A `customFilter` condition is one key other than `_or` / `_and` / `_not` /
  `_native` — a custom field, a `field.link.name` edge or a relationship name —
  at the top level or inside a group (#2355, #2446), however deep. A key pays
  once whatever operators it holds, as a `customWhere` condition does.
  `_native` (built-in columns) is free, as the `filter` argument is.
  """
  @spec custom_where_complexity(map(), non_neg_integer(), term()) :: non_neg_integer()
  def custom_where_complexity(args, child_complexity, info) do
    AshGraphql.Graphql.Resolver.query_complexity(args, child_complexity, info) +
      custom_condition_price(args)
  end

  defp custom_condition_price(args) when is_map(args) do
    count =
      condition_count(Map.get(args, :custom_where)) +
        filter_condition_count(Map.get(args, :custom_filter))

    count * @custom_condition_cost
  end

  defp custom_condition_price(_args), do: 0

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

  defp filter_members_count(members),
    do: members |> Enum.map(&filter_condition_count/1) |> Enum.sum()

  defp group_members(list) when is_list(list), do: list
  defp group_members(map) when is_map(map) and not is_struct(map), do: Map.values(map)
  defp group_members(_other), do: []

  # Every leaf condition prices alike, however deep a group (#2445) nests it.
  defp condition_count(nodes) when is_list(nodes),
    do: nodes |> Enum.map(&condition_count/1) |> Enum.sum()

  defp condition_count(node) when is_map(node) do
    groups = Enum.filter([:_or, :_and, :_not], &(Map.get(node, &1) != nil))

    if groups == [],
      do: 1,
      else: groups |> Enum.map(&condition_count(Map.fetch!(node, &1))) |> Enum.sum()
  end

  defp condition_count(_other), do: 0

  @doc "The most conditions one `customWhere` may hold."
  @spec max_custom_conditions() :: pos_integer()
  def max_custom_conditions, do: @max_custom_conditions

  @doc "The most values one `in` operator of a `customWhere` condition may hold."
  @spec max_custom_in_values() :: pos_integer()
  def max_custom_in_values, do: @max_custom_in_values
end
