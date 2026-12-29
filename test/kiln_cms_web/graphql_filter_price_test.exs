defmodule KilnCMSWeb.GraphqlFilterPriceTest do
  @moduledoc """
  What a list pays for the built-in columns it filters by: the derived `filter`
  argument and `customFilter`'s `_native`. Both were free, so one list took
  hundreds of `or`-ed predicates for the price of none and only the rate limit
  bounded an anonymous client. Each predicate now adds to the list's complexity
  (`KilnCMSWeb.GraphqlLimits.native_predicate_count/2`), on every list query and
  relationship list of the schema and over every transport.
  """
  # async: false — the documents go through the shared endpoint and socket.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  use Absinthe.Phoenix.SubscriptionTest, schema: KilnCMSWeb.GraphqlSchema

  alias Absinthe.Phase.Document.Complexity
  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlLimits
  alias KilnCMSWeb.GraphqlSocket

  @schema KilnCMSWeb.GraphqlSchema

  # The complexity Absinthe computes for a document on the real schema.
  defp price(query, variables \\ %{}) do
    pipeline =
      @schema
      |> Absinthe.Pipeline.for_document(
        [variables: variables, context: %{actor: nil}] ++ GraphqlLimits.options()
      )
      |> Absinthe.Pipeline.upto(Complexity.Analysis)

    assert {:ok, blueprint, _phases} = Absinthe.Pipeline.run(query, pipeline)
    operation = Absinthe.Blueprint.current_operation(blueprint)
    assert operation, "the document did not validate: #{inspect(blueprint.execution)}"
    operation.complexity
  end

  # The document run under the endpoint's limits, as `/gql` runs it.
  defp capped(query, variables, actor \\ nil) do
    Absinthe.run(
      query,
      @schema,
      [variables: variables, context: %{actor: actor}] ++ GraphqlLimits.options()
    )
  end

  defp assert_too_complex(result) do
    assert {:ok, %{errors: [_ | _] = errors} = answer} = result
    refute Map.has_key?(answer, :data)
    assert Enum.any?(errors, &(&1.message =~ "too complex")), inspect(errors)
  end

  defp titles(count), do: for(n <- 1..count, do: %{"title" => %{"eq" => "t#{n}"}})

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "gfp-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp filter_query(name, type),
    do: "query ($f: #{type}) { #{name}(limit: 1, filter: $f) { results { id } } }"

  defp native_query(name),
    do: "query ($f: JsonString) { #{name}(limit: 1, customFilter: $f) { results { id } } }"

  @published [
    {"publishedPages", "PageFilterInput"},
    {"publishedPosts", "PostFilterInput"},
    {"publishedEntries", "EntryFilterInput"}
  ]

  describe "the derived filter argument" do
    test "500 or-ed predicates are refused as too complex, on every published list" do
      for {name, type} <- @published do
        query = filter_query(name, type)

        assert {:ok, %{data: %{^name => %{"results" => _}}} = ok} =
                 capped(query, %{"f" => %{"or" => titles(2)}})

        refute ok[:errors]
        assert_too_complex(capped(query, %{"f" => %{"or" => titles(500)}}))
      end
    end

    test "each predicate adds one to the list's price" do
      for {name, type} <- @published do
        query = filter_query(name, type)
        none = price(query)

        assert price(query, %{"f" => %{"title" => %{"eq" => "a"}}}) == none + 1
        assert price(query, %{"f" => %{"or" => titles(7)}}) == none + 7
        # 500 predicates, and 1 for the 1,892 bytes of their operands.
        assert price(query, %{"f" => %{"or" => titles(500)}}) == none + 500 + 1
      end
    end

    test "and, or and not hide nothing, and one column pays for each operator" do
      query = filter_query("publishedPosts", "PostFilterInput")

      nested = %{
        "locale" => %{"eq" => "en"},
        "and" => [
          %{"or" => [%{"title" => %{"eq" => "a"}}, %{"slug" => %{"eq" => "b"}}]},
          %{"not" => [%{"title" => %{"contains" => "c", "notEq" => "d"}}]}
        ]
      }

      assert price(query, %{"f" => nested}) == price(query) + 5
    end

    test "an in list is one predicate and a null operand is still one" do
      query = filter_query("publishedPosts", "PostFilterInput")
      none = price(query)

      assert price(query, %{"f" => %{"slug" => %{"in" => ["a", "b", "c"]}}}) == none + 1

      # Distinct ones: Ash folds a predicate repeated word for word into one.
      nulls = [
        %{"title" => %{"isNil" => true}},
        %{"slug" => %{"isNil" => true}},
        %{"title" => %{"eq" => nil}}
      ]

      assert price(query, %{"f" => %{"or" => nulls}}) == none + 3
    end

    test "a filter on a relationship pays for what it holds on the related row" do
      query = filter_query("publishedPosts", "PostFilterInput")

      related = %{"tags" => %{"or" => [%{"name" => %{"eq" => "a"}}, %{"slug" => %{"eq" => "b"}}]}}

      assert price(query, %{"f" => related}) >= price(query) + 2

      wide = %{"tags" => %{"or" => for(n <- 1..500, do: %{"name" => %{"eq" => "n#{n}"}})}}
      assert_too_complex(capped(query, %{"f" => wide}))
    end

    test "a literal filter in the document is priced as a variable is" do
      literal =
        ~s|{ publishedPosts(limit: 1, filter: {or: [{title: {eq: "a"}}, {title: {eq: "b"}}]}) { results { id } } }|

      assert price(literal) == price("{ publishedPosts(limit: 1) { results { id } } }") + 2
    end
  end

  describe "customFilter's _native" do
    test "500 or-ed predicates are refused as too complex, on every published list" do
      for {name, _type} <- @published do
        query = native_query(name)
        encode = &Jason.encode!(%{"_native" => %{"or" => titles(&1)}})

        assert {:ok, %{data: %{^name => %{"results" => _}}} = ok} =
                 capped(query, %{"f" => encode.(2)})

        refute ok[:errors]
        assert_too_complex(capped(query, %{"f" => encode.(500)}))
      end
    end

    test "each predicate adds one, at the top or inside a group, beside the custom conditions" do
      query = native_query("publishedPosts")
      none = price(query)
      cost = fn filter -> price(query, %{"f" => Jason.encode!(filter)}) - none end

      assert cost.(%{"_native" => %{"title" => %{"eq" => "a"}}}) == 1
      assert cost.(%{"_native" => %{"or" => titles(7)}}) == 7

      # Two custom conditions at 5 each, and four built-in predicates.
      assert cost.(%{
               "count" => 1,
               "_or" => [
                 %{"_native" => %{"title" => %{"eq" => "a"}, "slug" => %{"eq" => "b"}}},
                 %{"_not" => %{"_and" => [%{"price" => 2}, %{"_native" => %{"or" => titles(2)}}]}}
               ]
             }) == 2 * 5 + 4
    end

    test "a filter encoded twice costs what it costs encoded once" do
      query = native_query("publishedPosts")
      filter = %{"_native" => %{"or" => titles(9)}}
      once = price(query, %{"f" => Jason.encode!(filter)})

      assert once == price(query) + 9
      assert price(query, %{"f" => filter |> Jason.encode!() |> Jason.encode!()}) == once

      wide = %{"_native" => %{"or" => titles(500)}}
      assert_too_complex(capped(query, %{"f" => wide |> Jason.encode!() |> Jason.encode!()}))
    end

    test "filter and _native add up" do
      query = """
      query ($n: JsonString, $f: PostFilterInput) {
        publishedPosts(limit: 1, customFilter: $n, filter: $f) { results { id } }
      }
      """

      none = price(query)
      native = Jason.encode!(%{"_native" => %{"or" => titles(3)}})

      assert price(query, %{"n" => native, "f" => %{"or" => titles(4)}}) == none + 7
    end

    test "a filter the read would refuse is priced as it is spelt, not for nothing" do
      query = native_query("publishedPosts")
      unknown = for n <- 1..500, into: %{}, do: {"nope#{n}", %{"eq" => n}}

      # 500 values, and 4 for the bytes of their keys.
      assert price(query, %{"f" => Jason.encode!(%{"_native" => unknown})}) ==
               price(query) + 500 + 4

      assert_too_complex(capped(query, %{"f" => Jason.encode!(%{"_native" => unknown})}))
    end
  end

  describe "what a built-in filter pays besides its predicates" do
    setup do
      query = filter_query("publishedPosts", "PostFilterInput")
      native = native_query("publishedPosts")

      %{
        query: query,
        native: native,
        none: price(query),
        cost: fn filter -> price(query, %{"f" => filter}) - price(query) end,
        native_cost: fn filter ->
          price(native, %{"f" => Jason.encode!(%{"_native" => filter})}) - price(native)
        end
      }
    end

    test "an in list pays 1 per 50 values past its first 50", ctx do
      slugs = fn count -> %{"slug" => %{"in" => for(n <- 1..count, do: "s#{n}")}} end

      for cost <- [ctx.cost, ctx.native_cost] do
        assert cost.(slugs.(50)) == 1
        assert cost.(slugs.(51)) == 2
        # 9 for the values past 50, and 1 for their 1,892 bytes.
        assert cost.(slugs.(500)) == 1 + 9 + 1
      end

      # 20,000 values is over the cap on its size alone, so it is never parsed.
      assert_too_complex(capped(ctx.query, %{"f" => slugs.(20_000)}))

      assert_too_complex(
        capped(ctx.native, %{"f" => Jason.encode!(%{"_native" => slugs.(20_000)})})
      )
    end

    test "long operands pay 1 per 1,000 bytes", ctx do
      contains = fn bytes -> %{"title" => %{"contains" => String.duplicate("a", bytes)}} end

      for cost <- [ctx.cost, ctx.native_cost] do
        assert cost.(contains.(900)) == 1
        assert cost.(contains.(5_000)) == 1 + 5
      end

      assert_too_complex(capped(ctx.query, %{"f" => contains.(1_000_000)}))

      assert_too_complex(
        capped(ctx.native, %{"f" => Jason.encode!(%{"_native" => contains.(1_000_000)})})
      )
    end

    test "each distinct relationship hop pays 5, once however many predicates share it", ctx do
      for {cost, key} <- [{ctx.cost, "relatedPosts"}, {ctx.native_cost, "related_posts"}] do
        assert cost.(%{"category" => %{"slug" => %{"eq" => "a"}}}) == 1 + 5

        assert cost.(%{
                 "category" => %{"slug" => %{"eq" => "a"}, "name" => %{"eq" => "b"}}
               }) == 2 + 5

        # Two hops, and a second path beside them.
        assert cost.(%{
                 key => %{"category" => %{"slug" => %{"eq" => "a"}}},
                 "tags" => %{"name" => %{"eq" => "t"}}
               }) == 2 + 3 * 5
      end
    end

    test "a relationship chained past 3 hops is refused, at 4 and at 40", ctx do
      chain = fn key, hops ->
        Enum.reduce(1..hops, %{"title" => %{"eq" => "a"}}, fn _hop, inner -> %{key => inner} end)
      end

      assert ctx.cost.(chain.("relatedPosts", 3)) == 1 + 3 * 5

      assert {:ok, %{data: %{"publishedPosts" => _}} = ok} =
               capped(ctx.query, %{"f" => chain.("relatedPosts", 3)})

      refute ok[:errors]

      for hops <- [4, 40] do
        assert_too_complex(capped(ctx.query, %{"f" => chain.("relatedPosts", hops)}))

        assert_too_complex(
          capped(ctx.native, %{
            "f" => Jason.encode!(%{"_native" => chain.("related_posts", hops)})
          })
        )
      end
    end

    test "a wide group of empty members is priced on its size and never parsed", ctx do
      empty = %{"or" => List.duplicate(%{}, 5_000)}

      # Parsed, it would hold no predicate at all and cost nothing. Ash takes
      # seconds to parse a group of 40,000; sizing one is a single pass.
      assert ctx.cost.(empty) == 5_001
      assert_too_complex(capped(ctx.query, %{"f" => empty}))
    end
  end

  describe "a list inside a list" do
    # Ash reads a list statement as an `and` of its members, so a group can be
    # wrapped in one. It is a group to the price too, not one `in` value.
    test "is sized as the group Ash reads it as" do
      wrapped = %{"and" => [[%{"or" => titles(300)}]]}

      size = GraphqlLimits.raw_filter_size(wrapped)
      assert size.values == 300
      assert size.nodes >= 300

      # A string in a nested list is counted in the bytes.
      assert GraphqlLimits.raw_filter_size(%{"slug" => %{"in" => [["abcd"], "ef"]}}).bytes ==
               4 + 2 + 4 + 2

      assert GraphqlLimits.built_in_filter_cost([wrapped], KilnCMS.CMS.Post) >= 300
      assert GraphqlLimits.built_in_filter_cost([[[%{"or" => titles(300)}]]], nil) >= 300
    end

    test "is refused under _native, however many predicates it wraps" do
      query = """
      query ($f: JsonString) { publishedPosts(customFilter: $f, limit: 1) { results { id } } }
      """

      for count <- [300, 20_000] do
        filter = Jason.encode!(%{"_native" => %{"and" => [[%{"or" => titles(count)}]]}})
        assert_too_complex(capped(query, %{"f" => filter}))
      end
    end
  end

  describe "a predicate whose operand is null" do
    # A null is a value to the size as any other, so a filter made only of
    # such predicates has a width before anything parses it.
    defp null_groups(count) do
      for n <- 1..count do
        %{"and" => [%{"title" => %{"eq" => nil}}, %{"slug" => %{"not_eq" => "s#{n}"}}]}
      end
    end

    test "is one value, with string keys and with atom keys" do
      assert GraphqlLimits.raw_filter_size(%{"id" => %{"eq" => nil}}).values == 1
      assert GraphqlLimits.raw_filter_size(%{id: %{eq: nil}}).values == 1
      assert GraphqlLimits.raw_filter_size(%{id: %{is_nil: true}}).values == 1
      assert GraphqlLimits.raw_filter_size(%{"title" => %{"eq" => ""}}).values == 1

      only_nulls = %{or: for(_ <- 1..300, do: %{and: [%{id: %{eq: nil}}, %{title: %{eq: nil}}]})}
      assert GraphqlLimits.raw_filter_size(only_nulls).values == 600
      assert GraphqlLimits.built_in_filter_cost([only_nulls], nil) >= 600
      assert GraphqlLimits.built_in_filter_cost([only_nulls], KilnCMS.CMS.Post) >= 600
    end

    test "is refused at width on a list and on a mutation" do
      list =
        "query ($f: JsonString) { publishedPosts(customFilter: $f, limit: 1) { results { id } } }"

      mutation = """
      mutation ($f: JsonString) {
        deletePage(id: "00000000-0000-0000-0000-000000000000", customFilter: $f) {
          errors { message }
        }
      }
      """

      for count <- [300, 16_000], query <- [list, mutation] do
        filter = Jason.encode!(%{"_native" => %{"or" => null_groups(count)}})
        assert_too_complex(capped(query, %{"f" => filter}))
      end
    end
  end

  describe "a filter priced as it is spelt" do
    @chain %{"a" => %{"b" => %{"c" => %{"title" => %{"eq" => "x"}}}}}

    test "pays for the relationships its nesting spells" do
      # Three relationships and a predicate, as the parsed filter would cost.
      assert GraphqlLimits.built_in_filter_cost([@chain], nil) == 1 + 3 * 5
      assert GraphqlLimits.built_in_filter_cost([%{"title" => %{"eq" => "x"}}], nil) == 1
      assert GraphqlLimits.built_in_filter_cost([%{"title" => "x"}], nil) == 1

      # `and` / `or` / `not` are not relationships, at any depth.
      nested = %{"or" => [%{"and" => [%{"not" => %{"or" => [%{"title" => %{"eq" => "x"}}]}}]}]}
      assert GraphqlLimits.built_in_filter_cost([nested], nil) == 1
    end

    test "is over the cap past three relationships, with or without an operator" do
      for leaf <- [%{"title" => %{"eq" => "x"}}, %{"title" => "x"}] do
        deep = %{"a" => %{"b" => %{"c" => %{"d" => leaf}}}}
        assert GraphqlLimits.built_in_filter_cost([deep], nil) > GraphqlLimits.max_complexity()

        grouped = %{"or" => [%{"a" => %{"and" => [%{"b" => %{"c" => %{"d" => leaf}}}]}}]}

        assert GraphqlLimits.built_in_filter_cost([grouped], nil) >
                 GraphqlLimits.max_complexity()
      end
    end

    test "a filter Ash refuses for the resource keeps its depth bound" do
      deep = %{"category" => %{"nope" => %{"category" => %{"posts" => %{"title" => "x"}}}}}

      assert GraphqlLimits.built_in_filter_cost([deep], KilnCMS.CMS.Post) >
               GraphqlLimits.max_complexity()
    end

    test "a parse that raises logs one short line, without the filter or a trace" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # Not a resource: Ash raises parsing a filter for it.
          assert GraphqlLimits.built_in_filter_cost([%{"SECRETKEY" => "SECRETVALUE"}], String) ==
                   1
        end)

      assert log =~ "priced as spelt"
      refute log =~ "SECRET"
      refute log =~ ".ex:"
      assert log |> String.trim() |> String.split("\n") |> length() == 1
    end
  end

  describe "raw_filter_size/1 and filter_relationship_paths/1" do
    test "size a filter as it is spelt" do
      assert GraphqlLimits.raw_filter_size(%{
               "or" => [
                 %{"title" => %{"eq" => "abc"}},
                 %{"slug" => %{"in" => for(n <- 1..101, do: "s#{n}")}},
                 %{}
               ]
             }) == %{
               values: 2,
               nodes: 1 + 3 + 4,
               in_points: 2,
               bytes: 2 + 5 + 2 + 3 + 4 + 2 + 296
             }

      assert GraphqlLimits.raw_filter_size(nil).values == 1
      assert GraphqlLimits.raw_filter_size(%{}) == %{values: 0, nodes: 0, in_points: 0, bytes: 0}
    end

    test "list every hop of every path, an exists included" do
      require Ash.Query

      query =
        Ash.Query.filter(
          CMS.Post,
          category.slug == "a" and category.name == "b" and
            exists(related_posts, tags.name == "x")
        )

      assert Enum.sort(GraphqlLimits.filter_relationship_paths(query.filter)) == [
               [:category],
               [:related_posts],
               [:related_posts, :tags]
             ]

      assert GraphqlLimits.filter_relationship_paths(nil) == []
    end
  end

  describe "ordinary queries" do
    test "a handful of predicates stays well inside the cap, at its exact price" do
      plain = "{ publishedPosts { results { title slug publishedAt } } }"

      filtered = """
      {
        publishedPosts(
          filter: {locale: {eq: "en"}, title: {contains: "kiln"}, publishedAt: {greaterThan: "2026-01-01T00:00:00Z"}}
          sort: [{field: PUBLISHED_AT, order: DESC}]
        ) { results { title slug publishedAt } }
      }
      """

      # A default page of 25 rows, each 1 and its 3 fields, then 3 predicates.
      assert price(plain) == 100
      assert price(filtered) == 103
      assert {:ok, %{data: %{"publishedPosts" => %{"results" => _}}} = ok} = capped(filtered, %{})
      refute ok[:errors]
    end

    test "the documented boundary query keeps room for its filter" do
      # 175 without a filter (`GraphqlLimits`, on `@unlimited_list_rows`).
      query = """
      query ($f: PostFilterInput) {
        publishedPosts(filter: $f) { results { title tags { name } } }
      }
      """

      assert price(query) == 175
      assert price(query, %{"f" => %{"or" => titles(10)}}) == 185

      assert {:ok, %{data: %{"publishedPosts" => _}}} =
               capped(query, %{"f" => %{"or" => titles(25)}})

      assert_too_complex(capped(query, %{"f" => %{"or" => titles(26)}}))
    end
  end

  describe "relationship lists" do
    test "pay for their filter once per parent row" do
      query = fn limit ->
        """
        query ($f: TagFilterInput) {
          publishedPosts(limit: #{limit}) { results { tags(limit: 1, filter: $f) { name } } }
        }
        """
      end

      filter = %{"or" => [%{"name" => %{"eq" => "a"}}, %{"name" => %{"eq" => "b"}}]}

      assert price(query.(1), %{"f" => filter}) == price(query.(1)) + 2
      assert price(query.(10), %{"f" => filter}) == price(query.(10)) + 10 * 2
    end

    test "refuse a wide filter, on filter and on _native" do
      tags = """
      query ($f: TagFilterInput) {
        publishedPosts(limit: 1) { results { tags(limit: 1, filter: $f) { name } } }
      }
      """

      names = for n <- 1..500, do: %{"name" => %{"eq" => "n#{n}"}}

      assert {:ok, %{data: %{"publishedPosts" => _}}} =
               capped(tags, %{"f" => %{"or" => Enum.take(names, 2)}})

      assert_too_complex(capped(tags, %{"f" => %{"or" => names}}))

      related = """
      query ($f: JsonString) {
        publishedPosts(limit: 1) { results { relatedPosts(limit: 1, customFilter: $f) { id } } }
      }
      """

      assert_too_complex(
        capped(related, %{"f" => Jason.encode!(%{"_native" => %{"or" => titles(500)}})})
      )
    end
  end

  describe "every list on the schema" do
    # A list left on ash_graphql's own price takes any filter for nothing, so a
    # new list query has to be priced here before this passes.
    test "that takes a filter is priced by GraphqlLimits, and prices 500 predicates over the cap" do
      wide = %{or: for(n <- 1..500, do: %{id: %{eq: "id-#{n}"}})}

      fields =
        for %Absinthe.Type.Object{identifier: type} = object <- Absinthe.Schema.types(@schema),
            type not in [:mutation, :subscription],
            {_name, field} <- object.fields,
            Map.has_key?(field.args, :filter) or Map.has_key?(field.args, :custom_filter),
            do: {type, field}

      assert length(fields) > 40

      for {type, field} <- fields do
        label = "#{type}.#{field.identifier}"

        assert {GraphqlLimits, function} = field.complexity, label
        assert function in [:query_complexity, :custom_where_complexity, :list_complexity], label

        info = %Absinthe.Complexity{
          definition: %{schema_node: field},
          context: %{actor: nil},
          root_value: %{},
          schema: @schema
        }

        price = &apply(GraphqlLimits, function, [&1, 1, info])

        # 500 predicates and 2 for the bytes of their operands.
        assert price.(%{limit: 1, filter: wide}) - price.(%{limit: 1}) == 502, label

        # The field's resource is found, so a small filter is counted as Ash
        # parses it: `and: []` is spelt as one value and parses to nothing.
        assert price.(%{limit: 1, filter: %{and: []}}) == price.(%{limit: 1}), label

        if Map.has_key?(field.args, :custom_filter) do
          native = %{"_native" => %{"or" => titles(500)}}
          assert price.(%{limit: 1, custom_filter: native}) - price.(%{limit: 1}) >= 500, label
        end
      end
    end

    test "the lists that had no price of their own refuse a wide filter" do
      for {query, variable} <- [
            {"query ($f: TagFilterInput) { tags(filter: $f) { name } }", "name"},
            {"query ($f: CategoryFilterInput) { categories(filter: $f) { name } }", "name"},
            {~s|query ($f: PostFilterInput) { autocompletePublishedPosts(prefix: "a", filter: $f) { title } }|,
             "title"},
            {~s|query ($f: PostFilterInput) { postTranslations(slug: "a", filter: $f) { title } }|,
             "title"}
          ] do
        wide = %{"or" => for(n <- 1..500, do: %{variable => %{"eq" => "v#{n}"}})}
        none = price(query)

        assert price(query, %{"f" => %{"or" => Enum.take(wide["or"], 3)}}) == none + 3, query
        assert_too_complex(capped(query, %{"f" => wide}))
      end
    end
  end

  describe "every caller and every transport" do
    setup do
      %{
        query: filter_query("publishedPosts", "PostFilterInput"),
        wide: %{"or" => titles(500)},
        narrow: %{"or" => titles(2)}
      }
    end

    test "an editor and an admin are held to the cap an anonymous caller is", ctx do
      for role <- [:editor, :admin] do
        actor = user(role)

        assert {:ok, %{data: %{"publishedPosts" => _}}} =
                 capped(ctx.query, %{"f" => ctx.narrow}, actor)

        assert_too_complex(capped(ctx.query, %{"f" => ctx.wide}, actor))
      end
    end

    test "POST /gql", %{conn: conn} = ctx do
      post = fn filter ->
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/gql", Jason.encode!(%{query: ctx.query, variables: %{f: filter}}))
        |> json_response(200)
      end

      assert %{"data" => %{"publishedPosts" => _}} = post.(ctx.narrow)
      assert %{"errors" => [%{"message" => message} | _]} = refused = post.(ctx.wide)
      refute Map.has_key?(refused, "data")
      assert message =~ "too complex"
    end

    test "GET /gql", %{conn: conn} = ctx do
      get = fn filter ->
        conn
        |> get("/gql", %{query: ctx.query, variables: Jason.encode!(%{f: filter})})
        |> json_response(200)
      end

      assert %{"data" => %{"publishedPosts" => _}} = get.(ctx.narrow)
      assert %{"errors" => [%{"message" => message} | _]} = refused = get.(%{"or" => titles(250)})
      refute Map.has_key?(refused, "data")
      assert message =~ "too complex"
    end

    test "the socket", ctx do
      {:ok, socket} = Phoenix.ChannelTest.connect(GraphqlSocket, %{})
      {:ok, socket} = join_absinthe(socket)

      ref = push_doc(socket, ctx.query, variables: %{"f" => ctx.narrow})
      assert_reply(ref, :ok, %{data: %{"publishedPosts" => _}})

      ref = push_doc(socket, ctx.query, variables: %{"f" => ctx.wide})
      assert_reply(ref, :error, %{errors: [%{message: message} | _]})
      assert message =~ "too complex"
    end
  end

  describe "native_predicate_count/2" do
    test "counts on the parsed filter with a resource, and as spelt without one" do
      args = %{
        filter: %{or: [%{title: %{eq: "a"}}, %{title: %{eq: "b"}}]},
        custom_filter: %{
          "count" => 1,
          "_or" => [%{"_native" => %{"slug" => %{"in" => ["a", "b"]}}}]
        }
      }

      assert GraphqlLimits.native_predicate_count(args, CMS.Post) == 3
      assert GraphqlLimits.native_predicate_count(args, nil) == 3
      assert GraphqlLimits.native_predicate_count(%{}, CMS.Post) == 0

      assert GraphqlLimits.native_predicate_count(%{custom_filter: %{"count" => 1}}, CMS.Post) ==
               0

      assert GraphqlLimits.native_predicate_count(nil, CMS.Post) == 0
    end

    test "predicate_count/1 counts through and, or, not and exists" do
      require Ash.Query

      query =
        Ash.Query.filter(
          CMS.Post,
          (title == "a" or slug == "b") and not (locale == "en") and exists(tags, name == "x")
        )

      assert GraphqlLimits.predicate_count(query.filter) == 5
      assert GraphqlLimits.predicate_count(nil) == 0
    end
  end

  describe "a list's custom field text and sort" do
    @sorted "query ($s: String, $f: JsonString, $w: [CustomFieldCondition!]) " <>
              "{ publishedPosts(limit: 1, customSort: $s, customFilter: $f, customWhere: $w) " <>
              "{ results { id } } }"

    defp keys(count), do: Enum.map_join(1..count, ",", &"f#{&1}")

    test "five sort keys are free and each one after costs a condition" do
      bare = price(@sorted)
      assert price(@sorted, %{"s" => keys(5)}) == bare
      assert price(@sorted, %{"s" => "-price"}) == bare
      assert price(@sorted, %{"s" => keys(7)}) == bare + 10
      assert_too_complex(capped(@sorted, %{"s" => keys(5_000)}))
      assert_too_complex(capped(@sorted, %{"s" => String.duplicate("a", 1_000_000)}))
    end

    test "long text costs what it does under _native, in customFilter and customWhere" do
      bare = price(@sorted)
      long = String.duplicate("a", 10_000)
      filter = &Jason.encode!(%{"a" => %{"contains" => &1}})
      where = &[%{"name" => "a", "string" => %{"eq" => &1}}]

      assert price(@sorted, %{"f" => filter.("short")}) == bare + 5
      assert price(@sorted, %{"f" => filter.(long)}) == bare + 5 + 10
      assert price(@sorted, %{"w" => where.("short")}) == bare + 5
      assert price(@sorted, %{"w" => where.(long)}) == bare + 5 + 10
      assert_too_complex(capped(@sorted, %{"f" => filter.(String.duplicate("a", 1_000_000))}))
    end

    test "_native's text is charged once" do
      native = %{"title" => %{"contains" => String.duplicate("a", 10_000)}}
      bare = price(@sorted)
      assert price(@sorted, %{"f" => Jason.encode!(%{"_native" => native})}) == bare + 1 + 10
    end
  end

  test "an in list keyed by position is priced as a list, its keys as text" do
    values = Enum.map(1..251, &"s#{&1}")
    indexed = values |> Enum.with_index() |> Map.new(fn {value, at} -> {"#{at}", value} end)
    cost = &GraphqlLimits.built_in_filter_cost([%{"title" => %{"in" => &1}}], KilnCMS.CMS.Post)

    # The positions are text too, which 251 of them hold under a point of.
    assert (cost.(indexed) - cost.(values)) in 0..1
    assert cost.(values) < 10

    # A position padded to a megabyte pays for it.
    # So does one of a million digits, and no integer is made of it: that takes
    # over 2.3 million reductions for the key, reading its digits 1.2 million.
    for digit <- ["0", "9"] do
      long = %{String.duplicate(digit, 1_000_000) => "a", "1" => "b"}
      {:reductions, before} = Process.info(self(), :reductions)
      assert cost.(long) > GraphqlLimits.max_complexity()
      {:reductions, spent} = Process.info(self(), :reductions)
      assert spent - before < 2_000_000
    end

    # A group keyed by position still counts each of its members.
    group = Map.new(0..9, &{"#{&1}", %{"title" => %{"eq" => "t#{&1}"}}})
    assert GraphqlLimits.built_in_filter_cost([%{"or" => group}], KilnCMS.CMS.Post) == 10
  end
end
