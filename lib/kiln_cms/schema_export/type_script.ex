defmodule KilnCMS.SchemaExport.TypeScript do
  @moduledoc """
  `.d.ts` emitter over the exported JSON Schema (#430).

  The issue left this optional — "or leave it to json-schema-to-typescript
  downstream". It ships because the downstream tool is a Node dependency in a
  build that may not otherwise have one, and because generating from our own
  document is a dozen lines of formatting rather than a toolchain.

  It reads the **JSON Schema document** rather than the block registry, so the
  two emitters cannot disagree about what a field is: everything
  `Kiln.Block.JsonSchema` and `KilnCMS.SchemaExport` decide (nullability,
  enums, the recursive block union, closed custom-field maps) is already baked
  into the document by the time this sees it. The reading itself is
  `KilnCMS.SchemaExport.Walk`, shared with `KilnCMS.SchemaExport.Swift`; this
  module only spells the walked model as TypeScript.

  Anything the emitter cannot express — `format`, `minimum`, `default` — is
  dropped rather than approximated. A `.d.ts` that lies about a constraint is
  worse than one that is merely loose about it.
  """

  alias KilnCMS.SchemaExport.GraphQL
  alias KilnCMS.SchemaExport.Walk

  # The TypeScript spelling of each scalar GraphQL kind
  # (`KilnCMS.SchemaExport.GraphQL.accessor/1` names the accessor).
  @scalar_ts %{
    "string" => "string",
    "int" => "number",
    "float" => "number",
    "boolean" => "boolean",
    "date" => "string",
    "datetime" => "string"
  }

  @doc """
  Emit TypeScript declarations for a schema document from
  `KilnCMS.SchemaExport.json_schema/1`.
  """
  @spec emit(map()) :: String.t()
  def emit(document) do
    model = Walk.model(document, variants: true)

    [
      header(model),
      section("Shared", declarations(model.shared)),
      section("Blocks", declarations(model.blocks)),
      section("Block union", [union_alias("KilnBlock", model.block_union)]),
      section("Flexible items", declarations(model.flex_items) ++ flex_unions(model.unions)),
      section("Documents", declarations(model.documents)),
      section("Document union", [document_union(model.document_union.members)])
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @doc """
  `emit/1` plus a GraphQL section (#2290): per content type, a `Fields` type and
  a ready GraphQL fragment for the site's custom fields.

  The document must come from `KilnCMS.SchemaExport.json_schema(graphql: true)`:
  the accessor chosen for a field is the `x-kiln-graphql-kind` annotation, i.e.
  what `KilnCMS.CMS.FieldKind` decides, not an inference from the JSON type. A
  document without the annotations gets no GraphQL section.

  The output is a `.ts` module, not a `.d.ts`: the fragments are values.
  """
  @spec emit_graphql(map()) :: String.t()
  def emit_graphql(document) do
    model = Walk.model(document, variants: true)

    sections =
      model
      |> GraphQL.types(&(&1 |> String.replace_prefix("content_", "") |> pascal()))
      |> Enum.map(&graphql_type/1)

    if sections == [] do
      emit(document)
    else
      emit(document) <> "\n" <> graphql_prelude() <> "\n" <> Enum.join(sections, "\n")
    end
  end

  defp graphql_prelude do
    """
    // -- GraphQL custom fields #{String.duplicate("-", 40)}
    //
    // The GraphQL schema is the same for every site; a custom field cannot be a
    // GraphQL field of its own, so it is read through an *accessor* typed by
    // the field's kind. For each content type this section has:
    //
    //   * `<Type>CustomFields`         the shape of the fragment's result;
    //   * `<Type>CustomFieldsFragment` a named GraphQL fragment to spread.
    //
    // A string, integer, float, boolean, date or datetime field is read as an
    // alias of its accessor (`price: customFloat(name: "price")`) and is typed
    // here. Every other kind (list, group, reference, media, geolocation, json) has no scalar
    // accessor, so the field is read as an alias of `fields(names: ["..."])`: a
    // list of one `CustomFieldValue`, or an empty one. Narrow it on
    // `__typename`. Values arrive under per-kind aliases (`asString`, `asInt`,
    // ...) because GraphQL forbids one response key with several types. The
    // fragment goes one level into lists and groups, and into a flexible
    // field's items (`FlexibleItemValue`: `id`, `type`, its `settings` and its
    // `fields`) without following a nested flexible field or group.
    //
    // It selects only the kinds a field could hold when this file was generated.
    // Any other value (a media value inside a flexible item, a sub-field of a
    // kind added since) has its `__typename` and `name` and nothing else, so
    // check for that where a site's fields can change under a running client.
    //
    // The server refuses a document over a complexity of 200. If a type's
    // fragment is over it, put some of its lines in a second query: each line
    // stands alone. A flexible field that is over it alone can read `settings`
    // in one query and `fields` in the other.
    //
    // A field that is unknown, deleted, private to the reader or of another
    // kind than the accessor is `null` (or absent from `fields`), so the
    // server never rejects a stale fragment. A dynamic content type is an
    // `Entry`: select its fragment on `publishedEntries(filter: {typeName: ...})`.
    // The names here are the site's definitions *now*: regenerate after an admin
    // changes them. Filtering and sorting still use `customFilter`/`customSort`.

    /** A custom-field value as `fields(names:)` returns it. */
    export type KilnCustomFieldValue =
      | { __typename: "StringValue"; name: string; asString: string }
      | { __typename: "IntValue"; name: string; asInt: number }
      | { __typename: "FloatValue"; name: string; asFloat: number }
      | { __typename: "BooleanValue"; name: string; asBoolean: boolean }
      | { __typename: "DateValue"; name: string; asDate: string }
      | { __typename: "DateTimeValue"; name: string; asDateTime: string }
      | {
          __typename: "GeolocationValue";
          name: string;
          lat: number;
          lng: number;
          label: string | null;
          zoom: number | null;
        }
      | { __typename: "JsonValue"; name: string; asJson: string | null }
      | { __typename: "ReferenceValue"; name: string; ids: string[] }
      | {
          __typename: "MediaValue";
          name: string;
          id: string;
          url: string | null;
          alt: string | null;
          width: number | null;
          height: number | null;
          mimeType: string | null;
          focal: { x: number; y: number } | null;
          variants: Array<{
            label: string | null;
            width: number | null;
            height: number | null;
            format: string | null;
            url: string | null;
            bytes: number | null;
            cropped: boolean | null;
          }>;
        }
      | { __typename: "ListValue"; name: string; items: KilnCustomFieldValue[] }
      | { __typename: "GroupValue"; name: string; fields: KilnCustomFieldValue[] }
      | {
          __typename: "FlexibleItemValue";
          name: string;
          id: string | null;
          type: string;
          /** Selected only when an item type has a setting. */
          settings?: KilnCustomFieldValue[];
          /** Selected only when an item type has a sub-field that is not a setting. */
          fields?: KilnCustomFieldValue[];
        };
    """
  end

  defp graphql_type(%{decl: decl, scalars: scalars, others: others} = type) do
    on = type.on
    name = type.base <> "CustomFields"

    members =
      Enum.map(scalars, fn field ->
        "  #{property_key(field.alias)}: #{Map.fetch!(@scalar_ts, field.graphql_kind)} | null;"
      end) ++
        Enum.map(others, &"  #{property_key(&1.alias)}: KilnCustomFieldValue[];")

    """
    #{graphql_comment(decl, on)}export interface #{name} {
    #{Enum.join(members, "\n")}
    }

    export const #{name}Fragment = `
    #{GraphQL.fragment(name, type)}
    `;
    """
  end

  defp graphql_comment(%{graphql: %{"type_name" => type_name}}, on),
    do: "/** On `#{on}` with `typeName: #{literal(type_name)}`. */\n"

  defp graphql_comment(_decl, on), do: "/** On `#{on}`. */\n"

  defp header(model) do
    """
    // Generated by KilnCMS (`mix kiln.export.schema --format ts` or `GET /api/schema`). Do not edit.
    //
    // The `:json` fired-artifact shape served by
    // `GET /api/content/:type/:slug?surface=json`.
    //
    // Artifact format version: #{model.format_version || "unknown"}
    """
  end

  defp section(title, declarations) do
    case Enum.reject(declarations, &(&1 == "")) do
      [] ->
        ""

      declarations ->
        rule = String.duplicate("-", max(0, 60 - String.length(title)))
        "\n// -- #{title} #{rule}\n\n" <> Enum.join(declarations, "\n\n") <> "\n"
    end
  end

  defp declarations(decls), do: Enum.map(decls, &interface/1)

  # A document with no block union at all (a hand-assembled `$defs`, or a future
  # partial export) simply has no alias to emit.
  defp union_alias(_name, nil), do: ""

  defp union_alias(name, %{members: members}) do
    members = Enum.map_join(members, "\n  | ", &type_name(&1.def))
    "export type #{name} =\n  | #{members};"
  end

  # A flexible field's item union (#2282): an alias over the item interfaces,
  # which every member's `_type` literal tells apart. No catch-all member — an
  # item whose type was removed is the caller's to narrow away.
  defp flex_unions(unions) do
    Enum.map(unions, fn %{members: members} = union ->
      members = Enum.map_join(members, "\n  | ", &type_name(&1.def))
      comment = if union.description, do: doc_comment(union), else: ""
      "#{comment}export type #{type_name(union.name)} =\n  | #{members};"
    end)
  end

  defp document_union([]), do: ""

  defp document_union(members) do
    members = Enum.map_join(members, "\n  | ", &type_name(&1.def))
    "export type KilnDocument =\n  | #{members};"
  end

  defp interface(%{shape: {:object, fields, open?}} = decl) do
    body =
      Enum.map_join(fields, "\n", fn field ->
        "  #{property_key(field.key)}#{optional(field)}: #{annotation(field)}#{ts_type(field.type)};"
      end)

    extra = if open?, do: "\n  [k: string]: unknown;", else: ""

    "#{doc_comment(decl)}export interface #{type_name(decl.name)} {\n#{body}#{extra}\n}"
  end

  # A schema with no `properties` (a lone `const`, an open object) has no
  # interface to write — alias it to `unknown` rather than emitting `{}`, which
  # TypeScript treats as "anything but null".
  defp interface(%{shape: :opaque} = decl),
    do: "#{doc_comment(decl)}export type #{type_name(decl.name)} = unknown;"

  defp doc_comment(%{description: nil}), do: ""

  defp doc_comment(%{description: description}),
    do: "/** #{String.replace(description, "*/", "*\\/")} */\n"

  defp optional(%{required?: true}), do: ""
  defp optional(_field), do: "?"

  # ── type mapping ────────────────────────────────────────────────────────────

  defp ts_type({:ref, name}), do: type_name(name)
  defp ts_type({:union, members}), do: Enum.map_join(members, " | ", &ts_type/1)
  defp ts_type({:nullable, inner}), do: ts_type(inner) <> " | null"
  defp ts_type({:const, value}), do: literal(value)
  defp ts_type({:enum, values}), do: Enum.map_join(values, " | ", &literal/1)
  defp ts_type({:array, items}), do: "Array<" <> ts_type(items) <> ">"
  defp ts_type({:object, fields, _open?}), do: inline_object(fields)
  defp ts_type(:map), do: "Record<string, unknown>"
  defp ts_type(:integer), do: "number"
  defp ts_type(:number), do: "number"
  defp ts_type(:boolean), do: "boolean"
  defp ts_type(:string), do: "string"
  defp ts_type(:null), do: "null"
  defp ts_type(:unknown), do: "unknown"

  defp inline_object(fields) do
    body =
      Enum.map_join(fields, "; ", fn field ->
        "#{property_key(field.key)}#{optional(field)}: #{annotation(field)}#{ts_type(field.type)}"
      end)

    "{ " <> body <> " }"
  end

  # A `:reference` custom field's allowed target types (R2) ride along as an
  # inline comment ahead of its type. Not a literal union on the snapshot's
  # `type`: the JSON Schema states them as an annotation, not an `enum`, since
  # a stored value may name a type the field has since stopped allowing.
  defp annotation(%{target_types: [_ | _] = types}),
    do:
      "/* links to: #{types |> Enum.map_join(" | ", &literal/1) |> String.replace("*/", "*\\/")} */ "

  defp annotation(_field), do: ""

  defp literal(value) when is_binary(value), do: ~s(") <> escape(value) <> ~s(")
  defp literal(value), do: to_string(value)

  # Custom-field names and `:select` options are admin input with no charset
  # validation, so a backslash or a newline in one would otherwise emit a
  # `.d.ts` that silently changes meaning (`C:\reports` → `C:reports`) or does
  # not parse at all. Backslash first, or it would re-escape the escapes.
  defp escape(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace(~s("), ~s(\\"))
    |> String.replace("\n", "\\n")
    |> String.replace("\r", "\\r")
    |> String.replace("\t", "\\t")
  end

  # ── naming ──────────────────────────────────────────────────────────────────

  # `block_rich_text` → `RichTextBlock`, `content_post` → `PostDocument`,
  # `portable_text_block` → `PortableTextBlock`, `block` → `KilnBlock`.
  defp type_name("block"), do: "KilnBlock"

  defp type_name("block_" <> rest), do: pascal(rest) <> "Block"
  defp type_name("content_" <> rest), do: pascal(rest) <> "Document"
  defp type_name(name), do: pascal(name)

  defp pascal(name), do: Kiln.Block.JsonSchema.pascal(name)

  # A key that is not a plain identifier has to be quoted, or the declaration
  # will not parse. Custom-field names are admin input, so this is not
  # hypothetical.
  defp property_key(key) do
    if Regex.match?(~r/^[A-Za-z_$][A-Za-z0-9_$]*$/, key),
      do: key,
      else: ~s(") <> escape(key) <> ~s(")
  end
end
