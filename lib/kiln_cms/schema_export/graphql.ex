defmodule KilnCMS.SchemaExport.GraphQL do
  @moduledoc """
  What the typed-GraphQL sections of the TypeScript, Swift and Kotlin emitters
  (#2290) share, so they cannot disagree about it.

  The GraphQL schema is the same for every site, so a custom field cannot be a
  GraphQL field of its own. It is read through an **accessor** chosen by the
  field's kind (the `x-kiln-graphql-kind` annotation of
  `KilnCMS.SchemaExport.json_schema(graphql: true)`, i.e. what
  `KilnCMS.CMS.FieldKind` decides):

    * a string, integer, float, boolean, date or datetime field is read as an
      alias of its scalar accessor (`price: customFloat(name: "price")`) and
      typed per language;
    * a field of any other kind is read, alone, as an alias of
      `fields(names: ["…"])`, which returns a list of at most one
      `CustomFieldValue`, narrowed on `__typename`. Its selection names only the
      kinds the field can hold (the `x-kiln-graphql-item-kind`, `-sub-kinds` and
      `-setting-kinds` annotations).

  One call per field, not one for all of them, because `fields(names:)` prices
  every name at the dearest kind its selection covers
  (`KilnCMSWeb.GraphqlLimits.custom_fields_complexity/3`): sharing a call, a list
  of strings costs as much as the flexible field beside it, and a list, a group
  and a flexible field together are over the cap (#3346).

  This module owns the part that is the same in every language: which types get
  a section, the alias each field is read under (and the collision rules), and
  the text of the GraphQL fragment. A language spells the result type and embeds
  the fragment.

  ## How deep a selection goes

  One level into a list and into a group. A repeating group's rows and a
  flexible field's items (#2282) are read one level further, scalar kinds only.
  A value below that, or of a kind the field gained after the export, arrives as
  its `__typename` and `name` alone, which the Swift and Kotlin models decode as
  an unknown value.
  """

  alias KilnCMS.SchemaExport.Walk

  # Reserved GraphQL names a custom field's alias must not shadow: the document's
  # own properties (camelized by AshGraphql) and the typed readers themselves.
  @reserved_aliases ~w(id title slug excerpt blocks type locale status audience customFields
                       customFieldsPlain customFieldsPortable fields typeName inheritedFields
                       seoTitle seoDescription seoKeywords pathAlias seoImage canonicalUrl
                       state published publishedAt insertedAt updatedAt references referencedBy
                       customString customInt customFloat customBoolean customDate customDateTime)

  # The rest of a content type's own fields. The alias of a field read through
  # `fields(names:)` avoids these too, and any `related<Type>s`: a custom list
  # named `tags` read beside the record's `tags` would be one response key for
  # two things. A scalar's alias does not avoid them, since those names are in
  # clients already. `GraphQLEmittersTest` holds this list to the schema.
  @record_fields ~w(authorId blockIds category categoryId createdViaKeyId createdViaKeyName dueAt
                    effectiveReviewAfterDays effectiveSeoDescription effectiveSeoTitle expiryAction
                    featuredImage featuredImageId health highlight lastReviewedAt latestEditAt
                    latestEditSeverity lockVersion nofollow noindex onBehalfOf path
                    readingTimeMinutes reviewAfterDays scheduledAt tags typeDefinitionId
                    unpublishAt wordCount)

  @scalar_accessors %{
    "string" => "customString",
    "int" => "customInt",
    "float" => "customFloat",
    "boolean" => "customBoolean",
    "date" => "customDate",
    "datetime" => "customDateTime"
  }

  # What every value is told apart by.
  @common "__typename name"

  # The selection of each kind that holds no further `CustomFieldValue`s. The
  # aliases are per kind because GraphQL forbids one response key with several
  # types.
  @parts %{
    "string" => "... on StringValue { asString: value }",
    "int" => "... on IntValue { asInt: value }",
    "float" => "... on FloatValue { asFloat: value }",
    "boolean" => "... on BooleanValue { asBoolean: value }",
    "date" => "... on DateValue { asDate: value }",
    "datetime" => "... on DateTimeValue { asDateTime: value }",
    "geolocation" => "... on GeolocationValue { lat lng label zoom }",
    "json" => "... on JsonValue { asJson: value }",
    "reference" => "... on ReferenceValue { ids }",
    "media" =>
      "... on MediaValue { id url alt width height mimeType focal { x y } " <>
        "variants { label width height format url bytes cropped } }"
  }

  # The kinds read in a repeating group's row and a flexible item, and the ones
  # read one level up.
  @row_kinds ~w(string int float boolean date datetime geolocation json)
  @leaf_kinds @row_kinds ++ ~w(reference media)

  @typedoc """
  One content type's section. `scalars` and `others` are the custom fields
  (annotated, so readable over GraphQL), split by whether the kind has a scalar
  accessor; each carries its `:alias`.
  """
  @type section :: %{
          decl: map(),
          base: String.t(),
          on: String.t(),
          type_name: String.t() | nil,
          scalars: [map()],
          others: [map()]
        }

  @doc "The accessor for a scalar GraphQL kind: `float` is read by `customFloat`, `int` by `customInt`."
  @spec accessor(String.t()) :: String.t()
  def accessor(kind), do: Map.fetch!(@scalar_accessors, kind)

  @doc """
  The sections for a walked model, one per content type that has a GraphQL type
  and at least one readable custom field (an empty selection set is not valid
  GraphQL). `base_name` turns the `$defs` name (`content_post`) into the base
  the language names its types from.
  """
  @spec types(Walk.model(), (String.t() -> String.t())) :: [section()]
  def types(model, base_name) do
    model.documents
    |> Enum.filter(& &1.graphql)
    |> Enum.map(fn decl -> {decl, custom_fields(decl)} end)
    |> Enum.reject(fn {_decl, custom} -> custom == [] end)
    |> Enum.map(fn {decl, custom} ->
      {scalars, others} =
        custom
        |> Enum.split_with(&scalar?/1)
        |> put_aliases()

      %{
        decl: decl,
        base: base_name.(decl.name),
        on: decl.graphql["type"],
        type_name: decl.graphql["type_name"],
        scalars: scalars,
        others: others
      }
    end)
  end

  @doc """
  The named GraphQL fragment `name` on the section's type, as text (no trailing
  newline).
  """
  @spec fragment(String.t(), section()) :: String.t()
  def fragment(name, %{on: on, scalars: scalars, others: others}) do
    selection =
      Enum.map(scalars, fn field ->
        "  #{field.alias}: #{accessor(field.graphql_kind)}(name: #{inspect(field.key)})"
      end) ++
        Enum.map(others, fn field ->
          "  #{field.alias}: fields(names: [#{inspect(field.key)}]) { #{value_selection(field)} }"
        end)

    "fragment #{name} on #{on} {\n#{Enum.join(selection, "\n")}\n}"
  end

  defp custom_fields(decl) do
    case Enum.find(elem(decl.shape, 1), &(&1.key == "custom_fields")) do
      %{type: {:object, fields, _open?}} -> Enum.filter(fields, & &1.graphql_kind)
      _other -> []
    end
  end

  defp scalar?(field), do: Map.has_key?(@scalar_accessors, field.graphql_kind)

  # Aliases must be unique within one fragment: `Macro.camelize/1` is not
  # injective (`foo_bar` and `foo__bar` both give `fooBar`), so a taken alias
  # gets a numeric suffix. The scalars are named first.
  defp put_aliases({scalars, others}) do
    {scalars, taken} =
      Enum.map_reduce(
        scalars,
        MapSet.new(),
        &put_alias(&1, &2, fn a -> a in @reserved_aliases end)
      )

    taken = MapSet.union(taken, MapSet.new(@reserved_aliases ++ @record_fields))

    {others, _taken} =
      Enum.map_reduce(others, taken, &put_alias(&1, &2, fn a -> record_field?(a) end))

    {scalars, others}
  end

  defp put_alias(field, taken, shadows?) do
    base = field_alias(field.key, shadows?)

    alias_name =
      Enum.find(
        [base | Enum.map(2..1000, &"#{base}#{&1}")],
        &(not MapSet.member?(taken, &1))
      )

    {Map.put(field, :alias, alias_name), MapSet.put(taken, alias_name)}
  end

  # Every field name is `[a-z][a-z0-9_]*` (`FieldDefinition`), a valid GraphQL name.
  defp field_alias(key, shadows?) do
    pascal = <<first::utf8, rest::binary>> = Macro.camelize(key)
    camel = String.downcase(<<first::utf8>>) <> rest

    if shadows?.(camel), do: "custom" <> pascal, else: camel
  end

  # `related…s` is `relatedPosts`, `relatedLinks`, and one per type a project adds.
  defp record_field?(name),
    do: name in @reserved_aliases or name in @record_fields or name =~ ~r/^related[A-Z].*s$/

  # The selection of one field's value under `fields(names:)`.
  defp value_selection(%{graphql_kind: "list"} = field) do
    item =
      case field.graphql_item_kind do
        "group" -> group_part(field.graphql_sub_kinds, @row_kinds)
        "flexible_item" -> flexible_item_part(field)
        kind -> parts(kind && [kind], @leaf_kinds)
      end

    "#{@common} ... on ListValue { items { #{join([@common, item])} } }"
  end

  defp value_selection(%{graphql_kind: "group"} = field),
    do: join([@common, group_part(field.graphql_sub_kinds, @leaf_kinds)])

  defp value_selection(%{graphql_kind: kind}), do: join([@common, parts([kind], @leaf_kinds)])

  defp group_part(kinds, allowed),
    do: "... on GroupValue { #{sub_selection("fields", kinds, allowed)} }"

  # `settings` and `fields` only when some item type has such a sub-field: each
  # is a list the server prices at five rows, inside a list priced at five.
  defp flexible_item_part(field) do
    subs =
      for {name, kinds} <- [
            {"settings", field.graphql_setting_kinds},
            {"fields", field.graphql_sub_kinds}
          ],
          kinds != [],
          do: sub_selection(name, kinds, @row_kinds)

    "... on FlexibleItemValue { #{join(["id type" | subs])} }"
  end

  defp sub_selection(name, kinds, allowed),
    do: "#{name} { #{join([@common, parts(kinds, allowed)])} }"

  # In `allowed`'s order. A kind it does not list (a list or group inside a row)
  # is not selected. `nil`, from a document without the annotation, is every kind.
  defp parts(kinds, allowed) do
    allowed
    |> Enum.filter(&(is_nil(kinds) or &1 in kinds))
    |> Enum.map_join(" ", &Map.fetch!(@parts, &1))
  end

  defp join(parts), do: parts |> Enum.reject(&(&1 == "")) |> Enum.join(" ")
end
