defmodule KilnCMS.SchemaExportTest do
  @moduledoc """
  The delivery schema export (#430).

  The half that cannot be a compile-time artifact: dynamic content types and
  custom fields are rows, per organization, so two sites on one deployment get
  two different documents. These tests are the reason the export takes an
  `org_id` at all.

  Not async: `ContentTypes.dynamic_all/1` reads across the table (its cache is
  off in tests for exactly this reason), so a shared sandbox is required.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.SchemaExport

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "sx-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp org(name) do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: name,
      slug: "#{name}-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp type_name, do: "widget#{System.unique_integer([:positive])}"

  setup do
    %{actor: admin(), org: org("sx")}
  end

  describe "document assembly" do
    test "the root is a oneOf over the content types, each addressable in $defs", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id)

      assert document["$schema"] == "https://json-schema.org/draft/2020-12/schema"

      refs = Enum.map(document["oneOf"], & &1["$ref"])
      assert "#/$defs/content_page" in refs
      assert "#/$defs/content_post" in refs

      for "#/$defs/" <> name <- refs, do: assert(Map.has_key?(document["$defs"], name))
    end

    test "a document schema mirrors the :json artifact's own keys", %{org: org} do
      page = SchemaExport.json_schema(org_id: org.id)["$defs"]["content_page"]

      # Exactly the keys `KilnCMS.Firing.Engine.compose/4` writes for `:json`,
      # plus the one optional key field-level localization adds (#1327):
      # `inherited_fields` is declared on a type that can inherit along the
      # locale fallback chain, and this suite registers a block with a
      # `localized: :fallback` field (the fixture plugin's `product_card`).
      assert page["properties"] |> Map.keys() |> Enum.sort() ==
               ~w(blocks custom_fields id inherited_fields locale robots slug social title type updated_at)

      assert Enum.sort(page["required"]) == ~w(blocks custom_fields id locale slug title type)

      assert page["properties"]["type"] == %{"const" => "page"}
      assert page["properties"]["blocks"]["items"] == %{"$ref" => "#/$defs/block"}
      assert page["additionalProperties"] == false
    end

    test "the block union comes along", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id)

      assert Map.has_key?(document["$defs"], "block")
      assert Map.has_key?(document["$defs"], "block_heading")
      assert "heading" in document["x-kiln"]["blocks"]
    end

    test "base_url becomes the document $id", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id, base_url: "https://example.com")
      assert document["$id"] == "https://example.com/api/schema"
    end

    test "without base_url there is no $id — a relative $ref still resolves", %{org: org} do
      refute Map.has_key?(SchemaExport.json_schema(org_id: org.id), "$id")
    end
  end

  describe "custom fields" do
    test "a definition becomes a typed property on its content type", %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "subtitle",
          label: "Subtitle",
          field_type: :string,
          help_text: "Shown under the title."
        },
        actor: actor,
        tenant: org
      )

      fields =
        SchemaExport.json_schema(org_id: org.id)["$defs"]["content_page"]["properties"][
          "custom_fields"
        ]

      assert fields["properties"]["subtitle"]["type"] == ["string", "null"]

      # `help_text` is admin-authored editor guidance behind an editor-gated read
      # policy, and it is rendered on no public surface. It is not schema, and it
      # does not go out on an anonymous endpoint.
      refute fields["properties"]["subtitle"]["description"]
      refute Jason.encode!(fields) =~ "Shown under the title."

      # Open: a point-in-time read serves the values stored at that instant,
      # under the names their fields had then.
      assert fields["additionalProperties"] == true
    end

    test "value constraints are annotations, never JSON Schema assertions (#2276)",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "sku",
          label: "SKU",
          field_type: :string,
          validation: %{
            "min_length" => 3,
            "max_length" => 12,
            "pattern" => "[A-Z]+-[0-9]+",
            "pattern_message" => "Use LETTERS-123",
            "unique" => true
          }
        },
        actor: actor,
        tenant: org
      )

      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "rating",
          label: "Rating",
          field_type: :integer,
          validation: %{"min" => 1, "max" => 5}
        },
        actor: actor,
        tenant: org
      )

      CMS.create_field_definition!(
        %{content_type: :page, name: "plain", label: "Plain", field_type: :string},
        actor: actor,
        tenant: org
      )

      properties = custom_fields(org, "content_page")["properties"]

      sku = properties["sku"]

      assert {sku["x-kiln-min-length"], sku["x-kiln-max-length"], sku["x-kiln-pattern"],
              sku["x-kiln-unique"]} == {3, 12, "[A-Z]+-[0-9]+", true}

      assert {properties["rating"]["x-kiln-minimum"], properties["rating"]["x-kiln-maximum"]} ==
               {1, 5}

      # A stored value may predate a constraint, so none is an assertion; the
      # editor-facing message is not exported.
      for key <- ~w(minLength maxLength pattern minimum maximum),
          do: refute(Map.has_key?(sku, key) or Map.has_key?(properties["rating"], key))

      refute Jason.encode!(sku) =~ "Use LETTERS-123"

      # No constraint, no annotation.
      assert properties["plain"] == %{"type" => ["string", "null"]}
    end

    test "a select's options are neither published nor pinned as an enum",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "tier",
          label: "Tier",
          field_type: :select,
          options: ["embargoed_q4", "zephyr_launch"]
        },
        actor: actor,
        tenant: org
      )

      fields = custom_fields(org, "content_page")

      # No `enum`, on two independent grounds. It would be wrong — firing never
      # re-coerces, so narrowing the option list leaves published documents
      # carrying a value outside it — and the vocabulary is editorial, not
      # structural, so an anonymous caller has no business reading it.
      refute fields["properties"]["tier"]["enum"]
      assert fields["properties"]["tier"]["type"] == ["string", "null"]
      refute Jason.encode!(fields) =~ "embargoed_q4"
    end

    test "a composite Kiln.FieldType declares its parts", %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{content_type: :page, name: "where", label: "Where", field_type: :geolocation},
        actor: actor,
        tenant: org
      )

      where = custom_fields(org, "content_page")["properties"]["where"]

      assert where["type"] == ["object", "null"]
      assert where["properties"]["lat"] == %{"type" => "number"}
      assert where["properties"]["lng"] == %{"type" => "number"}

      # No `required`: `input_part.required?` tracks the *definition's* required
      # flag, which is an editor concern — the same reason nothing else in
      # `custom_fields` is required either.
      refute where["required"]
    end

    test "a field type whose stored value diverges from its widget declares it",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{content_type: :page, name: "cadence", label: "Cadence", field_type: :recurrence},
        actor: actor,
        tenant: org
      )

      cadence = custom_fields(org, "content_page")["properties"]["cadence"]

      # `exdates` renders as one comma-separated text input but `cast/2` stores
      # a list, so widget inference would have typed it `string`.
      assert cadence["properties"]["exdates"]["type"] == "array"
      assert cadence["properties"]["rrule"]["type"] == "string"
    end

    test "a computed field is unconstrained — its type follows the formula",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "words",
          label: "Words",
          field_type: :computed,
          compute: "{{ word_count(body) }}"
        },
        actor: actor,
        tenant: org
      )

      words = custom_fields(org, "content_page")["properties"]["words"]

      # A single `{{ … }}` template delivers the native value, so this field
      # serves an integer while the widget is a text input.
      refute words["type"]
      assert words["description"] =~ "native value"
    end

    test "a plugin field type falls back to its declared input kind", %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{content_type: :page, name: "quality", label: "Quality", field_type: :rating},
        actor: actor,
        tenant: org
      )

      assert custom_fields(org, "content_page")["properties"]["quality"]["type"] ==
               ["number", "null"]
    end

    test "no field definition is required — firing does not invent a missing value",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "mandatory",
          label: "Mandatory",
          field_type: :string,
          required: true
        },
        actor: actor,
        tenant: org
      )

      refute Map.has_key?(custom_fields(org, "content_page"), "required")
    end
  end

  describe "deliver_plain" do
    test "declares a closed custom_fields_plain of nullable strings, and the .d.ts types it",
         %{actor: actor, org: org} do
      for {name, plain?} <- [{"properties", true}, {"notes", false}] do
        CMS.create_field_definition!(
          %{
            content_type: :page,
            name: name,
            label: name,
            field_type: :text,
            deliver_plain: plain?
          },
          actor: actor,
          tenant: org
        )
      end

      schema = SchemaExport.json_schema(org_id: org.id)
      page = schema["$defs"]["content_page"]

      assert page["properties"]["custom_fields_plain"]["properties"] == %{
               "properties" => %{"type" => ["string", "null"]}
             }

      assert page["properties"]["custom_fields_plain"]["additionalProperties"] == false
      # An artifact fired before the flag was set lacks it until the re-fire.
      refute "custom_fields_plain" in page["required"]

      # Only on the type that flags a field.
      refute Map.has_key?(schema["$defs"]["content_post"]["properties"], "custom_fields_plain")

      ts = SchemaExport.TypeScript.emit(schema)
      assert ts =~ "custom_fields_plain?:"
    end

    test "a field that keeps its breaks says so, and is still a nullable string",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "actions",
          label: "Actions",
          field_type: :text,
          deliver_plain: true,
          plain_breaks: true
        },
        actor: actor,
        tenant: org
      )

      actions =
        SchemaExport.json_schema(org_id: org.id)["$defs"]["content_page"]["properties"][
          "custom_fields_plain"
        ]["properties"]["actions"]

      assert actions["type"] == ["string", "null"]
      assert actions["x-kiln-plain-breaks"] == true
    end
  end

  describe "deliver_portable" do
    test "declares custom_fields_portable by $ref to the shared Portable Text block, and the .d.ts types it",
         %{actor: actor, org: org} do
      for {name, attrs} <- [
            {"body", %{deliver_portable: true}},
            {"notes", %{}},
            {"code", %{format: :plain, deliver_portable: true}}
          ] do
        CMS.create_field_definition!(
          Map.merge(%{content_type: :page, name: name, label: name, field_type: :text}, attrs),
          actor: actor,
          tenant: org
        )
      end

      schema = SchemaExport.json_schema(org_id: org.id)
      page = schema["$defs"]["content_page"]
      portable = page["properties"]["custom_fields_portable"]

      # Only the rich field that flags it — the plain one was cleared.
      assert Map.keys(portable["properties"]) == ["body"]
      assert portable["additionalProperties"] == false

      # The very schema a `:rich_text` block field declares, so one renderer
      # (and one generated type) serves both.
      assert portable["properties"]["body"] == Kiln.Block.JsonSchema.type_schema(:rich_text)

      assert portable["properties"]["body"]["items"] == %{
               "$ref" => "#/$defs/portable_text_block"
             }

      # Open, nothing required (a headless write may store any node), but the
      # standard keys are declared: a Swift/Kotlin model decodes declared
      # properties only, and `_type`/`_key` alone dropped every span.
      node = schema["$defs"]["portable_text_block"]
      assert node["additionalProperties"] == true
      refute Map.has_key?(node, "required")

      assert Enum.sort(Map.keys(node["properties"])) ==
               ~w(_key _type children level listItem markDefs style)

      assert node["properties"]["children"]["items"]["properties"]["text"] == %{
               "type" => "string"
             }

      assert node["properties"]["markDefs"]["items"]["properties"]["href"] == %{
               "type" => "string"
             }

      refute "custom_fields_portable" in page["required"]
      refute Map.has_key?(schema["$defs"]["content_post"]["properties"], "custom_fields_portable")

      ts = SchemaExport.TypeScript.emit(schema)
      assert ts =~ "custom_fields_portable?:"
      assert ts =~ ~r/custom_fields_portable\?: \{[^}]*body\??: Array<PortableTextBlock>/
    end
  end

  describe "media" do
    test "a :media field, a gallery and an image block all declare the one media shape",
         %{actor: actor, org: org} do
      for {name, multiple} <- [{"hero", false}, {"shots", true}] do
        CMS.create_field_definition!(
          %{content_type: :page, name: name, label: name, field_type: :media, multiple: multiple},
          actor: actor,
          tenant: org
        )
      end

      schema = SchemaExport.json_schema(org_id: org.id)
      fields = schema["$defs"]["content_page"]["properties"]["custom_fields"]["properties"]
      shape = KilnCMS.Media.Snapshot.json_schema()
      ref = %{"$ref" => "#/$defs/media_snapshot"}

      # One `$defs` entry, referenced from every place the shape appears.
      assert schema["$defs"]["media_snapshot"] == shape
      refute Jason.encode!(Map.delete(schema["$defs"], "media_snapshot")) =~ ~s("mime_type")

      # Nullable as `anyOf: [$ref, null]`, the type list kept beside it for a
      # generator that does not read `anyOf`.
      assert fields["hero"]["anyOf"] == [ref, %{"type" => "null"}]
      assert fields["hero"]["type"] == ["object", "null"]
      assert fields["shots"]["items"] == ref

      variant = shape["properties"]["variants"]["items"]["properties"]

      assert Map.keys(variant) |> Enum.sort() ==
               ~w(bytes cropped format height label url width)

      # A value stored before the shape grew keeps only these until re-saved.
      assert shape["required"] == ["id", "url"]

      image = schema["$defs"]["block_image"]["properties"]["media"]
      assert image["anyOf"] == [ref, %{"type" => "null"}]
      assert image["description"] =~ "library item"

      gallery_item = schema["$defs"]["block_gallery"]["properties"]["images"]["items"]
      assert gallery_item["properties"]["media"]["anyOf"] == [ref, %{"type" => "null"}]
      # Only firing adds it, so it is not required of every gallery image.
      refute "media" in gallery_item["required"]

      ts = SchemaExport.TypeScript.emit(schema)
      assert ts =~ "export interface MediaSnapshot {"
      assert ts =~ "hero?: MediaSnapshot | null"
      assert ts =~ "shots?: Array<MediaSnapshot> | null"
    end
  end

  describe "dynamic content types" do
    test "are exported with their own field definitions", %{actor: actor, org: org} do
      name = type_name()

      definition =
        CMS.create_type_definition!(%{name: name, label: "Widget"}, actor: actor, tenant: org)

      CMS.create_field_definition!(
        %{
          type_definition_id: definition.id,
          name: "torque",
          label: "Torque",
          field_type: :integer
        },
        actor: actor,
        tenant: org
      )

      schema =
        SchemaExport.json_schema(org_id: org.id)["$defs"][SchemaExport.content_def_name(name)]

      assert schema["x-kiln-content-type-source"] == "dynamic"
      assert schema["properties"]["type"] == %{"const" => name}

      assert schema["properties"]["custom_fields"]["properties"]["torque"]["type"] ==
               ["integer", "null"]
    end

    test "one site's types never appear in another's schema", %{actor: actor, org: org} do
      other = org("sx-other")
      name = type_name()

      CMS.create_type_definition!(%{name: name, label: "Widget"}, actor: actor, tenant: org)

      assert name in SchemaExport.json_schema(org_id: org.id)["x-kiln"]["content_types"]
      refute name in SchemaExport.json_schema(org_id: other.id)["x-kiln"]["content_types"]
    end
  end

  describe "filtering" do
    test "types restricts the export, in the order asked for", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id, types: ["post", "page"])

      assert document["x-kiln"]["content_types"] == ["post", "page"]

      assert Enum.map(document["oneOf"], & &1["$ref"]) ==
               ~w(#/$defs/content_post #/$defs/content_page)
    end

    test "a filtered-out type is absent from $defs entirely", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id, types: ["post"])

      assert Map.has_key?(document["$defs"], "content_post")
      refute Map.has_key?(document["$defs"], "content_page")
    end

    test "an unknown type name raises rather than silently exporting everything", %{org: org} do
      assert_raise ArgumentError, ~r/unknown content type\(s\): nope/, fn ->
        SchemaExport.json_schema(org_id: org.id, types: ["nope"])
      end
    end

    test "blocks_only drops the documents and the root oneOf", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id, blocks_only: true)

      assert document["x-kiln"]["content_types"] == []
      refute Map.has_key?(document, "oneOf")
      assert Map.has_key?(document["$defs"], "block")
      refute Enum.any?(Map.keys(document["$defs"]), &String.starts_with?(&1, "content_"))
    end

    test "blocks restricts the block union to those modules", %{org: org} do
      core = KilnCMS.Blocks.core_modules()
      document = SchemaExport.json_schema(org_id: org.id, types: ["post"], blocks: core)

      names = Enum.map(core, &to_string(Kiln.Block.Info.name(&1)))
      assert Enum.sort(document["x-kiln"]["blocks"]) == Enum.sort(names)
      # The test env compiles the dependency fixture plugin's block in.
      refute "dep_badge" in document["x-kiln"]["blocks"]
      refute Map.has_key?(document["$defs"], "block_dep_badge")

      union = Enum.map(document["$defs"]["block"]["oneOf"], & &1["$ref"])
      assert Enum.sort(union) == Enum.sort(Enum.map(names, &"#/$defs/block_#{&1}"))
    end

    test "without blocks, every registered block is described", %{org: org} do
      document = SchemaExport.json_schema(org_id: org.id, types: ["post"])

      assert "dep_badge" in document["x-kiln"]["blocks"]
      assert Map.has_key?(document["$defs"], "block_dep_badge")
    end
  end

  test "the whole document is JSON-encodable", %{org: org} do
    assert {:ok, _json} = Jason.encode(SchemaExport.json_schema(org_id: org.id))
  end

  describe "a select holding several terms and a :text field's format" do
    test "a multiple select is an array of strings with its bounds; a rich text is HTML",
         %{actor: actor, org: org} do
      for attrs <- [
            %{
              name: "props",
              label: "Props",
              field_type: :select,
              multiple: true,
              options: ["tonic"],
              allow_custom: true,
              max_items: 5
            },
            %{name: "uses", label: "Uses", field_type: :text},
            %{name: "code", label: "Code", field_type: :text, format: :plain},
            %{
              name: "symptoms",
              label: "Symptoms",
              field_type: :string,
              multiple: true,
              section: "Clinical"
            }
          ] do
        CMS.create_field_definition!(Map.put(attrs, :content_type, :page),
          actor: actor,
          tenant: org
        )
      end

      fields = custom_fields(org, "content_page")["properties"]

      assert fields["props"]["type"] == ["array", "null"]
      assert fields["props"]["items"] == %{"type" => "string"}
      assert fields["props"]["x-kiln-max-items"] == 5
      refute Jason.encode!(fields["props"]) =~ "tonic"

      assert fields["uses"] == %{"type" => ["string", "null"], "contentMediaType" => "text/html"}
      assert fields["code"]["type"] == ["string", "null"]

      assert fields["symptoms"]["type"] == ["array", "null"]
      assert fields["symptoms"]["items"] == %{"type" => "string"}
      assert fields["symptoms"]["x-kiln-section"] == "Clinical"
      refute Map.has_key?(fields["code"], "x-kiln-section")
      refute Map.has_key?(fields["code"], "contentMediaType")
    end
  end

  describe "editor layout annotations (#2280)" do
    test "a non-full width and a fieldset or tab section are reported; defaults are not",
         %{actor: actor, org: org} do
      for attrs <- [
            %{name: "dose", label: "Dose", section: "Clinical", width: :half},
            %{name: "route", label: "Route", section: "Clinical", width: :third},
            %{name: "note", label: "Note", section: "Notes"},
            %{name: "loose", label: "Loose"}
          ] do
        CMS.create_field_definition!(Map.put(attrs, :content_type, :page),
          actor: actor,
          tenant: org
        )
      end

      CMS.create_field_section!(%{content_type: :page, name: "Clinical", display: :tab},
        actor: actor,
        tenant: org
      )

      CMS.create_field_section!(%{content_type: :page, name: "Notes", initially: :collapsed},
        actor: actor,
        tenant: org
      )

      fields = custom_fields(org, "content_page")["properties"]

      assert fields["dose"]["x-kiln-width"] == "half"
      assert fields["dose"]["x-kiln-section-display"] == "tab"
      assert fields["route"]["x-kiln-width"] == "third"
      assert fields["route"]["x-kiln-section-display"] == "tab"

      assert fields["note"]["x-kiln-section"] == "Notes"
      refute Map.has_key?(fields["note"], "x-kiln-section-display")
      refute Map.has_key?(fields["note"], "x-kiln-width")
      refute Map.has_key?(fields["loose"], "x-kiln-section-display")
    end

    test "a display a newer release wrote is not reported (#3293)", %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{content_type: :page, name: "dose", label: "Dose", section: "Clinical"},
        actor: actor,
        tenant: org
      )

      layout =
        CMS.create_field_section!(%{content_type: :page, name: "Clinical", display: :tab},
          actor: actor,
          tenant: org
        )

      KilnCMS.Repo.query!("UPDATE field_sections SET display = $1 WHERE id = $2", [
        "zz_display_from_a_newer_release_3293",
        Ecto.UUID.dump!(layout.id)
      ])

      fields = custom_fields(org, "content_page")["properties"]

      assert fields["dose"]["x-kiln-section"] == "Clinical"
      refute Map.has_key?(fields["dose"], "x-kiln-section-display")
    end

    test "a dynamic type's fieldset is reported, and another site's layout is not",
         %{actor: actor, org: org} do
      name = type_name()
      type = CMS.create_type_definition!(%{name: name, label: "W"}, actor: actor, tenant: org)

      CMS.create_field_definition!(
        %{type_definition_id: type.id, name: "size", label: "Size", section: "Specs"},
        actor: actor,
        tenant: org
      )

      CMS.create_field_section!(
        %{type_definition_id: type.id, name: "Specs", display: :fieldset},
        actor: actor,
        tenant: org
      )

      CMS.create_field_definition!(
        %{content_type: :page, name: "dose", label: "Dose", section: "Clinical"},
        actor: actor,
        tenant: org
      )

      # The other site lays out a section of its own field by the same name.
      other = org("sx-other")

      CMS.create_field_definition!(
        %{content_type: :page, name: "dose", label: "Dose", section: "Clinical"},
        actor: actor,
        tenant: other
      )

      CMS.create_field_section!(%{content_type: :page, name: "Clinical", display: :tab},
        actor: actor,
        tenant: other
      )

      def_name = SchemaExport.content_def_name(name)

      assert custom_fields(org, def_name)["properties"]["size"]["x-kiln-section-display"] ==
               "fieldset"

      refute Map.has_key?(
               custom_fields(org, "content_page")["properties"]["dose"],
               "x-kiln-section-display"
             )
    end

    test "a refused layout read fails the export rather than dropping the annotation",
         %{org: org} do
      assert_raise Ash.Error.Forbidden, fn ->
        SchemaExport.with_actor(KilnCMS.SystemActor.new(:firing), fn ->
          SchemaExport.json_schema(org_id: org.id, types: ["page"])
        end)
      end
    end
  end

  describe "a field's editor widget (#2284)" do
    test "x-kiln-widget names a chosen widget and is absent for the default",
         %{actor: actor, org: org} do
      for attrs <- [
            %{
              name: "mood",
              label: "Mood",
              field_type: :select,
              options: ["calm", "bright"],
              widget: "radios"
            },
            %{name: "tone", label: "Tone", field_type: :select, options: ["a", "b"]},
            %{
              name: "line",
              label: "Line",
              field_type: :text,
              format: :plain,
              widget: "single_line"
            }
          ] do
        CMS.create_field_definition!(Map.put(attrs, :content_type, :page),
          actor: actor,
          tenant: org
        )
      end

      fields = custom_fields(org, "content_page")["properties"]

      assert fields["mood"]["x-kiln-widget"] == "radios"
      assert fields["line"]["x-kiln-widget"] == "single_line"
      refute Map.has_key?(fields["tone"], "x-kiln-widget")
    end

    # #2673: a sub-field's widget, on its group row's property and on an
    # item type's member property.
    test "x-kiln-widget names a sub-field's chosen widget", %{actor: actor, org: org} do
      opts = [actor: actor, tenant: org]

      group =
        CMS.create_field_definition!(
          %{
            content_type: :page,
            name: "doses",
            label: "Doses",
            field_type: :group,
            multiple: true
          },
          opts
        )

      flexible =
        CMS.create_field_definition!(
          %{content_type: :page, name: "blocks", label: "Blocks", field_type: :flexible},
          opts
        )

      banner =
        CMS.create_field_definition!(
          %{name: "xw_banner", label: "Banner", field_type: :group, flex_of_id: flexible.id},
          opts
        )

      for parent <- [group, banner] do
        CMS.create_field_definition!(
          %{
            group_of_id: parent.id,
            name: "unit",
            label: "Unit",
            field_type: :select,
            options: ["g", "mg"],
            widget: "radios"
          },
          opts
        )

        CMS.create_field_definition!(
          %{
            group_of_id: parent.id,
            name: "kind",
            label: "Kind",
            field_type: :select,
            options: ["a", "b"]
          },
          opts
        )
      end

      schema = SchemaExport.json_schema(org_id: org.id, types: ["page"])
      fields = custom_fields(org, "content_page")["properties"]
      row = fields["doses"]["items"]["properties"]

      assert row["unit"]["x-kiln-widget"] == "radios"
      refute Map.has_key?(row["kind"], "x-kiln-widget")

      member =
        schema
        |> Jason.encode!()
        |> Jason.decode!()
        |> find_member("xw_banner")

      assert member["properties"]["unit"]["x-kiln-widget"] == "radios"
      refute Map.has_key?(member["properties"]["kind"], "x-kiln-widget")
    end

    # #3944: a sub-field's slider and dropdown list, and a link field's input.
    test "x-kiln-widget names a sub-field's slider and a link field's input",
         %{actor: actor, org: org} do
      opts = [actor: actor, tenant: org]
      define = &CMS.create_field_definition!(Map.put_new(&1, :label, "L"), opts)

      group = define.(%{content_type: :page, name: "doses", field_type: :group, multiple: true})

      define.(%{
        group_of_id: group.id,
        name: "amount",
        field_type: :integer,
        validation: %{"min" => 0, "max" => 5},
        widget: "slider"
      })

      reference =
        define.(%{
          content_type: :page,
          name: "parts",
          field_type: :reference,
          target_type: "page",
          multiple: true
        })

      define.(%{
        link_of_id: reference.id,
        name: "role",
        field_type: :select,
        options: ["a", "b"],
        widget: "buttons"
      })

      define.(%{link_of_id: reference.id, name: "note", field_type: :string})

      fields = custom_fields(org, "content_page")["properties"]
      assert fields["doses"]["items"]["properties"]["amount"]["x-kiln-widget"] == "slider"

      parts = Jason.encode!(fields["parts"])
      assert parts =~ ~s("x-kiln-widget":"buttons")
      assert length(String.split(parts, "x-kiln-widget")) == 2
    end

    test "a stored widget the field no longer offers is not advertised",
         %{actor: actor, org: org} do
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "mood",
          label: "Mood",
          field_type: :select,
          options: ["calm"]
        },
        actor: actor,
        tenant: org
      )

      # As if a plugin had dropped the widget since it was chosen: no write
      # path stores a name the field doesn't offer.
      %{num_rows: 1} =
        KilnCMS.Repo.query!(
          "UPDATE field_definitions SET widget = 'gone' WHERE name = 'mood' AND org_id = $1",
          [Ecto.UUID.dump!(org.id)]
        )

      fields = custom_fields(org, "content_page")["properties"]
      refute Map.has_key?(fields["mood"], "x-kiln-widget")
    end
  end

  describe "a number's editor options (#2432)" do
    test "x-kiln-step, -prefix, -suffix and a slider widget, absent while unset",
         %{actor: actor, org: org} do
      for attrs <- [
            %{
              name: "dose",
              label: "Dose",
              field_type: :float,
              step: 0.5,
              prefix: "~",
              suffix: "mg",
              validation: %{"min" => 0, "max" => 10},
              widget: "slider"
            },
            %{name: "whole", label: "Whole", field_type: :integer, step: 5},
            %{name: "plain", label: "Plain", field_type: :integer},
            %{name: "doses", label: "Doses", field_type: :float, multiple: true, suffix: "mg"}
          ] do
        CMS.create_field_definition!(Map.put(attrs, :content_type, :page),
          actor: actor,
          tenant: org
        )
      end

      fields = custom_fields(org, "content_page")["properties"]

      assert %{"x-kiln-step" => 0.5, "x-kiln-prefix" => "~", "x-kiln-suffix" => "mg"} =
               fields["dose"]

      assert fields["dose"]["x-kiln-widget"] == "slider"
      assert fields["dose"]["x-kiln-minimum"] == 0
      assert fields["whole"]["x-kiln-step"] == 5.0
      refute Map.has_key?(fields["whole"], "x-kiln-prefix")
      refute Map.has_key?(fields["whole"], "x-kiln-suffix")
      refute Map.has_key?(fields["whole"], "x-kiln-widget")

      for key <- ~w(x-kiln-step x-kiln-prefix x-kiln-suffix) do
        refute Map.has_key?(fields["plain"], key)
      end

      assert fields["doses"]["x-kiln-suffix"] == "mg"
    end
  end

  describe "a typed list (#2289)" do
    setup %{actor: actor, org: org} do
      for attrs <- [
            %{name: "scores", field_type: :integer, multiple: true},
            %{name: "weights", field_type: :float, multiple: true},
            %{name: "dates", field_type: :date, multiple: true, min_items: 1, max_items: 10},
            %{name: "contacts", field_type: :email, multiple: true},
            %{name: "colours", field_type: :color, multiple: true},
            %{name: "launch", field_type: :date}
          ] do
        CMS.create_field_definition!(
          Map.merge(attrs, %{content_type: :page, label: attrs.name}),
          actor: actor,
          tenant: org
        )
      end

      :ok
    end

    test "an integer list is an array of integers that keeps repeats", %{org: org} do
      fields = custom_fields(org, "content_page")["properties"]

      assert fields["scores"]["type"] == ["array", "null"]
      assert fields["scores"]["items"] == %{"type" => "integer"}
      refute Map.has_key?(fields["scores"], "uniqueItems")

      assert fields["weights"]["items"] == %{"type" => "number"}
      refute Map.has_key?(fields["weights"], "uniqueItems")
    end

    test "a date list carries the item format, uniqueItems and its bounds", %{org: org} do
      dates = custom_fields(org, "content_page")["properties"]["dates"]

      assert dates["items"] == %{"type" => "string", "format" => "date"}
      assert dates["uniqueItems"] == true
      assert dates["x-kiln-min-items"] == 1
      assert dates["x-kiln-max-items"] == 10
      refute Map.has_key?(dates, "minItems")
      refute Map.has_key?(dates, "maxItems")
    end

    test "email and colour items keep their format and pattern", %{org: org} do
      fields = custom_fields(org, "content_page")["properties"]

      assert fields["contacts"]["items"] == %{"type" => "string", "format" => "email"}
      assert fields["contacts"]["uniqueItems"] == true
      assert fields["colours"]["items"] == %{"type" => "string", "pattern" => "^#[0-9a-f]{6}$"}
    end

    test "a single field of the same type is unchanged", %{org: org} do
      assert custom_fields(org, "content_page")["properties"]["launch"] ==
               %{"type" => ["string", "null"], "format" => "date"}
    end

    test "the GraphQL annotation names a list", %{org: org} do
      fields =
        SchemaExport.json_schema(org_id: org.id, graphql: true)["$defs"]["content_page"][
          "properties"
        ]["custom_fields"]["properties"]

      assert fields["dates"]["x-kiln-graphql-kind"] == "list"
      assert fields["scores"]["x-kiln-graphql-kind"] == "list"
    end
  end

  describe "a list of a plugin field type (#2680)" do
    setup %{actor: actor, org: org} do
      for attrs <- [
            %{name: "stars_list", field_type: :stars, multiple: true},
            %{name: "tag_list", field_type: :tag, multiple: true},
            %{name: "shapes", field_type: :shapeshifter, multiple: true}
          ] do
        CMS.create_field_definition!(
          Map.merge(attrs, %{content_type: :page, label: attrs.name}),
          actor: actor,
          tenant: org
        )
      end

      :ok
    end

    test "items are the type's json_schema/1 without null; uniqueItems as it says", %{org: org} do
      fields = custom_fields(org, "content_page")["properties"]

      assert fields["stars_list"]["type"] == ["array", "null"]

      assert fields["stars_list"]["items"] == %{
               "type" => "integer",
               "minimum" => 1,
               "maximum" => 5
             }

      refute Map.has_key?(fields["stars_list"], "uniqueItems")

      # A string `"type"` (no null to drop) is kept as it is.
      assert fields["tag_list"]["items"] == %{"type" => "string", "maxLength" => 40}
      assert fields["tag_list"]["uniqueItems"] == true

      # An `anyOf` loses its null member.
      assert fields["shapes"]["items"] == %{
               "anyOf" => [%{"type" => "string"}, %{"type" => "object"}]
             }
    end
  end

  describe "list_item_schema/1 (#2680)" do
    test "drops null from a type list, unwrapping one left and dropping none" do
      assert SchemaExport.list_item_schema(%{"type" => ["integer", "null"]}) ==
               %{"type" => "integer"}

      assert SchemaExport.list_item_schema(%{"type" => ["string", "number", "null"]}) ==
               %{"type" => ["string", "number"]}

      assert SchemaExport.list_item_schema(%{"type" => ["null"], "x" => 1}) == %{"x" => 1}
    end

    test "keeps a string type, and drops a lone null type" do
      assert SchemaExport.list_item_schema(%{"type" => "string", "format" => "email"}) ==
               %{"type" => "string", "format" => "email"}

      assert SchemaExport.list_item_schema(%{"type" => "null"}) == %{}
    end

    test "with no type, an anyOf/oneOf loses its null members; one left is inlined" do
      assert SchemaExport.list_item_schema(%{
               "anyOf" => [%{"type" => "string", "maxLength" => 3}, %{"type" => "null"}],
               "description" => "d"
             }) == %{"type" => "string", "maxLength" => 3, "description" => "d"}

      assert SchemaExport.list_item_schema(%{
               "oneOf" => [%{"type" => "string"}, %{"type" => "integer"}, %{"type" => "null"}]
             }) == %{"oneOf" => [%{"type" => "string"}, %{"type" => "integer"}]}
    end

    test "anything else is kept verbatim" do
      assert SchemaExport.list_item_schema(%{"$ref" => "#/x"}) == %{"$ref" => "#/x"}
      assert SchemaExport.list_item_schema(%{}) == %{}
    end
  end

  defp custom_fields(org, def_name) do
    SchemaExport.json_schema(org_id: org.id)["$defs"][def_name]["properties"]["custom_fields"]
  end

  # The schema of a flexible item type's member, wherever the export put it.
  defp find_member(%{"properties" => %{"_type" => %{"const" => type}}} = schema, type),
    do: schema

  defp find_member(%{} = map, type), do: map |> Map.values() |> find_member(type)

  defp find_member(list, type) when is_list(list),
    do: Enum.find_value(list, &find_member(&1, type))

  defp find_member(_other, _type), do: nil
end
