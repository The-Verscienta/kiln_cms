defmodule KilnCMS.SchemaExport.GraphQLEmittersTest do
  @moduledoc """
  The GraphQL custom-field sections of the TypeScript, Swift and Kotlin emitters
  (#2290), over the same hand-written documents: the selection (aliases, the
  collision rules, the `fields(names:)` kinds) must be identical in all three,
  because `KilnCMS.SchemaExport.GraphQL` owns it. `GoldenTest` covers the full
  export, and the `:swiftc`/`:kotlinc` compile tests run the output.
  """
  use ExUnit.Case, async: true

  import Absinthe.Adapter.LanguageConventions, only: [to_external_name: 2]

  alias KilnCMS.SchemaExport.{Kotlin, Swift, TypeScript}

  defp document(defs), do: %{"x-kiln" => %{"artifact_format_version" => 3}, "$defs" => defs}

  defp content(type, graphql, custom) do
    %{
      "type" => "object",
      "x-kiln-graphql" => graphql,
      "properties" => %{
        "type" => %{"const" => type},
        "custom_fields" => %{
          "type" => "object",
          "properties" => custom,
          "additionalProperties" => true
        }
      }
    }
  end

  defp field(kind, type \\ ["string", "null"]),
    do: %{"type" => type, "x-kiln-graphql-kind" => kind}

  defp annotated(kind, inner) do
    Enum.reduce(inner, field(kind, ["array", "null"]), fn {key, value}, acc ->
      Map.put(acc, "x-kiln-graphql-#{key}", value)
    end)
  end

  defp post(custom),
    do: document(%{"content_post" => content("post", %{"type" => "Post"}, custom)})

  defp emitters do
    [
      swift: &Swift.emit_graphql/1,
      kotlin: &Kotlin.emit_graphql/1,
      typescript: &TypeScript.emit_graphql/1
    ]
  end

  defp for_each(doc, fun) do
    for {name, emit} <- emitters(), do: fun.(name, emit.(doc))
  end

  test "every emitter reads scalar kinds through the same aliased accessors" do
    doc =
      post(%{
        "price" => field("float", ["number", "null"]),
        "seats" => field("int", ["integer", "null"]),
        "title_tag" => field("string"),
        "on_sale" => field("boolean", ["boolean", "null"]),
        "opens" => field("date"),
        "starts_at" => field("datetime")
      })

    for_each(doc, fn name, out ->
      for line <- [
            ~s|price: customFloat(name: "price")|,
            ~s|seats: customInt(name: "seats")|,
            ~s|titleTag: customString(name: "title_tag")|,
            ~s|onSale: customBoolean(name: "on_sale")|,
            ~s|opens: customDate(name: "opens")|,
            ~s|startsAt: customDateTime(name: "starts_at")|,
            "fragment PostCustomFields on Post {"
          ] do
        assert out =~ line, "#{name} lacks #{line}"
      end

      refute out =~ ~r/fields\(names: \["[a-z]/,
             "#{name} selects fields(names:) with no such kind"
    end)

    swift = Swift.emit_graphql(doc)
    assert swift =~ "public let price: Double?"
    assert swift =~ "public let seats: Int?"
    assert swift =~ "public let onSale: Bool?"
    assert swift =~ "public let startsAt: String?"
    assert swift =~ ~s|public static let fragment = """|
    refute swift =~ "public let price: [KilnCustomFieldValue]"

    kotlin = Kotlin.emit_graphql(doc)
    assert kotlin =~ "public val price: Double? = null,"
    assert kotlin =~ "public val seats: Long? = null,"
    assert kotlin =~ "public val onSale: Boolean? = null,"
    assert kotlin =~ "public data class PostCustomFields("
    refute kotlin =~ "List<KilnCustomFieldValue> = emptyList(),\n) {"
  end

  test "each field without a scalar accessor is its own aliased fields(names:) call" do
    doc =
      post(%{
        "photo_list" => annotated("list", "item-kind": "media"),
        "seo" => annotated("group", "sub-kinds": ["boolean", "string"]),
        "venue" => field("geolocation", ["object", "null"]),
        "price" => field("float", ["number", "null"])
      })

    for_each(doc, fn name, out ->
      for line <- [
            ~s|photoList: fields(names: ["photo_list"]) { __typename name ... on ListValue { items { | <>
              "__typename name ... on MediaValue { id url alt",
            ~s|seo: fields(names: ["seo"]) { __typename name ... on GroupValue { fields { __typename | <>
              "name ... on StringValue { asString: value } ... on BooleanValue { asBoolean: value } } } }",
            ~s|venue: fields(names: ["venue"]) { __typename name ... on GeolocationValue { lat lng | <>
              "label zoom } }",
            ~s|price: customFloat(name: "price")|
          ] do
        assert out =~ line, "#{name} lacks #{line}"
      end

      refute out =~ "... on IntValue { asInt: value }", "#{name} selects a kind no field has"
    end)

    swift = Swift.emit_graphql(doc)
    assert swift =~ "public let photoList: [KilnCustomFieldValue]?"
    assert swift =~ "public let venue: [KilnCustomFieldValue]?"
    assert swift =~ "case geolocation(name: String, value: KilnGeolocationValue)"
    assert swift =~ "case unknown(typename: String, name: String)"

    kotlin = Kotlin.emit_graphql(doc)
    assert kotlin =~ "public val photoList: List<KilnCustomFieldValue> = emptyList(),"
    assert kotlin =~ "public data class GeolocationValue("
    assert kotlin =~ "public data class Unknown("
    assert kotlin =~ "import kotlinx.serialization.KSerializer"

    assert TypeScript.emit_graphql(doc) =~ "  photoList: KilnCustomFieldValue[];"
  end

  test "a flexible item selects settings and fields only when an item type has them" do
    flexible = fn settings, subs ->
      post(%{
        "sections" =>
          annotated("list",
            "item-kind": "flexible_item",
            "setting-kinds": settings,
            "sub-kinds": subs
          )
      })
    end

    head = "items { __typename name ... on FlexibleItemValue { id type "

    for {doc, selection} <- [
          {flexible.(["string"], ["int"]),
           "settings { __typename name ... on StringValue { asString: value } } " <>
             "fields { __typename name ... on IntValue { asInt: value } } }"},
          {flexible.([], ["int"]),
           "fields { __typename name ... on IntValue { asInt: value } } }"},
          # Neither is scalar, so a row names them and reads no further.
          {flexible.([], ["list", "media"]), "fields { __typename name } }"}
        ] do
      for_each(doc, fn name, out -> assert out =~ head <> selection, "#{name}" end)
    end

    for_each(flexible.([], []), fn name, out ->
      assert out =~ "... on FlexibleItemValue { id type } }", "#{name}"
    end)
  end

  test "without the inner annotations every kind is selected" do
    for_each(post(%{"things" => field("list"), "box" => field("group")}), fn name, out ->
      assert out =~
               ~s|things: fields(names: ["things"]) { __typename name ... on ListValue { items { | <>
                 "__typename name ... on StringValue { asString: value } ... on IntValue",
             "#{name}"

      assert out =~ "... on ReferenceValue { ids } ... on MediaValue {", "#{name}"
    end)
  end

  # Read beside the record's own `tags { name }`, an alias `tags` would be one
  # response key for two fields.
  test "the alias of a field(names:) read is never a field of a content type" do
    schema = KilnCMSWeb.GraphqlSchema

    names =
      for type <- [:post, :page, :entry, :content_record],
          {_id, field} <- Absinthe.Schema.lookup_type(schema, type).fields,
          not String.starts_with?(field.name, "__"),
          uniq: true,
          do: to_external_name(field.name, :field)

    assert "tags" in names and "relatedPosts" in names

    doc = post(Map.new(names, &{Macro.underscore(&1), annotated("list", "item-kind": "string")}))

    aliases =
      ~r/^  (\w+): fields\(names:/m
      |> Regex.scan(TypeScript.emit_graphql(doc), capture: :all_but_first)
      |> List.flatten()

    assert length(aliases) == length(names)
    assert Enum.uniq(aliases) == aliases
    assert aliases -- names == aliases
    assert "customTags" in aliases
  end

  test "a dynamic type is an Entry fragment that names its typeName" do
    doc =
      document(%{
        "content_recipe" =>
          content("recipe", %{"type" => "Entry", "type_name" => "recipe"}, %{
            "serves" => field("int", ["integer", "null"])
          })
      })

    for_each(doc, fn name, out ->
      assert out =~ "fragment RecipeCustomFields on Entry {", "#{name}"
      assert out =~ ~s(`typeName: "recipe"`), "#{name}"
    end)
  end

  test "an alias that shadows a document field is prefixed, and collisions stay unique" do
    doc =
      post(%{
        "title" => field("string"),
        "state" => field("string"),
        "foo_bar" => field("string"),
        "foo__bar" => field("string")
      })

    for_each(doc, fn name, out ->
      assert out =~ ~s|customTitle: customString(name: "title")|, "#{name}"
      assert out =~ ~s|customState: customString(name: "state")|, "#{name}"
      assert out =~ ~s|fooBar: customString(name: "foo__bar")|, "#{name}"
      assert out =~ ~s|fooBar2: customString(name: "foo_bar")|, "#{name}"
    end)

    assert Swift.emit_graphql(doc) =~ "public let fooBar2: String?"
    assert Kotlin.emit_graphql(doc) =~ "public val fooBar2: String? = null,"
  end

  test "names Swift and Kotlin cannot take as a property are rescued" do
    doc = post(%{"self" => field("string"), "class" => field("string"), "in" => field("string")})

    swift = Swift.emit_graphql(doc)
    assert swift =~ "public let self_: String?"
    assert swift =~ "case self_ = \"self\""
    assert swift =~ "public let `class`: String?"

    kotlin = Kotlin.emit_graphql(doc)
    assert kotlin =~ "public val `class`: String? = null,"
    assert kotlin =~ "public val `in`: String? = null,"
  end

  test "a type with no custom fields gets no section" do
    doc = document(%{"content_post" => content("post", %{"type" => "Post"}, %{})})

    for_each(doc, fn name, out ->
      refute out =~ "fragment PostCustomFields", "#{name}"
      refute out =~ "KilnCustomFieldValue", "#{name}"
    end)
  end

  test "a document without the annotations is the plain emit" do
    doc = document(%{"content_post" => content("post", nil, %{"a" => %{"type" => "string"}})})

    assert Swift.emit_graphql(doc) == Swift.emit(doc)
    assert Kotlin.emit_graphql(doc) == Kotlin.emit(doc)
    assert TypeScript.emit_graphql(doc) == TypeScript.emit(doc)
  end

  test "Kotlin's GraphQL section honours the package option" do
    out = Kotlin.emit_graphql(post(%{"a" => field("string")}), package: "com.example.cms")
    assert out =~ "package com.example.cms"
  end
end
