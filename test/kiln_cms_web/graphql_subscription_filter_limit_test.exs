defmodule KilnCMSWeb.GraphqlSubscriptionFilterLimitTest do
  @moduledoc """
  What a subscription's `customFilter` / `customWhere` may hold, checked when
  the client subscribes (`KilnCMSWeb.GraphqlLimits.SubscriptionFilter`).

  A subscription's filter is applied again on every matching write, for as long
  as the socket stays open, and nothing prices it as a query's is priced. So it
  is capped at `KilnCMSWeb.GraphqlLimits.max_custom_conditions/0` conditions in
  all, groups included, and a filter the read would refuse is refused before
  the subscription is registered.
  """
  # async: false — subscriptions register on the global endpoint registry.
  use KilnCMS.DataCase, async: false

  import Phoenix.ChannelTest

  use Absinthe.Phoenix.SubscriptionTest, schema: KilnCMSWeb.GraphqlSchema

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlLimits
  alias KilnCMSWeb.GraphqlSocket

  @endpoint KilnCMSWeb.Endpoint
  @password "password123456"
  @org KilnCMS.Accounts.default_org_id()
  @max GraphqlLimits.max_custom_conditions()

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "subcap-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp bearer_token(user) do
    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => user.email, "password" => @password},
        []
      )

    signed_in.__metadata__.token
  end

  defp socket!(params \\ %{}) do
    {:ok, socket} = connect(GraphqlSocket, params)
    {:ok, socket} = join_absinthe(socket)
    socket
  end

  defp document(field) do
    """
    subscription ($w: [CustomFieldCondition!], $f: JsonString) {
      #{field}(customWhere: $w, customFilter: $f) {
        created { id }
        updated { id title }
        destroyed
      }
    }
    """
  end

  defp variables(args) do
    args
    |> Map.new(fn
      {:where, where} -> {"w", where}
      {:filter, filter} -> {"f", Jason.encode!(filter)}
    end)
  end

  # What one socket has registered on the endpoint. A refused subscription
  # leaves its own socket with nothing; the count over every socket would also
  # move when an earlier test's channel exits late.
  defp registrations(socket) do
    @endpoint |> Absinthe.Subscription.registry_name() |> Registry.keys(socket.channel_pid)
  end

  defp accepted!(field, args, params \\ %{}),
    do: accepted_document!(document(field), variables(args), params)

  defp accepted_document!(document, variables, params \\ %{}) do
    socket = socket!(params)
    ref = push_doc(socket, document, variables: variables)
    assert_reply(ref, :ok, %{subscriptionId: subscription_id}, 1_000)
    assert subscription_id in registrations(socket)
    subscription_id
  end

  defp refused!(field, args, params \\ %{}),
    do: refused_document!(document(field), variables(args), params)

  defp refused_document!(document, variables, params \\ %{}) do
    socket = socket!(params)
    ref = push_doc(socket, document, variables: variables)
    assert_reply(ref, :error, %{errors: [error]} = reply, 1_000)
    refute Map.has_key?(reply, :subscriptionId)
    assert registrations(socket) == []
    error
  end

  # A relationship list pays for its filter in complexity, which is checked
  # before the subscription's own caps, so a very wide filter there is refused
  # on its price. One refusal per level of the selection it is priced through.
  defp refused_on_price!(document, variables) do
    socket = socket!(%{})
    ref = push_doc(socket, document, variables: variables)
    assert_reply(ref, :error, %{errors: [_ | _] = errors} = reply, 1_000)
    refute Map.has_key?(reply, :subscriptionId)
    assert registrations(socket) == []
    assert Enum.all?(errors, &(&1.message =~ "is too complex: complexity is"))
    assert hd(errors).message =~ "relatedPages"
  end

  # A value as a GraphQL literal. JSON's spelling of a string is GraphQL's, and
  # an input object's is JSON's without the quotes on its keys.
  defp literal(value) when is_binary(value), do: Jason.encode!(value)

  defp literal(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ", ", &literal/1) <> "]"

  defp literal(value) when is_integer(value), do: Integer.to_string(value)

  defp literal(value) when is_map(value),
    do:
      "{" <> Enum.map_join(value, ", ", fn {key, value} -> "#{key}: #{literal(value)}" end) <> "}"

  defp where(count), do: for(i <- 1..count, do: %{"name" => "rank", "int" => %{"gt" => i}})
  defp filter(count), do: %{"_and" => for(i <- 1..count, do: %{"rank" => %{"gt" => i}})}

  defp slug, do: "subcap-#{System.unique_integer([:positive])}"

  setup do
    admin = user(:admin)

    for type <- [:page, :post] do
      CMS.create_field_definition!(
        %{content_type: type, label: "Rank", name: "rank", field_type: :integer},
        actor: admin,
        tenant: @org
      )
    end

    %{admin: admin}
  end

  describe "the condition cap" do
    for field <- ~w(pageChanged postChanged entryChanged) do
      test "#{field} refuses a customWhere over the cap" do
        error = refused!(unquote(field), where: where(@max + 1))

        assert error.message ==
                 "a subscription takes at most #{@max} conditions in all, across customWhere, " <>
                   "customFilter (its groups and _native included) and filter, and a " <>
                   "condition on a related record counts once more for each relationship " <>
                   "it crosses (got #{@max + 1})"

        assert error.code == "invalid_argument"
        assert error.fields == [:custom_where]
      end

      test "#{field} refuses a customFilter over the cap" do
        error = refused!(unquote(field), filter: filter(@max + 1))

        assert error.message =~ "at most #{@max} conditions"
        assert error.message =~ "(got #{@max + 1})"
        assert error.code == "invalid_argument"
        assert error.fields == [:custom_filter]
      end
    end

    test "a customWhere at the cap is accepted, and its pushes arrive", %{admin: admin} do
      accepted!("pageChanged", where: [%{"name" => "rank", "int" => %{"gt" => 100}} | where(9)])

      page =
        CMS.create_page!(
          %{title: "Ranked", slug: slug(), custom_fields: %{"rank" => 500}},
          actor: admin,
          tenant: @org
        )

      CMS.publish_page!(page, %{}, actor: admin, tenant: @org)

      assert_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Ranked"}}}}},
        2_000
      )

      low =
        CMS.create_page!(
          %{title: "Unranked", slug: slug(), custom_fields: %{"rank" => 50}},
          actor: admin,
          tenant: @org
        )

      CMS.publish_page!(low, %{}, actor: admin, tenant: @org)

      refute_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Unranked"}}}}},
        300
      )
    end

    test "a customFilter at the cap is accepted" do
      accepted!("postChanged", filter: filter(@max))
    end

    test "the two arguments are counted together" do
      accepted!("pageChanged", where: where(5), filter: filter(5))

      error = refused!("pageChanged", where: where(5), filter: filter(6))
      assert error.message =~ "(got 11)"
    end

    test "conditions inside customWhere groups count" do
      # Two elements at the top, which the read's own size check passes.
      hidden = [
        %{"_or" => where(6)},
        %{"_and" => [%{"_not" => %{"_or" => where(3)}} | where(2)]}
      ]

      error = refused!("pageChanged", where: hidden)
      assert error.message =~ "(got 11)"

      accepted!("pageChanged", where: [%{"_or" => where(6)}, %{"_and" => where(4)}])
    end

    test "conditions inside customFilter groups count" do
      hidden = %{
        "rank" => %{"gt" => 0},
        "_or" => [filter(5), %{"_not" => filter(5)}]
      }

      error = refused!("pageChanged", filter: hidden)
      assert error.message =~ "(got 11)"

      accepted!("pageChanged", filter: %{"_or" => [filter(5), %{"_not" => filter(5)}]})
    end

    test "a signed-in editor and an admin are held to the same cap", %{admin: admin} do
      for actor <- [user(:editor), admin] do
        params = %{"token" => bearer_token(actor)}

        error = refused!("pageChanged", [where: where(@max + 1)], params)
        assert error.message =~ "at most #{@max}"

        accepted!("pageChanged", [where: where(@max)], params)
      end
    end

    # A push re-runs the phases recorded at subscribe, and the resolver builds
    # the filtered read on each one. The check must not be a second copy of it.
    test "the check runs when subscribing and is not recorded for the pushes" do
      subscription_id = accepted!("pageChanged", where: where(@max))

      assert [{_pid, document}] =
               Registry.lookup(Absinthe.Subscription.registry_name(@endpoint), subscription_id)

      phases =
        document.initial_phases
        |> Absinthe.Subscription.PipelineSerializer.unpack()
        |> Enum.map(fn
          {phase, _opts} -> phase
          phase -> phase
        end)

      assert GraphqlLimits.MaxDepth in phases
      refute GraphqlLimits.SubscriptionFilter in phases
    end

    test "an inline literal is counted as a variable is" do
      inline = fn arguments ->
        "subscription { pageChanged(#{arguments}) { destroyed } }"
      end

      error = refused_document!(inline.("customWhere: #{literal(where(@max + 1))}"), %{})
      assert error.message =~ "(got #{@max + 1})"

      error =
        refused_document!(
          inline.("customFilter: #{literal(Jason.encode!(filter(@max + 1)))}"),
          %{}
        )

      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(inline.("customWhere: #{literal(where(@max))}"), %{})
    end

    test "a variable's default value is counted" do
      document = fn count ->
        """
        subscription ($w: [CustomFieldCondition!] = #{literal(where(count))}) {
          pageChanged(customWhere: $w) { destroyed }
        }
        """
      end

      error = refused_document!(document.(@max + 1), %{})
      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(document.(@max), %{})
    end

    # `JsonString` decodes one layer of JSON and the read's `:map` argument
    # decodes whatever string is left, so a filter encoded twice reaches the
    # read whole. It is counted as the read will see it.
    test "a customFilter encoded twice is counted as the read decodes it" do
      twice = fn filter -> filter |> Jason.encode!() |> Jason.encode!() end

      error = refused_document!(document("pageChanged"), %{"f" => twice.(filter(@max + 1))})
      assert error.message =~ "(got #{@max + 1})"
      assert error.fields == [:custom_filter]

      inline =
        "subscription { pageChanged(customFilter: #{literal(twice.(filter(@max + 1)))}) " <>
          "{ destroyed } }"

      error = refused_document!(inline, %{})
      assert error.message =~ "(got #{@max + 1})"

      three_times = filter(@max + 1) |> twice.() |> Jason.encode!()
      error = refused_document!(document("pageChanged"), %{"f" => three_times})
      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(document("pageChanged"), %{"f" => twice.(filter(@max))})
    end

    test "entryChanged holds a dynamic type's fields to the cap", %{admin: admin} do
      type =
        CMS.create_type_definition!(
          %{name: "subcap#{System.unique_integer([:positive])}", label: "Subcap"},
          actor: admin,
          tenant: @org
        )

      CMS.create_field_definition!(
        %{type_definition_id: type.id, label: "Rank", name: "rank", field_type: :integer},
        actor: admin,
        tenant: @org
      )

      accepted!("entryChanged", where: where(@max))
      accepted!("entryChanged", filter: filter(@max))

      assert refused!("entryChanged", where: where(@max + 1)).message =~ "(got #{@max + 1})"
      assert refused!("entryChanged", filter: filter(@max + 1)).message =~ "(got #{@max + 1})"
    end

    test "POST /gql refuses a subscription over the cap" do
      body = %{query: document("pageChanged"), variables: variables(where: where(@max + 1))}

      response =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Phoenix.ConnTest.dispatch(@endpoint, :post, "/gql", Jason.encode!(body))
        |> Phoenix.ConnTest.json_response(200)

      assert %{"errors" => [%{"message" => message, "code" => "invalid_argument"}]} = response
      assert message =~ "(got #{@max + 1})"
      refute Map.has_key?(response, "data")
    end

    test "a subscription with no custom filter is untouched" do
      ref = push_doc(socket!(), "subscription { pageChanged { destroyed } }")
      assert_reply(ref, :ok, %{subscriptionId: _id}, 1_000)
    end
  end

  describe "built-in columns share the budget" do
    defp titles(count), do: for(i <- 1..count, do: %{"title" => %{"eq" => "t#{i}"}})

    # A subscription with the derived `filter` argument written inline.
    defp filtered(field, filter, more \\ "") do
      "subscription ($w: [CustomFieldCondition!], $f: JsonString) { " <>
        "#{field}(filter: #{literal(filter)}, customWhere: $w, customFilter: $f#{more}) " <>
        "{ destroyed } }"
    end

    test "the subscriptions take filter and the custom arguments, and no sort of their own" do
      subscriptions = Absinthe.Schema.lookup_type(KilnCMSWeb.GraphqlSchema, :subscription).fields

      for field <- [:page_changed, :post_changed, :entry_changed] do
        assert subscriptions
               |> Map.fetch!(field)
               |> Map.fetch!(:args)
               |> Map.keys()
               |> Enum.sort() ==
                 [:custom_filter, :custom_sort, :custom_where, :filter]
      end
    end

    test "_native predicates are counted, however many an `or` holds" do
      error = refused!("pageChanged", filter: %{"_native" => %{"or" => titles(500)}})
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got 500)"
      assert error.code == "invalid_argument"
      assert error.fields == [:custom_filter]

      assert refused!("postChanged", filter: %{"_native" => %{"or" => titles(@max + 1)}}).message =~
               "(got #{@max + 1})"

      accepted!("pageChanged", filter: %{"_native" => %{"or" => titles(@max)}})
    end

    test "_native inside custom groups is counted" do
      hidden = %{
        "_or" => [
          %{"_native" => %{"or" => titles(6)}},
          %{"_not" => %{"_native" => %{"and" => titles(5)}}}
        ]
      }

      assert refused!("pageChanged", filter: hidden).message =~ "(got 11)"
    end

    test "a customFilter encoded twice has its _native predicates counted" do
      twice = fn filter -> filter |> Jason.encode!() |> Jason.encode!() end
      native = fn count -> %{"_native" => %{"or" => titles(count)}} end

      error = refused_document!(document("pageChanged"), %{"f" => twice.(native.(@max + 1))})
      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(document("pageChanged"), %{"f" => twice.(native.(@max))})
    end

    for field <- ~w(pageChanged postChanged entryChanged) do
      test "#{field} refuses a filter argument over the cap" do
        error = refused_document!(filtered(unquote(field), %{"or" => titles(@max + 1)}), %{})

        assert error.message =~ "at most #{@max} conditions"
        assert error.message =~ "(got #{@max + 1})"
        assert error.code == "invalid_argument"
        assert error.fields == [:filter]
      end
    end

    test "a filter argument at the cap is accepted" do
      accepted_document!(filtered("pageChanged", %{"or" => titles(@max)}), %{})
    end

    test "and, or and not in the filter argument hide nothing" do
      nested = %{
        "and" => [
          %{"or" => titles(5)},
          %{"not" => [%{"or" => titles(3)}]},
          %{"title" => %{"eq" => "a"}, "slug" => %{"eq" => "b", "notEq" => "c"}}
        ]
      }

      assert refused_document!(filtered("pageChanged", nested), %{}).message =~ "(got 11)"
    end

    test "custom conditions, _native and filter are one budget" do
      mixed = fn filter_count ->
        {filtered("pageChanged", %{"or" => titles(filter_count)}),
         variables(
           where: where(4),
           filter: %{"_native" => %{"or" => titles(3)}}
         )}
      end

      {document, variables} = mixed.(4)
      assert refused_document!(document, variables).message =~ "(got 11)"

      {document, variables} = mixed.(3)
      accepted_document!(document, variables)
    end

    test "an editor's filter argument is held to the same cap" do
      params = %{"token" => bearer_token(user(:editor))}
      document = filtered("pageChanged", %{"or" => titles(@max + 1)})

      assert refused_document!(document, %{}, params).message =~ "(got #{@max + 1})"
    end
  end

  describe "the values a condition on a built-in column carries" do
    @max_values GraphqlLimits.max_custom_in_values()
    @max_values_in_all KilnCMS.CMS.Preparations.CustomFieldQuery.max_in_values()
    @max_ids KilnCMS.CMS.Preparations.CustomFieldQuery.Relations.max_ids()

    defp values(count), do: for(i <- 1..count, do: "v#{i}")
    defp title_in(count), do: %{"title" => %{"in" => values(count)}}

    defp one_condition(count),
      do:
        "a subscription's condition on a built-in column takes at most #{@max_values} values " <>
          "(got #{count})"

    test "the caps are the custom field ones" do
      assert @max_values == 50
      assert @max_values_in_all == 1000
    end

    test "a _native `in` over the cap is refused, and one at the cap accepted" do
      error = refused!("pageChanged", filter: %{"_native" => title_in(@max_values + 1)})

      assert error.message == one_condition(@max_values + 1)
      assert error.code == "invalid_argument"
      assert error.fields == [:custom_filter]

      accepted!("pageChanged", filter: %{"_native" => title_in(@max_values)})
    end

    for field <- ~w(pageChanged postChanged entryChanged) do
      test "#{field} refuses a filter argument's `in` over the cap" do
        error = refused_document!(filtered(unquote(field), title_in(@max_values + 1)), %{})

        assert error.message == one_condition(@max_values + 1)
        assert error.code == "invalid_argument"
        assert error.fields == [:filter]
      end

      test "#{field} accepts a filter argument's `in` at the cap" do
        accepted_document!(filtered(unquote(field), title_in(@max_values)), %{})
      end

      test "#{field} refuses a _native `in` over the cap" do
        error = refused!(unquote(field), filter: %{"_native" => title_in(@max_values + 1)})
        assert error.message == one_condition(@max_values + 1)
      end
    end

    test "a value given twice is one value, as it is in the filter a push applies" do
      repeated = values(@max_values) ++ values(@max_values)
      accepted!("pageChanged", filter: %{"_native" => %{"title" => %{"in" => repeated}}})
    end

    test "and, or and not in the filter argument hide no values" do
      nested = fn count ->
        %{"and" => [%{"not" => [%{"or" => [%{"slug" => %{"eq" => "a"}}, title_in(count)]}]}]}
      end

      error = refused_document!(filtered("pageChanged", nested.(@max_values + 1)), %{})
      assert error.message == one_condition(@max_values + 1)
      assert error.fields == [:filter]

      accepted_document!(filtered("pageChanged", nested.(@max_values)), %{})
    end

    test "a _native inside custom groups hides no values" do
      nested = fn count ->
        %{"_or" => [%{"rank" => %{"gt" => 1}}, %{"_not" => %{"_native" => title_in(count)}}]}
      end

      error = refused!("pageChanged", filter: nested.(@max_values + 1))
      assert error.message == one_condition(@max_values + 1)
      assert error.fields == [:custom_filter]

      accepted!("pageChanged", filter: nested.(@max_values))
    end

    test "a condition on a related record hides no values" do
      related = fn count -> %{"_native" => %{"tags" => %{"name" => %{"in" => values(count)}}}} end

      error = refused!("pageChanged", filter: related.(@max_values + 1))
      assert error.message == one_condition(@max_values + 1)

      accepted!("pageChanged", filter: related.(@max_values))
    end

    test "a list under another operator is counted as `in`'s is" do
      error =
        refused!("pageChanged",
          filter: %{"_native" => %{"title" => %{"eq" => values(@max_values + 1)}}}
        )

      assert error.message == one_condition(@max_values + 1)
    end

    test "a customFilter encoded twice has its _native values counted" do
      twice = fn filter -> filter |> Jason.encode!() |> Jason.encode!() end
      native = fn count -> twice.(%{"_native" => title_in(count)}) end

      error = refused_document!(document("pageChanged"), %{"f" => native.(@max_values + 1)})
      assert error.message == one_condition(@max_values + 1)
      assert error.fields == [:custom_filter]

      accepted_document!(document("pageChanged"), %{"f" => native.(@max_values)})
    end

    # No one condition is over its cap here. The custom field's `in` values and
    # the built-in ones are one total, across all three arguments. Ten
    # conditions at the per-condition cap stay under it, so no document
    # reaches it through the socket and the phase is run with a lower one.
    defp errors_with_total(document, variables, total) do
      pipeline =
        KilnCMSWeb.GraphqlSchema
        |> Absinthe.Pipeline.for_document(
          variables: variables,
          context: %{actor: nil, tenant: @org}
        )
        |> Absinthe.Pipeline.before(Absinthe.Phase.Subscription.SubscribeSelf)
        |> Kernel.++([
          {GraphqlLimits.SubscriptionFilter,
           max_conditions: @max,
           max_sort_keys: GraphqlLimits.max_custom_sort_keys(),
           max_values: @max_values,
           max_values_in_all: total,
           max_bytes: GraphqlLimits.max_subscription_filter_bytes()},
          # Where a refusal jumps to.
          {Absinthe.Phase.Document.Result, []}
        ])

      {:ok, blueprint, _phases} = Absinthe.Pipeline.run(document, pipeline)
      blueprint.execution.validation_errors
    end

    test "values spread over several conditions are held to the total" do
      spread = fn custom_count ->
        {filtered("pageChanged", title_in(@max_values)),
         variables(
           filter: %{
             "rank" => %{"in" => Enum.to_list(1..custom_count)},
             "_native" => %{"slug" => %{"in" => values(@max_values)}}
           }
         )}
      end

      total = 2 * @max_values + 20

      {document, variables} = spread.(21)
      assert [error] = errors_with_total(document, variables, total)

      assert error.message ==
               "a subscription takes at most #{total} values in all, across the " <>
                 "conditions of customWhere, customFilter (its _native included) and filter " <>
                 "(got #{total + 1})"

      assert error.extra.code == "invalid_argument"

      {document, variables} = spread.(20)
      assert errors_with_total(document, variables, total) == []
    end

    test "the total holds when the customFilter is encoded twice" do
      filter = fn custom_count ->
        %{
          "rank" => %{"in" => Enum.to_list(1..custom_count)},
          "_native" => title_in(@max_values)
        }
        |> Jason.encode!()
        |> Jason.encode!()
      end

      total = @max_values + 20

      assert [error] = errors_with_total(document("pageChanged"), %{"f" => filter.(21)}, total)
      assert error.message =~ "at most #{total} values in all"
      assert error.message =~ "(got #{total + 1})"

      assert errors_with_total(document("pageChanged"), %{"f" => filter.(20)}, total) == []
    end

    # Every list a condition carries counts, not `in`'s alone: one condition
    # can hold `has`, `has_all` and `has_none`, each a full list of ids.
    test "the lists of the relationship operators count toward the total" do
      ids = fn -> for _ <- 1..@max_ids, do: Ash.UUID.generate() end

      tagged = fn conditions ->
        %{
          "_and" =>
            for _ <- 1..conditions do
              %{"tags" => %{"has" => ids.(), "has_all" => ids.(), "has_none" => ids.()}}
            end
        }
      end

      assert 3 * 3 * @max_ids < @max_values_in_all

      error = refused!("pageChanged", filter: tagged.(4))

      assert error.message ==
               "a subscription takes at most #{@max_values_in_all} values in all, across the " <>
                 "conditions of customWhere, customFilter (its _native included) and filter " <>
                 "(got #{4 * 3 * @max_ids})"

      assert error.fields == [:custom_filter]

      accepted!("pageChanged", filter: tagged.(3))
    end

    test "every list of a customFilter condition is counted, a link filter's target too" do
      filter = %{
        "_or" => [
          %{"rank" => %{"in" => [1, 2, 3]}},
          %{"_not" => %{"tags" => %{"has" => ["a", "b"], "has_none" => ["c"]}}}
        ],
        "credits.link.role" => %{"eq" => "photo", "target" => ["x", "y"]},
        "rank" => [7, 8],
        "title" => %{"eq" => ["p", "q", "r", "s"]},
        "_native" => %{"title" => %{"in" => ["not", "counted", "here"]}}
      }

      lists = fn filter ->
        %{custom_filter: filter} |> GraphqlLimits.custom_filter_lists() |> Enum.sort()
      end

      expected =
        Enum.sort([{"in", 3}, {"has", 2}, {"has_none", 1}, {"target", 2}, {nil, 2}, {"eq", 4}])

      assert lists.(filter) == expected
      assert lists.(filter |> Jason.encode!() |> Jason.encode!()) == expected
      assert GraphqlLimits.custom_filter_lists(%{}) == []
    end

    test "a signed-in editor and an admin are held to the same caps", %{admin: admin} do
      for actor <- [user(:editor), admin] do
        params = %{"token" => bearer_token(actor)}

        error =
          refused!("pageChanged", [filter: %{"_native" => title_in(@max_values + 1)}], params)

        assert error.message == one_condition(@max_values + 1)

        document = filtered("pageChanged", title_in(@max_values + 1))
        assert refused_document!(document, %{}, params).message == one_condition(@max_values + 1)

        accepted!("pageChanged", [filter: %{"_native" => title_in(@max_values)}], params)
      end
    end

    test "a subscription at the cap still gets its pushes", %{admin: admin} do
      wanted = ["Wanted" | values(@max_values - 1)]

      document =
        "subscription { pageChanged(filter: #{literal(%{"title" => %{"in" => wanted}})}) " <>
          "{ updated { title } } }"

      accepted_document!(document, %{})

      for title <- ["Wanted", "Unwanted"] do
        %{title: title, slug: slug()}
        |> CMS.create_page!(actor: admin, tenant: @org)
        |> CMS.publish_page!(%{}, actor: admin, tenant: @org)
      end

      assert_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Wanted"}}}}},
        2_000
      )

      refute_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Unwanted"}}}}},
        300
      )
    end

    test "a list query takes the same filters unchanged" do
      query = fn variables, arguments ->
        "query #{variables} { publishedPages(#{arguments}) { results { id } } }"
      end

      run = fn document, variables ->
        Absinthe.run(document, KilnCMSWeb.GraphqlSchema,
          variables: variables,
          context: %{actor: nil, tenant: @org}
        )
      end

      over = @max_values + 1

      assert {:ok, %{data: %{"publishedPages" => %{"results" => []}}} = result} =
               run.(query.("", "filter: #{literal(title_in(over))}"), %{})

      refute Map.has_key?(result, :errors)

      native = Jason.encode!(%{"_native" => title_in(over)})

      assert {:ok, %{data: %{"publishedPages" => %{"results" => []}}} = result} =
               run.(query.("($f: JsonString)", "customFilter: $f"), %{"f" => native})

      refute Map.has_key?(result, :errors)
    end
  end

  describe "the values one list of a custom field condition carries" do
    @max_values GraphqlLimits.max_custom_in_values()
    @max_ids KilnCMS.CMS.Preparations.CustomFieldQuery.Relations.max_ids()

    defp rank_in(count), do: %{"rank" => %{"in" => Enum.to_list(1..count)}}

    defp one_operator(count),
      do:
        "an `in` list in a subscription's customFilter takes at most #{@max_values} values " <>
          "(got #{count})"

    defp one_id_list(op, count),
      do:
        "a `#{op}` list in a subscription's customFilter takes at most #{@max_ids} values " <>
          "(got #{count})"

    test "the caps are the read's own" do
      assert @max_values == 50
      assert @max_ids == 100
    end

    for field <- ~w(pageChanged postChanged) do
      test "#{field} refuses a customFilter `in` over the cap, and accepts one at it" do
        error = refused!(unquote(field), filter: rank_in(@max_values + 1))

        assert error.message == one_operator(@max_values + 1)
        assert error.code == "invalid_argument"
        assert error.fields == [:custom_filter]

        accepted!(unquote(field), filter: rank_in(@max_values))
      end
    end

    test "it is the cap a customWhere `in` has on every surface" do
      over = [%{"name" => "rank", "int" => %{"in" => Enum.to_list(1..(@max_values + 1))}}]

      assert refused!("pageChanged", where: over).message =~
               "takes at most #{@max_values} values"
    end

    test "groups hide no values" do
      nested = fn count ->
        %{
          "_or" => [
            %{"rank" => %{"gt" => 1}},
            %{"_and" => [%{"_not" => rank_in(count)}]}
          ]
        }
      end

      error = refused!("pageChanged", filter: nested.(@max_values + 1))
      assert error.message == one_operator(@max_values + 1)
      assert error.fields == [:custom_filter]

      accepted!("pageChanged", filter: nested.(@max_values))
    end

    test "a customFilter encoded twice is read as the read decodes it" do
      twice = fn filter -> filter |> Jason.encode!() |> Jason.encode!() end

      error =
        refused_document!(document("pageChanged"), %{"f" => twice.(rank_in(@max_values + 1))})

      assert error.message == one_operator(@max_values + 1)
      assert error.fields == [:custom_filter]

      three_times = rank_in(@max_values + 1) |> twice.() |> Jason.encode!()
      error = refused_document!(document("pageChanged"), %{"f" => three_times})
      assert error.message == one_operator(@max_values + 1)

      accepted_document!(document("pageChanged"), %{"f" => twice.(rank_in(@max_values))})
    end

    test "an inline literal is held to the cap as a variable is" do
      inline = fn count ->
        "subscription { pageChanged(customFilter: #{literal(Jason.encode!(rank_in(count)))}) " <>
          "{ destroyed } }"
      end

      assert refused_document!(inline.(@max_values + 1), %{}).message ==
               one_operator(@max_values + 1)

      accepted_document!(inline.(@max_values), %{})
    end

    # The read takes 100 ids under these, on every surface, so a subscription
    # does too.
    test "the list of a relationship operator is held to the read's cap for ids" do
      tagged = fn op, count ->
        %{"tags" => %{op => for(_ <- 1..count, do: Ash.UUID.generate())}}
      end

      for op <- ~w(has has_all has_none) do
        error = refused!("pageChanged", filter: tagged.(op, @max_ids + 1))
        assert error.message == one_id_list(op, @max_ids + 1)
        assert error.code == "invalid_argument"
        assert error.fields == [:custom_filter]

        accepted!("pageChanged", filter: tagged.(op, @max_ids))
      end
    end

    test "a link filter's target is held to the cap for ids, and is not called an operator" do
      linked = fn count ->
        %{"credits.link.role" => %{"eq" => "photo", "target" => values(count)}}
      end

      error = refused!("pageChanged", filter: linked.(@max_ids + 1))

      assert error.message ==
               "a link filter's target in a subscription's customFilter takes at most " <>
                 "#{@max_ids} ids (got #{@max_ids + 1})"

      # Within the cap the read answers, as it does a list query.
      refute refused!("pageChanged", filter: linked.(@max_ids)).message =~ "at most"
    end

    test "a list where one value belongs is held to the stricter cap" do
      wrong = "a list in a subscription's customFilter takes at most #{@max_values} values "

      under_eq = %{"rank" => %{"eq" => Enum.to_list(1..(@max_values + 1))}}

      assert refused!("pageChanged", filter: under_eq).message ==
               wrong <> "(got #{@max_values + 1})"

      bare = %{"rank" => Enum.to_list(1..(@max_values + 1))}
      assert refused!("pageChanged", filter: bare).message == wrong <> "(got #{@max_values + 1})"

      unknown = %{"rank" => %{"any_of" => Enum.to_list(1..(@max_values + 1))}}

      assert refused!("pageChanged", filter: unknown).message ==
               wrong <> "(got #{@max_values + 1})"

      nested = %{"tags" => %{"count" => %{"gt" => Enum.to_list(1..(@max_values + 1))}}}

      assert refused!("pageChanged", filter: nested).message ==
               wrong <> "(got #{@max_values + 1})"
    end

    test "each operator is held to the cap on its own, not the conditions together" do
      accepted!("pageChanged",
        filter: %{"_and" => [rank_in(@max_values), %{"_not" => rank_in(@max_values)}]}
      )
    end

    test "a signed-in editor and an admin are held to the same cap", %{admin: admin} do
      for actor <- [user(:editor), admin] do
        params = %{"token" => bearer_token(actor)}

        error = refused!("pageChanged", [filter: rank_in(@max_values + 1)], params)
        assert error.message == one_operator(@max_values + 1)

        accepted!("pageChanged", [filter: rank_in(@max_values)], params)
      end
    end

    test "a subscription at the cap still gets its pushes", %{admin: admin} do
      accepted!("pageChanged", filter: %{"rank" => %{"in" => [500 | Enum.to_list(1..49)]}})

      for {title, rank} <- [{"Ranked", 500}, {"Unranked", 900}] do
        %{title: title, slug: slug(), custom_fields: %{"rank" => rank}}
        |> CMS.create_page!(actor: admin, tenant: @org)
        |> CMS.publish_page!(%{}, actor: admin, tenant: @org)
      end

      assert_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Ranked"}}}}},
        2_000
      )

      refute_push(
        "subscription:data",
        %{result: %{data: %{"pageChanged" => %{"updated" => %{"title" => "Unranked"}}}}},
        300
      )
    end

    test "a list query takes the same filter unchanged" do
      assert {:ok, %{data: %{"publishedPages" => %{"results" => []}}} = result} =
               Absinthe.run(
                 "query ($f: JsonString) { publishedPages(customFilter: $f) { results { id } } }",
                 KilnCMSWeb.GraphqlSchema,
                 variables: %{"f" => Jason.encode!(rank_in(@max_values + 1))},
                 context: %{actor: nil, tenant: @org}
               )

      refute Map.has_key?(result, :errors)
    end
  end

  describe "a filter inside the selection" do
    # A relationship list under the payload takes its destination read's
    # arguments, and is resolved again on every push.
    defp nested(arguments, more \\ ""),
      do: "subscription { pageChanged { updated { #{more} relatedPages(#{arguments}) { id } } } }"

    defp json(filter), do: literal(Jason.encode!(filter))

    test "a nested customFilter `in` over the cap is refused, and one at it accepted" do
      error = refused_document!(nested("customFilter: #{json(rank_in(@max_values + 1))}"), %{})

      assert error.message == one_operator(@max_values + 1)
      assert error.code == "invalid_argument"
      assert error.fields == [:custom_filter]

      accepted_document!(nested("customFilter: #{json(rank_in(@max_values))}"), %{})
    end

    test "nested conditions are held to the condition cap" do
      error = refused_document!(nested("customFilter: #{json(filter(@max + 1))}"), %{})
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got #{@max + 1})"

      error = refused_document!(nested("customWhere: #{literal(where(@max + 1))}"), %{})
      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(nested("customFilter: #{json(filter(@max))}"), %{})
    end

    test "aliased fields share one allowance" do
      aliased = fn count ->
        "subscription { pageChanged { updated { " <>
          "a: relatedPages(customFilter: #{json(filter(count))}) { id } " <>
          "b: relatedPages(customFilter: #{json(filter(count))}) { id } } } }"
      end

      error = refused_document!(aliased.(div(@max, 2) + 1), %{})
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got #{@max + 2})"

      accepted_document!(aliased.(div(@max, 2)), %{})
    end

    test "the root field and the selection share one allowance" do
      both = fn nested_count ->
        "subscription ($w: [CustomFieldCondition!]) { pageChanged(customWhere: $w) { updated { " <>
          "relatedPages(customFilter: #{json(filter(nested_count))}) { id } } } }"
      end

      error = refused_document!(both.(@max - 4), %{"w" => where(5)})
      assert error.message =~ "(got #{@max + 1})"

      accepted_document!(both.(@max - 5), %{"w" => where(5)})
    end

    test "a field inside a fragment, and one further down, is held to the caps" do
      spread =
        "subscription { pageChanged { updated { ...Related } } } " <>
          "fragment Related on Page { " <>
          "relatedPages(customFilter: #{json(rank_in(@max_values + 1))}) { id } }"

      assert refused_document!(spread, %{}).message == one_operator(@max_values + 1)

      inline =
        "subscription { pageChanged { ... on page_changed_result { updated { ... on Page { " <>
          "relatedPages(customFilter: #{json(rank_in(@max_values + 1))}) { id } } } } } }"

      assert refused_document!(inline, %{}).message == one_operator(@max_values + 1)

      deeper =
        "subscription { pageChanged { updated { relatedPages { " <>
          "relatedPages(customFilter: #{json(rank_in(@max_values + 1))}) { id } } } } }"

      assert refused_document!(deeper, %{}).message == one_operator(@max_values + 1)
    end

    test "a nested _native and a nested filter argument are held to the built-in caps" do
      native = %{"_native" => title_in(@max_values + 1)}
      error = refused_document!(nested("customFilter: #{json(native)}"), %{})
      assert error.message == one_condition(@max_values + 1)

      error = refused_document!(nested("filter: #{literal(title_in(@max_values + 1))}"), %{})
      assert error.message == one_condition(@max_values + 1)
      assert error.fields == [:filter]

      error =
        refused_document!(nested("filter: #{literal(%{"or" => titles(@max + 1)})}"), %{})

      assert error.message =~ "at most #{@max} conditions"

      accepted_document!(nested("filter: #{literal(title_in(@max_values))}"), %{})
    end

    test "a relationship that takes only filter is held to them as well" do
      tags = fn count ->
        "subscription { pageChanged { updated { tags(filter: " <>
          "#{literal(%{"name" => %{"in" => values(count)}})}) { id } } } }"
      end

      assert refused_document!(tags.(@max_values + 1), %{}).message ==
               one_condition(@max_values + 1)

      accepted_document!(tags.(@max_values), %{})
    end

    # Refused on the filter Ash parses for the destination, so the read
    # behind each relationship was found.
    for {field, related} <- [postChanged: "relatedPosts", entryChanged: "relatedEntrys"] do
      test "#{field} holds its #{related} to the caps" do
        document = fn count ->
          "subscription { #{unquote(field)} { updated { #{unquote(related)}(" <>
            "customFilter: #{json(%{"_native" => title_in(count)})}) { id } } } }"
        end

        assert refused_document!(document.(@max_values + 1), %{}).message ==
                 one_condition(@max_values + 1)

        accepted_document!(document.(@max_values), %{})
      end
    end

    test "the text of every field's filters is one total" do
      half = div(max_bytes(), 2)

      both = fn nested_bytes ->
        nested(
          "filter: #{literal(%{"title" => %{"eq" => text(nested_bytes)}})}",
          "a: relatedPages(filter: #{literal(%{"title" => %{"eq" => text(half)}})}) { id }"
        )
      end

      assert too_long?(refused_document!(both.(half + 1), %{}))
    end

    test "nested customSort keys are held to the sort cap, with the root's" do
      keys = fn count -> Enum.map_join(1..count, ",", fn _ -> "rank" end) end
      max = GraphqlLimits.max_custom_sort_keys()

      error = refused_document!(nested("customSort: #{literal(keys.(max + 1))}"), %{})
      assert error.message =~ "at most #{max} keys"

      accepted_document!(nested("customSort: #{literal(keys.(max))}"), %{})
    end

    test "the values of every field's conditions are one total" do
      document = fn custom_count ->
        ("subscription ($f: JsonString) { pageChanged(filter: #{literal(title_in(@max_values))}) " <>
           "{ updated { relatedPages(customFilter: $f) { id } } } }")
        |> then(&{&1, %{"f" => Jason.encode!(rank_in(custom_count))}})
      end

      total = @max_values + 20

      {subscription, variables} = document.(21)
      assert [error] = errors_with_total(subscription, variables, total)
      assert error.message =~ "at most #{total} values in all"
      assert error.message =~ "(got #{total + 1})"

      {subscription, variables} = document.(20)
      assert errors_with_total(subscription, variables, total) == []
    end

    test "a nested filter the read refuses is refused when subscribing" do
      error = refused_document!(nested("customFilter: #{json(%{"nope" => %{"eq" => 1}})}"), %{})
      assert error.message =~ "nope"
    end

    test "a selection with no filter is untouched" do
      accepted_document!(nested("limit: 3"), %{})
    end
  end

  describe "the socket's frame limit" do
    defp socket_options(path) do
      {^path, _handler, opts} =
        Enum.find(@endpoint.__sockets__(), &match?({^path, _, _}, &1))

      opts
    end

    # A frame is read whole and decoded before any phase sees its document, so
    # the transport bounds it. Nothing else fails if the declaration is dropped.
    test "/ws/gql takes a frame no larger than a /gql request body" do
      limit = socket_options("/ws/gql")[:websocket][:max_frame_size]

      assert limit == 8_000_000
      # Room for the text a subscription's filters may hold, JSON-escaped twice.
      assert limit > 8 * GraphqlLimits.max_subscription_filter_bytes()
    end

    test "the limit is declared on /ws/gql alone" do
      for path <- ~w(/live /ws/collab /ws/bridge) do
        refute Keyword.has_key?(socket_options(path)[:websocket], :max_frame_size)
      end
    end
  end

  describe "a condition on a related record" do
    # `related_pages`, `count` deep, around one condition on a title.
    defp related(count, key),
      do:
        Enum.reduce(1..count, %{"title" => %{"eq" => "x"}}, fn _hop, inner -> %{key => inner} end)

    test "each relationship a _native condition crosses counts against the budget" do
      # Two hops and the condition itself.
      accepted!("pageChanged", filter: %{"_native" => related(2, "related_pages")})
      accepted!("pageChanged", filter: %{"_native" => related(@max - 1, "related_pages")})

      error = refused!("pageChanged", filter: %{"_native" => related(@max, "related_pages")})
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got #{@max + 1})"
      assert error.fields == [:custom_filter]

      error = refused!("pageChanged", filter: %{"_native" => related(40, "related_pages")})
      assert error.message =~ "(got 41)"
    end

    test "each relationship a filter argument's condition crosses counts too" do
      accepted_document!(filtered("pageChanged", related(2, "relatedPages")), %{})

      error = refused_document!(filtered("pageChanged", related(@max, "relatedPages")), %{})
      assert error.message =~ "(got #{@max + 1})"
      assert error.fields == [:filter]

      error = refused_document!(filtered("pageChanged", related(40, "relatedPages")), %{})
      assert error.message =~ "(got 41)"
    end

    test "the hops share the budget with the other conditions" do
      # Three for the related condition, seven more.
      native = fn count ->
        %{"_native" => %{"and" => [related(2, "related_pages") | titles(count)]}}
      end

      accepted!("pageChanged", filter: native.(@max - 3))
      assert refused!("pageChanged", filter: native.(@max - 2)).message =~ "(got #{@max + 1})"
    end
  end

  describe "a filter far over a cap" do
    defp too_large(count),
      do:
        "a subscription's conditions on built-in columns hold at most " <>
          "#{@max + KilnCMS.CMS.Preparations.CustomFieldQuery.max_in_values()} conditions and " <>
          "values between them (got #{count})"

    # Ash takes seconds to parse an `or` this wide, so the reply inside
    # `refused!`'s second shows it was not parsed.
    test "a very wide _native is refused on a count of what the document holds" do
      error = refused!("pageChanged", filter: %{"_native" => %{"or" => titles(40_000)}})

      assert error.message == too_large(40_000)
      assert error.code == "invalid_argument"
      assert error.fields == [:custom_filter]
    end

    test "so is a _native inside a group, encoded twice" do
      wide = %{"_or" => [%{"_not" => %{"_native" => %{"or" => titles(40_000)}}}]}
      twice = wide |> Jason.encode!() |> Jason.encode!()

      error = refused_document!(document("pageChanged"), %{"f" => twice})
      assert error.message == too_large(40_000)
    end

    test "so is a filter argument" do
      count = @max + KilnCMS.CMS.Preparations.CustomFieldQuery.max_in_values() + 1

      error = refused_document!(filtered("postChanged", title_in(count)), %{})
      assert error.message == too_large(count)
      assert error.fields == [:filter]
    end

    test "_native and filter are counted together" do
      half = div(@max + KilnCMS.CMS.Preparations.CustomFieldQuery.max_in_values(), 2) + 1

      error =
        refused_document!(
          filtered("pageChanged", title_in(half)),
          variables(filter: %{"_native" => title_in(half)})
        )

      assert error.message == too_large(2 * half)
      assert error.fields == [:custom_filter, :filter]
    end
  end

  describe "a list inside a list, and a null" do
    @far 40_000

    # Ash reads a list statement as an `and` of its members, whatever holds it.
    defp wrapped(filter), do: %{"and" => [[filter]]}

    defp twice(filter), do: filter |> Jason.encode!() |> Jason.encode!()

    # Predicates with nothing to compare: no value a count of values would find.
    defp nulls(count, key \\ & &1),
      do: for(_ <- 1..count, do: %{key.("id") => %{key.("eq") => nil}})

    test "a wide _native inside a nested list is refused on a count of the document" do
      wide = %{"_native" => wrapped(%{"or" => titles(@far)})}

      error = refused!("pageChanged", filter: wide)
      assert error.message == too_large(@far)
      assert error.fields == [:custom_filter]

      error = refused_document!(document("pageChanged"), %{"f" => twice(wide)})
      assert error.message == too_large(@far)

      error = refused_document!(document("pageChanged"), %{"f" => Jason.encode!(twice(wide))})
      assert error.message == too_large(@far)

      in_a_group = %{"_or" => [%{"_not" => wide}]}
      assert refused!("pageChanged", filter: in_a_group).message == too_large(@far)
    end

    test "so is one inside the selection" do
      wide = %{"_native" => wrapped(%{"or" => titles(@far)})}

      document =
        "subscription ($f: JsonString) { pageChanged { updated { " <>
          "relatedPages(customFilter: $f) { id } } } }"

      refused_on_price!(document, %{"f" => Jason.encode!(wide)})
      refused_on_price!(document, %{"f" => twice(wide)})
    end

    test "a _native that is itself a list of lists is counted too" do
      error = refused!("pageChanged", filter: %{"_native" => [[%{"or" => titles(@far)}]]})
      assert error.message == too_large(@far)
    end

    test "conditions inside a nested list count against the budget" do
      nested = fn count -> %{"_native" => wrapped(%{"or" => titles(count)})} end

      error = refused!("pageChanged", filter: nested.(@max + 1))
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got #{@max + 1})"

      assert refused_document!(document("pageChanged"), %{"f" => twice(nested.(@max + 1))}).message =~
               "(got #{@max + 1})"

      accepted!("pageChanged", filter: nested.(@max))
    end

    test "values inside a nested list are held to the value caps" do
      nested = fn count -> %{"_native" => wrapped(title_in(count))} end

      error = refused!("pageChanged", filter: nested.(@max_values + 1))
      assert error.message == one_condition(@max_values + 1)

      accepted!("pageChanged", filter: nested.(@max_values))
    end

    test "a relationship inside a nested list is charged its hops" do
      related = &%{"related_pages" => %{"related_pages" => &1}}

      nested = fn count ->
        %{"_native" => wrapped(%{"or" => Enum.map(titles(count), related)})}
      end

      # Three conditions each: the predicate and the two relationships it crosses.
      error = refused!("pageChanged", filter: nested.(4))
      assert error.message =~ "at most #{@max} conditions"
      assert error.message =~ "(got 12)"

      accepted!("pageChanged", filter: nested.(3))
    end

    # A group's members are conditions, so the read refuses a list among them
    # before it parses anything under it.
    test "a list among a custom group's members is refused by the read" do
      wide = %{"_native" => %{"or" => titles(2_000)}}

      for group <- [%{"_or" => [[wide]]}, %{"_and" => %{"0" => [wide]}}] do
        error = refused!("pageChanged", filter: group)
        assert error.message =~ "must be a non-empty list of conditions"
      end
    end

    test "the filter argument takes no list inside a list" do
      document =
        "subscription { pageChanged(filter: {and: [[{title: {eq: \"a\"}}]]}) { destroyed } }"

      refused_document!(document, %{})
    end

    test "a wide filter argument of null operands is refused on a count of the document" do
      document = "subscription ($n: PageFilterInput) { pageChanged(filter: $n) { destroyed } }"

      error = refused_document!(document, %{"n" => %{"or" => nulls(@far)}})
      assert error.message == too_large(@far)
      assert error.fields == [:filter]
    end

    test "so is a _native of null operands, encoded once or twice, at the root or below" do
      count = 2_000
      wide = %{"_native" => %{"or" => nulls(count)}}

      assert refused!("pageChanged", filter: wide).message == too_large(count)

      assert refused_document!(document("pageChanged"), %{"f" => twice(wide)}).message ==
               too_large(count)

      nested =
        "subscription ($f: JsonString) { pageChanged { updated { " <>
          "relatedPages(customFilter: $f) { id } } } }"

      refused_on_price!(nested, %{"f" => Jason.encode!(wide)})
    end

    test "a null is one leaf, with an atom key or a string one, and no argument is none" do
      assert GraphqlLimits.raw_size(%{"or" => nulls(7)}).leaves == 7
      assert GraphqlLimits.raw_size(%{or: nulls(7, &String.to_existing_atom/1)}).leaves == 7
      assert GraphqlLimits.raw_size([[nil, [nil]]]).leaves == 2
      assert GraphqlLimits.raw_size(nil) == %{leaves: 0, bytes: 0}
    end

    test "a few null operands are still a filter" do
      accepted!("pageChanged", filter: %{"_native" => %{"or" => nulls(3)}})
    end
  end

  describe "the text a filter holds" do
    defp text(bytes), do: String.duplicate("a", bytes)
    defp max_bytes, do: GraphqlLimits.max_subscription_filter_bytes()

    defp too_long?(error) do
      assert error.message =~
               "a subscription's customWhere, customFilter and filter hold at most " <>
                 "#{max_bytes()} bytes of text in all (got "

      assert error.code == "invalid_argument"
    end

    test "the cap is 64,000 bytes" do
      assert max_bytes() == 64_000
    end

    test "a long operand on a built-in column is refused in _native" do
      long = fn bytes -> %{"_native" => %{"title" => %{"contains" => text(bytes)}}} end

      error = refused!("pageChanged", filter: long.(max_bytes() + 1))
      too_long?(error)
      assert error.fields == [:custom_filter]

      assert refused!("pageChanged", filter: long.(4_000_000)).message =~ "bytes of text"

      accepted!("pageChanged", filter: long.(max_bytes() - 100))
    end

    for field <- ~w(pageChanged postChanged entryChanged) do
      test "#{field} refuses a long operand in the filter argument" do
        long = fn bytes -> %{"title" => %{"contains" => text(bytes)}} end

        error = refused_document!(filtered(unquote(field), long.(max_bytes() + 1)), %{})
        too_long?(error)
        assert error.fields == [:filter]

        accepted_document!(filtered(unquote(field), long.(max_bytes() - 100)), %{})
      end
    end

    test "a long operand on a custom field is refused as well", %{admin: admin} do
      CMS.create_field_definition!(
        %{content_type: :page, label: "Note", name: "note", field_type: :string},
        actor: admin,
        tenant: @org
      )

      where = fn bytes -> [%{"name" => "note", "string" => %{"contains" => text(bytes)}}] end
      filter = fn bytes -> %{"note" => %{"contains" => text(bytes)}} end

      error = refused!("pageChanged", where: where.(max_bytes() + 1))
      too_long?(error)
      assert error.fields == [:custom_where]

      error = refused!("pageChanged", filter: filter.(max_bytes() + 1))
      too_long?(error)
      assert error.fields == [:custom_filter]

      accepted!("pageChanged", where: where.(1_000), filter: filter.(1_000))
    end

    test "the strings of a list and of every argument are one total" do
      third = div(max_bytes(), 3)
      strings = fn bytes -> for(i <- 1..3, do: "#{i}" <> text(bytes)) end

      error =
        refused!("pageChanged", filter: %{"_native" => %{"title" => %{"in" => strings.(third)}}})

      too_long?(error)

      error =
        refused_document!(
          filtered("pageChanged", %{"title" => %{"eq" => text(third + 100)}}),
          variables(
            where: [%{"name" => "rank", "string" => %{"eq" => text(third)}}],
            filter: %{"_native" => %{"slug" => %{"eq" => text(third)}}}
          )
        )

      too_long?(error)
      assert error.fields == [:custom_where, :custom_filter, :filter]
    end

    test "a long key is text too, and a filter encoded twice hides none" do
      error = refused!("pageChanged", filter: %{"_native" => %{text(max_bytes() + 1) => 1}})
      too_long?(error)

      twice =
        %{"_native" => %{"title" => %{"contains" => text(max_bytes() + 1)}}}
        |> Jason.encode!()
        |> Jason.encode!()

      too_long?(refused_document!(document("pageChanged"), %{"f" => twice}))
    end
  end

  describe "what the budget is charged for" do
    test "an empty _native costs nothing" do
      accepted!("pageChanged", where: where(@max), filter: %{"_native" => %{}})
      accepted!("pageChanged", filter: Map.put(filter(@max), "_native", %{}))
    end

    test "the refusal names the arguments that made the count up" do
      error =
        refused_document!(
          filtered("pageChanged", %{"or" => titles(@max)}),
          variables(where: where(1))
        )

      assert error.message =~ "(got #{@max + 1})"
      assert error.fields == [:custom_where, :filter]

      # An empty customWhere is given, and counts nothing.
      error =
        refused_document!(
          filtered("pageChanged", %{"or" => titles(@max + 1)}),
          variables(where: [])
        )

      assert error.fields == [:filter]

      error =
        refused_document!(
          filtered("pageChanged", %{"or" => titles(5)}),
          variables(filter: %{"rank" => %{"gt" => 1}, "_native" => %{"or" => titles(5)}})
        )

      assert error.message =~ "(got 11)"
      assert error.fields == [:custom_filter, :filter]
    end

    test "_native under a position-keyed group is counted" do
      keyed = fn count ->
        %{
          "_or" => %{
            "0" => %{"_native" => %{"or" => titles(count)}},
            "1" => %{"_native" => %{"and" => titles(5)}}
          }
        }
      end

      assert refused!("pageChanged", filter: keyed.(6)).message =~ "(got 11)"
      accepted!("pageChanged", filter: keyed.(5))
    end
  end

  describe "a _native Ash cannot parse" do
    # It counts nothing, and the read refuses it.
    test "an unknown column is refused" do
      error = refused!("pageChanged", filter: %{"_native" => %{"nope" => %{"eq" => 1}}})
      assert error.message =~ "invalid _native filter"
      assert error.code == "invalid_argument"
    end

    test "a string is refused" do
      error = refused!("pageChanged", filter: %{"_native" => "title"})
      assert error.message =~ "_native must be a map"
    end

    test "a list is refused" do
      error = refused!("postChanged", filter: %{"_native" => titles(2)})
      assert error.message =~ "_native must be a map"
    end

    test "one inside a group is refused" do
      nested = %{"_or" => [%{"rank" => %{"gt" => 1}}, %{"_not" => %{"_native" => ["title"]}}]}
      assert refused!("pageChanged", filter: nested).message =~ "_native must be a map"
    end
  end

  describe "the sort cap" do
    @max_sort GraphqlLimits.max_custom_sort_keys()

    defp sorted(count) do
      keys = ["rank", "-_native:title"] |> Stream.cycle() |> Enum.take(count) |> Enum.join(",")
      "subscription { pageChanged(customSort: #{literal(keys)}) { destroyed } }"
    end

    test "customSort over the cap is refused" do
      error = refused_document!(sorted(@max_sort + 1), %{})

      assert error.message ==
               "a subscription's customSort takes at most #{@max_sort} keys (got #{@max_sort + 1})"

      assert error.code == "invalid_argument"
      assert error.fields == [:custom_sort]
    end

    test "customSort at the cap is accepted" do
      accepted_document!(sorted(@max_sort), %{})
    end
  end

  describe "an invalid filter" do
    # The same answer the list query gives for the same arguments.
    defp query_error(args) do
      query = """
      query ($w: [CustomFieldCondition!], $f: JsonString) {
        publishedPages(customWhere: $w, customFilter: $f) { results { id } }
      }
      """

      assert {:ok, %{errors: [error]}} =
               Absinthe.run(query, KilnCMSWeb.GraphqlSchema,
                 variables: variables(args),
                 context: %{actor: nil, tenant: @org}
               )

      error
    end

    test "a customWhere on an unknown field is refused as the query refuses it" do
      args = [where: [%{"name" => "nope", "int" => %{"gt" => 1}}]]

      error = refused!("pageChanged", args)
      expected = query_error(args)

      assert error.message =~ "nope"
      assert error.message == expected.message
      assert error.code == expected.code
      assert error.fields == expected.fields
    end

    test "a customFilter on an unknown field is refused as the query refuses it" do
      args = [filter: %{"nope" => %{"gt" => 1}}]

      error = refused!("pageChanged", args)
      expected = query_error(args)

      assert error.message =~ "nope"
      assert error.message == expected.message
      assert error.code == expected.code
      assert error.fields == expected.fields
    end

    test "a customWhere of the wrong kind is refused" do
      error = refused!("postChanged", where: [%{"name" => "rank", "string" => %{"eq" => "x"}}])
      assert error.message =~ ~s("rank")
      assert error.code == "invalid_argument"
    end

    test "a customFilter of the wrong shape is refused" do
      error = refused!("postChanged", filter: %{"_or" => "rank"})
      assert error.message =~ "non-empty list"
      assert error.code == "invalid_argument"
    end

    test "an unknown field is refused on the entry tier too" do
      error = refused!("entryChanged", filter: %{"nope" => %{"gt" => 1}})
      assert error.message =~ "nope"
    end
  end

  describe "a check that raises" do
    import ExUnit.CaptureLog
    import KilnCMS.Test.FailingReads

    # The phase, run in the test's own process: the reads fail only there.
    defp checked(document, variables, actor) do
      pipeline =
        KilnCMSWeb.GraphqlSchema
        |> Absinthe.Pipeline.for_document(
          variables: variables,
          context: %{actor: actor, tenant: @org}
        )
        |> Absinthe.Pipeline.before(Absinthe.Phase.Subscription.SubscribeSelf)
        |> Kernel.++([
          {GraphqlLimits.SubscriptionFilter,
           max_conditions: @max,
           max_sort_keys: GraphqlLimits.max_custom_sort_keys(),
           max_values: GraphqlLimits.max_custom_in_values(),
           max_values_in_all: 1_000,
           max_bytes: GraphqlLimits.max_subscription_filter_bytes()},
          {Absinthe.Phase.Document.Result, []}
        ])

      {:ok, blueprint, _phases} = Absinthe.Pipeline.run(document, pipeline)
      blueprint.execution.validation_errors
    end

    test "because the membership can't be read is temporarily_unavailable" do
      viewer = user(:viewer)

      log =
        capture_log(fn ->
          errors =
            error_reads(:org_membership, fn ->
              checked(document("postChanged"), variables(filter: %{"rank" => 1}), viewer)
            end)

          assert [%{message: message, extra: %{code: "temporarily_unavailable"}}] = errors
          refute message =~ viewer.id
          refute message =~ "arguments"
        end)

      refute log =~ "checking its arguments raised"
    end
  end
end
