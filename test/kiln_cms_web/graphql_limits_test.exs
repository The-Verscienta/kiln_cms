defmodule KilnCMSWeb.GraphqlLimitsTest do
  @moduledoc """
  The document limits `KilnCMSWeb.GraphqlLimits` puts on both GraphQL
  transports: complexity, depth, token count, per-row pricing of relationship
  lists, and the production introspection block. The API review of 2026-09-19
  found that `/ws/gql` ran with no limits at all, that a batched `/gql` body got
  past the introspection block, and that relationship lists nested almost for
  free. Each has a test here, on the transport where it was found.
  """
  # async: false — the introspection tests flip a global app env, and the
  # socket tests register on the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  # ConnCase imports `Phoenix.ConnTest`, which has a `connect/2` of its own, so
  # the socket one is called qualified.
  import Phoenix.ChannelTest, except: [connect: 2, connect: 3]

  use Absinthe.Phoenix.SubscriptionTest, schema: KilnCMSWeb.GraphqlSchema

  import KilnCMS.RateLimitHelpers,
    only: [put_limit: 3, restore_limits_on_exit: 0, spent: 2, test_config: 0]

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Test.BudgetWindow
  alias KilnCMSWeb.GraphqlLimits
  alias KilnCMSWeb.GraphqlSocket
  alias KilnCMSWeb.RateLimit

  defp gql(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/gql", Jason.encode!(body))
    |> json_response(200)
  end

  defp messages(%{"errors" => errors}), do: Enum.map(errors, & &1["message"])
  defp messages(_no_errors), do: []

  defp socket! do
    {:ok, socket} = Phoenix.ChannelTest.connect(GraphqlSocket, %{})
    {:ok, socket} = join_absinthe(socket)
    socket
  end

  # `__type(name: "Post") { ofType { … { name } } }`, nested `depth` fields
  # deep. Introspection fields are cheap and need no data, so the depth limit
  # is the only one this document can hit.
  defp nested(depth) do
    inner = depth - 2

    ~s|{ __type(name: "Post") { | <>
      String.duplicate("ofType { ", inner) <> "name" <> String.duplicate(" }", inner) <> " } }"
  end

  # `relatedPosts` inside itself `levels` times, from a single post.
  defp related_chain(levels, args \\ "") do
    ~s|{ postBySlug(slug: "none", locale: "en") { | <>
      String.duplicate("relatedPosts#{args} { ", levels) <>
      "title" <> String.duplicate(" }", levels) <> " } }"
  end

  describe "depth" do
    test "a document nested past the limit is refused, and one at the limit is not", %{
      conn: conn
    } do
      max = GraphqlLimits.max_depth()

      assert %{"data" => %{"__type" => %{}}} = gql(conn, %{query: nested(max)})

      refused = gql(conn, %{query: nested(max + 1)})
      refute Map.has_key?(refused, "data")

      assert messages(refused) == [
               "Operation is too deep: fields nest #{max + 1} levels and the maximum is #{max}"
             ]
    end

    test "a fragment adds no depth of its own but hides none either", %{conn: conn} do
      inner = GraphqlLimits.max_depth() - 1

      query = """
      { __type(name: "Post") { ...Chain } }
      fragment Chain on __Type {
        #{String.duplicate("ofType { ", inner)}name#{String.duplicate(" }", inner)}
      }
      """

      assert [message] = messages(gql(conn, %{query: query}))
      assert message =~ "Operation is too deep"
    end

    # In the pipeline Absinthe's own cycle check aborts first, so this runs the
    # phase alone on a blueprint that still has the cycle.
    test "the check ends on a fragment cycle instead of walking it forever" do
      query = """
      { __type(name: "Post") { ...A } }
      fragment A on __Type { ofType { ...B } }
      fragment B on __Type { ofType { ...A } }
      """

      to_blueprint =
        KilnCMSWeb.GraphqlSchema
        |> Absinthe.Pipeline.for_document()
        |> Absinthe.Pipeline.upto(Absinthe.Phase.Blueprint)

      {:ok, blueprint, _phases} = Absinthe.Pipeline.run(query, to_blueprint)

      assert {:ok, %{operations: [operation]}} =
               GraphqlLimits.MaxDepth.run(blueprint, max_depth: 2)

      assert [%{message: "Operation is too deep: fields nest 3 levels and the maximum is 2"}] =
               operation.errors
    end
  end

  test "a document over the token limit is refused before it is parsed", %{conn: conn} do
    query = "{ " <> String.duplicate("health ", GraphqlLimits.token_limit()) <> "}"

    assert messages(gql(conn, %{query: query})) == ["Token limit exceeded"]
  end

  describe "typed custom fields (#2290)" do
    test "fields(names:) is priced at one plus one value per name" do
      assert GraphqlLimits.custom_fields_complexity(%{names: ["a", "b", "c"]}, 2, nil) == 7
      assert GraphqlLimits.custom_fields_complexity(%{names: []}, 2, nil) == 1
      assert GraphqlLimits.custom_fields_complexity(%{names: ["a"]}, 0, nil) == 2
    end

    test "a page of records cannot ask for many names each, and an accessor is cheap", %{
      conn: conn
    } do
      names = fn n -> Enum.map_join(1..n, ", ", &~s("f#{&1}")) end

      many =
        "{ publishedPosts(limit: 25) { results { fields(names: [#{names.(10)}]) { name } } } }"

      assert Enum.any?(messages(gql(conn, %{query: many})), &(&1 =~ "is too complex"))

      few = "{ publishedPosts(limit: 25) { results { fields(names: [#{names.(1)}]) { name } } } }"
      refute Map.has_key?(gql(conn, %{query: few}), "errors")

      accessors =
        ~s|{ publishedPosts(limit: 25) { results { a: customFloat(name: "a") b: customString(name: "b") } } }|

      refute Map.has_key?(gql(conn, %{query: accessors}), "errors")
    end

    test "a group's fields and a list's items are priced as unlimited lists", %{conn: conn} do
      # Five rows each, so two nested levels (5 x 5 = 25) over a 25-row page
      # is past the cap while one level is not.
      nested = """
      { publishedPosts(limit: 25) { results {
        fields(names: ["g"]) { ... on ListValue { items { ... on GroupValue { fields { name } } } } }
      } } }
      """

      assert Enum.any?(messages(gql(conn, %{query: nested})), &(&1 =~ "is too complex"))
    end

    # A flexible item's `settings` and `fields` are each a list priced like a
    # group's: nested twice over a page they are over the cap, one level is not.
    test "a flexible item's settings and fields are priced as unlimited lists", %{conn: conn} do
      for list <- ["settings", "fields"] do
        nested = """
        { publishedPosts(limit: 25) { results {
          fields(names: ["s"]) { ... on ListValue { items { ... on FlexibleItemValue {
            #{list} { ... on ListValue { items { ... on FlexibleItemValue { #{list} { name } } } } }
          } } } }
        } } }
        """

        assert Enum.any?(messages(gql(conn, %{query: nested})), &(&1 =~ "is too complex")),
               "nested #{list} was not priced"
      end

      one_level = """
      { publishedPosts(limit: 1) { results {
        fields(names: ["s"]) { ... on ListValue { items { ... on FlexibleItemValue {
          id type settings { name } fields { name }
        } } } }
      } } }
      """

      refute Map.has_key?(gql(conn, %{query: one_level}), "errors")
    end

    test "a value pays for the dearest of its object types, not for all of them" do
      # name + max(string 1, media 3) instead of name + 1 + 3.
      assert fields_price(
               ~s|{ name ... on StringValue { value } ... on MediaValue { id url alt } }|
             ) ==
               1 + 4

      # Two fragments on one type both run, so they add up.
      assert fields_price(
               ~s|{ ... on MediaValue { id url } ... on StringValue { value } ... on MediaValue { alt } }|
             ) == 1 + 3

      # Inside a list, on every row.
      assert fields_price("""
             { ... on ListValue { items { name ... on StringValue { value } ... on IntValue { value } } }
               ... on GroupValue { fields { name } } }
             """) == 1 + 5 * 2
    end

    test "what runs for every value, or cannot be told apart, is added up" do
      for selection <- [
            "{ ... on CustomFieldValue { a: name } ... on StringValue { value } b: name }",
            "{ ... { a: name } ... on StringValue { value } b: name }",
            "{ ... on CustomFieldValue { ... on IntValue { value } ... on StringValue { value } } name }"
          ] do
        assert fields_price(selection) == 1 + 3, selection
      end

      spreads = """
      fragment S on StringValue { value }
      fragment I on IntValue { value }
      """

      assert fields_price("{ name ...S ...I }", spreads) == 1 + 3
    end

    # The bound that matters: whatever a selection is made of, its price is no
    # less than what it resolves for a value of the worst type (`worst/1`, an
    # independent reading of which fragments apply), and no more than the sum
    # Absinthe would charge, which is what every document paid before #3346.
    test "over random selections, the price covers the worst value and never exceeds the sum" do
      gaps =
        for _ <- 1..400 do
          Process.put(:next_alias, 0)
          Process.put(:fragments, [])
          selection = random_selection(3)
          text = render(selection)

          price = fields_price(text, Enum.join(Process.get(:fragments), "\n"))
          worst = 1 + max(worst(selection), 1)
          sum = 1 + max(sum(selection), 1)

          assert worst <= price and price <= sum,
                 "worst #{worst}, priced #{price}, sum #{sum}: #{text}"

          unless summed?(selection), do: assert(price == worst, text)
          sum - price
        end

      assert Enum.any?(gaps, &(&1 > 0))
      assert Enum.any?(gaps, &(&1 == 0))
    end
  end

  # What `GET /api/schema?format=typescript-graphql` (and `swift-`, `kotlin-`)
  # generates for a type, run over HTTP against real content (#3346).
  describe "the generated custom-field fragment" do
    setup do
      admin =
        Ash.Seed.seed!(User, %{
          email: "gql-limits-flex-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      %{admin: admin}
    end

    # The mix the guide states: docs/headless-graphql-api.md, "Generate types
    # and fragments for your site".
    test "ten scalars, a list, a group and a flexible field fit in one query", %{
      conn: conn,
      admin: admin
    } do
      slug = stated_mix!(admin)
      query = by_slug(slug, fragment())
      assert complexity(query) <= GraphqlLimits.max_complexity()
      assert {:ok, tokens} = Absinthe.Lexer.tokenize(query)
      assert length(tokens) < GraphqlLimits.token_limit()

      assert %{"data" => %{"postBySlug" => post}} = body = gql(conn, %{query: query})
      refute Map.has_key?(body, "errors")

      assert post["scalar1"] == "one"
      assert post["scalar2"] == nil

      assert [%{"__typename" => "ListValue", "items" => items}] = post["synonyms"]
      assert Enum.map(items, & &1["asString"]) == ["a", "b"]

      assert [%{"__typename" => "GroupValue", "fields" => values}] = post["seo"]

      assert Enum.sort_by(values, & &1["name"]) == [
               %{"__typename" => "StringValue", "name" => "heading", "asString" => "H"},
               %{"__typename" => "BooleanValue", "name" => "no_index", "asBoolean" => true}
             ]

      assert [%{"items" => [%{"type" => "hero", "id" => id} = item]}] = post["sections"]
      assert is_binary(id)
      assert [%{"name" => "background", "asString" => "dark"}] = item["settings"]

      assert Map.new(
               item["fields"],
               &{&1["name"], &1["asString"] || &1["asInt"] || &1["asFloat"]}
             ) ==
               %{"headline" => "Hi", "columns" => 3, "ratio" => 0.5}
    end

    # The refusals a generated fragment meets: they are the limit working.
    test "one repeating group more is refused, and the query split in two runs", %{
      conn: conn,
      admin: admin
    } do
      slug = stated_mix!(admin)
      dosages = define!(admin, %{name: "dosages", field_type: :group, multiple: true})
      sub!(admin, dosages, "amount", :float)
      whole = fragment()

      refused = gql(conn, %{query: by_slug(slug, whole)})
      refute Map.has_key?(refused, "data")
      assert Enum.any?(messages(refused), &(&1 =~ "is too complex"))

      # The way out the guide gives: some lines in a second query.
      [head | lines] = String.split(whole, "\n", trim: true)
      {flexible, rest} = lines |> Enum.drop(-1) |> Enum.split_with(&(&1 =~ "sections:"))
      assert length(flexible) == 1

      for half <- [flexible, rest] do
        query = by_slug(slug, Enum.join([head | half] ++ ["}"], "\n"))
        refute Map.has_key?(gql(conn, %{query: query}), "errors"), query
      end
    end

    test "the fragment over a default page of records is refused", %{conn: conn, admin: admin} do
      define!(admin, %{name: "synonyms", field_type: :string, multiple: true})

      page = fn args ->
        "{ publishedPosts#{args} { results { ...PostCustomFields } } }\n" <> fragment()
      end

      assert Enum.any?(messages(gql(conn, %{query: page.("")})), &(&1 =~ "is too complex"))
      refute Map.has_key?(gql(conn, %{query: page.("(limit: 10)")}), "errors")
    end

    # A record of a type with the fields of the stated mix; its slug.
    defp stated_mix!(admin) do
      for n <- 1..10, do: define!(admin, %{name: "scalar#{n}", field_type: :string})
      define!(admin, %{name: "synonyms", field_type: :string, multiple: true})
      seo = define!(admin, %{name: "seo", field_type: :group})
      sub!(admin, seo, "heading", :string)
      sub!(admin, seo, "no_index", :boolean)
      hero = flexible!(admin, "sections", "hero")
      sub!(admin, hero, "headline", :string)
      sub!(admin, hero, "columns", :integer)
      sub!(admin, hero, "ratio", :float)
      sub!(admin, hero, "background", :string, %{item_setting: true})

      publish!(admin, %{
        "scalar1" => "one",
        "synonyms" => ["a", "b"],
        "seo" => %{"heading" => "H", "no_index" => true},
        "sections" => [
          %{
            "_type" => "hero",
            "headline" => "Hi",
            "columns" => 3,
            "ratio" => 0.5,
            "_settings" => %{"background" => "dark"}
          }
        ]
      })
    end

    defp define!(admin, attrs) do
      CMS.create_field_definition!(Map.merge(%{label: "Field", content_type: :post}, attrs),
        actor: admin
      )
    end

    defp sub!(admin, parent, name, type, extra \\ %{}) do
      CMS.create_field_definition!(
        Map.merge(%{label: "Field", name: name, field_type: type, group_of_id: parent.id}, extra),
        actor: admin
      )
    end

    defp flexible!(admin, name, item_type) do
      field = define!(admin, %{name: name, field_type: :flexible})

      CMS.create_field_definition!(
        %{label: "Item", name: item_type, field_type: :group, flex_of_id: field.id},
        actor: admin
      )
    end

    defp publish!(admin, custom_fields) do
      slug = "generated-#{System.unique_integer([:positive])}"

      %{title: "T", slug: slug, custom_fields: custom_fields}
      |> CMS.create_post!(actor: admin)
      |> CMS.publish_post!(%{}, actor: admin)

      slug
    end

    defp fragment do
      KilnCMS.SchemaExport.json_schema(graphql: true)
      |> KilnCMS.SchemaExport.Walk.model()
      |> KilnCMS.SchemaExport.GraphQL.types(& &1)
      |> Enum.find(&(&1.on == "Post"))
      |> then(&KilnCMS.SchemaExport.GraphQL.fragment("PostCustomFields", &1))
    end

    defp by_slug(slug, fragment),
      do:
        ~s|{ postBySlug(slug: "#{slug}", locale: "en") { title ...PostCustomFields } }\n| <>
          fragment
  end

  # The analysed blueprint of a document, priced as `/gql` prices it.
  defp analysed(query) do
    pipeline =
      KilnCMSWeb.GraphqlSchema
      |> Absinthe.Pipeline.for_document(GraphqlLimits.options())
      |> Absinthe.Pipeline.upto(Absinthe.Phase.Document.Complexity.Analysis)

    {:ok, blueprint, _phases} = Absinthe.Pipeline.run(query, pipeline)
    blueprint
  end

  defp complexity(query), do: hd(analysed(query).operations).complexity

  # The price of one name's `fields(names:)` with `selection`.
  defp fields_price(selection, fragments \\ "") do
    query =
      ~s|{ postBySlug(slug: "x", locale: "en") { fields(names: ["a"]) #{selection} } }\n| <>
        fragments

    # The operation's own `fields`: a `GroupValue` in a fragment has one too.
    [%{selections: [%{selections: [%{name: "fields", complexity: price}]}]}] =
      analysed(query).operations

    price
  end

  # -- Random selections over `CustomFieldValue` -------------------------------
  #
  # `{:leaf, name}`, `{:rows, name, selection}`, `{:on, type, selection}`,
  # `{:every, how, selection}` (a fragment every value runs) and
  # `{:spread, type, selection}`. Every field gets an alias of its own.

  @leaves %{
    "StringValue" => ["value"],
    "IntValue" => ["value"],
    "MediaValue" => ["id", "url", "alt", "width"],
    "ListValue" => [],
    "GroupValue" => [],
    "FlexibleItemValue" => ["id", "type"]
  }
  @rows %{
    "ListValue" => ["items"],
    "GroupValue" => ["fields"],
    "FlexibleItemValue" => ["settings", "fields"]
  }
  @types Map.keys(@leaves)

  defp random_selection(depth) do
    for _ <- 1..Enum.random(1..4) do
      case Enum.random([:leaf, :on, :on, :on, :every, :spread]) do
        :leaf ->
          {:leaf, "name"}

        :every when depth > 0 ->
          {:every, Enum.random([:interface, :bare]), random_selection(depth - 1)}

        kind when kind in [:on, :spread] ->
          random_branch(kind, Enum.random(@types), depth)

        _too_deep ->
          {:leaf, "__typename"}
      end
    end
  end

  defp random_branch(kind, type, depth) do
    leaves = for name <- ["name" | @leaves[type]], Enum.random([true, false]), do: {:leaf, name}

    rows =
      for name <- Map.get(@rows, type, []), depth > 0 do
        {:rows, name, random_selection(depth - 1)}
      end

    {kind, type, if(leaves ++ rows == [], do: [{:leaf, "name"}], else: leaves ++ rows)}
  end

  defp render(selection), do: "{ " <> Enum.map_join(selection, " ", &render_node/1) <> " }"

  defp render_node({:leaf, name}), do: "a#{next()}: #{name}"
  defp render_node({:rows, name, inner}), do: "a#{next()}: #{name} #{render(inner)}"
  defp render_node({:on, type, inner}), do: "... on #{type} #{render(inner)}"
  defp render_node({:every, :interface, inner}), do: "... on CustomFieldValue #{render(inner)}"
  defp render_node({:every, :bare, inner}), do: "... #{render(inner)}"

  defp render_node({:spread, type, inner}) do
    name = "F#{next()}"
    text = "fragment #{name} on #{type} #{render(inner)}"
    # A fragment is defined after the ones it spreads.
    Process.put(:fragments, Process.get(:fragments) ++ [text])
    "...#{name}"
  end

  defp next do
    n = Process.get(:next_alias) + 1
    Process.put(:next_alias, n)
    n
  end

  # The fields resolved for one value of the type that costs the most.
  defp worst(selection), do: @types |> Enum.map(&resolved(selection, &1)) |> Enum.max()

  defp resolved(selection, type) do
    selection
    |> Enum.map(fn
      {:leaf, name} -> leaf_cost(name)
      {:rows, _name, inner} -> 5 * max(worst(inner), 1)
      {:every, _how, inner} -> resolved(inner, type)
      {_on_or_spread, ^type, inner} -> resolved(inner, type)
      {_on_or_spread, _another, _inner} -> 0
    end)
    |> Enum.sum()
  end

  # Absinthe prices `__typename` at nothing: it is read off the type.
  defp leaf_cost("__typename"), do: 0
  defp leaf_cost(_name), do: 1

  defp sum(selection) do
    selection
    |> Enum.map(fn
      {:leaf, name} -> leaf_cost(name)
      {:rows, _name, inner} -> 5 * max(sum(inner), 1)
      {_fragment, _type, inner} -> sum(inner)
    end)
    |> Enum.sum()
  end

  # Whether the selection holds a fragment that stays in the sum.
  defp summed?(selection) do
    Enum.any?(selection, fn
      {:leaf, _name} -> false
      {kind, _type, _inner} when kind in [:every, :spread] -> true
      {_rows_or_on, _name, inner} -> summed?(inner)
    end)
  end

  describe "the socket" do
    # The channel replaces a socket's Absinthe options with `[context: …]` after
    # every document, so a cap set at connect would hold for the first document
    # only. The over-limit documents go second on purpose.
    test "runs every document under the limits /gql has, not only the first" do
      socket = socket!()

      ref = push_doc(socket, "{ health }")
      assert_reply(ref, :ok, %{data: %{"health" => "ok"}})

      ref = push_doc(socket, related_chain(4))
      assert_reply(ref, :error, %{errors: [%{message: too_complex} | _]})
      assert too_complex =~ "is too complex"

      ref = push_doc(socket, nested(GraphqlLimits.max_depth() + 1))
      assert_reply(ref, :error, %{errors: [%{message: too_deep}]})
      assert too_deep =~ "Operation is too deep"
    end

    test "refuses introspection where it is disabled" do
      Application.put_env(:kiln_cms, :graphql_introspection, false)
      on_exit(fn -> Application.put_env(:kiln_cms, :graphql_introspection, true) end)

      ref = push_doc(socket!(), "{ __schema { types { name } } }")
      assert_reply(ref, :error, %{errors: [%{message: "GraphQL introspection is disabled"}]})
    end
  end

  test "a caller's options cannot loosen the limits" do
    pipeline =
      GraphqlLimits.socket_pipeline(KilnCMSWeb.GraphqlSchema,
        analyze_complexity: false,
        max_complexity: :infinity,
        token_limit: :infinity
      )

    assert {:ok, %{result: %{errors: [%{message: message} | _]}}, _phases} =
             Absinthe.Pipeline.run(related_chain(4), pipeline)

    assert message =~ "is too complex"
  end

  describe "the socket's document budget" do
    setup %{conn: conn} do
      restore_limits_on_exit()

      # `:gql` at its test-env limit, but in a window that opened as the test
      # started rather than the shipped one minute (#3629). Hammer's windows
      # are clock-aligned (`div(now, scale)`): a minute boundary mid-test
      # splits the documents a test counts across two windows, so the one that
      # should be refused is allowed, and a clean tick after the boundary takes
      # the closed window's row and `spent/2` reads low. Every test here keeps
      # this window when it changes the limit.
      window = BudgetWindow.fresh_window_ms()
      {limit, _scale} = test_config()[:limits][:gql]
      put_limit(:gql, limit, window)

      # The socket connects from the address the injected conn already has, so
      # a test can charge `/gql` and the socket as one client.
      connect_info = %{
        peer_data: %{address: conn.remote_ip, port: 111, ssl_cert: nil},
        x_headers: []
      }

      %{connect_info: connect_info, client: RateLimit.client_key(conn.remote_ip), window: window}
    end

    defp socket!(connect_info) do
      {:ok, socket} =
        Phoenix.ChannelTest.connect(GraphqlSocket, %{}, connect_info: connect_info)

      {:ok, socket} = join_absinthe(socket)
      socket
    end

    defp context(socket), do: :sys.get_state(socket.channel_pid).assigns.absinthe.opts[:context]

    test "charges every document to :gql, under the address /gql charges", %{
      conn: conn,
      connect_info: connect_info,
      client: client
    } do
      assert %{"data" => %{"health" => "ok"}} = gql(conn, %{query: "{ health }"})
      assert spent(:gql, client) == 1

      socket = socket!(connect_info)

      for _ <- 1..3 do
        ref = push_doc(socket, "{ health }")
        assert_reply(ref, :ok, %{data: %{"health" => "ok"}})
      end

      assert spent(:gql, client) == 4
    end

    test "refuses a document over the budget without closing the socket", %{
      connect_info: connect_info,
      client: client,
      window: window
    } do
      put_limit(:gql, 2, window)
      socket = socket!(connect_info)

      for _ <- 1..2 do
        ref = push_doc(socket, "{ health }")
        assert_reply(ref, :ok, %{data: %{"health" => "ok"}})
      end

      ref = push_doc(socket, "{ health }")

      assert_reply(ref, :error, %{
        errors: [
          %{
            message: "Too many requests.",
            extensions: %{code: "too_many_requests", retry_after: retry_after}
          }
        ]
      })

      # At most the window, in seconds (60 at the shipped one minute).
      assert retry_after in 0..div(window, 1_000)

      # The refusal left the socket as it was: same context, and once the
      # budget allows it the next document runs and is charged to the same key.
      assert %{tenant: tenant, pubsub: KilnCMSWeb.Endpoint, rate_limit_key: ^client} =
               context(socket)

      assert is_binary(tenant)

      put_limit(:gql, 100, window)
      ref = push_doc(socket, "{ health }")
      assert_reply(ref, :ok, %{data: %{"health" => "ok"}})
      assert spent(:gql, client) == 4
    end

    # A document refused before Absinthe copies the context onto it used to
    # end with an empty context, which the channel then kept for the socket:
    # no tenant, no actor, no pubsub, and no budget key.
    test "a malformed document is charged, and the socket keeps its context", %{
      connect_info: connect_info,
      client: client
    } do
      socket = socket!(connect_info)
      before = context(socket)

      ref = push_doc(socket, "{ health ")
      assert_reply(ref, :error, %{errors: [%{message: "syntax error" <> _}]})

      assert context(socket) == before
      assert spent(:gql, client) == 1

      # Without the pubsub in the context, subscribing crashed the channel.
      ref = push_doc(socket, "subscription { pageChanged { destroyed } }")
      assert_reply(ref, :ok, %{subscriptionId: _})
      assert spent(:gql, client) == 2
    end

    # A push re-runs the subscription document through the phases recorded when
    # it was first run. The budget phase runs before they are recorded, so the
    # subscriber pays once, when it subscribes. The Batcher is off in test, so a
    # push would be charged in this process if it were charged at all.
    test "a subscription's pushes are not charged", %{
      connect_info: connect_info,
      client: client
    } do
      socket = socket!(connect_info)

      ref =
        push_doc(socket, """
        subscription { pageChanged { created { id title } updated { id title } destroyed } }
        """)

      assert_reply(ref, :ok, %{subscriptionId: _})
      assert spent(:gql, client) == 1

      actor =
        Ash.Seed.seed!(User, %{
          email: "budget-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      org = KilnCMS.Accounts.default_org_id()
      slug = "budget-#{System.unique_integer([:positive])}"

      page = CMS.create_page!(%{title: "Budget", slug: slug}, actor: actor, tenant: org)
      page = CMS.publish_page!(page, %{}, actor: actor, tenant: org)
      CMS.update_page!(page, %{title: "Budget v2"}, actor: actor, tenant: org)

      assert_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Budget v2"}}}}},
        2_000
      )

      assert spent(:gql, client) == 1
    end
  end

  describe "one response key, one field" do
    # What the rule protects: execution merges the two and keeps one field's
    # arguments, so the pair must never reach the price.
    test "one key with two sets of arguments is refused, whichever comes first", %{conn: conn} do
      small = "a: publishedPosts(limit: 1) { results { title slug excerpt locale state } }"
      large = "a: publishedPosts(limit: 25) { results { id } }"

      for query <- ["{ #{small} #{large} }", "{ #{large} #{small} }"] do
        refused = gql(conn, %{query: query})
        refute Map.has_key?(refused, "data")

        assert messages(refused) == [
                 ~s(Fields conflict: "a" asks for "publishedPosts" more than once with ) <>
                   "different arguments. Give each its own alias"
               ]
      end
    end

    test "one key for two fields is refused", %{conn: conn} do
      assert messages(gql(conn, %{query: "{ a: health a: __typename }"})) == [
               ~s(Fields conflict: "a" names both "__typename" and "health". ) <>
                 "Give each its own alias"
             ]

      # A plain name is a response key too.
      assert [message] = messages(gql(conn, %{query: "{ health health: __typename }"}))
      assert message =~ "Fields conflict"
    end

    test "the same field with the same arguments may repeat", %{conn: conn} do
      query = """
      query($n: Int) {
        publishedPosts(limit: $n, offset: 0) { results { title } }
        publishedPosts(offset: 0, limit: $n) { results { id title } }
      }
      """

      body = gql(conn, %{query: query, variables: %{n: 2}})
      assert %{"data" => %{"publishedPosts" => %{"results" => _}}} = body
      refute Map.has_key?(body, "errors")
    end

    test "a conflict is found through fragments and below merged parents" do
      for {query, conflict?} <- [
            # Inline fragments and spreads, on the same type.
            {"{ ... { a: publishedPosts(limit: 1) { count } } a: publishedPosts(limit: 2) { count } }",
             true},
            {"{ ...A ...B } #{on_root("A", 1)} #{on_root("B", 2)}", true},
            {"{ ...A ...B } #{on_root("A", 1)} #{on_root("B", 1)}", false},
            {"{ ...C } fragment C on RootQueryType { ...A ...B } #{on_root("A", 1)} #{on_root("B", 2)}",
             true},
            # The parents agree and are merged, so their children meet.
            {twice("relatedPosts(limit: 1) { id }", "relatedPosts(limit: 9) { title }"), true},
            {twice("relatedPosts(limit: 9) { id }", "relatedPosts(limit: 9) { title }"), false},
            # The parents have keys of their own, so their children never meet.
            {~s|{ x: postBySlug(slug: "s", locale: "en") { relatedPosts(limit: 1) { id } }
                  y: postBySlug(slug: "s", locale: "en") { relatedPosts(limit: 9) { id } } }|,
             false}
          ] do
        assert conflict?(query) == conflict?, query
      end
    end

    test "only fields that can meet are compared" do
      for {selection, conflict?} <- [
            # A value is one type or the other.
            {"... on StringValue { v: value } ... on IntValue { v: value }", false},
            {"... on ListValue { v: items { name } } ... on GroupValue { v: fields { name } }",
             false},
            # An interface's fragment runs for every type.
            {"v: name ... on StringValue { v: value }", true},
            {"... on CustomFieldValue { v: name } ... on StringValue { v: value }", true},
            {"... on StringValue { v: name } ... on StringValue { v: value }", true},
            {"... on StringValue { ... on CustomFieldValue { v: name } v: value }", true}
          ] do
        query =
          ~s|{ postBySlug(slug: "s", locale: "en") { fields(names: ["a"]) { #{selection} } } }|

        assert conflict?(query) == conflict?, selection
      end
    end

    test "arguments are compared as they are written" do
      filter = fn text -> "a: publishedPosts(filter: #{text}) { count }" end

      for {one, two, conflict?} <- [
            {~s|{title: {eq: "x"}, slug: {eq: "y"}}|, ~s|{slug: {eq: "y"}, title: {eq: "x"}}|,
             false},
            {~s|{title: {eq: "x"}}|, ~s|{title: {eq: "z"}}|, true},
            {~s|{title: {in: ["x", "y"]}}|, ~s|{title: {in: ["y", "x"]}}|, true},
            {"$f", "$f", false},
            {"$f", "$g", true},
            {"$f", ~s|{title: {eq: "x"}}|, true}
          ] do
        # A declared variable that nothing uses is an error of its own.
        vars =
          for v <- ["$f", "$g"], v in [one, two], do: "#{v}: PostFilterInput"

        head = if vars == [], do: "query", else: "query(#{Enum.join(vars, ", ")})"
        query = "#{head} { #{filter.(one)} #{filter.(two)} }"

        assert conflict?(query) == conflict?, "#{one} beside #{two}"
      end

      # Left out is not the same as written out.
      assert conflict?("{ a: publishedPosts { count } a: publishedPosts(limit: 25) { count } }")
      refute conflict?("{ a: publishedPosts { count } a: publishedPosts { results { id } } }")
    end

    test "a field under a directive is compared like any other" do
      assert conflict?(
               "{ a: publishedPosts(limit: 1) @skip(if: true) { count } " <>
                 "a: publishedPosts(limit: 2) { count } }"
             )
    end

    test "every operation of a batched body is checked", %{conn: conn} do
      assert [_ok, second] =
               gql(conn, [%{query: "{ health }"}, %{query: "{ a: health a: __typename }"}])

      refute Map.has_key?(second["payload"], "data")
      assert [message] = messages(second["payload"])
      assert message =~ "Fields conflict"
    end

    test "the socket refuses it too" do
      ref = push_doc(socket!(), "{ a: health a: __typename }")
      assert_reply ref, :error, reply
      assert inspect(reply) =~ "Fields conflict"
    end

    @too_large ["Document is too large: its fragments repeat too many fields"]

    # `depth` fragments that each hold the next under two keys, down to `leaf`:
    # 2^depth selections of it once merged.
    defp doubling(depth, leaf) do
      chain =
        Enum.map_join(1..depth, "\n", fn n ->
          "fragment F#{n} on Post { a: relatedPosts { ...F#{n + 1} } b: relatedPosts { ...F#{n + 1} } }"
        end)

      ~s|fragment R on RootQueryType { postBySlug(slug: "s", locale: "en") { ...F1 } } | <>
        "#{chain} fragment F#{depth + 1} on Post { #{leaf} }"
    end

    test "a document whose fragments multiply is refused" do
      assert phase_errors("{ ...R } " <> doubling(9, "id")) == []
      assert phase_errors("{ ...R } " <> doubling(20, "id")) == @too_large
    end

    test "its operations share one bound, and the first refusal is the only one" do
      operations = Enum.map_join(1..30, " ", &"query Q#{&1} { ...R }")
      document = operations <> " " <> doubling(9, "id")
      assert phase_errors(document, operation_name: "Q1") == @too_large
    end

    test "a spread counts towards the bound, repeated or not" do
      leaf = String.duplicate("...L ", 100) <> "id"
      document = "{ ...R } " <> doubling(9, leaf) <> " fragment L on Post { id }"
      assert phase_errors(document) == @too_large
    end

    test "long names and strings are compared whole" do
      long = String.duplicate("x", 500)

      field = fn key, last ->
        ~s|#{key}: publishedPosts(customSort: "#{long}#{last}") { count }|
      end

      refute conflict?("{ #{field.("a", "1")} #{field.("a", "1")} }")
      assert conflict?("{ #{field.("a", "1")} #{field.("a", "2")} }")
      assert conflict?("{ #{field.(long, "1")} #{field.(long, "2")} }")
      refute conflict?("{ #{field.(long <> "1", "1")} #{field.(long <> "2", "2")} }")
    end
  end

  defp on_root(name, limit),
    do: "fragment #{name} on RootQueryType { a: publishedPosts(limit: #{limit}) { count } }"

  defp twice(one, two) do
    ~s|{ postBySlug(slug: "s", locale: "en") { #{one} }
         postBySlug(slug: "s", locale: "en") { #{two} } }|
  end

  defp conflict?(query) do
    case phase_errors(query) do
      [] -> false
      ["Fields conflict: " <> _] -> true
    end
  end

  # What the phase says about `query`, run where the pipelines run it. The rest
  # of the document must be valid, or the case tests something else.
  defp phase_errors(query, opts \\ []) do
    phases =
      KilnCMSWeb.GraphqlSchema
      |> Absinthe.Pipeline.for_document(opts)
      |> Absinthe.Pipeline.before(Absinthe.Phase.Document.Validation.Result)

    {:ok, blueprint, _phases} = Absinthe.Pipeline.run(query, phases)

    {_blueprint, invalid} =
      Absinthe.Blueprint.prewalk(blueprint, [], fn
        %{errors: errors} = node, acc -> {node, Enum.map(errors, & &1.message) ++ acc}
        node, acc -> {node, acc}
      end)

    assert invalid == [], query

    {:ok, %{operations: operations}} = GraphqlLimits.OneFieldPerKey.run(blueprint, [])
    for operation <- operations, error <- operation.errors, do: error.message
  end

  describe "relationship lists" do
    test "are priced per row, so a list nested in itself runs out of budget", %{conn: conn} do
      # 5 × 5 × 5 × title, then the post: 126.
      assert %{"data" => %{"postBySlug" => nil}} = gql(conn, %{query: related_chain(3)})

      assert [message | _] = messages(gql(conn, %{query: related_chain(4)}))
      assert message =~ "is too complex"
    end

    test "with a limit cost that many rows", %{conn: conn} do
      assert %{"data" => %{"postBySlug" => nil}} =
               gql(conn, %{query: related_chain(8, "(limit: 1)")})
    end

    test "list_complexity/3 prices a row count at its rows, none at five, and never at zero" do
      assert GraphqlLimits.list_complexity(%{limit: 3}, 4, nil) == 12
      assert GraphqlLimits.list_complexity(%{}, 4, nil) == 20
      assert GraphqlLimits.list_complexity(%{}, 0, nil) == 5

      # Relay pages count their rows too (ash_graphql reads `first`/`last` as of
      # 1.12); a zero row count still costs one row, where ash_graphql's own
      # pricing would make the subtree free.
      assert GraphqlLimits.list_complexity(%{first: 3}, 4, nil) == 12
      assert GraphqlLimits.list_complexity(%{last: 3}, 4, nil) == 12
      assert GraphqlLimits.list_complexity(%{limit: 0}, 4, nil) == 4
      assert GraphqlLimits.list_complexity(%{first: 0}, 4, nil) == 4
    end
  end

  describe "introspection, disabled as in production" do
    setup do
      Application.put_env(:kiln_cms, :graphql_introspection, false)
      on_exit(fn -> Application.put_env(:kiln_cms, :graphql_introspection, true) end)
    end

    test "is refused in a single query", %{conn: conn} do
      refused = gql(conn, %{query: "{ __schema { types { name } } }"})

      refute Map.has_key?(refused, "data")
      assert messages(refused) == ["GraphQL introspection is disabled"]
    end

    # The bypass the review found: the old plug read `params["query"]` alone,
    # and a JSON array body has none (Plug puts it under `_json`).
    test "is refused in every operation of a batched body", %{conn: conn} do
      assert [first, second] =
               gql(conn, [
                 %{query: "{ health }"},
                 %{query: "{ __schema { types { name } } }"}
               ])

      assert first["payload"]["data"] == %{"health" => "ok"}
      refute Map.has_key?(second["payload"], "data")
      assert messages(second["payload"]) == ["GraphQL introspection is disabled"]
    end

    test "is refused through an alias and over GET", %{conn: conn} do
      assert messages(gql(conn, %{query: ~s|{ t: __type(name: "Post") { name } }|})) ==
               ["GraphQL introspection is disabled"]

      assert conn
             |> get("/gql", %{query: "{ __schema { queryType { name } } }"})
             |> json_response(200)
             |> messages() == ["GraphQL introspection is disabled"]
    end

    test "leaves __typename alone", %{conn: conn} do
      assert %{"data" => %{"__typename" => "RootQueryType"}} =
               gql(conn, %{query: "{ __typename }"})
    end
  end

  test "introspection still answers where it is enabled (dev, the playground)", %{conn: conn} do
    assert %{"data" => %{"__schema" => %{"queryType" => %{"name" => "RootQueryType"}}}} =
             gql(conn, %{query: "{ __schema { queryType { name } } }"})
  end
end
