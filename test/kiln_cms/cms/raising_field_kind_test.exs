defmodule KilnCMS.CMS.RaisingFieldKindTest do
  @moduledoc """
  A plugin field type whose `graphql_kind/1` raises or throws (#3884): filters
  on it over JSON:API and GraphQL are refused, never a 500, and typed reads and
  schema exports serve the field as JSON.

  The fixture plugin's `:exploding` raises for a field named `kaboom…` and
  throws for one named `kathrow…`; `:shapeshifter`, which takes lists, raises
  for `kaboom…`. `KilnCMS.CMS.FieldKindTest` covers the warning.
  """
  # async: false: the documents go through the shared endpoint, and the first
  # read here logs `FieldKind`'s one warning, which `ListFieldQueryTest` counts.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.SchemaExport

  @accept "application/vnd.api+json"
  @schema KilnCMSWeb.GraphqlSchema
  @refused "can't be compared by value: its field type failed to say what kind of value it holds"

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rfk-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    uniq = System.unique_integer([:positive])

    [kaboom, kathrow, list] =
      for {base, type, extra} <- [
            {"kaboom", :exploding, %{}},
            {"kathrow", :exploding, %{}},
            {"kaboomlist", :shapeshifter, %{multiple: true}}
          ] do
        name = "#{base}#{uniq}"

        CMS.create_field_definition!(
          Map.merge(%{content_type: :post, name: name, label: "F", field_type: type}, extra),
          actor: admin
        )

        name
      end

    [first, second] =
      for value <- ["a", "b"] do
        %{
          title: "Post #{value}",
          slug: "rfk-#{value}-#{uniq}",
          custom_fields: %{kaboom => value, kathrow => value, list => [value, "z"]}
        }
        |> CMS.create_post!(actor: admin)
        |> then(&CMS.publish_post!(&1, %{}, actor: admin))
      end

    %{kaboom: kaboom, kathrow: kathrow, list: list, first: first, second: second}
  end

  defp json_api(query) do
    conn =
      build_conn()
      |> put_req_header("accept", @accept)
      |> get("/api/json/posts?" <> query)

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp json_api_ids!(query) do
    assert {200, %{"data" => data}} = json_api(query)
    Enum.map(data, & &1["id"])
  end

  defp gql(vars) do
    query = """
    query ($w: [CustomFieldCondition!], $f: JsonString) {
      publishedPosts(limit: 100, customWhere: $w, customFilter: $f) { results { id } }
    }
    """

    {:ok, result} = Absinthe.run(query, @schema, variables: vars, context: %{actor: nil})
    result
  end

  defp gql_error!(vars) do
    assert %{errors: [_ | _] = errors} = gql(vars)
    Enum.map_join(errors, "; ", & &1.message)
  end

  defp gql_ids!(filter) do
    result = gql(%{"f" => Jason.encode!(filter)})
    refute Map.has_key?(result, :errors), inspect(result[:errors])
    Enum.map(result.data["publishedPosts"]["results"], & &1["id"])
  end

  test "a value comparison is refused over JSON:API, never a 500", ctx do
    for name <- [ctx.kaboom, ctx.kathrow],
        query <- ["=a", "[eq]=a", "[not_eq]=a", "[in][]=a", "[gt]=a", "[lte]=a"] do
      assert {400, %{"errors" => [error]}} = json_api("custom_filter[#{name}]#{query}")
      assert error["detail"] =~ ~s(custom field "#{name}" #{@refused})
    end
  end

  test "a value comparison is refused over GraphQL", ctx do
    for name <- [ctx.kaboom, ctx.kathrow], operand <- ["a", %{gt: "a"}, %{in: ["a"]}] do
      assert gql_error!(%{"f" => Jason.encode!(%{name => operand})}) =~ @refused
    end
  end

  test "customWhere refuses it, a list included", ctx do
    for name <- [ctx.kaboom, ctx.kathrow] do
      assert gql_error!(%{"w" => [%{"name" => name, "string" => %{"eq" => "a"}}]}) =~
               ~s(custom field "#{name}" has kind json, which customWhere does not support)
    end

    assert gql_error!(%{"w" => [%{"name" => ctx.list, "string" => %{"eq" => "a"}}]}) =~
             "customWhere does not support a list of json values"
  end

  # Nothing here compares an operand as a value of the field's kind.
  test "null, the text operators and the sort keep working", ctx do
    %{kaboom: name, first: first, second: second} = ctx

    assert Enum.sort(json_api_ids!("custom_filter[#{name}][is_nil]=false")) ==
             Enum.sort([first.id, second.id])

    assert json_api_ids!("custom_filter[#{name}][contains]=a") == [first.id]

    assert json_api_ids!("custom_filter[#{name}][null]=false&custom_sort=-#{name}") ==
             [second.id, first.id]
  end

  # A list's operand goes through the type's `cast/2`, so it is compared as
  # stored without the kind; one `cast/2` can't store has only the kind left.
  test "a list still matches by its cast items, and refuses what it cannot cast", ctx do
    %{list: list, first: first} = ctx

    assert json_api_ids!("custom_filter[#{list}][has]=a") == [first.id]
    assert gql_ids!(%{list => %{"eq" => "a"}}) == [first.id]

    assert {400, %{"errors" => [error]}} = json_api("custom_filter[#{list}][has]=%7Bx")
    assert error["detail"] =~ ~s(custom field "#{list}" #{@refused})
    assert gql_error!(%{"f" => Jason.encode!(%{list => %{"eq" => "{x"}})}) =~ @refused
  end

  test "a list operand its type's cast/2 fails on is refused, never a 500", ctx do
    failed = ~s(custom field "#{ctx.list}" can't be compared with this value)

    for value <- ["!raise", "!throw", "!contract"] do
      for op <- ["has", "has_none"] do
        assert {400, %{"errors" => [error]}} =
                 json_api("custom_filter[#{ctx.list}][#{op}]=#{value}")

        assert error["detail"] =~ failed
      end

      assert gql_error!(%{"f" => Jason.encode!(%{ctx.list => %{"eq" => value}})}) =~ failed
    end
  end

  test "typed GraphQL reads serve the value as JSON", ctx do
    query = """
    query ($slug: String!, $name: String!, $names: [String!]!) {
      postBySlug(slug: $slug, locale: "en") {
        customString(name: $name)
        fields(names: $names) {
          __typename
          ... on JsonValue { value }
          ... on ListValue { items { __typename } }
        }
      }
    }
    """

    vars = %{
      "slug" => ctx.first.slug,
      "name" => ctx.kaboom,
      "names" => [ctx.kaboom, ctx.kathrow, ctx.list]
    }

    assert {:ok, result} = Absinthe.run(query, @schema, variables: vars, context: %{actor: nil})
    refute Map.has_key?(result, :errors), inspect(result[:errors])

    assert %{"customString" => nil, "fields" => [kaboom, kathrow, list]} =
             result.data["postBySlug"]

    assert %{"__typename" => "JsonValue", "value" => value} = kaboom
    assert value in ["a", ~s("a")]
    assert kathrow["__typename"] == "JsonValue"

    assert list == %{
             "__typename" => "ListValue",
             "items" => [%{"__typename" => "JsonValue"}, %{"__typename" => "JsonValue"}]
           }
  end

  test "the schema exports type the fields as JSON", ctx do
    document =
      SchemaExport.json_schema(org_id: KilnCMS.Accounts.default_org_id(), graphql: true)

    fields =
      document["$defs"]["content_post"]["properties"]["custom_fields"]["properties"]

    assert fields[ctx.kaboom]["x-kiln-graphql-kind"] == "json"
    assert fields[ctx.kathrow]["x-kiln-graphql-kind"] == "json"
    assert fields[ctx.list]["x-kiln-graphql-kind"] == "list"

    for emitter <- [SchemaExport.TypeScript, SchemaExport.Swift, SchemaExport.Kotlin] do
      assert emitter.emit_graphql(document) =~ ctx.kaboom
    end
  end
end
