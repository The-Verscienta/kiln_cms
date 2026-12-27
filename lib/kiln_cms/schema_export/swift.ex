defmodule KilnCMS.SchemaExport.Swift do
  @moduledoc """
  Swift emitter over the exported JSON Schema — `Codable` models for a native
  app (`mix kiln.export.schema --format swift`).

  Like `KilnCMS.SchemaExport.TypeScript` it reads the schema **document**
  through `KilnCMS.SchemaExport.Walk`, so the two cannot disagree about what a
  field is. What is Swift's own:

    * Every content type, block, shared definition (`MediaSnapshot`) and
      inline object (a `:group` row, a `columns` column) becomes a
      `public struct … : Codable, Hashable, Sendable`. Inline objects nest
      inside the struct that holds them, named after their key (`custom_fields`
      → `CustomFields`; an array's items take an `Item` suffix).
    * A key that is nullable **or** not required is an optional — the decoder's
      `decodeIfPresent` treats an absent key and a `null` alike.
    * Swift names are `lowerCamelCase`; a `CodingKeys` enum pins the JSON key
      exactly whenever the two differ. Keywords are back-ticked, and a key that
      collides with another after conversion keeps a sanitized spelling of its
      own.
    * A string `enum` becomes a `String`-backed enum with an `unknown(String)`
      case and hand-written `Codable`, so an option added on the server never
      fails a decode in an app already in the store.
    * The block union is `public indirect enum Block`, switching on `_type`,
      with `.unknown(type:)` for a block type this build does not know; the
      content types get the same treatment as `Document`, switching on `type`.
    * An open map (an object without `properties`), a multi-type union and
      anything unconstrained is `JSONValue`, a small enum bundled in the file.

  What Swift cannot express is dropped, as the TypeScript emitter drops it:
  `format` (a `date-time` is a `String`, not a `Date` — the decoder's date
  strategy is the app's call), numeric bounds, a `const` (the field is typed by
  its value, not pinned to it), and an open object's unknown keys (ignored on
  decode). The file needs only the Swift standard library.
  """

  alias KilnCMS.SchemaExport.GraphQL
  alias KilnCMS.SchemaExport.Walk

  @indent "    "

  @conformances "Codable, Hashable, Sendable"

  # https://docs.swift.org/swift-book/documentation/the-swift-programming-language/lexicalstructure#Keywords-and-Punctuation
  @keywords ~w(associatedtype borrowing class consuming deinit enum extension fileprivate func
               import init inout internal let nonisolated open operator private precedencegroup
               protocol public rethrows static struct subscript typealias var break case catch
               continue default defer do else fallthrough for guard if in repeat return throw
               switch where while Any as await false is nil super throws true try
               associativity convenience didSet dynamic final get indirect infix lazy left
               mutating none nonmutating optional override postfix precedence prefix required
               right set some unowned weak willSet)

  # Back-ticks do not rescue these as a stored property: `self`/`Self`/`Type`
  # are special even quoted, and `hashValue` is `Hashable`'s own requirement.
  @unquotable ~w(self Self Type Protocol hashValue)

  # Names a nested type must not take: the standard-library types the file
  # spells, and what every struct already declares.
  @reserved_types ~w(String Int Double Bool Array Dictionary Optional Set Never Any Error
                     Decoder Encoder CodingKey CodingKeys Codable Hashable Sendable Type Self
                     Protocol JSONValue)

  @doc """
  Emit Swift source for a schema document from
  `KilnCMS.SchemaExport.json_schema/1`.
  """
  @spec emit(map()) :: String.t()
  def emit(document) do
    model = Walk.model(document)
    names = top_level_names(model)

    ctx = %{
      names: names,
      kinds: model.defs,
      reserved: MapSet.new(Map.values(names)),
      unions: emitted_unions(model, names)
    }

    [
      header(model),
      section("Shared", Enum.map(model.shared, &declaration(&1, ctx))),
      section("Blocks", Enum.map(model.blocks, &declaration(&1, ctx))),
      section("Block union", [tagged_union(model.block_union, ctx)]),
      section(
        "Flexible items",
        Enum.map(model.flex_items, &declaration(&1, ctx)) ++
          Enum.map(model.unions, &tagged_union(&1, ctx))
      ),
      section("Documents", Enum.map(model.documents, &declaration(&1, ctx))),
      section("Document union", [tagged_union(model.document_union, ctx)]),
      section("JSONValue", [json_value()])
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @doc """
  `emit/1` plus a GraphQL section (#2290): per content type, a `Codable` result
  type for the site's custom fields and the GraphQL fragment that selects them.

  Mirrors `KilnCMS.SchemaExport.TypeScript.emit_graphql/1` — the aliases, the
  collision rules and the fragment text come from `KilnCMS.SchemaExport.GraphQL`
  — so the document must come from
  `KilnCMS.SchemaExport.json_schema(graphql: true)`; one without the
  annotations gets no GraphQL section.

  Per content type `<Type>CustomFields` is the shape of the fragment's result
  and `<Type>CustomFields.fragment` the fragment to spread. A string, integer,
  float, boolean, date or datetime field is an optional property under the alias
  it is read as; a field of any other kind is an optional list of at most one
  `KilnCustomFieldValue`, which carries the `GeolocationValue` and `MediaValue`
  payloads. A value of a kind this build does not know, or the fragment does not
  select, decodes as `.unknown`.
  """
  @spec emit_graphql(map()) :: String.t()
  def emit_graphql(document) do
    model = Walk.model(document)
    names = top_level_names(model)

    taken =
      MapSet.union(
        MapSet.new(Map.values(names)),
        MapSet.new(~w(Block Document JSONValue KilnCustomFieldValue KilnGeolocationValue
                      KilnMediaValue))
      )

    {types, _taken} =
      model
      |> GraphQL.types(&upper_camel(String.replace_prefix(&1, "content_", "")))
      |> Enum.map_reduce(taken, fn type, taken ->
        name = unique(type.base <> "CustomFields", taken)
        {graphql_type(name, type), MapSet.put(taken, name)}
      end)

    if types == [] do
      emit(document)
    else
      emit(document) <> "\n" <> section("GraphQL custom fields", [graphql_values() | types])
    end
  end

  defp graphql_type(name, %{scalars: scalars, others: others} = type) do
    props =
      Enum.map(scalars, fn field ->
        %{
          name: unquotable(field.alias),
          key: field.alias,
          type: scalar_type(field.graphql_kind),
          optional?: true
        }
      end) ++
        Enum.map(others, fn field ->
          %{
            name: unquotable(field.alias),
            key: field.alias,
            type: "[KilnCustomFieldValue]",
            optional?: true
          }
        end)

    comment =
      case type.type_name do
        nil -> "On `#{type.on}`."
        type_name -> "On `#{type.on}` with `typeName: #{literal(type_name)}`."
      end

    members =
      [
        Enum.map_join(props, "\n", &property_line/1),
        initializer(props, @indent),
        result_coding_keys(props),
        fragment_constant(name, type)
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    doc("The result of `#{name}.fragment` — the site's custom fields. " <> comment, "") <>
      "public struct #{name}: #{@conformances} {\n#{members}\n}"
  end

  # The response key is the alias; the property only differs for the few names
  # Swift cannot take as a stored property (`self`, `Type`, ...).
  defp result_coding_keys(props) do
    if Enum.all?(props, &(&1.name == &1.key)) do
      ""
    else
      i2 = @indent <> @indent
      cases = Enum.map_join(props, "\n", &"#{i2}case #{ident(&1.name)}#{result_raw(&1)}")
      "#{@indent}enum CodingKeys: String, CodingKey {\n#{cases}\n#{@indent}}"
    end
  end

  defp result_raw(%{name: key, key: key}), do: ""
  defp result_raw(%{key: key}), do: " = " <> literal(key)

  defp property_line(prop),
    do: "#{@indent}public let #{ident(prop.name)}: #{type_ref(prop)}"

  defp fragment_constant(name, type) do
    i2 = @indent <> @indent

    lines =
      name
      |> GraphQL.fragment(type)
      |> String.split("\n")
      |> Enum.map_join("\n", &(i2 <> &1))

    doc("The GraphQL fragment to spread into a query; it decodes into this type.", @indent) <>
      "#{@indent}public static let fragment = \"\"\"\n#{lines}\n#{i2}\"\"\""
  end

  defp scalar_type("int"), do: "Int"
  defp scalar_type("float"), do: "Double"
  defp scalar_type("boolean"), do: "Bool"
  defp scalar_type(kind) when kind in ["string", "date", "datetime"], do: "String"

  defp graphql_values do
    """
    // The GraphQL schema is the same for every site; a custom field cannot be a
    // GraphQL field of its own, so it is read through an *accessor* typed by the
    // field's kind. For each content type this section has:
    //
    //   * `<Type>CustomFields`          the shape of the fragment's result;
    //   * `<Type>CustomFields.fragment` a named GraphQL fragment to spread.
    //
    // A string, integer, float, boolean, date or datetime field is read as an
    // alias of its accessor (`price: customFloat(name: "price")`) and is typed
    // here. Every other kind (list, group, reference, media, geolocation, json)
    // has no scalar accessor, so the field is read as an alias of
    // `fields(names: ["..."])`: a list of one `KilnCustomFieldValue`, or an empty
    // one. Values arrive under per-kind aliases (`asString`, `asInt`, ...)
    // because GraphQL forbids one response key with several types. The fragment
    // goes one level into lists and groups, and into a flexible field's items
    // (`.flexibleItem`: `id`, `type`, `settings` and `fields`) without following
    // a nested flexible field or group.
    //
    // It selects only the kinds a field could hold when this file was generated.
    // Any other value (a media value inside a flexible item, a sub-field of a
    // kind added since) decodes as `.unknown`.
    //
    // The server refuses a document over a complexity of 200. If a type's
    // fragment is over it, put some of its lines in a second query: each line
    // stands alone, and either result decodes, with `nil` for the fields it left
    // out. A flexible field that is over it alone can read `settings` in one
    // query and `fields` in the other.
    //
    // A field that is unknown, deleted, private to the reader or of another
    // kind than the accessor is `null` (or absent from `fields`), so the server
    // never rejects a stale fragment. A dynamic content type is an `Entry`:
    // select its fragment on `publishedEntries(filter: {typeName: ...})`. The
    // names here are the site's definitions *now*: regenerate after an admin
    // changes them. Filtering and sorting still use `customFilter`/`customSort`.

    /// A custom-field value as `fields(names:)` returns it, told apart by `__typename`.
    public enum KilnCustomFieldValue: #{@conformances} {
        case string(name: String, value: String)
        case int(name: String, value: Int)
        case float(name: String, value: Double)
        case boolean(name: String, value: Bool)
        case date(name: String, value: String)
        case dateTime(name: String, value: String)
        case geolocation(name: String, value: KilnGeolocationValue)
        case json(name: String, value: String?)
        case reference(name: String, ids: [String])
        case media(name: String, value: KilnMediaValue)
        case list(name: String, items: [KilnCustomFieldValue])
        case group(name: String, fields: [KilnCustomFieldValue])
        case flexibleItem(name: String, id: String?, type: String, settings: [KilnCustomFieldValue], fields: [KilnCustomFieldValue])
        /// A value the fragment does not read: of a kind added since this file was
        /// generated, or nested deeper than the fragment goes.
        case unknown(typename: String, name: String)

        /// The custom field's name.
        public var name: String {
            switch self {
            case .string(let name, _), .int(let name, _), .float(let name, _),
                 .boolean(let name, _), .date(let name, _), .dateTime(let name, _),
                 .geolocation(let name, _), .json(let name, _), .reference(let name, _),
                 .media(let name, _), .list(let name, _), .group(let name, _),
                 .flexibleItem(let name, _, _, _, _), .unknown(_, let name):
                return name
            }
        }

        private enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case name, asString, asInt, asFloat, asBoolean, asDate, asDateTime, asJson, ids, items, fields, id, type, settings, lat
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let typename = try container.decode(String.self, forKey: .typename)
            let name = try container.decode(String.self, forKey: .name)
            // Its type and name alone: the fragment does not select this kind here.
            guard container.allKeys.contains(where: { $0 != .typename && $0 != .name }) else {
                self = .unknown(typename: typename, name: name)
                return
            }
            switch typename {
            case "StringValue": self = .string(name: name, value: try container.decode(String.self, forKey: .asString))
            case "IntValue": self = .int(name: name, value: try container.decode(Int.self, forKey: .asInt))
            case "FloatValue": self = .float(name: name, value: try container.decode(Double.self, forKey: .asFloat))
            case "BooleanValue": self = .boolean(name: name, value: try container.decode(Bool.self, forKey: .asBoolean))
            case "DateValue": self = .date(name: name, value: try container.decode(String.self, forKey: .asDate))
            case "DateTimeValue": self = .dateTime(name: name, value: try container.decode(String.self, forKey: .asDateTime))
            case "GeolocationValue": self = .geolocation(name: name, value: try KilnGeolocationValue(from: decoder))
            case "JsonValue": self = .json(name: name, value: try container.decodeIfPresent(String.self, forKey: .asJson))
            case "ReferenceValue": self = .reference(name: name, ids: try container.decode([String].self, forKey: .ids))
            case "MediaValue": self = .media(name: name, value: try KilnMediaValue(from: decoder))
            case "ListValue": self = .list(name: name, items: try container.decode([KilnCustomFieldValue].self, forKey: .items))
            case "GroupValue": self = .group(name: name, fields: try container.decode([KilnCustomFieldValue].self, forKey: .fields))
            case "FlexibleItemValue": self = .flexibleItem(name: name, id: try container.decodeIfPresent(String.self, forKey: .id), type: try container.decode(String.self, forKey: .type), settings: try container.decodeIfPresent([KilnCustomFieldValue].self, forKey: .settings) ?? [], fields: try container.decodeIfPresent([KilnCustomFieldValue].self, forKey: .fields) ?? [])
            default: self = .unknown(typename: typename, name: name)
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            switch self {
            case .string(_, let value):
                try container.encode("StringValue", forKey: .typename)
                try container.encode(value, forKey: .asString)
            case .int(_, let value):
                try container.encode("IntValue", forKey: .typename)
                try container.encode(value, forKey: .asInt)
            case .float(_, let value):
                try container.encode("FloatValue", forKey: .typename)
                try container.encode(value, forKey: .asFloat)
            case .boolean(_, let value):
                try container.encode("BooleanValue", forKey: .typename)
                try container.encode(value, forKey: .asBoolean)
            case .date(_, let value):
                try container.encode("DateValue", forKey: .typename)
                try container.encode(value, forKey: .asDate)
            case .dateTime(_, let value):
                try container.encode("DateTimeValue", forKey: .typename)
                try container.encode(value, forKey: .asDateTime)
            case .geolocation(_, let value):
                try container.encode("GeolocationValue", forKey: .typename)
                try value.encode(to: encoder)
            case .json(_, let value):
                try container.encode("JsonValue", forKey: .typename)
                try container.encode(value, forKey: .asJson)
            case .reference(_, let ids):
                try container.encode("ReferenceValue", forKey: .typename)
                try container.encode(ids, forKey: .ids)
            case .media(_, let value):
                try container.encode("MediaValue", forKey: .typename)
                try value.encode(to: encoder)
            case .list(_, let items):
                try container.encode("ListValue", forKey: .typename)
                try container.encode(items, forKey: .items)
            case .group(_, let fields):
                try container.encode("GroupValue", forKey: .typename)
                try container.encode(fields, forKey: .fields)
            case .flexibleItem(_, let id, let type, let settings, let fields):
                try container.encode("FlexibleItemValue", forKey: .typename)
                try container.encodeIfPresent(id, forKey: .id)
                try container.encode(type, forKey: .type)
                try container.encode(settings, forKey: .settings)
                try container.encode(fields, forKey: .fields)
            case .unknown(let typename, _):
                try container.encode(typename, forKey: .typename)
            }
        }
    }

    /// A `GeolocationValue` — a point, with an optional label and zoom.
    public struct KilnGeolocationValue: #{@conformances} {
        public let lat: Double
        public let lng: Double
        public let label: String?
        public let zoom: Double?

        public init(lat: Double, lng: Double, label: String? = nil, zoom: Double? = nil) {
            self.lat = lat
            self.lng = lng
            self.label = label
            self.zoom = zoom
        }
    }

    /// A `MediaValue` — the media a custom field points at, with its variants.
    public struct KilnMediaValue: #{@conformances} {
        public let id: String
        public let url: String?
        public let alt: String?
        public let width: Int?
        public let height: Int?
        public let mimeType: String?
        public let focal: Focal?
        public let variants: [Variant]

        public struct Focal: #{@conformances} {
            public let x: Double
            public let y: Double

            public init(x: Double, y: Double) {
                self.x = x
                self.y = y
            }
        }

        public struct Variant: #{@conformances} {
            public let label: String?
            public let width: Int?
            public let height: Int?
            public let format: String?
            public let url: String?
            public let bytes: Int?
            public let cropped: Bool?

            public init(label: String? = nil, width: Int? = nil, height: Int? = nil, format: String? = nil, url: String? = nil, bytes: Int? = nil, cropped: Bool? = nil) {
                self.label = label
                self.width = width
                self.height = height
                self.format = format
                self.url = url
                self.bytes = bytes
                self.cropped = cropped
            }
        }

        public init(id: String, url: String? = nil, alt: String? = nil, width: Int? = nil, height: Int? = nil, mimeType: String? = nil, focal: Focal? = nil, variants: [Variant] = []) {
            self.id = id
            self.url = url
            self.alt = alt
            self.width = width
            self.height = height
            self.mimeType = mimeType
            self.focal = focal
            self.variants = variants
        }
    }\
    """
  end

  defp header(model) do
    """
    // Generated by `mix kiln.export.schema --format swift`. Do not edit.
    //
    // The `:json` fired-artifact shape served by
    // `GET /api/content/:type/:slug?surface=json`.
    //
    // Artifact format version: #{model.format_version || "unknown"}
    """
  end

  defp section(title, declarations) do
    case Enum.reject(declarations, &(&1 == "")) do
      [] -> ""
      declarations -> "\n// MARK: - #{title}\n\n" <> Enum.join(declarations, "\n\n") <> "\n"
    end
  end

  # ── naming ──────────────────────────────────────────────────────────────────

  # `$defs` name → Swift type name, unique across the file. The bundled types
  # are claimed first, so a site whose content type happens to be called
  # `json_value` gets a suffixed name rather than shadowing the helper.
  defp top_level_names(model) do
    decls = model.shared ++ model.blocks ++ model.flex_items ++ model.documents
    union = if model.block_union, do: [model.block_union.name], else: []
    taken = MapSet.new(~w(Block Document JSONValue))

    {names, taken} =
      Enum.reduce(Enum.map(decls, & &1.name), {%{}, taken}, fn name, {acc, taken} ->
        swift = unique(base_type_name(name), taken)
        {Map.put(acc, name, swift), MapSet.put(taken, swift)}
      end)

    # A flexible field's union is a type of its own (#2282), named like any
    # other def, so a clash with a struct or the bundled names gets a suffix.
    {names, _taken} =
      Enum.reduce(model.unions, {names, taken}, fn %{name: name}, {acc, taken} ->
        swift = unique(base_type_name(name), taken)
        {Map.put(acc, name, swift), MapSet.put(taken, swift)}
      end)

    # Only the block union is reachable by `$ref`; `Document` is never a
    # `$defs` entry, so it takes no key here (a shared def called `document`
    # already holds that one).
    Map.merge(names, Map.new(union, &{&1, "Block"}))
  end

  # The unions that get an enum: the block union (as ever, whatever its
  # members), and a flexible field's once it has a member to decode.
  defp emitted_unions(model, names) do
    block = if model.block_union, do: [model.block_union.name], else: []

    flexible =
      for union <- model.unions, union_rows(union, names) != [], do: union.name

    MapSet.new(block ++ flexible)
  end

  defp base_type_name("block_" <> rest), do: upper_camel(rest) <> "Block"
  defp base_type_name("content_" <> rest), do: upper_camel(rest) <> "Document"
  defp base_type_name(name), do: upper_camel(name)

  defp unique(name, taken) do
    if MapSet.member?(taken, name),
      do: Enum.find_value(Stream.iterate(2, &(&1 + 1)), &if_free("#{name}#{&1}", taken)),
      else: name
  end

  defp if_free(name, taken), do: if(MapSet.member?(taken, name), do: nil, else: name)

  defp words(key), do: String.split(key, ~r/[^A-Za-z0-9]+/, trim: true)

  defp upper_camel(key) do
    key |> words() |> Enum.map_join("", &capitalize_first/1) |> leading_digit()
  end

  defp lower_camel(key) do
    case words(key) do
      [] ->
        "empty"

      [first | rest] ->
        (lower_first(first) <> Enum.map_join(rest, "", &capitalize_first/1)) |> leading_digit()
    end
  end

  defp capitalize_first(<<c::utf8, rest::binary>>), do: String.upcase(<<c::utf8>>) <> rest
  defp lower_first(<<c::utf8, rest::binary>>), do: String.downcase(<<c::utf8>>) <> rest

  defp leading_digit(""), do: "_"
  defp leading_digit(<<c, _::binary>> = name) when c in ?0..?9, do: "_" <> name
  defp leading_digit(name), do: name

  # The raw key with everything Swift rejects replaced — the fallback when two
  # keys camel-case to one name (`_type` beside `type`).
  defp sanitized(key), do: key |> String.replace(~r/[^A-Za-z0-9_]/, "_") |> leading_digit()

  # Swift property names for `fields`, in their order: keys whose camel-cased
  # form *is* the key claim it first, so a block's `type` field keeps `type`
  # and its `_type` discriminator falls back to `_type`.
  defp property_names(fields) do
    keys = Enum.map(fields, & &1.key)
    {exact, converted} = Enum.split_with(keys, &(lower_camel(&1) == &1))

    {names, _taken} =
      Enum.reduce(exact ++ converted, {%{}, MapSet.new()}, fn key, {acc, taken} ->
        name = pick_name([lower_camel(key), sanitized(key)], taken)
        {Map.put(acc, key, name), MapSet.put(taken, name)}
      end)

    names
  end

  defp pick_name(candidates, taken) do
    candidates = Enum.map(candidates, &unquotable/1)
    Enum.find(candidates, &(not MapSet.member?(taken, &1))) || unique(hd(candidates), taken)
  end

  defp unquotable(name) when name in @unquotable, do: name <> "_"
  defp unquotable(name), do: name

  defp ident(name) when name in @keywords, do: "`#{name}`"
  defp ident(name), do: name

  # ── declarations ────────────────────────────────────────────────────────────

  defp declaration(%{shape: :opaque} = decl, ctx),
    do: doc(decl.description, "") <> "public typealias #{ctx.names[decl.name]} = JSONValue"

  defp declaration(%{shape: {:object, fields, _open?}} = decl, ctx) do
    struct(ctx.names[decl.name], decl.description, fields, "", ctx)
  end

  defp struct(name, description, fields, indent, ctx) do
    inner = indent <> @indent
    props = property_names(fields)
    scope = %{ctx | reserved: MapSet.put(ctx.reserved, name)}

    {members, nested, _scope} =
      Enum.reduce(fields, {[], [], scope}, fn field, {members, nested, scope} ->
        {swift, optional?, decls, scope} = swift_type(field.type, field.key, false, inner, scope)
        optional? = optional? or not field.required?
        member = %{field: field, name: props[field.key], type: swift, optional?: optional?}
        {[member | members], nested ++ decls, scope}
      end)

    members = Enum.reverse(members)

    body =
      [
        Enum.map_join(members, "\n", &property(&1, inner)),
        initializer(members, inner),
        coding_keys(members, inner)
        | nested
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    doc(description, indent) <>
      "#{indent}public struct #{name}: #{@conformances} {\n" <>
      if(body == "", do: "", else: body <> "\n") <> "#{indent}}"
  end

  defp property(member, indent) do
    doc(field_doc(member.field), indent) <>
      "#{indent}public let #{ident(member.name)}: #{type_ref(member)}"
  end

  defp type_ref(%{optional?: true, type: type}), do: type <> "?"
  defp type_ref(%{type: type}), do: type

  defp field_doc(%{description: description, target_types: types}) do
    links = if types == [], do: nil, else: "Links to: #{Enum.map_join(types, ", ", &"`#{&1}`")}."
    [description, links] |> Enum.reject(&is_nil/1) |> Enum.join("\n\n") |> nil_if_empty()
  end

  defp nil_if_empty(""), do: nil
  defp nil_if_empty(text), do: text

  # Public, because a synthesized memberwise init is internal — an app could
  # decode these but never build one for a preview or a test.
  defp initializer(members, indent) do
    inner = indent <> @indent

    params =
      Enum.map_join(members, ", ", fn member ->
        default = if member.optional?, do: " = nil", else: ""
        "#{ident(member.name)}: #{type_ref(member)}#{default}"
      end)

    assignments =
      Enum.map_join(members, "\n", fn member ->
        "#{inner}self.#{ident(member.name)} = #{ident(member.name)}"
      end)

    body = if assignments == "", do: "", else: "\n" <> assignments <> "\n" <> indent

    "#{indent}public init(#{params}) {#{body}}"
  end

  defp coding_keys(members, indent) do
    if Enum.all?(members, &(&1.name == &1.field.key)) do
      ""
    else
      inner = indent <> @indent

      cases = Enum.map_join(members, "\n", &"#{inner}case #{ident(&1.name)}#{raw_value(&1)}")
      "#{indent}enum CodingKeys: String, CodingKey {\n#{cases}\n#{indent}}"
    end
  end

  defp raw_value(%{name: key, field: %{key: key}}), do: ""
  defp raw_value(%{field: %{key: key}}), do: " = " <> literal(key)

  # ── type mapping ────────────────────────────────────────────────────────────

  # `{swift_type, optional?, nested_declarations, scope}`. `key` names any type
  # this has to hoist; `item?` says it is an array's element (→ `…Item`).
  defp swift_type({:ref, name}, _key, _item?, _indent, scope) do
    swift =
      case scope.kinds[name] do
        kind when kind in [:object, :opaque] -> scope.names[name]
        :union -> if name in scope.unions, do: scope.names[name], else: "JSONValue"
        nil -> "JSONValue"
      end

    {swift, false, [], scope}
  end

  defp swift_type({:nullable, inner}, key, item?, indent, scope) do
    {swift, _optional?, decls, scope} = swift_type(inner, key, item?, indent, scope)
    {swift, true, decls, scope}
  end

  defp swift_type({:union, [one]}, key, item?, indent, scope),
    do: swift_type(one, key, item?, indent, scope)

  defp swift_type({:union, _many}, _key, _item?, _indent, scope),
    do: {"JSONValue", false, [], scope}

  defp swift_type({:const, value}, _key, _item?, _indent, scope),
    do: {value_type([value]), is_nil(value), [], scope}

  defp swift_type({:enum, values}, key, item?, indent, scope) do
    {nils, values} = Enum.split_with(values, &is_nil/1)
    optional? = nils != []

    if values != [] and Enum.all?(values, &is_binary/1) do
      {name, scope} = nested_name(key, item?, scope)
      {name, optional?, [open_enum(name, Enum.uniq(values), indent)], scope}
    else
      {value_type(values), optional?, [], scope}
    end
  end

  defp swift_type({:array, items}, key, _item?, indent, scope) do
    {swift, optional?, decls, scope} = swift_type(items, key, true, indent, scope)
    element = if optional?, do: swift <> "?", else: swift
    {"[" <> element <> "]", false, decls, scope}
  end

  defp swift_type({:object, fields, _open?}, key, item?, indent, scope) do
    {name, scope} = nested_name(key, item?, scope)
    {name, false, [struct(name, nil, fields, indent, scope)], scope}
  end

  defp swift_type(:map, _key, _item?, _indent, scope),
    do: {"[String: JSONValue]", false, [], scope}

  defp swift_type(:integer, _key, _item?, _indent, scope), do: {"Int", false, [], scope}
  defp swift_type(:number, _key, _item?, _indent, scope), do: {"Double", false, [], scope}
  defp swift_type(:boolean, _key, _item?, _indent, scope), do: {"Bool", false, [], scope}
  defp swift_type(:string, _key, _item?, _indent, scope), do: {"String", false, [], scope}
  defp swift_type(:null, _key, _item?, _indent, scope), do: {"JSONValue", true, [], scope}
  defp swift_type(:unknown, _key, _item?, _indent, scope), do: {"JSONValue", false, [], scope}

  # The Swift type of a literal's values — a `const` is typed, never pinned.
  defp value_type([]), do: "JSONValue"

  defp value_type(values) do
    cond do
      Enum.all?(values, &is_binary/1) -> "String"
      Enum.all?(values, &is_boolean/1) -> "Bool"
      Enum.all?(values, &is_integer/1) -> "Int"
      Enum.all?(values, &is_number/1) -> "Double"
      true -> "JSONValue"
    end
  end

  # A nested type's name must not shadow a top-level type (a key `block`
  # would otherwise hide `Block` from everything nested below it), a sibling,
  # or an enclosing struct.
  defp nested_name(key, item?, scope) do
    base = upper_camel(key) <> if(item?, do: "Item", else: "")
    taken = MapSet.union(scope.reserved, MapSet.new(@reserved_types))
    name = if MapSet.member?(taken, base), do: unique(base <> "Value", taken), else: base
    {name, %{scope | reserved: MapSet.put(scope.reserved, name)}}
  end

  # ── enums ───────────────────────────────────────────────────────────────────

  defp open_enum(name, values, indent) do
    i1 = indent <> @indent
    i2 = i1 <> @indent
    cases = enum_cases(values, [])

    """
    #{indent}public enum #{name}: RawRepresentable, #{@conformances} {
    #{Enum.map_join(cases, "\n", fn {_value, c} -> "#{i1}case #{ident(c)}" end)}
    #{i1}/// A value this schema does not list — an option added since it was generated.
    #{i1}case unknown(String)

    #{i1}public init(rawValue: String) {
    #{i2}switch rawValue {
    #{Enum.map_join(cases, "\n", fn {value, c} -> "#{i2}case #{literal(value)}: self = .#{ident(c)}" end)}
    #{i2}default: self = .unknown(rawValue)
    #{i2}}
    #{i1}}

    #{i1}public var rawValue: String {
    #{i2}switch self {
    #{Enum.map_join(cases, "\n", fn {value, c} -> "#{i2}case .#{ident(c)}: return #{literal(value)}" end)}
    #{i2}case .unknown(let value): return value
    #{i2}}
    #{i1}}

    #{i1}public init(from decoder: Decoder) throws {
    #{i2}self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    #{i1}}

    #{i1}public func encode(to encoder: Encoder) throws {
    #{i2}var container = encoder.singleValueContainer()
    #{i2}try container.encode(rawValue)
    #{i1}}
    #{indent}}\
    """
  end

  # `{value, case_name}` in value order. `unknown` is the fallback's, and a
  # union also reserves the `type` accessor it declares.
  defp enum_cases(values, reserved) do
    {cases, _taken} =
      Enum.reduce(values, {[], MapSet.new(["unknown" | reserved])}, fn value, {acc, taken} ->
        name = pick_name([lower_camel(value), sanitized(value)], taken)
        {[{value, name} | acc], MapSet.put(taken, name)}
      end)

    Enum.reverse(cases)
  end

  # ── tagged unions ───────────────────────────────────────────────────────────

  defp tagged_union(nil, _ctx), do: ""

  defp tagged_union(%{tag: tag} = union, ctx) do
    rows = union_rows(union, ctx.names)

    if rows == [] do
      ""
    else
      swift_name = if union.origin == :document, do: "Document", else: ctx.names[union.name]
      emit_tagged_union(swift_name, union, tag, rows, ctx)
    end
  end

  # A member without a `const` tag cannot be told apart on the wire, so it
  # gets no case; it decodes as `.unknown` like any other unlisted type.
  defp union_rows(%{members: members}, names),
    do: Enum.filter(members, &(is_binary(&1.tag) and Map.has_key?(names, &1.def)))

  defp emit_tagged_union(name, union, tag, members, ctx) do
    cases = enum_cases(Enum.map(members, & &1.tag), ["type"])
    rows = Enum.zip(members, Enum.map(cases, &elem(&1, 1)))
    i1 = @indent
    i2 = i1 <> @indent
    i3 = i2 <> @indent

    {summary, unknown_doc} = union_docs(union, tag)

    """
    #{doc(summary, "")}public indirect enum #{name}: #{@conformances} {
    #{Enum.map_join(rows, "\n", fn {m, c} -> "#{i1}case #{ident(c)}(#{ctx.names[m.def]})" end)}
    #{i1}/// #{unknown_doc}
    #{i1}case unknown(type: String)

    #{i1}private enum TagKey: String, CodingKey {
    #{i2}case tag = #{literal(tag)}
    #{i1}}

    #{i1}public var type: String {
    #{i2}switch self {
    #{Enum.map_join(rows, "\n", fn {m, c} -> "#{i2}case .#{ident(c)}: return #{literal(m.tag)}" end)}
    #{i2}case .unknown(let type): return type
    #{i2}}
    #{i1}}

    #{i1}public init(from decoder: Decoder) throws {
    #{i2}let type = try decoder.container(keyedBy: TagKey.self).decode(String.self, forKey: .tag)
    #{i2}switch type {
    #{Enum.map_join(rows, "\n", fn {m, c} -> "#{i2}case #{literal(m.tag)}: self = .#{ident(c)}(try #{ctx.names[m.def]}(from: decoder))" end)}
    #{i2}default: self = .unknown(type: type)
    #{i2}}
    #{i1}}

    #{i1}public func encode(to encoder: Encoder) throws {
    #{i2}switch self {
    #{Enum.map_join(rows, "\n", fn {_m, c} -> "#{i2}case .#{ident(c)}(let value): try value.encode(to: encoder)" end)}
    #{i2}case .unknown(let type):
    #{i3}var container = encoder.container(keyedBy: TagKey.self)
    #{i3}try container.encode(type, forKey: .tag)
    #{i2}}
    #{i1}}
    }\
    """
  end

  defp flexible_field(%{flexible: %{"path" => [_ | _] = path}}), do: List.last(path)
  defp flexible_field(union), do: union.name

  defp union_docs(%{origin: :flexible} = union, tag) do
    summary =
      "One item of the flexible field `#{flexible_field(union)}`, told apart by `#{tag}`."

    {summary, "An item type this build does not know — one added after it was generated."}
  end

  defp union_docs(%{origin: origin}, tag) do
    what = if origin == :block, do: "block", else: "content"

    {"Any #{what} in a fired `:json` artifact, told apart by `#{tag}`.",
     "A #{what} type this build does not know — one added after it was generated."}
  end

  defp json_value do
    """
    /// Any JSON value — what an open map, an unconstrained field or a union
    /// Swift cannot name decodes to.
    public indirect enum JSONValue: #{@conformances} {
        case null
        case bool(Bool)
        case number(Double)
        case string(String)
        case array([JSONValue])
        case object([String: JSONValue])

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([JSONValue].self) {
                self = .array(value)
            } else {
                self = .object(try container.decode([String: JSONValue].self))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .null: try container.encodeNil()
            case .bool(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            case .array(let value): try container.encode(value)
            case .object(let value): try container.encode(value)
            }
        }
    }\
    """
  end

  # ── literals ────────────────────────────────────────────────────────────────

  defp doc(nil, _indent), do: ""

  defp doc(text, indent) do
    text
    |> String.split(~r/\r\n|\r|\n/)
    |> Enum.map_join("", fn
      "" -> "#{indent}///\n"
      line -> "#{indent}/// #{line}\n"
    end)
  end

  # Custom-field names and `:select` options are admin input with no charset
  # validation; a quote or a control character in one must not end the
  # literal early or break the file.
  defp literal(value) do
    escaped =
      value
      |> String.to_charlist()
      |> Enum.map_join(fn
        ?\\ -> "\\\\"
        ?" -> "\\\""
        ?\n -> "\\n"
        ?\r -> "\\r"
        ?\t -> "\\t"
        c when c < 0x20 or c == 0x7F -> "\\u{#{Integer.to_string(c, 16)}}"
        c -> <<c::utf8>>
      end)

    ~s(") <> escaped <> ~s(")
  end
end
