defmodule KilnCMS.CMS.UnknownFieldSettingsTest do
  @moduledoc """
  A custom field whose `width`, `format`, `on_target_delete`,
  `schema_org_property`, `localization` or `default_source` holds a value this
  release does not know (#3890): a newer release's, read after a rollback.

  A write cannot produce one, so each is set with raw SQL
  (`KilnCMS.NewerReleaseRows.field_setting!/3`). Reading one used to fail every
  read of the type's fields. Now it loads, acts as its documented fallback
  (`KilnCMS.CMS.FieldDefinition.unknown_settings/1`), and an edit of anything
  else leaves the stored text alone.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.TargetStillConnected
  alias KilnCMS.CMS.FieldConstraints
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldDisplay
  alias KilnCMS.CMS.FieldSync
  alias KilnCMS.CMS.JoinGraduation
  alias KilnCMS.CMS.PortableFields
  alias KilnCMS.CMS.Preparations.SkipRestrictedTargets
  alias KilnCMS.Firing.Bylines
  alias KilnCMS.I18n.FieldLocalization
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.SchemaExport
  alias KilnCMS.Types.UnknownAtom

  # Each setting on a field type it means something to.
  @settings [
    width: :string,
    format: :text,
    on_target_delete: :reference,
    schema_org_property: :reference,
    localization: :string,
    default_source: :string
  ]

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, attrs) do
    attrs = Map.merge(%{content_type: :post, name: "f_#{uniq()}", label: "Field"}, attrs)

    attrs =
      if attrs[:field_type] == :reference,
        do: Map.put_new(attrs, :target_type, "page"),
        else: Map.put_new(attrs, :field_type, :string)

    CMS.create_field_definition!(attrs, actor: admin)
  end

  # A field with `setting` as a newer release stored it, as this one reads it.
  defp newer!(admin, setting, attrs) do
    field = field!(admin, attrs)
    NewerReleaseRows.field_setting!(field.id, setting)
    reload(field, admin)
  end

  defp reload(field, admin), do: CMS.get_field_definition!(field.id, actor: admin)
  defp stored(field), do: NewerReleaseRows.stored_row("field_definitions", field.id)
  defp unknown, do: NewerReleaseRows.unknown()

  defp create_post(admin, fields) do
    CMS.create_post(%{title: "T", slug: "ufs-#{uniq()}", custom_fields: fields}, actor: admin)
  end

  defp create_post!(admin, fields) do
    {:ok, post} = create_post(admin, fields)
    post
  end

  defp page!(admin),
    do: CMS.create_page!(%{title: "Target", slug: "ufs-#{uniq()}"}, actor: admin)

  defp post_schema(field) do
    page = SchemaExport.json_schema(org_id: field.org_id)["$defs"]["content_post"]
    page["properties"]["custom_fields"]["properties"][field.name]
  end

  setup do
    %{
      admin:
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "ufs-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })
    }
  end

  for {setting, type} <- @settings do
    describe "an unknown #{setting}" do
      @describetag setting: setting, type: type

      test "loads through for_type and for_definition", ctx do
        %{admin: admin, setting: setting, type: type} = ctx
        field = newer!(admin, setting, %{field_type: type})

        loaded =
          :post |> CMS.field_definitions_for!(actor: admin) |> Enum.find(&(&1.id == field.id))

        assert Map.get(loaded, setting) == %UnknownAtom{value: unknown()}
        assert FieldDefinition.unknown_settings(loaded) == [setting]

        owner = CMS.create_type_definition!(%{name: "ufs#{uniq()}", label: "U"}, actor: admin)

        dynamic =
          newer!(admin, setting, %{
            content_type: nil,
            type_definition_id: owner.id,
            field_type: type
          })

        assert [%{id: id} = loaded] =
                 CMS.field_definitions_for_definition!(owner.id, actor: admin)

        assert id == dynamic.id
        assert %UnknownAtom{} = Map.get(loaded, setting)
      end

      test "leaves documents to create, save and export", ctx do
        %{admin: admin, setting: setting, type: type} = ctx
        field = newer!(admin, setting, %{field_type: type})
        value = if type == :reference, do: page!(admin).id, else: "hello"

        post = create_post!(admin, %{field.name => value})
        assert post.custom_fields[field.name]

        assert {:ok, saved} =
                 CMS.update_post(post, %{title: "Again", custom_fields: post.custom_fields},
                   actor: admin
                 )

        assert saved.custom_fields == post.custom_fields
        assert %{} = schema = post_schema(field)
        refute inspect(schema) =~ unknown()
      end

      test "survives an edit of something else, and goes when another is chosen", ctx do
        %{admin: admin, setting: setting, type: type} = ctx
        field = newer!(admin, setting, %{field_type: type})

        renamed =
          CMS.update_field_definition!(field, %{label: "Renamed", position: 7}, actor: admin)

        assert renamed.label == "Renamed"
        assert stored(field)[to_string(setting)] == unknown()

        known =
          Ash.Resource.Info.attribute(FieldDefinition, setting).constraints[:one_of]
          |> List.last()

        chosen = if setting == :default_source, do: :site_locale, else: known
        updated = CMS.update_field_definition!(renamed, %{setting => chosen}, actor: admin)
        assert Map.get(updated, setting) == chosen
      end

      test "is refused as input", ctx do
        %{admin: admin, setting: setting, type: type} = ctx
        field = newer!(admin, setting, %{field_type: type})

        for value <- [unknown(), "zz_another_unknown", %UnknownAtom{value: unknown()}] do
          assert {:error, %Ash.Error.Invalid{}} =
                   CMS.update_field_definition(field, %{setting => value}, actor: admin)
        end

        assert stored(field)[to_string(setting)] == unknown()
      end
    end
  end

  describe "width" do
    test "is a full row", %{admin: admin} do
      field = newer!(admin, :width, %{})
      assert FieldDefinition.width_of(field) == :full
      refute Map.has_key?(post_schema(field), "x-kiln-width")
    end
  end

  describe "format" do
    @script ~s[<p onclick="x">Hi</p><script>alert(1)</script>]

    test "is sanitized on write", %{admin: admin} do
      field = newer!(admin, :format, %{field_type: :text})
      value = create_post!(admin, %{field.name => @script}).custom_fields[field.name]
      assert value =~ "Hi"
      refute value =~ "onclick"
      refute value =~ "<script"
    end

    test "is text to every reader", %{admin: admin} do
      field =
        admin
        |> field!(%{field_type: :text, deliver_portable: true})
        |> then(&NewerReleaseRows.field_setting!(&1.id, :format))
        |> then(&CMS.get_field_definition!(&1, actor: admin))

      assert FieldDisplay.display(field, "<p>Hi</p>", %{}) =~ "<p>Hi</p>"
      assert PortableFields.names([field]) == []
      refute Map.has_key?(post_schema(field), "contentMediaType")
      assert FieldConstraints.allowed_keys(:text, field.format) == []
    end

    test "an unrelated edit keeps the options that depend on it", %{admin: admin} do
      plain =
        field!(admin, %{
          field_type: :text,
          format: :plain,
          widget: "single_line",
          validation: %{"max_length" => 40}
        })

      portable = field!(admin, %{field_type: :text, deliver_portable: true})

      for field <- [plain, portable] do
        NewerReleaseRows.field_setting!(field.id, :format)
        CMS.update_field_definition!(reload(field, admin), %{label: "New"}, actor: admin)
      end

      kept = reload(plain, admin)
      assert kept.label == "New"
      assert kept.widget == "single_line"
      assert kept.validation == %{"max_length" => 40}
      assert reload(portable, admin).deliver_portable

      # The stored widget named again (as a field sync does) is no change.
      assert {:ok, _} =
               CMS.update_field_definition(kept, %{widget: "single_line", label: "X"},
                 actor: admin
               )
    end

    test "a new constraint or another widget is still refused", %{admin: admin} do
      field =
        field!(admin, %{field_type: :text, format: :plain, validation: %{"max_length" => 40}})

      NewerReleaseRows.field_setting!(field.id, :format)
      field = reload(field, admin)

      assert {:error, error} =
               CMS.update_field_definition(
                 field,
                 %{validation: %{"max_length" => 40, "pattern" => "a+"}},
                 actor: admin
               )

      assert Exception.message(error) =~ "pattern can't be set"

      assert {:error, error} =
               CMS.update_field_definition(field, %{widget: "single_line"}, actor: admin)

      assert Exception.message(error) =~ "no choice of editor input"
    end

    test "goes with a retype", %{admin: admin} do
      field = newer!(admin, :format, %{field_type: :text})
      retyped = CMS.update_field_definition!(field, %{field_type: :string}, actor: admin)
      assert retyped.format == :rich
    end

    test "a sibling its condition reads can still be renamed", %{admin: admin} do
      kind = field!(admin, %{})

      dependent =
        field!(admin, %{
          field_type: :text,
          format: :plain,
          widget: "single_line",
          visible_when: %{"field" => kind.name, "op" => "eq", "value" => "a"}
        })

      NewerReleaseRows.field_setting!(dependent.id, :format)
      name = "renamed_#{uniq()}"

      assert {:ok, _} = CMS.update_field_definition(kind, %{name: name}, actor: admin)
      assert reload(dependent, admin).visible_when["field"] == name
    end
  end

  describe "on_target_delete" do
    test "refuses the purge, and the nightly purge skips the target", %{admin: admin} do
      field = newer!(admin, :on_target_delete, %{field_type: :reference, label: "Lead"})
      target = page!(admin)
      post = create_post!(admin, %{field.name => target.id})

      :ok = CMS.destroy_page!(target, actor: admin)
      trashed = Enum.find(CMS.list_trashed_pages!(actor: admin), &(&1.id == target.id))

      assert {:error, %Ash.Error.Invalid{errors: errors}} = CMS.purge_page(trashed, actor: admin)
      assert Enum.any?(errors, &match?(%TargetStillConnected{field_label: "Lead"}, &1))
      assert target.id in SkipRestrictedTargets.restricted_target_ids(target.org_id)

      assert post_schema(field)["x-kiln-on-target-delete"] == "restrict"

      # Choosing a rule this release knows lets it go.
      CMS.update_field_definition!(field, %{on_target_delete: :keep}, actor: admin)
      refute target.id in SkipRestrictedTargets.restricted_target_ids(target.org_id)
      assert :ok = CMS.purge_page(trashed, actor: admin)
      assert CMS.get_post!(post.id, actor: admin)
    end

    test "the known rules keep their meaning in the nightly skip", %{admin: admin} do
      for {rule, skipped?} <- [keep: false, clear: false, restrict: true] do
        field = field!(admin, %{field_type: :reference, on_target_delete: rule})
        target = page!(admin)
        create_post!(admin, %{field.name => target.id})
        ids = SkipRestrictedTargets.restricted_target_ids(target.org_id)
        assert target.id in ids == skipped?
      end
    end

    test "graduates as restrict", %{admin: admin} do
      field = newer!(admin, :on_target_delete, %{field_type: :reference})

      assert {:ok, %{on_target_delete: :restrict}} =
               JoinGraduation.resolve("post.#{field.name}", org_id: field.org_id)
    end

    test "goes with a retype", %{admin: admin} do
      field = newer!(admin, :on_target_delete, %{field_type: :reference})
      retyped = CMS.update_field_definition!(field, %{field_type: :string}, actor: admin)
      assert retyped.on_target_delete == :keep
    end
  end

  test "an unknown schema_org_property names nobody", %{admin: admin} do
    field = newer!(admin, :schema_org_property, %{field_type: :reference})
    assert FieldDefinition.schema_org_property_of(field) == nil
    post = create_post!(admin, %{field.name => page!(admin).id})
    assert Bylines.for_document(post) == %{}
  end

  describe "localization" do
    test "is localized: neither shared nor inherited", %{admin: admin} do
      field = newer!(admin, :localization, %{})
      assert FieldDefinition.localization_of(field) == :localized
      assert FieldLocalization.custom_fields([field]) == %{}
      refute Map.has_key?(post_schema(field), "x-kiln-localization")
    end

    test "a field can't be made private under it; a private one stays editable", %{admin: admin} do
      field = newer!(admin, :localization, %{})

      assert {:error, error} =
               CMS.update_field_definition(field, %{private: true}, actor: admin)

      assert Exception.message(error) =~ "can't inherit from another locale"

      private = newer!(admin, :localization, %{private: true})
      assert {:ok, _} = CMS.update_field_definition(private, %{label: "New"}, actor: admin)
    end
  end

  describe "default_source" do
    test "fills nothing in, itself or through a copy", %{admin: admin} do
      field = newer!(admin, :default_source, %{})

      copy =
        field!(admin, %{default_source: :copy_of, default_field: field.name})

      fields = create_post!(admin, %{}).custom_fields
      refute Map.has_key?(fields, field.name)
      refute Map.has_key?(fields, copy.name)
    end

    test "an unrelated edit keeps the field it names", %{admin: admin} do
      source = field!(admin, %{})
      field = field!(admin, %{default_source: :copy_of, default_field: source.name})
      NewerReleaseRows.field_setting!(field.id, :default_source)

      CMS.update_field_definition!(reload(field, admin), %{label: "New"}, actor: admin)
      assert %{"default_field" => name, "default_source" => text} = stored(field)
      assert {name, text} == {source.name, unknown()}
    end

    test "goes with a retype, and with turning on several values", %{admin: admin} do
      for change <- [%{field_type: :integer}, %{multiple: true}] do
        field = newer!(admin, :default_source, %{})
        updated = CMS.update_field_definition!(field, change, actor: admin)
        assert updated.default_source == nil
      end
    end
  end

  test "a sub-field's unknown settings survive an edit too", %{admin: admin} do
    group = field!(admin, %{field_type: :group})
    sub = field!(admin, %{content_type: nil, group_of_id: group.id})
    for setting <- [:width, :localization], do: NewerReleaseRows.field_setting!(sub.id, setting)

    CMS.update_field_definition!(reload(sub, admin), %{label: "New"}, actor: admin)
    assert %{"width" => width, "localization" => localization} = stored(sub)
    assert {width, localization} == {unknown(), unknown()}
  end

  describe "field sync" do
    setup %{admin: admin} do
      field = newer!(admin, :on_target_delete, %{field_type: :reference})
      {:ok, doc} = FieldSync.export(actor: admin)
      %{field: field, doc: doc}
    end

    defp edit(doc, name, fun) do
      update_in(
        doc,
        ["owners", Access.all(), "fields", Access.filter(&(&1["name"] == name))],
        fun
      )
    end

    test "exports the stored text; the same file changes nothing", ctx do
      %{admin: admin, field: field, doc: doc} = ctx
      assert inspect(doc, limit: :infinity, printable_limit: :infinity) =~ unknown()
      assert {:ok, report} = FieldSync.import_doc(doc, actor: admin, apply?: true)
      assert Enum.all?(report.ops, &(&1.op == :unchanged))
      assert stored(field)["on_target_delete"] == unknown()
    end

    test "a key the file leaves out keeps it; one it names replaces it", ctx do
      %{admin: admin, field: field, doc: doc} = ctx

      silent =
        edit(doc, field.name, &(&1 |> Map.delete("on_target_delete") |> Map.put("label", "New")))

      assert {:ok, _} = FieldSync.import_doc(silent, actor: admin, apply?: true)
      assert %{"label" => "New", "on_target_delete" => kept} = stored(field)
      assert kept == unknown()

      named = edit(silent, field.name, &Map.put(&1, "on_target_delete", "clear"))
      assert {:ok, _} = FieldSync.import_doc(named, actor: admin, apply?: true)
      assert stored(field)["on_target_delete"] == "clear"
    end

    test "a silent file keeps what depends on the unknown setting", %{admin: admin} do
      source = field!(admin, %{})

      text =
        field!(admin, %{
          field_type: :text,
          format: :plain,
          widget: "single_line",
          validation: %{"max_length" => 40}
        })

      copy = field!(admin, %{default_source: :copy_of, default_field: source.name})
      NewerReleaseRows.field_setting!(text.id, :format)
      NewerReleaseRows.field_setting!(copy.id, :default_source)

      fields =
        for field <- [text, copy],
            do: %{
              "name" => field.name,
              "label" => "New",
              "field_type" => to_string(field.field_type)
            }

      doc = %{
        "format" => "kiln-field-definitions",
        "version" => 1,
        "owners" => [%{"kind" => "compiled", "type" => "post", "fields" => fields}]
      }

      assert {:ok, _} = FieldSync.import_doc(doc, actor: admin, apply?: true)

      assert %{"label" => "New", "widget" => "single_line", "validation" => validation} =
               row = stored(text)

      assert validation == %{"max_length" => 40}
      assert row["format"] == unknown()

      assert %{"label" => "New", "default_field" => name, "default_source" => kept} = stored(copy)
      assert {name, kept} == {source.name, unknown()}
    end

    test "a site without the field refuses the file", ctx do
      %{admin: admin, field: field, doc: doc} = ctx
      :ok = CMS.destroy_field_definition!(field, actor: admin)
      assert {:error, _reason} = FieldSync.import_doc(doc, actor: admin, apply?: true)
    end
  end
end
