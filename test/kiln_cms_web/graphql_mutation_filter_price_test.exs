defmodule KilnCMSWeb.GraphqlMutationFilterPriceTest do
  @moduledoc """
  What a mutation pays for the filter arguments it takes. An update or destroy
  finds its record through the type's `:read` action, so ash_graphql gives the
  mutation that read's `customFilter` / `customWhere` / `customSort`, and it
  priced them at nothing: a `JsonString` variable is one token whatever it
  holds, and the read parses it before any policy refuses the write.

  Each such mutation is priced as a list is
  (`KilnCMSWeb.GraphqlLimits.mutation_complexity/3`).
  """
  # async: false — the documents go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  alias Absinthe.Phase.Document.Complexity
  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlLimits

  @schema KilnCMSWeb.GraphqlSchema
  @filter_args [:custom_filter, :custom_where, :custom_sort]

  defp price(query, variables) do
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

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "gmfp-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp titles(count), do: for(n <- 1..count, do: %{"title" => %{"eq" => "t#{n}"}})
  defp native(count), do: Jason.encode!(%{"_native" => %{"or" => titles(count)}})

  defp where(count),
    do: for(n <- 1..count, do: %{"name" => "f#{n}", "string" => %{"eq" => "v"}})

  @update """
  mutation ($id: ID!, $f: JsonString, $w: [CustomFieldCondition!]) {
    updatePost(id: $id, input: {title: "Renamed"}, customFilter: $f, customWhere: $w) {
      result { id title }
      errors { message }
    }
  }
  """

  @delete """
  mutation ($id: ID!, $f: JsonString) {
    deletePage(id: $id, customFilter: $f) { result { id } errors { message } }
  }
  """

  @id "00000000-0000-0000-0000-000000000000"

  describe "every mutation on the schema" do
    # A mutation that gains a filter argument has to be priced before this
    # passes.
    test "that takes a filter argument is priced by GraphqlLimits" do
      mutation = Absinthe.Schema.lookup_type(@schema, :mutation)

      fields =
        for {_name, field} <- mutation.fields,
            Enum.any?(@filter_args, &Map.has_key?(field.args, &1)),
            do: field

      assert length(fields) >= 18

      for field <- fields do
        label = "mutation.#{field.identifier}"
        assert field.complexity == {GraphqlLimits, :mutation_complexity}, label
        complexity = &GraphqlLimits.mutation_complexity/3

        info = %Absinthe.Complexity{
          definition: %{schema_node: field},
          context: %{actor: nil},
          root_value: %{},
          schema: @schema
        }

        bare = complexity.(%{id: @id}, 4, info)
        # What Absinthe charges a field with no price of its own.
        assert bare == 5, label

        wide = %{"_native" => %{"or" => titles(500)}}
        assert complexity.(%{id: @id, custom_filter: wide}, 4, info) - bare >= 500, label

        # 5 per custom field condition, as on a list.
        assert complexity.(%{id: @id, custom_where: where(3)}, 4, info) - bare == 15, label
        assert complexity.(%{id: @id, custom_filter: %{"a" => 1, "b" => 2}}, 4, info) - bare == 10
      end
    end
  end

  describe "an anonymous mutation" do
    test "with 500 built-in predicates in customFilter is refused as too complex" do
      assert_too_complex(capped(@update, %{"id" => @id, "f" => native(500)}))
      assert_too_complex(capped(@delete, %{"id" => @id, "f" => native(500)}))
    end

    test "with 50 customWhere conditions is refused as too complex" do
      assert_too_complex(capped(@update, %{"id" => @id, "w" => where(50)}))
    end

    test "with a 1 MB operand or a 20,000 value in list is refused as too complex" do
      long = %{"_native" => %{"title" => %{"contains" => String.duplicate("a", 1_000_000)}}}
      many = %{"_native" => %{"slug" => %{"in" => Enum.map(1..20_000, &"s#{&1}")}}}

      for filter <- [long, many] do
        assert_too_complex(capped(@update, %{"id" => @id, "f" => Jason.encode!(filter)}))
      end
    end

    test "is refused over POST /gql", %{conn: conn} do
      body =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/gql", Jason.encode!(%{query: @update, variables: %{id: @id, f: native(500)}}))
        |> json_response(200)

      assert Enum.any?(body["errors"], &(&1["message"] =~ "too complex"))
      refute body["data"]
    end

    test "with a 1 MB operand on a custom field is refused as too complex" do
      long = String.duplicate("a", 1_000_000)
      filter = Jason.encode!(%{"a" => %{"contains" => long}})
      where = [%{"name" => "a", "string" => %{"eq" => long}}]

      assert_too_complex(capped(@update, %{"id" => @id, "f" => filter}))
      assert_too_complex(capped(@update, %{"id" => @id, "w" => where}))
    end

    test "pays one per built-in predicate" do
      bare = price(@update, %{"id" => @id})

      assert price(@update, %{"id" => @id, "f" => native(3)}) == bare + 3
      assert price(@update, %{"id" => @id, "w" => where(2)}) == bare + 10
    end
  end

  describe "an ordinary mutation" do
    test "costs what it did and still runs" do
      admin = user(:admin)

      post =
        CMS.create_post!(
          %{title: "Before", slug: "gmfp-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      assert price(@update, %{"id" => post.id}) == 6

      assert {:ok, %{data: %{"updatePost" => %{"result" => %{"title" => "Renamed"}}}} = answer} =
               capped(@update, %{"id" => post.id}, admin)

      refute answer[:errors]
    end

    test "with a small filter still runs, at its price" do
      admin = user(:admin)

      post =
        CMS.create_post!(
          %{title: "Before", slug: "gmfp-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      filter = Jason.encode!(%{"_native" => %{"title" => %{"eq" => "Before"}}})
      assert price(@update, %{"id" => post.id, "f" => filter}) == 7

      assert {:ok, %{data: %{"updatePost" => %{"result" => %{"title" => "Renamed"}}}}} =
               capped(@update, %{"id" => post.id, "f" => filter}, admin)
    end

    test "an editor and an admin are capped as an anonymous caller is" do
      for role <- [:editor, :admin] do
        assert_too_complex(capped(@update, %{"id" => @id, "f" => native(500)}, user(role)))
      end
    end
  end
end
