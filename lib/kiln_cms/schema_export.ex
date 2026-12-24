defmodule KilnCMS.SchemaExport do
  @moduledoc """
  Machine-readable schema for the headless `:json` delivery surface (#430).

  The last unshipped "one definition fans out" item from the v2 plan. A block
  definition already produces an embedded resource, a union member, an editor
  input and four serializers; this produces the artifact typed clients were
  missing — a JSON Schema (and a `.d.ts` on top of it, see
  `KilnCMS.SchemaExport.TypeScript`) describing exactly what
  `GET /api/content/:type/:slug?surface=json` returns.

  ## What it covers

    * every registered block, derived from its `Kiln.Block` declaration
      (`Kiln.Block.JsonSchema`), including plugin-contributed ones;
    * the `_type`-discriminated union over them, recursing into container
      blocks;
    * one document schema **per content type** — compiled types *and* the
      admin-defined dynamic ones, whose custom fields are rows rather than
      code, read at export time.

  That last part is why this is not a compile-time artifact and why the export
  is per-organization: two sites on one deployment have different dynamic types
  and different custom fields, so they have different schemas. `org_id` is
  therefore an argument everywhere here, defaulting to the sole org.

  ## Where it comes out

    * `mix kiln.export.schema` — a file or stdout, for a build step;
    * `GET /api/schema` — the live schema for the requesting site, so a client
      can fetch rather than vendor it.

  ## What it deliberately does not cover

  The **authoring** shape. The write API (#330) accepts the stored block tree,
  not the fired projection, and that surface is already described by the
  OpenAPI document at `/api/json/open_api`. Conflating the two would produce a
  schema that is wrong for both.
  """

  alias Kiln.Block.JsonSchema
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes
  alias KilnCMS.CMS.FieldWidgets
  alias KilnCMS.CMS.ReferenceSelection
  alias KilnCMS.CMS.ReverseFields
  alias KilnCMS.CMS.ScalarLists
  alias KilnCMS.Media

  @dialect "https://json-schema.org/draft/2020-12/schema"

  @typed_lists ScalarLists.typed()

  @served_formats ~w(typescript typescript-graphql swift swift-graphql kotlin kotlin-graphql openapi)

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The renderings `GET /api/schema?format=` serves besides the default `json`.

  One list for the two places that must agree on it: `KilnCMSWeb.SchemaController`
  accepts exactly these, and `KilnCMS.Cache.bust_type_registry/1` evicts each
  one's cache key (`KilnCMS.Cache.delivery_schema_key/2`). A format added to the
  controller but not to the bust would serve a stale document for the TTL after
  every registry write.
  """
  @spec served_formats() :: [String.t()]
  def served_formats, do: @served_formats

  @doc """
  The actor the export reads a type's field definitions as (#1659): a
  `KilnCMS.SystemActor`, which `KilnCMS.CMS.FieldDefinition` admits for reads
  (see `docs/policy-matrix.md`, "The system actor"), rather than
  `authorize?: false`, which would skip every policy on it.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:schema_export)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process, so a test can take the grant away and prove the definitions read
  # fails CLOSED (raises) instead of exporting a type with no custom fields.
  # Process-local, and nothing on a request path calls it; code that could call
  # it could equally pass any actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  @typedoc """
  Options for `json_schema/1`.

    * `:org_id` — the site whose dynamic types and custom fields are described
      (default: the sole org);
    * `:types` — restrict to these content-type names (strings or atoms);
      unknown names raise, so a typo in a build script fails loudly;
    * `:base_url` — origin used for the document `$id`;
    * `:blocks_only` — skip content types entirely (no database read);
    * `:blocks` — describe these block modules instead of every registered
      one (default: `KilnCMS.Blocks.modules/0`). A checked-in generation that
      must not depend on which plugins are compiled in passes
      `KilnCMS.Blocks.core_modules/0`.
  """
  @type option ::
          {:org_id, Ash.UUID.t()}
          | {:types, [atom() | String.t()]}
          | {:base_url, String.t() | nil}
          | {:blocks_only, boolean()}
          | {:blocks, [module()]}
          | {:graphql, boolean()}

  @doc """
  The full JSON Schema document.

  Its root is a `oneOf` over the document schemas, so a fired `:json` artifact
  validates against the document as-is; individual pieces are addressable under
  `$defs` (`#/$defs/block`, `#/$defs/content_post`) for a consumer that wants
  one of them.

  With `graphql: true` each content definition also carries `x-kiln-graphql`
  (the GraphQL object it is read through and, for a dynamic type, its
  `typeName`) and each public custom field carries `x-kiln-graphql-kind` (its
  `KilnCMS.CMS.FieldKind`, #2290). Both are annotations a validator ignores;
  they are absent by default, so the plain document is unchanged. The
  TypeScript GraphQL emitter reads them, which keeps the accessor it picks the
  one `KilnCMS.CMS.FieldKind` decides rather than a second inference from the
  JSON type.
  """
  @spec json_schema([option()]) :: map()
  def json_schema(opts \\ []) do
    model = model(opts)

    {content_defs, flexible_defs} =
      model.content_types
      |> Enum.map(&{&1, content_schema(&1, opts)})
      |> hoist_flexible()

    root_refs =
      Enum.map(model.content_types, &%{"$ref" => "#/$defs/#{content_def_name(&1.type)}"})

    %{
      "$schema" => @dialect,
      "title" => "KilnCMS delivery schema",
      "description" =>
        "The `:json` fired-artifact shape served by `GET /api/content/:type/:slug`. " <>
          "Generated by `mix kiln.export.schema` / `GET /api/schema`.",
      "x-kiln" => %{
        "surface" => "json",
        "artifact_format_version" => KilnCMS.Firing.Engine.format_version(),
        "content_types" => Enum.map(model.content_types, &to_string(&1.type)),
        # From the same filtered list `$defs` uses, not the raw registry scan:
        # `Blocks.modules/0` is duck-typed on `render/2`, so a module that
        # implements the renderer behaviour without `use Kiln.Block` is in the
        # list but has no DSL, and `Info.name/1` raises on it. Reading the raw
        # list here would 500 the endpoint on exactly the module `$defs` was
        # careful to skip.
        "blocks" => Enum.map(model.block_modules, &to_string(Kiln.Block.Info.name(&1)))
      },
      "$defs" =>
        model.block_modules
        |> JsonSchema.defs()
        |> Map.merge(content_defs)
        |> Map.merge(flexible_defs)
        |> hoist_media()
    }
    |> put_id(Keyword.get(opts, :base_url))
    |> put_root(root_refs)
  end

  # -- Flexible fields (#2282) -------------------------------------------------
  #
  # A flexible field's items are one of its item types, told apart by `_type`.
  # `base_custom_field_schema/2` writes them inline (a marked `oneOf` under the
  # field's `items`); this pass lifts each such union, and each of its members,
  # into `$defs` and leaves a `$ref` behind, so a generated client gets one
  # named type per union and per item type instead of a copy per use.
  #
  # Def names are built from the path (`flex_<type>_<field>` for the union,
  # `…_<item type>` for a member, `…_<item type>_<sub-field>` for a nested
  # union) and are not injective: `a_b` beside `a` + `b_…` collide. A taken
  # name gets `_2`, `_3`, … in traversal order, which is deterministic (types in
  # order, fields by name, members in editor order). So a name is a label, not
  # an address: the union def carries `x-kiln-flexible` (`content_type`, `field`,
  # `path`) and no emitter parses a name. The `flex_` prefix is reserved for
  # these (`KilnCMS.SchemaExport.Walk`).
  @flex_union_marker "x-kiln-flexible-union"

  defp hoist_flexible(described) do
    {content, state} =
      Enum.map_reduce(described, %{defs: %{}, taken: MapSet.new()}, fn {ct, schema}, state ->
        type = to_string(ct.type)

        {schema, state} =
          case get_in(schema, ["properties", "custom_fields", "properties"]) do
            %{} = properties ->
              {properties, state} = hoist_properties(properties, type, [], state)
              {put_in(schema, ["properties", "custom_fields", "properties"], properties), state}

            _none ->
              {schema, state}
          end

        {{content_def_name(ct.type), schema}, state}
      end)

    {Map.new(content), state.defs}
  end

  # Sorted by key so the names do not depend on map order.
  defp hoist_properties(properties, type, path, state) do
    properties
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_reduce(state, fn {key, schema}, state ->
      {schema, state} = hoist_field(schema, type, path ++ [key], state)
      {{key, schema}, state}
    end)
    |> then(fn {pairs, state} -> {Map.new(pairs), state} end)
  end

  defp hoist_field(
         %{"items" => %{@flex_union_marker => true} = union} = schema,
         type,
         path,
         state
       ) do
    {name, state} = flex_name(type, path, state)
    members = Map.fetch!(union, "oneOf")

    {refs, state} =
      Enum.map_reduce(members, state, fn member, state ->
        tag = get_in(member, ["properties", "_type", "const"])
        member_path = path ++ [tag]
        {member_name, state} = flex_name(type, member_path, state)

        {member, state} = hoist_member(member, type, member_path, state)
        {%{"$ref" => "#/$defs/" <> member_name}, put_def(state, member_name, member)}
      end)

    def = %{
      "description" =>
        "One item of the flexible field `#{List.last(path)}` of `#{type}`, told apart by " <>
          "`_type`. An item whose type has since been removed can still appear in an older " <>
          "revision or a point-in-time read (`?as_of=`): treat an unrecognized `_type` as " <>
          "an unknown item.",
      "oneOf" => refs,
      "discriminator" => %{"propertyName" => "_type"},
      "x-kiln-flexible" => %{
        "content_type" => type,
        "field" => hd(path),
        "path" => path
      }
    }

    {Map.put(schema, "items", %{"$ref" => "#/$defs/" <> name}), put_def(state, name, def)}
  end

  defp hoist_field(schema, _type, _path, state), do: {schema, state}

  # A member's sub-fields (and its settings') may be flexible fields of their
  # own: their unions are hoisted under the member's path.
  defp hoist_member(member, type, path, state) do
    {properties, state} =
      member
      |> Map.fetch!("properties")
      |> Map.delete("_settings")
      |> hoist_properties(type, path, state)

    {settings, state} =
      case get_in(member, ["properties", "_settings"]) do
        %{"properties" => settings} = holder ->
          {settings, state} = hoist_properties(settings, type, path, state)
          {Map.put(holder, "properties", settings), state}

        _none ->
          {nil, state}
      end

    properties = if settings, do: Map.put(properties, "_settings", settings), else: properties
    {Map.put(member, "properties", properties), state}
  end

  defp flex_name(type, path, state) do
    base =
      "flex_" <> Enum.map_join([type | path], "_", &String.replace(&1, ~r/[^A-Za-z0-9_]/, "_"))

    name =
      if base in state.taken do
        Stream.iterate(2, &(&1 + 1))
        |> Stream.map(&"#{base}_#{&1}")
        |> Enum.find(&(&1 not in state.taken))
      else
        base
      end

    {name, %{state | taken: MapSet.put(state.taken, name)}}
  end

  defp put_def(state, name, schema), do: %{state | defs: Map.put(state.defs, name, schema)}

  @media_def "media_snapshot"

  # `Media.Snapshot`'s shape is one thing in delivery — a `:media` field, a
  # gallery's items, an `image` block's and each gallery image's `media` — so
  # it is one `$defs` entry, and a generated client gets one type for it
  # rather than a copy per place it appears.
  #
  # Hoisted here, over the assembled `$defs`, rather than at each source: the
  # block schemas come from `Kiln.Block.JsonSchema.defs/1`, which the block
  # conformance suite and `mix kiln.plugins.doctor` validate on their own,
  # without this document — a `$ref` there would dangle.
  #
  # A nullable use is `anyOf: [$ref, null]` (2020-12 has no nullable `$ref`),
  # with the `["object", "null"]` type list kept beside it. A generator that
  # does not read `anyOf` — `kiln-types` before it learned to — then falls
  # back to a loose but true `Record<string, unknown> | null`, where a
  # `oneOf` with a null member would have broken its output.
  defp hoist_media(defs) do
    {defs, hoisted?} =
      Enum.map_reduce(defs, false, fn {name, schema}, acc ->
        {schema, found?} = hoist(schema)
        {{name, schema}, acc or found?}
      end)

    defs = Map.new(defs)
    if hoisted?, do: Map.put(defs, @media_def, Media.Snapshot.json_schema()), else: defs
  end

  defp hoist(%{} = schema) do
    if media_snapshot?(schema) do
      {media_ref(schema), true}
    else
      Enum.map_reduce(schema, false, fn {key, value}, acc ->
        {value, found?} = hoist(value)
        {{key, value}, acc or found?}
      end)
      |> then(fn {pairs, found?} -> {Map.new(pairs), found?} end)
    end
  end

  defp hoist(list) when is_list(list) do
    Enum.map_reduce(list, false, fn value, acc ->
      {value, found?} = hoist(value)
      {value, acc or found?}
    end)
  end

  defp hoist(other), do: {other, false}

  @snapshot_shape_keys ~w(properties required additionalProperties)

  defp media_snapshot?(schema) do
    Map.has_key?(schema, "properties") and
      Map.take(schema, @snapshot_shape_keys) ==
        Map.take(Media.Snapshot.json_schema(), @snapshot_shape_keys)
  end

  defp media_ref(schema) do
    ref = %{"$ref" => "#/$defs/#{@media_def}"}

    base =
      if Map.get(schema, "type") == ["object", "null"],
        do: %{"anyOf" => [ref, %{"type" => "null"}], "type" => ["object", "null"]},
        else: ref

    case Map.fetch(schema, "description") do
      {:ok, description} -> Map.put(base, "description", description)
      :error -> base
    end
  end

  # What `json_schema/1` resolves before it formats anything: the block modules,
  # and the content types with their custom-field definitions loaded.
  defp model(opts) do
    org_id = Keyword.get_lazy(opts, :org_id, &KilnCMS.Accounts.default_org_id/0)
    types = Keyword.get(opts, :types)

    content_types =
      if Keyword.get(opts, :blocks_only, false) do
        # Still validate the names. `--blocks-only --type typo` would otherwise
        # write a silently-wrong artifact, and the endpoint would answer 200 to
        # `?blocks=only&type=nope` while documenting that unknown names are 400.
        if types, do: resolve_types(org_id, types)
        []
      else
        org_id |> resolve_types(types) |> Enum.map(&describe(&1, org_id))
      end

    %{
      org_id: org_id,
      block_modules:
        opts |> Keyword.get_lazy(:blocks, &KilnCMS.Blocks.modules/0) |> JsonSchema.block_modules(),
      content_types: content_types
    }
  end

  @doc "The `$defs` key for a content type (`:post` → `content_post`)."
  @spec content_def_name(atom() | String.t()) :: String.t()
  def content_def_name(type), do: "content_" <> String.replace(to_string(type), "-", "_")

  # ── content types ───────────────────────────────────────────────────────────

  defp resolve_types(org_id, nil), do: ContentTypes.all() ++ ContentTypes.dynamic_all(org_id)

  defp resolve_types(org_id, names) do
    all = resolve_types(org_id, nil)
    index = Map.new(all, &{to_string(&1.type), &1})

    # Deduplicated, and that is correctness rather than tidiness: `content_defs`
    # is a map and collapses a repeat, but the root `oneOf` is a list and does
    # not — and `oneOf` means *exactly one*, so `?type=post,post` would publish
    # a document that rejects every post it describes. Deduping also caps the
    # per-name `field_definitions` read, which an unbounded `?type=` list would
    # otherwise multiply into one query per repetition on a public endpoint.
    wanted = names |> Enum.map(&to_string/1) |> Enum.uniq()

    case Enum.reject(wanted, &Map.has_key?(index, &1)) do
      [] ->
        # Preserve the caller's order, so `--type post,page` reads back that way.
        Enum.map(wanted, &Map.fetch!(index, &1))

      unknown ->
        raise ArgumentError,
              "unknown content type(s): #{Enum.join(unknown, ", ")}. " <>
                "Known: #{Enum.map_join(all, ", ", &to_string(&1.type))}"
    end
  end

  # Definitions are registry metadata for a type the caller already named, and
  # the export runs outside any actor's session (a mix task has none), so the
  # read runs as `system/0` under the export's own org — the same posture
  # firing takes in `KilnCMS.Firing.CustomFields`. It fails closed (#1659): a
  # refused read would filter to `[]` and publish a schema with every custom
  # field missing, which a typed client would then build against.
  defp describe(%{source: :dynamic, definition: definition} = ct, org_id) do
    ct
    |> Map.put(
      :field_definitions,
      definition.id
      |> CMS.field_definitions_for_definition!(
        actor: system(),
        authorize_with: :error,
        tenant: org_id
      )
      |> put_live_selection(org_id)
    )
    |> put_section_displays(
      CMS.field_sections_for_definition!(definition.id,
        actor: system(),
        authorize_with: :error,
        tenant: org_id
      )
    )
    |> put_reverse(org_id)
  end

  defp describe(%{type: type} = ct, org_id) do
    ct
    |> Map.put(
      :field_definitions,
      type
      |> CMS.field_definitions_for!(actor: system(), authorize_with: :error, tenant: org_id)
      |> put_live_selection(org_id)
    )
    |> put_section_displays(
      CMS.field_sections_for!(type, actor: system(), authorize_with: :error, tenant: org_id)
    )
    |> put_reverse(org_id)
  end

  # A reference's `selection` is reported as it would still be evaluated:
  # without the conditions whose type, field, tag or category is gone
  # (`ReferenceSelection.live/3`). Nothing is read for a field without one.
  defp put_live_selection(definitions, org_id) do
    Enum.map(definitions, fn
      %{field_type: :reference, selection: %{} = selection} = definition ->
        targets = FieldDefinition.reference_targets(definition)
        %{definition | selection: ReferenceSelection.live(selection, targets, org_id)}

      definition ->
        definition
    end)
  end

  # How each section of the type is laid out (#2280), by name — only the ones
  # that are not the default accordion, which is all the export reports. A
  # display this release does not know (#3293) is laid out as an accordion
  # here, so it is not reported either.
  defp put_section_displays(ct, sections) do
    displays =
      for section <- sections,
          display = KilnCMS.CMS.FieldSection.display_of(section),
          display != :accordion,
          into: %{} do
        {section.name, to_string(display)}
      end

    Map.put(ct, :section_displays, displays)
  end

  # The reverse fields records of this type show (R4): the other side of
  # every reference that may point here and names it.
  defp put_reverse(ct, org_id),
    do: Map.put(ct, :reverse_fields, ReverseFields.for_type(ct.type, org_id))

  defp content_schema(ct, opts) do
    graphql? = Keyword.get(opts, :graphql, false)

    ct
    |> base_content_schema()
    |> put_graphql_kinds(ct, graphql?)
    |> put_inherited_fields(ct)
    |> put_plain_fields(ct)
    |> put_portable_fields(ct)
    |> put_reverse_fields(Map.get(ct, :reverse_fields, []))
  end

  # Annotations for the GraphQL emitter (#2290), only on request so the default
  # document stays byte-identical. A private field is not in `properties`, so it
  # cannot gain a kind here either.
  defp put_graphql_kinds(schema, _ct, false), do: schema

  defp put_graphql_kinds(schema, ct, true) do
    kinds =
      ct.field_definitions
      |> Enum.reject(&(Map.get(&1, :private) == true))
      |> Map.new(&{&1.name, &1})

    schema
    |> update_in(["properties", "custom_fields", "properties"], fn properties ->
      Map.new(properties, fn {name, property} ->
        definition = Map.fetch!(kinds, name)

        {name,
         property
         |> Map.put("x-kiln-graphql-kind", graphql_kind(definition))
         |> put_graphql_inner_kinds(definition)}
      end)
    end)
    |> Map.put("x-kiln-graphql", graphql_target(ct))
  end

  defp graphql_kind(definition),
    do: definition |> KilnCMS.CMS.FieldKind.kind_for() |> Atom.to_string()

  # What is inside a value that is not a scalar, so the generated selection can
  # name the kinds the field can hold and no others (#3346): a list's item kind,
  # and the kinds of a group's sub-fields. A flexible field reports its item
  # types together, its setting sub-fields apart from the rest. Every definition
  # here is one the document already describes: no private field reaches it.
  defp put_graphql_inner_kinds(property, definition) do
    property
    |> then(fn property ->
      if definition.multiple,
        do: Map.put(property, "x-kiln-graphql-item-kind", graphql_item_kind(definition)),
        else: property
    end)
    |> put_graphql_sub_kinds(definition)
  end

  defp put_graphql_sub_kinds(property, %{field_type: :group} = definition) do
    Map.put(
      property,
      "x-kiln-graphql-sub-kinds",
      graphql_kinds(FieldDefinition.group_fields(definition))
    )
  end

  defp put_graphql_sub_kinds(property, %{field_type: :flexible} = definition) do
    {settings, content} =
      definition
      |> item_types_of()
      |> Enum.flat_map(&FieldDefinition.group_fields/1)
      |> Enum.split_with(& &1.item_setting)

    property
    |> Map.put("x-kiln-graphql-sub-kinds", graphql_kinds(content))
    |> Map.put("x-kiln-graphql-setting-kinds", graphql_kinds(settings))
  end

  defp put_graphql_sub_kinds(property, _definition), do: property

  defp graphql_kinds(definitions),
    do: definitions |> Enum.map(&graphql_kind/1) |> Enum.uniq() |> Enum.sort()

  defp graphql_item_kind(definition),
    do: definition |> KilnCMS.CMS.FieldKind.item_kind_for() |> Atom.to_string()

  defp graphql_target(%{source: :dynamic} = ct),
    do: %{"type" => "Entry", "type_name" => to_string(ct.type)}

  defp graphql_target(%{resource: resource}) do
    %{
      "type" =>
        resource |> AshGraphql.Resource.Info.type() |> Atom.to_string() |> Macro.camelize()
    }
  end

  # Reverse fields (R4) are not part of the fired document — the connection
  # is the source's value — so they are an annotation, not a property: what a
  # consumer can ask `referencedBy(inverse:)` (GraphQL) for, and which
  # reference field on which source type each one mirrors.
  defp put_reverse_fields(schema, []), do: schema

  defp put_reverse_fields(schema, reverse_fields) do
    Map.put(
      schema,
      "x-kiln-reverse-fields",
      Enum.map(reverse_fields, fn reverse ->
        %{
          "name" => reverse.name,
          "label" => reverse.label,
          "field" => reverse.field,
          "source_type" => reverse.source_type
        }
      end)
    )
  end

  # Field-level localization (#1327): a type that can inherit a value along
  # the locale fallback chain fires an `inherited_fields` key naming what it
  # filled. Optional — it is present only when something was inherited — and
  # declared only on such a type, so every other type's schema is unchanged.
  defp put_inherited_fields(schema, ct) do
    if KilnCMS.I18n.FieldLocalization.inherits?(ct.resource, ct.field_definitions) do
      put_in(schema, ["properties", "inherited_fields"], %{
        "type" => "object",
        "description" =>
          "Which `:fallback` fields this variant left empty and inherited along the " <>
            "site's locale fallback chain, and from which locale: `custom_fields` and " <>
            "`blocks` (by block `_id`) nest, a record attribute maps straight to a " <>
            "locale. Present only when something was inherited.",
        "additionalProperties" => true
      })
    else
      schema
    end
  end

  # `deliver_plain` `:text` fields fire a `custom_fields_plain` sibling of
  # `custom_fields` (`KilnCMS.CMS.PlainFields`): one key per flagged field,
  # the value with its markup stripped. **Closed**, unlike `custom_fields` —
  # it is projected from the current definitions on every fire, a
  # point-in-time read included. Not `required`: an artifact fired before
  # the flag was set lacks it until the re-fire the flip enqueues lands.
  # Declared only on a type that flags a field, so every other type's schema
  # is unchanged.
  defp put_plain_fields(schema, ct) do
    case KilnCMS.CMS.PlainFields.names(ct.field_definitions) do
      [] ->
        schema

      names ->
        put_in(schema, ["properties", "custom_fields_plain"], %{
          "type" => "object",
          "description" =>
            "Plain-text renditions of the `:text` custom fields marked `deliver_plain`: " <>
              "the stored value with its HTML tags removed, entities decoded and " <>
              "whitespace collapsed (to one line, unless the field keeps its breaks). " <>
              "`null` where the record holds no value.",
          "properties" => Map.new(names, &{&1, plain_field_schema(&1, ct.field_definitions)}),
          "additionalProperties" => false
        })
    end
  end

  # A field that keeps its breaks (`plain_breaks`) says so: the value is
  # still a string, but `"\n\n"` separates its paragraphs and `"\n"` its
  # lines, which a client may want to render rather than collapse.
  defp plain_field_schema(name, definitions) do
    if Enum.any?(definitions, &(&1.name == name and Map.get(&1, :plain_breaks) == true)),
      do: %{
        "type" => ["string", "null"],
        "description" =>
          "Keeps the value's breaks: a blank line between paragraphs, a newline per line break and list item.",
        "x-kiln-plain-breaks" => true
      },
      else: %{"type" => ["string", "null"]}
  end

  # `deliver_portable` rich `:text` fields fire a `custom_fields_portable`
  # sibling (`KilnCMS.CMS.PortableFields`), closed and optional for the
  # reasons above. Each value is the type a `:rich_text` block field has —
  # an array of the shared `#/$defs/portable_text_block`, by `$ref` — so the
  # `.d.ts` (and every other emitter) types a field's prose and a block's
  # body as one thing.
  defp put_portable_fields(schema, ct) do
    case KilnCMS.CMS.PortableFields.names(ct.field_definitions) do
      [] ->
        schema

      names ->
        put_in(schema, ["properties", "custom_fields_portable"], %{
          "type" => "object",
          "description" =>
            "Portable Text renditions of the rich `:text` custom fields marked " <>
              "`deliver_portable`: the stored HTML as the same block tree a `rich_text` " <>
              "block's `body` holds. `null` where the record holds no value.",
          "properties" => Map.new(names, &{&1, JsonSchema.type_schema(:rich_text)}),
          "additionalProperties" => false
        })
    end
  end

  defp base_content_schema(ct) do
    %{
      "type" => "object",
      "title" => document_title(ct.type),
      "description" => "A published `#{ct.label}` as fired to the `:json` surface.",
      "x-kiln-content-type" => to_string(ct.type),
      "x-kiln-content-type-source" => to_string(ct.source),
      "properties" => %{
        "id" => %{"type" => "string", "format" => "uuid"},
        "type" => %{"const" => to_string(ct.type)},
        "title" => %{"type" => ["string", "null"]},
        "slug" => %{"type" => ["string", "null"]},
        "locale" => %{"type" => ["string", "null"]},
        "custom_fields" =>
          custom_fields_schema(ct.field_definitions, Map.get(ct, :section_displays, %{})),
        "blocks" => %{"type" => "array", "items" => JsonSchema.block_ref()},
        # Optional: present only when the document sets a robots flag (#2256).
        "robots" => %{
          "type" => "object",
          "description" =>
            "The document's robots flags. Absent when neither is set; absent means both false.",
          "properties" => %{
            "noindex" => %{"type" => "boolean"},
            "nofollow" => %{"type" => "boolean"}
          },
          "required" => ["noindex", "nofollow"],
          "additionalProperties" => false
        },
        # Optional (#2258): an artifact fired before format_version 4 lacks it
        # until it is re-fired, so a consumer must not count on it.
        "social" => %{
          "type" => "object",
          "description" =>
            "The document's link-preview fields, for Open Graph and X (Twitter) card " <>
              "tags: the effective SEO title (else the title), the effective SEO " <>
              "description and the SEO image as an absolute URL. `description` and " <>
              "`image` are absent when there is none. Site-level values (card type, " <>
              "the site's X account, the brand's fallback image) are not included.",
          "properties" => %{
            "title" => %{"type" => ["string", "null"]},
            "description" => %{"type" => "string"},
            "image" => %{"type" => "string"}
          },
          "required" => ["title"],
          "additionalProperties" => false
        },
        # Optional (#3951): an artifact fired before format_version 5 lacks it
        # until it is re-fired, and a point-in-time read never has it.
        "updated_at" => %{
          "type" => "string",
          "format" => "date-time",
          "description" =>
            "When the document was last written, in the webhook payload's `updated_at` " <>
              "format. It can be later than the last webhook's value, so compare with " <>
              "\"at or after\", never equality. Not a content revision: it can move " <>
              "without the content changing, and the body can change without it moving " <>
              "(an embedded fragment, a computed field, a setting); use the ETag to " <>
              "detect a changed body. Absent on a point-in-time read (`?as_of=`) and on " <>
              "an artifact fired before format version 5."
        }
      },
      "required" => ["blocks", "custom_fields", "id", "locale", "slug", "title", "type"],
      "additionalProperties" => false
    }
  end

  # **Open**, though firing's own path is closed. `Firing.CustomFields.resolve/3`
  # projects onto the current definitions with a `Map.take` — but only on its
  # `recompute?: true` branch. Point-in-time delivery fires
  # `custom_fields: :as_stored`, which keeps the keys of the day, and `?as_of=`
  # is served from the very route this schema describes. So a field renamed last
  # month reaches a historical read under its old name, and a closed object
  # would make that legitimately-published document validate against nothing.
  #
  # Nothing is `required`, including definitions marked required. A definition
  # added after existing content was last saved has no stored value, and firing
  # does not invent one — so "required" describes the editor, not the payload.
  #
  # A private field (#2044) is not described at all: it is never in a
  # delivered payload (`KilnCMS.CMS.PrivateFields`), and this schema is public.
  defp custom_fields_schema(definitions, section_displays) do
    definitions = Enum.reject(definitions, &(Map.get(&1, :private) == true))

    %{
      "type" => "object",
      "description" =>
        "Admin-defined custom fields (`KilnCMS.CMS.FieldDefinition`). Open: a " <>
          "point-in-time read (`?as_of=`) serves the values stored at that " <>
          "instant under the names their fields had then. A field removed " <>
          "since is left out.",
      "properties" => Map.new(definitions, &{&1.name, custom_field_schema(&1, section_displays)}),
      "additionalProperties" => true
    }
  end

  # A link field or group sub-field has no section, so it reads no layout.
  defp custom_field_schema(definition, section_displays \\ %{}) do
    definition
    |> value_schema()
    |> put_constraints(definition)
    |> put_target_types(definition)
    |> put_target_rules(definition)
    |> put_inverse(definition)
    |> put_link_fields(definition)
    |> put_localization(FieldDefinition.localization_of(definition))
    |> put_section(Map.get(definition, :section), section_displays)
    |> put_width(FieldDefinition.width_of(definition))
    |> put_widget(definition)
    |> put_number_options(definition)
  end

  # A field's value constraints (#2276) as annotations, not as JSON Schema's
  # `minimum`/`maxLength`/`pattern` — for the reason the item bounds are: they
  # govern what a *write* accepts, and a value stored before a constraint was
  # added or tightened may fall outside it, so as assertions they would fail
  # legitimately-published documents. `x-kiln-unique` is the flag as set; the
  # check runs on write only. On a `multiple` string field the text
  # constraints apply to each item. The editor-facing `pattern_message` is
  # not exported.
  @constraint_annotations [
    {"min", "x-kiln-minimum"},
    {"max", "x-kiln-maximum"},
    {"min_length", "x-kiln-min-length"},
    {"max_length", "x-kiln-max-length"},
    {"pattern", "x-kiln-pattern"}
  ]

  defp put_constraints(schema, definition) do
    validation = KilnCMS.CMS.FieldConstraints.normalize(Map.get(definition, :validation))

    schema =
      Enum.reduce(@constraint_annotations, schema, fn {key, annotation}, acc ->
        put_bound(acc, annotation, validation[key])
      end)

    schema =
      if validation["unique"] == true, do: Map.put(schema, "x-kiln-unique", true), else: schema

    # A color field's palette and a JSON field's schema (#2434): annotations
    # for the same reason (they govern writes). The schema is the admin's
    # draft 2020-12 document, whole and local (no remote references).
    schema
    |> put_bound("x-kiln-palette", palette_of(definition))
    |> put_bound("x-kiln-json-schema", json_schema_of(validation))
  end

  defp palette_of(%{field_type: :color} = definition) do
    case KilnCMS.CMS.FieldTypes.Color.palette(definition) do
      [] -> nil
      palette -> palette
    end
  end

  defp palette_of(_definition), do: nil

  defp json_schema_of(%{"json_schema" => %{} = schema}) when schema != %{}, do: schema
  defp json_schema_of(_validation), do: nil

  # A number's editor options (#2432), for a client building its own input:
  # `x-kiln-step` (the HTML step), `x-kiln-prefix` and `x-kiln-suffix`, each
  # absent while unset. Annotations like the constraints, not assertions:
  # the step is never enforced on write. On a `multiple` number they describe
  # each item.
  defp put_number_options(schema, definition) do
    schema
    |> put_bound("x-kiln-step", Map.get(definition, :step))
    |> put_text("x-kiln-prefix", Map.get(definition, :prefix))
    |> put_text("x-kiln-suffix", Map.get(definition, :suffix))
  end

  defp put_text(schema, _key, text) when text in [nil, ""], do: schema
  defp put_text(schema, key, text), do: Map.put(schema, key, text)

  # A reference's link fields (R3): each connection's snapshot carries their
  # values under `"link"`, typed like any custom field and open like the
  # snapshot itself. `x-kiln-link-fields` names them in editor order. A
  # connection that holds no link value has no `"link"` key, so it is never
  # required.
  defp put_link_fields(schema, %{field_type: :reference} = definition) do
    case FieldDefinition.link_fields(definition) do
      [] ->
        schema

      links ->
        link = %{
          "type" => "object",
          "description" => "Data on this connection (the reference field's link fields).",
          "properties" => Map.new(links, &{&1.name, custom_field_schema(&1)}),
          "additionalProperties" => true
        }

        schema
        |> put_snapshot_link(link)
        |> Map.put("x-kiln-link-fields", Enum.map(links, & &1.name))
    end
  end

  defp put_link_fields(schema, _definition), do: schema

  defp put_snapshot_link(%{"items" => item} = schema, link),
    do: Map.put(schema, "items", put_in(item, ["properties", "link"], link))

  # A single reference's snapshot is spelled out once it carries link data,
  # so a consumer typing `link` keeps `id` and `type` too.
  defp put_snapshot_link(schema, link) do
    schema
    |> Map.merge(Map.delete(reference_item_schema(), "type"))
    |> put_in(["properties", "link"], link)
  end

  # The content types a `:reference` field may point at (R2), whichever option
  # names them — one `target_type` or several `target_types` — so a consumer
  # reads one key either way and can tell which types a value's `"type"` may
  # name. An annotation, not an `enum` on that `"type"`, for the reason
  # `:select` exports none: narrowing the list leaves stored values naming a
  # type it no longer holds.
  defp put_target_types(schema, %{field_type: :reference} = definition) do
    case FieldDefinition.reference_targets(definition) do
      [] -> schema
      types -> Map.put(schema, "x-kiln-target-types", types)
    end
  end

  defp put_target_types(schema, _definition), do: schema

  # A reference's target-side options: `max_sources` (R1b), how many records
  # may connect to one target through the field, a non-default
  # `on_target_delete` (R5), what purging a target does to its connections, and
  # its `selection` (#2285), which records a write may add — the live part
  # only (`put_live_selection/2`), tag and category as ids.
  # Annotations for the reason the item bounds are: they govern writes and
  # purges, and tightening the cap leaves stored connections alone.
  # A delete rule a newer release wrote (#3890) is exported as what it does
  # here, `restrict`.
  defp put_target_rules(schema, %{field_type: :reference} = definition) do
    schema
    |> put_bound("x-kiln-max-sources", Map.get(definition, :max_sources))
    |> put_bound(
      "x-kiln-on-target-delete",
      delete_rule(FieldDefinition.target_delete_of(definition))
    )
    |> put_bound("x-kiln-selection", Map.get(definition, :selection))
    |> put_edit_inline(definition)
  end

  defp put_target_rules(schema, _definition), do: schema

  # `x-kiln-edit-inline` (#2283): the editor shows each connected record as an
  # expandable card. An annotation for a client building its own editor, like
  # `x-kiln-widget`; present only when on, and never a type change.
  defp put_edit_inline(schema, %{edit_inline: true}),
    do: Map.put(schema, "x-kiln-edit-inline", true)

  defp put_edit_inline(schema, _definition), do: schema

  defp delete_rule(rule) when rule in [:clear, :restrict], do: to_string(rule)
  defp delete_rule(_keep), do: nil

  # What a reference's targets call it (R4): the reverse field each target
  # shows, by the name `referencedBy(inverse:)` takes.
  defp put_inverse(schema, %{field_type: :reference, inverse_name: name} = definition)
       when is_binary(name),
       do:
         Map.put(schema, "x-kiln-inverse", %{"name" => name, "label" => definition.inverse_label})

  defp put_inverse(schema, _definition), do: schema

  # Field-level localization (#1327), as `Kiln.Block.JsonSchema` annotates a
  # block field: absent for the default, `:localized`.
  defp put_localization(schema, mode) when mode in [:shared, :fallback],
    do: Map.put(schema, "x-kiln-localization", to_string(mode))

  defp put_localization(schema, _mode), do: schema

  # The editor heading a field is filed under, for a client that builds its
  # own form from the schema (absent when the field has none).
  # With `x-kiln-section-display` beside it when that section is laid out as
  # a `fieldset` or a `tab` (#2280); absent for the default accordion.
  defp put_section(schema, section, displays) when is_binary(section) do
    schema = Map.put(schema, "x-kiln-section", section)

    case Map.fetch(displays, section) do
      {:ok, display} -> Map.put(schema, "x-kiln-section-display", display)
      :error -> schema
    end
  end

  defp put_section(schema, _none, _displays), do: schema

  # How much of its section's row the field's input takes in the editor
  # (#2280): absent for the default, the whole row.
  defp put_width(schema, width) when width in [:half, :third],
    do: Map.put(schema, "x-kiln-width", to_string(width))

  defp put_width(schema, _full), do: schema

  # The editor input a field was set to (#2284), for a client building its
  # own form: absent while the field uses its type's default. Only while the
  # field still offers it (`FieldWidgets.resolve/1`): a stored name a plugin
  # has since dropped is never advertised, and the editor falls back to the
  # default, which absence already says.
  defp put_widget(schema, definition) do
    case Map.get(definition, :widget) do
      widget when is_binary(widget) ->
        if FieldWidgets.resolve(definition) == widget,
          do: Map.put(schema, "x-kiln-widget", widget),
          else: schema

      _default ->
        schema
    end
  end

  # A held list (#2680, `FieldDefinition.held_list?/1`): a list field whose
  # type no longer takes lists. Its records still hold arrays, served as
  # stored, so it is described as one — with unconstrained items, since what
  # was stored need not match the type's single-value schema today — and
  # `readOnly`, as a write that changes it is refused.
  defp value_schema(definition) do
    if FieldDefinition.held_list?(definition) do
      %{
        "type" => ["array", "null"],
        "items" => %{},
        "readOnly" => true,
        "description" =>
          "The items as stored. Read-only: the field's type no longer takes a list."
      }
    else
      base_custom_field_schema(definition.field_type, definition)
    end
  end

  # A typed list (`multiple` `:integer`, `:date`, `:email`, a plugin type that
  # takes lists — #2289, #2680): an array whose items are the single field's
  # schema without its `null` (`list_item_schema/1`), so an item keeps the
  # `format`/`pattern` the single value carries. Core numbers keep repeats,
  # and a plugin type keeps them unless its `unique_items?/0` says otherwise;
  # `uniqueItems` marks the lists that drop them.
  defp base_custom_field_schema(type, %{multiple: true} = d) when type in @typed_lists do
    item =
      type
      |> base_custom_field_schema(Map.put(d, :multiple, false))
      |> list_item_schema()

    %{
      "type" => ["array", "null"],
      "items" => item,
      "description" => "The items, in the order the editor arranged them."
    }
    |> put_unique_items(ScalarLists.distinct?(type))
    |> put_item_bounds(d)
  end

  defp base_custom_field_schema(:integer, _d), do: %{"type" => ["integer", "null"]}
  defp base_custom_field_schema(:float, _d), do: %{"type" => ["number", "null"]}
  defp base_custom_field_schema(:boolean, _d), do: %{"type" => ["boolean", "null"]}

  defp base_custom_field_schema(:date, _d),
    do: %{"type" => ["string", "null"], "format" => "date"}

  defp base_custom_field_schema(:datetime, _d),
    do: %{"type" => ["string", "null"], "format" => "date-time"}

  defp base_custom_field_schema(:url, _d), do: %{"type" => ["string", "null"], "format" => "uri"}

  # Deliberately **not** an `enum` of the definition's options, for two
  # independent reasons. It would be wrong: `ApplyCustomFields` keeps an
  # untouched key as-is and firing never re-coerces, so narrowing or renaming an
  # option leaves every already-published document carrying a value outside the
  # new list — and an `enum` alongside `["string", "null"]` also forbids the
  # `null` that same type admits. And it would disclose: the option list is
  # admin-authored editorial vocabulary, which this endpoint has no reason to
  # publish anonymously.
  #
  # A multiple select is a list of those strings, in the editor's order — the
  # same stance on `enum`, and doubly so with `allow_custom`.
  defp base_custom_field_schema(:select, %{multiple: true} = d) do
    %{
      "type" => ["array", "null"],
      "items" => %{"type" => "string"},
      "uniqueItems" => true,
      "description" => "The chosen terms, in the order the editor arranged them."
    }
    |> put_item_bounds(d)
  end

  defp base_custom_field_schema(:select, _d), do: %{"type" => ["string", "null"]}

  # The item shape is `Media.Snapshot`'s — the same one an `image` block's
  # `"media"` key carries, so one decoder reads both.
  defp base_custom_field_schema(:media, %{multiple: true} = d) do
    %{
      "type" => ["array", "null"],
      "items" => KilnCMS.Media.Snapshot.json_schema(),
      "description" => "Snapshots of the picked media items, in gallery order."
    }
    |> put_item_bounds(d)
  end

  defp base_custom_field_schema(:media, _d) do
    KilnCMS.Media.Snapshot.json_schema()
    |> Map.put("type", ["object", "null"])
    |> Map.put("description", "Snapshot of the picked media item.")
  end

  # A list of references: the snapshots in the editor's order. The item shape
  # is spelled out (and open, so a later addition such as link data is not a
  # breaking change for a validating consumer).
  defp base_custom_field_schema(:reference, %{multiple: true} = d) do
    %{
      "type" => ["array", "null"],
      "items" => reference_item_schema(),
      "description" =>
        "Write-time snapshots of the referenced records, in the order the editor arranged them."
    }
    |> put_item_bounds(d)
  end

  defp base_custom_field_schema(:reference, _d) do
    %{
      "type" => ["object", "null"],
      "description" => "Write-time snapshot of a referenced record."
    }
  end

  # A group: one object keyed by its sub-fields, or a list of them when it
  # holds repeating rows. **Closed**, unlike the custom-field map around it:
  # a write refuses any key no sub-field declares, and `SyncFieldValues`
  # moves or purges a key when its sub-field is renamed or deleted, so no
  # stored row carries one. Nothing is `required`, for the reason no custom
  # field is — a sub-field added later has no value in older rows.
  # `x-kiln-sub-fields` names them in editor order.
  defp base_custom_field_schema(:group, %{multiple: true} = d) do
    %{
      "type" => ["array", "null"],
      "items" => group_row_schema(d),
      "description" => "Rows of this group, in the order the editor arranged them."
    }
    |> put_item_bounds(d)
    |> put_sub_field_names(d)
  end

  defp base_custom_field_schema(:group, d) do
    d
    |> group_row_schema()
    |> Map.update!("type", &[&1, "null"])
    |> put_sub_field_names(d)
  end

  # A flexible field (#2282): a list of items, each an object carrying its
  # `_id` and `_type` beside the keys of its item type. With item types the
  # items are an inline, marked `oneOf` that `hoist_flexible/1` lifts into
  # `$defs`; without any (a field not yet set up) they are generic objects.
  # The item types are rows of their own and are not listed as fields.
  defp base_custom_field_schema(:flexible, d) do
    items =
      case item_types_of(d) do
        [] -> %{"type" => "object"}
        types -> flex_union_schema(types)
      end

    %{
      "type" => ["array", "null"],
      "items" => items,
      "description" =>
        "Items of mixed types, in the order the editor arranged them. Each item names " <>
          "its type in `_type`."
    }
    |> put_item_bounds(d)
  end

  # A rich `:text` field (the default `format`) holds sanitized HTML; saying
  # so lets a client pick its renderer without guessing. A plain one is text.
  defp base_custom_field_schema(:text, d) do
    if FieldDefinition.rich_text?(d),
      do: %{"type" => ["string", "null"], "contentMediaType" => "text/html"},
      else: %{"type" => ["string", "null"]}
  end

  # A list of phrases (`multiple` `:string`): its items in the editor's order.
  defp base_custom_field_schema(:string, %{multiple: true} = d) do
    %{
      "type" => ["array", "null"],
      "items" => %{"type" => "string"},
      "uniqueItems" => true,
      "description" => "The items, in the order the editor arranged them."
    }
    |> put_item_bounds(d)
  end

  defp base_custom_field_schema(:string, _d), do: %{"type" => ["string", "null"]}

  # Everything else is a `Kiln.FieldType` — a built-in (geolocation, computed,
  # the event pair) or a plugin's. Ask the module: it may declare its delivered
  # JSON shape outright, and otherwise we infer one from its editor widget.
  defp base_custom_field_schema(type, definition) do
    case FieldTypes.get(type) do
      nil -> %{}
      module -> field_type_schema(module, definition)
    end
  end

  defp item_types_of(definition) do
    case Map.get(definition, :item_types) do
      types when is_list(types) -> types
      _not_loaded -> []
    end
  end

  # The inline union `hoist_flexible/1` lifts. A member is **closed**, for the
  # reason a group row is: a write refuses any key the item type does not
  # declare. Only `_id` and `_type` are required (a sub-field added later has
  # no value in older items), `_settings` is optional and exists only when the
  # item type has setting sub-fields. A per-type `max_items` is an annotation
  # on the member, never a `$ref` sibling.
  defp flex_union_schema(types) do
    %{
      @flex_union_marker => true,
      "oneOf" => Enum.map(types, &flex_member_schema/1),
      "discriminator" => %{"propertyName" => "_type"}
    }
  end

  defp flex_member_schema(type) do
    {settings, content} = Enum.split_with(FieldDefinition.group_fields(type), & &1.item_setting)

    properties =
      %{
        "_id" => %{"type" => "string", "format" => "uuid"},
        "_type" => %{"const" => type.name}
      }
      |> Map.merge(Map.new(content, &{&1.name, custom_field_schema(&1)}))
      |> then(fn properties ->
        if settings == [],
          do: properties,
          else: Map.put(properties, "_settings", flex_settings_schema(settings))
      end)

    %{
      "type" => "object",
      "description" => "An item of the `#{type.name}` type.",
      "properties" => properties,
      "required" => ["_id", "_type"],
      "additionalProperties" => false
    }
    |> put_bound("x-kiln-max-items", Map.get(type, :max_items))
  end

  defp flex_settings_schema(settings) do
    %{
      "type" => "object",
      "description" => "The item's settings, apart from its content.",
      "properties" => Map.new(settings, &{&1.name, custom_field_schema(&1)}),
      "additionalProperties" => false
    }
  end

  defp group_row_schema(definition) do
    %{
      "type" => "object",
      "properties" =>
        Map.new(FieldDefinition.group_fields(definition), &{&1.name, custom_field_schema(&1)}),
      "additionalProperties" => false
    }
  end

  defp put_sub_field_names(schema, definition),
    do:
      Map.put(
        schema,
        "x-kiln-sub-fields",
        Enum.map(FieldDefinition.group_fields(definition), & &1.name)
      )

  defp reference_item_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "format" => "uuid"},
        "type" => %{"type" => "string"},
        "slug" => %{"type" => ["string", "null"]},
        "title" => %{"type" => ["string", "null"]}
      },
      "required" => ["id", "type"],
      "additionalProperties" => true
    }
  end

  # `min_items` / `max_items` (a list field's bounds) as annotations, not as
  # JSON Schema's `minItems`/`maxItems` — for the reason `:select` exports no
  # `enum`: the bounds govern what a *write* accepts, and a value stored before
  # a bound was tightened (or served by `?as_of=`) may fall outside it, so as
  # assertions they would fail legitimately-published documents.
  defp put_item_bounds(schema, d) do
    schema
    |> put_bound("x-kiln-min-items", Map.get(d, :min_items))
    |> put_bound("x-kiln-max-items", Map.get(d, :max_items))
  end

  # One item of a typed list: the single field's schema without its `null`.
  # Total over what a plugin's `json_schema/1` may answer (#2680): a `"type"`
  # list loses `"null"` (one left is unwrapped, none drops the key), a lone
  # `"null"` type is dropped, and with no `"type"` an `anyOf`/`oneOf` loses its
  # `null` members (one left is inlined). Anything else is kept verbatim.
  @doc false
  @spec list_item_schema(map()) :: map()
  def list_item_schema(%{"type" => types} = schema) when is_list(types) do
    case List.delete(types, "null") do
      [] -> Map.delete(schema, "type")
      [only] -> Map.put(schema, "type", only)
      several -> Map.put(schema, "type", several)
    end
  end

  def list_item_schema(%{"type" => "null"} = schema), do: Map.delete(schema, "type")
  def list_item_schema(%{"type" => _type} = schema), do: schema

  def list_item_schema(schema) when is_map(schema) do
    case Enum.find(["anyOf", "oneOf"], &is_list(schema[&1])) do
      nil -> schema
      key -> without_null_members(schema, key)
    end
  end

  defp without_null_members(schema, key) do
    case Enum.reject(schema[key], &null_schema?/1) do
      [only] when is_map(only) -> schema |> Map.delete(key) |> Map.merge(only)
      members -> Map.put(schema, key, members)
    end
  end

  defp null_schema?(%{"type" => "null"} = member), do: map_size(member) == 1
  defp null_schema?(_member), do: false

  defp put_unique_items(schema, true), do: Map.put(schema, "uniqueItems", true)
  defp put_unique_items(schema, false), do: schema

  defp put_bound(schema, _key, nil), do: schema
  defp put_bound(schema, key, value), do: Map.put(schema, key, value)

  # `Code.ensure_loaded?` before every probe: `FieldTypes.get/1` returns a module
  # atom out of a compile-baked literal map and never loads it, so under
  # interactive mode (which is how `mix kiln.export.schema` runs) an untouched
  # field-type module answers `false` to `function_exported?` and silently
  # exports as a bare string instead of its real shape.
  defp field_type_schema(module, definition) do
    loaded? = Code.ensure_loaded?(module)

    cond do
      loaded? and function_exported?(module, :json_schema, 1) ->
        module.json_schema(definition)

      # Branch on the parts themselves, not on whether the callback exists:
      # `use Kiln.FieldType` defaults `input_parts/1` to `[]`, so every scalar
      # type exports the callback too and probing for it would type them all as
      # empty objects.
      loaded? and parts(module, definition) != [] ->
        composite_schema(module.input_parts(definition))

      true ->
        %{"type" => [input_json_type(module, loaded?), "null"]}
    end
  end

  @doc """
  `module`'s declared composite input parts for `definition`, or `[]` if it
  doesn't implement `c:Kiln.FieldType.input_parts/1`.

  Public for the same reason `html_input_json_type/1` is: so `mix
  kiln.plugins.doctor` (#937) can ask "is this composite, and what are its
  parts" the same way this module does, rather than reimplementing the guard.
  """
  @spec parts(module(), struct()) :: [Kiln.FieldType.input_part()]
  def parts(module, definition) do
    if function_exported?(module, :input_parts, 1), do: module.input_parts(definition), else: []
  end

  # No `required`: `input_part.required?` means "carries the *definition's*
  # required flag", which is an editor concern — the same reason nothing in
  # `custom_fields` is required at all.
  defp composite_schema(parts) do
    %{
      "type" => ["object", "null"],
      "properties" =>
        Map.new(parts, fn part ->
          {part.key, %{"type" => html_input_json_type(Map.get(part, :type, "text"))}}
        end)
    }
  end

  defp input_json_type(module, true) do
    if function_exported?(module, :input_type, 0),
      do: html_input_json_type(module.input_type()),
      else: "string"
  end

  defp input_json_type(_module, false), do: "string"

  @doc """
  The JSON type an HTML input type implies (`"number"` → `"number"`, etc).

  Public so `mix kiln.plugins.doctor` (#937) can compare a plugin field
  type's `cast/2` output against what its editor widget implies, rather than
  reimplementing this table.
  """
  @spec html_input_json_type(String.t()) :: String.t()
  def html_input_json_type("number"), do: "number"
  def html_input_json_type("range"), do: "number"
  def html_input_json_type("checkbox"), do: "boolean"
  def html_input_json_type(_), do: "string"

  # ── document assembly ───────────────────────────────────────────────────────

  defp put_id(document, nil), do: document

  # `String.trim_trailing`: `$id` is the base every relative `$ref` resolves
  # against, and `--base-url https://example.com/` would otherwise publish
  # `https://example.com//api/schema`.
  defp put_id(document, base_url),
    do: Map.put(document, "$id", String.trim_trailing(base_url, "/") <> "/api/schema")

  # A blocks-only export has no document to be `oneOf` — leaving an empty
  # `oneOf` in would produce a schema nothing can satisfy.
  defp put_root(document, []), do: document
  defp put_root(document, refs), do: Map.put(document, "oneOf", refs)

  defp document_title(type), do: JsonSchema.pascal(type) <> "Document"
end
