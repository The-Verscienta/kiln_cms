defmodule KilnCMS.CMS.RenameFieldReferencesTest do
  @moduledoc """
  A custom field rename moves the grants and saved views that name it (#3374,
  `Changes.RenameFieldReferences`): role and membership grants of the field's
  site, the default site's user-column grants, and the `cf` and `sort` of the
  site's saved views of the field's type, or of no type when the name is the
  only one of its kind; the field's dynamic type's patterns (#3902); and the
  formulas, copied defaults and selections of other fields (#4027). In the
  rename's own transaction, so a refused rename moves none of them; a delete
  moves none of them either.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RenameFieldReferences
  alias KilnCMS.CMS.Computed
  alias KilnCMS.CMS.Errors.FieldValuesNotSynced

  defp n, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "rfr-#{n()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp field!(admin, attrs, org_id \\ Accounts.default_org_id()),
    do:
      CMS.create_field_definition!(
        Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
        actor: admin,
        tenant: org_id
      )

  defp other_site!,
    do: Ash.Seed.seed!(Organization, %{name: "Other #{n()}", slug: "other-#{n()}"})

  defp rename!(definition, to, admin),
    do: CMS.update_field_definition!(definition, %{name: to}, actor: admin)

  defp role!(attrs),
    do:
      Ash.Seed.seed!(
        KilnCMS.Accounts.Role,
        Map.merge(%{name: "Role #{n()}", org_id: Accounts.default_org_id()}, attrs)
      )

  defp membership!(user, org_id, attrs),
    do:
      Ash.Seed.seed!(
        KilnCMS.Accounts.OrgMembership,
        Map.merge(%{user_id: user.id, organization_id: org_id, role: :editor}, attrs)
      )

  defp view!(owner, params, org_id \\ Accounts.default_org_id()),
    do:
      Ash.Seed.seed!(KilnCMS.CMS.SavedView, %{
        name: "View #{n()}",
        params: params,
        org_id: org_id,
        owner_id: owner.id
      })

  # Read raw: the column as stored, whoever may read the row.
  defp raw(table, id, column) do
    %{rows: [[value]]} =
      KilnCMS.Repo.query!("SELECT #{column} FROM #{table} WHERE id = $1", [Ecto.UUID.dump!(id)])

    value
  end

  defp grants(table, row),
    do: {raw(table, row.id, "field_grants"), raw(table, row.id, "field_read_grants")}

  setup do
    admin = user(:admin)
    notes = field!(admin, %{name: "notes_#{n()}"})
    secret = field!(admin, %{name: "secret_#{n()}", private: true})
    %{admin: admin, notes: notes, secret: secret, to: "renamed_#{n()}"}
  end

  describe "a top-level rename" do
    test "moves a role's write and read grants for the field's type only", ctx do
      old = "custom_fields.#{ctx.notes.name}"

      role =
        role!(%{
          field_grants: %{"post" => ["title", old], "page" => [old]},
          field_read_grants: %{"post" => ["custom_fields.#{ctx.secret.name}"]}
        })

      rename!(ctx.notes, ctx.to, ctx.admin)
      secret_to = "hidden_#{n()}"
      rename!(ctx.secret, secret_to, ctx.admin)

      assert grants("roles", role) ==
               {%{"post" => ["title", "custom_fields.#{ctx.to}"], "page" => [old]},
                %{"post" => ["custom_fields.#{secret_to}"]}}
    end

    test "moves a membership's grants on the field's site, and not on another site", ctx do
      old = "custom_fields.#{ctx.notes.name}"
      editor = user(:editor)

      here =
        membership!(editor, Accounts.default_org_id(), %{
          field_grants: %{"post" => [old]},
          field_read_grants: %{"post" => [old]}
        })

      elsewhere_org = Ash.Seed.seed!(Organization, %{name: "Other #{n()}", slug: "other-#{n()}"})
      elsewhere = membership!(editor, elsewhere_org.id, %{field_grants: %{"post" => [old]}})

      rename!(ctx.notes, ctx.to, ctx.admin)

      new = "custom_fields.#{ctx.to}"
      assert grants("org_memberships", here) == {%{"post" => [new]}, %{"post" => [new]}}
      assert raw("org_memberships", elsewhere.id, "field_grants") == %{"post" => [old]}
    end

    test "moves the user-column grant, and the editor can write the renamed field", ctx do
      editor = user(:editor, %{field_grants: %{"post" => ["custom_fields.#{ctx.notes.name}"]}})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("users", editor.id, "field_grants") == %{"post" => ["custom_fields.#{ctx.to}"]}

      # A session that loads the account after the rename.
      reloaded = Accounts.get_user!(editor.id, authorize?: false)

      assert {:ok, post} =
               CMS.create_post(
                 %{title: "Granted", slug: "rfr-#{n()}", custom_fields: %{ctx.to => "kept"}},
                 actor: reloaded
               )

      assert post.custom_fields[ctx.to] == "kept"
    end

    test "leaves the user column of an account that is a member of another site", ctx do
      old = "custom_fields.#{ctx.notes.name}"
      editor = user(:editor, %{field_grants: %{"post" => [old]}})
      other = Ash.Seed.seed!(Organization, %{name: "Other #{n()}", slug: "other-#{n()}"})
      membership!(editor, other.id, %{})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("users", editor.id, "field_grants") == %{"post" => [old]}
    end

    test "moves a group's sub-field entries with it", ctx do
      group = field!(ctx.admin, %{name: "dosages_#{n()}", field_type: :group, multiple: true})

      field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})

      role =
        role!(%{
          field_grants: %{
            "post" => ["custom_fields.#{group.name}", "custom_fields.#{group.name}.unit"]
          }
        })

      rename!(group, ctx.to, ctx.admin)

      assert raw("roles", role.id, "field_grants") == %{
               "post" => ["custom_fields.#{ctx.to}", "custom_fields.#{ctx.to}.unit"]
             }
    end

    test "moves a saved view's conditions and field sort, for that type only", ctx do
      old = ctx.notes.name

      post_view =
        view!(ctx.admin, %{
          "type" => "post",
          "cf" => "#{old}:eq:red;zz_other:gte:10",
          "sort" => "-field:#{old}",
          "status" => "draft"
        })

      page_view = view!(ctx.admin, %{"type" => "page", "cf" => "#{old}:eq:red"})
      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("saved_views", post_view.id, "params") == %{
               "type" => "post",
               "cf" => "#{ctx.to}:eq:red;zz_other:gte:10",
               "sort" => "-field:#{ctx.to}",
               "status" => "draft"
             }

      assert raw("saved_views", page_view.id, "params") == page_view.params
    end

    test "moves a view stored without a type when no other field has the name", ctx do
      old = ctx.notes.name
      # A sub-field of the same name is no field a view can name.
      group = field!(ctx.admin, %{name: "dosages_#{n()}", field_type: :group, multiple: true})
      field!(ctx.admin, %{name: old, group_of_id: group.id, content_type: nil})

      # Nor is one on another site, whose own views stay.
      other = other_site!()
      field!(ctx.admin, %{name: old, content_type: :page}, other.id)
      elsewhere = view!(ctx.admin, %{"sort" => "field:#{old}"}, other.id)

      untyped = view!(ctx.admin, %{"cf" => "#{old}:eq:red", "sort" => "field:#{old}"})
      all = view!(ctx.admin, %{"type" => "all", "sort" => "-field:#{old}"})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("saved_views", untyped.id, "params") == %{
               "cf" => "#{ctx.to}:eq:red",
               "sort" => "field:#{ctx.to}"
             }

      assert raw("saved_views", all.id, "params") ==
               %{"type" => "all", "sort" => "-field:#{ctx.to}"}

      assert raw("saved_views", elsewhere.id, "params") == elsewhere.params
    end

    test "leaves a view stored without a type when another type's field has the name", ctx do
      old = ctx.notes.name
      field!(ctx.admin, %{name: old, content_type: :page})
      untyped = view!(ctx.admin, %{"cf" => "#{old}:eq:red", "sort" => "field:#{old}"})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("saved_views", untyped.id, "params") == untyped.params
    end
  end

  describe "a dynamic type's patterns" do
    @columns ~w(slug_pattern alias_pattern seo_title_pattern seo_description_pattern title_template)

    defp type!(admin, attrs, opts \\ []) do
      CMS.create_type_definition!(
        Map.merge(%{name: "rfr_type_#{n()}", label: "Type"}, attrs),
        [actor: admin] ++ opts
      )
    end

    defp type_field!(admin, type, attrs),
      do: field!(admin, Map.merge(%{content_type: nil, type_definition_id: type.id}, attrs))

    defp patterns(type), do: Map.new(@columns, &{&1, raw("type_definitions", type.id, &1)})

    # As stored: a dotted token is only accepted while its field exists.
    defp set_patterns!(type, patterns) do
      for {column, value} <- patterns do
        KilnCMS.Repo.query!("UPDATE type_definitions SET #{column} = $2 WHERE id = $1", [
          Ecto.UUID.dump!(type.id),
          value
        ])
      end
    end

    test "follow the rename, whole tokens and dotted ones, on that type only", ctx do
      stored = %{
        "slug_pattern" => "[yyyy]-[field:town]-[field:town2]",
        "alias_pattern" => "/in/[field:town.label]/[field:town]/[slug]",
        "seo_title_pattern" => "[title] | [field:town]",
        "seo_description_pattern" => "town [field:my_town]",
        "title_template" => ~s|{{ field.town }}, {{ concat(town, "town", town2) }}|
      }

      type = type!(ctx.admin, %{})
      twin = type!(ctx.admin, %{})
      field = type_field!(ctx.admin, type, %{name: "town"})
      type_field!(ctx.admin, twin, %{name: "town"})
      set_patterns!(type, stored)
      set_patterns!(twin, stored)
      before = raw("type_definitions", type.id, "updated_at")

      rename!(field, "city", ctx.admin)

      assert patterns(type) == %{
               "slug_pattern" => "[yyyy]-[field:city]-[field:town2]",
               "alias_pattern" => "/in/[field:city.label]/[field:city]/[slug]",
               "seo_title_pattern" => "[title] | [field:city]",
               "seo_description_pattern" => "town [field:my_town]",
               "title_template" => ~s|{{ field.city }}, {{ concat(city, "town", town2) }}|
             }

      assert patterns(twin) == stored
      assert raw("type_definitions", type.id, "updated_at") == before
    end

    test "a new entry's slug reads the renamed field", ctx do
      type = type!(ctx.admin, %{slug_pattern: "[title]-[field:town]"})
      field = type_field!(ctx.admin, type, %{name: "town"})

      rename!(field, "city", ctx.admin)

      entry =
        CMS.create_entry!(
          %{title: "Fair", type_definition_id: type.id, custom_fields: %{"city" => "Leeds"}},
          actor: ctx.admin
        )

      assert entry.slug == "fair-leeds"
    end

    test "an archived type's rename moves them all, for when it is restored", ctx do
      type = type!(ctx.admin, %{slug_pattern: "[field:town]"})
      field = type_field!(ctx.admin, type, %{name: "town"})
      role = role!(%{field_grants: %{type.name => ["custom_fields.town"]}})
      view = view!(ctx.admin, %{"type" => type.name, "sort" => "field:town"})
      CMS.destroy_type_definition!(type, actor: ctx.admin)

      rename!(field, "city", ctx.admin)

      assert raw("type_definitions", type.id, "slug_pattern") == "[field:city]"
      assert raw("roles", role.id, "field_grants") == %{type.name => ["custom_fields.city"]}
      assert raw("saved_views", view.id, "params")["sort"] == "field:city"
    end

    test "a compiled type's rename, or a sub-field's, changes no type", ctx do
      type = type!(ctx.admin, %{slug_pattern: "[field:unit]-[field:#{ctx.notes.name}]"})
      group = type_field!(ctx.admin, type, %{name: "dose", field_type: :group, multiple: true})
      unit = field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})

      rename!(ctx.notes, ctx.to, ctx.admin)
      rename!(unit, "measure", ctx.admin)

      assert raw("type_definitions", type.id, "slug_pattern") == type.slug_pattern
    end

    test "a pattern the longer name would overflow refuses the rename and says which", ctx do
      padding = String.duplicate("x", KilnCMS.Limits.line() - String.length("[field:town]"))

      type =
        type!(ctx.admin, %{
          slug_pattern: "[field:town]",
          seo_title_pattern: padding <> "[field:town]"
        })

      field = type_field!(ctx.admin, type, %{name: "town"})
      role = role!(%{field_grants: %{type.name => ["custom_fields.town"]}})
      before = patterns(type)

      assert {:error, %Ash.Error.Invalid{errors: [%{field: :name} = error]}} =
               CMS.update_field_definition(field, %{name: "township"}, actor: ctx.admin)

      assert Exception.message(error) =~ "SEO title pattern"
      assert CMS.get_field_definition!(field.id, authorize?: false).name == "town"
      assert patterns(type) == before
      assert raw("roles", role.id, "field_grants") == %{type.name => ["custom_fields.town"]}

      # A name that fits goes through.
      rename!(field, "city", ctx.admin)
      assert raw("type_definitions", type.id, "slug_pattern") == "[field:city]"
    end

    test "roll back with a rename refused later in its transaction", ctx do
      type = type!(ctx.admin, %{slug_pattern: "[field:town]", title_template: "{{ field.town }}"})
      field = type_field!(ctx.admin, type, %{name: "town"})
      untyped = view!(ctx.admin, %{"sort" => "field:town"})

      entry =
        CMS.create_entry!(
          %{title: "Fair", type_definition_id: type.id, custom_fields: %{"town" => "Leeds"}},
          actor: ctx.admin
        )

      # A held map no write produces makes the value sync refuse.
      KilnCMS.Repo.query!(
        """
        UPDATE entries SET working_fields = '{"custom_fields": "town"}'::jsonb,
               working_base = '{"custom_fields": "x"}'::jsonb, working_copy_at = now()
         WHERE id = $1
        """,
        [Ecto.UUID.dump!(entry.id)]
      )

      before = patterns(type)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          CMS.update_field_definition(field, %{name: "city"}, actor: ctx.admin)
        end)

      assert {:error, %{errors: [%FieldValuesNotSynced{subject: :values}]}} = result
      assert patterns(type) == before
      assert raw("saved_views", untyped.id, "params") == untyped.params
    end
  end

  describe "the other fields that name it" do
    # The definition's stored setting, not as the renaming test last read it.
    defp setting(definition, column), do: raw("field_definitions", definition.id, column)

    defp set_setting!(definition, column, value) do
      KilnCMS.Repo.query!("UPDATE field_definitions SET #{column} = $2 WHERE id = $1", [
        Ecto.UUID.dump!(definition.id),
        value
      ])
    end

    # The owner attributes of a field, and the type key a selection names it by.
    defp owner(:compiled, _admin), do: {%{content_type: :post}, "post"}

    defp owner(:dynamic, admin) do
      type = type!(admin, %{})
      {%{content_type: nil, type_definition_id: type.id}, type.name}
    end

    defp computed!(admin, owner, compute, attrs \\ %{}),
      do:
        field!(
          admin,
          owner
          |> Map.merge(%{name: "derived_#{n()}", field_type: :computed, compute: compute})
          |> Map.merge(attrs)
        )

    defp copy!(admin, owner, source, attrs \\ %{}),
      do:
        field!(
          admin,
          owner
          |> Map.merge(%{name: "copy_#{n()}", default_source: :copy_of, default_field: source})
          |> Map.merge(attrs)
        )

    defp selecting!(admin, type, fields, org_id \\ Accounts.default_org_id()),
      do:
        field!(
          admin,
          %{
            content_type: :page,
            name: "linked_#{n()}",
            field_type: :reference,
            target_type: type,
            selection: selection(type, fields)
          },
          org_id
        )

    defp selection(type, fields),
      do: %{"states" => ["published"], "by_type" => %{type => %{"fields" => fields}}}

    for kind <- [:compiled, :dynamic] do
      test "a formula, a copied default and a selection follow it on a #{kind} type", ctx do
        {owner, type} = owner(unquote(kind), ctx.admin)
        town = "town_#{n()}"
        city = "city_#{n()}"
        field = field!(ctx.admin, Map.put(owner, :name, town))
        field!(ctx.admin, Map.put(owner, :name, town <> "2"))

        formula =
          computed!(ctx.admin, owner, ~s|{{ concat(#{town}, "#{town}", #{town}2) }} #{town}|)

        near = computed!(ctx.admin, owner, "{{ #{town}2 }}")
        copy = copy!(ctx.admin, owner, town)
        near_copy = copy!(ctx.admin, owner, town <> "2")
        linked = selecting!(ctx.admin, type, %{town => "Leeds", (town <> "2") => "York"})
        before = setting(formula, "updated_at")

        rename!(field, city, ctx.admin)

        assert setting(formula, "compute") ==
                 ~s|{{ concat(#{city}, "#{town}", #{town}2) }} #{town}|

        assert setting(near, "compute") == "{{ #{town}2 }}"
        assert setting(copy, "default_field") == city
        assert setting(near_copy, "default_field") == town <> "2"

        assert setting(linked, "selection") ==
                 selection(type, %{city => "Leeds", (town <> "2") => "York"})

        assert setting(formula, "updated_at") == before
      end
    end

    test "another type's and another site's are left alone", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))

      {twin, twin_type} = owner(:dynamic, ctx.admin)
      field!(ctx.admin, Map.put(twin, :name, "town"))
      formula = computed!(ctx.admin, twin, "{{ town }}")
      copy = copy!(ctx.admin, twin, "town")
      linked = selecting!(ctx.admin, twin_type, %{"town" => "Leeds"})

      # The same type name on another site is another type.
      other = other_site!()
      there = type!(ctx.admin, %{name: type}, tenant: other.id)

      field!(
        ctx.admin,
        %{content_type: nil, type_definition_id: there.id, name: "town"},
        other.id
      )

      elsewhere = selecting!(ctx.admin, type, %{"town" => "Leeds"}, other.id)

      rename!(field, "city", ctx.admin)

      assert setting(formula, "compute") == "{{ town }}"
      assert setting(copy, "default_field") == "town"
      assert setting(linked, "selection") == linked.selection
      assert setting(elsewhere, "selection") == elsewhere.selection
    end

    test "a field matched by its selection alone keeps its own formula and default", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))

      {twin, _type} = owner(:dynamic, ctx.admin)
      field!(ctx.admin, Map.put(twin, :name, "town"))
      formula = computed!(ctx.admin, twin, "{{ town }}")
      copy = copy!(ctx.admin, twin, "town")

      # No save stores a selection beside either, so it is written raw.
      for row <- [formula, copy],
          do: set_setting!(row, "selection", selection(type, %{"town" => "Leeds"}))

      rename!(field, "city", ctx.admin)

      for row <- [formula, copy],
          do: assert(setting(row, "selection") == selection(type, %{"city" => "Leeds"}))

      assert setting(formula, "compute") == "{{ town }}"
      assert setting(copy, "default_field") == "town"
    end

    test "a selection keeps the moved condition when it already names the new one", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      linked = selecting!(ctx.admin, type, %{"town" => "Leeds"})
      # A condition on a field that has since been deleted.
      both = selection(type, %{"town" => "Leeds", "city" => "gone"})
      set_setting!(linked, "selection", both)

      rename!(field, "city", ctx.admin)

      assert setting(linked, "selection") == selection(type, %{"city" => "Leeds"})
    end

    test "a selection of another shape is left as it is", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      linked = selecting!(ctx.admin, type, %{"town" => "Leeds"})
      malformed = %{"by_type" => %{type => %{"fields" => ["town"]}}}
      set_setting!(linked, "selection", malformed)

      rename!(field, "city", ctx.admin)

      assert setting(linked, "selection") == malformed

      for odd <- [nil, [], %{}, %{"by_type" => []}, %{"by_type" => %{type => "town"}}],
          do: assert(RenameFieldReferences.rewrite_selection(odd, type, "town", "city") == odd)
    end

    test "a formula the longer name would overflow refuses the rename and names it", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      copy = copy!(ctx.admin, owner, "town")
      role = role!(%{field_grants: %{type => ["custom_fields.town"]}})
      full = "{{ town }}" <> String.duplicate("x", Computed.max_length() - 10)
      formula = computed!(ctx.admin, owner, full, %{label: "Address line"})

      assert {:error, %Ash.Error.Invalid{errors: [%{field: :name} = error]}} =
               CMS.update_field_definition(field, %{name: "township"}, actor: ctx.admin)

      assert Exception.message(error) =~ "Address line"
      assert Exception.message(error) =~ "2000"
      assert CMS.get_field_definition!(field.id, authorize?: false).name == "town"
      assert setting(formula, "compute") == full
      assert setting(copy, "default_field") == "town"
      assert raw("roles", role.id, "field_grants") == %{type => ["custom_fields.town"]}

      # A name that fits goes through, and so does a full formula with spaces
      # around it, which the parser does not count.
      set_setting!(formula, "compute", "  " <> full <> "  ")
      rename!(field, "city", ctx.admin)
      assert setting(formula, "compute") =~ "{{ city }}"
    end

    test "a formula already too long, which the rename does not lengthen, refuses nothing",
         ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      formula = computed!(ctx.admin, owner, "{{ town }}")
      over = "{{ town }}" <> String.duplicate("x", Computed.max_length())
      set_setting!(formula, "compute", over)

      rename!(field, "township", ctx.admin)

      assert setting(formula, "compute") == over
    end

    test "roll back with a rename refused later in its transaction", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      formula = computed!(ctx.admin, owner, "{{ town }}")
      copy = copy!(ctx.admin, owner, "town")
      linked = selecting!(ctx.admin, type, %{"town" => "Leeds"})

      # Hides the real table from this connection, so the views' statement,
      # which comes after these, fails.
      KilnCMS.Repo.query!("CREATE TEMP TABLE saved_views (id uuid) ON COMMIT DROP")

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          CMS.update_field_definition(field, %{name: "city"}, actor: ctx.admin)
        end)

      assert {:error, %{errors: [%FieldValuesNotSynced{subject: :references}]}} = result
      assert setting(formula, "compute") == "{{ town }}"
      assert setting(copy, "default_field") == "town"
      assert setting(linked, "selection") == linked.selection
    end

    # The rule is rewritten through the field's own `:update`, which judges the
    # copied default too: it has to have moved by then.
    test "a field that both copies it and has a rule on it follows", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      rule = fn name -> %{"field" => name, "op" => "not_empty"} end
      copy = copy!(ctx.admin, owner, "town", %{visible_when: rule.("town")})

      rename!(field, "city", ctx.admin)

      assert setting(copy, "default_field") == "city"
      assert setting(copy, "visible_when") == rule.("city")
    end

    test "a field that copies it can be saved again", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      copy = copy!(ctx.admin, owner, "town")

      rename!(field, "city", ctx.admin)

      copy = CMS.get_field_definition!(copy.id, actor: ctx.admin)
      saved = CMS.update_field_definition!(copy, %{label: "Again"}, actor: ctx.admin)
      assert {saved.label, saved.default_field} == {"Again", "city"}
    end

    test "a public field's default does not follow onto a private field", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      open = copy!(ctx.admin, owner, "town")
      closed = copy!(ctx.admin, owner, "town", %{private: true})

      CMS.update_field_definition!(field, %{name: "city", private: true}, actor: ctx.admin)

      assert setting(open, "default_field") == "town"
      assert setting(closed, "default_field") == "city"
    end

    test "nor from a struct read while the field was still public", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      read_public = field!(ctx.admin, Map.put(owner, :name, "town"))
      open = copy!(ctx.admin, owner, "town")
      # A save refuses this pair now; an older release could store it.
      Ash.Seed.update!(read_public, %{private: true})

      rename!(read_public, "city", ctx.admin)

      assert CMS.get_field_definition!(read_public.id, authorize?: false).private
      assert setting(open, "default_field") == "town"
    end

    test "a rename that would close a loop between formulas is refused", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      a = computed!(ctx.admin, owner, "{{ slugify(title) }}", %{name: "a"})
      c = computed!(ctx.admin, owner, "{{ upcase(a) }}", %{name: "c"})

      assert {:error, error} =
               CMS.update_field_definition(a, %{name: "x", compute: "{{ c }}"}, actor: ctx.admin)

      assert Exception.message(error) =~ "makes a loop: x → c → x"
      assert setting(c, "compute") == "{{ upcase(a) }}"

      # The rename on its own closes nothing.
      rename!(a, "x", ctx.admin)
      assert setting(c, "compute") == "{{ upcase(x) }}"
    end

    test "a sub-field's rename moves none of them", ctx do
      {owner, type} = owner(:dynamic, ctx.admin)
      group = field!(ctx.admin, Map.merge(owner, %{name: "dose", field_type: :group}))
      unit = field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})
      # Top-level fields of the same name as the sub-field.
      field!(ctx.admin, Map.put(owner, :name, "unit"))
      formula = computed!(ctx.admin, owner, "{{ unit }}")
      copy = copy!(ctx.admin, owner, "unit")
      linked = selecting!(ctx.admin, type, %{"unit" => "mg"})

      rename!(unit, "measure", ctx.admin)

      assert setting(formula, "compute") == "{{ unit }}"
      assert setting(copy, "default_field") == "unit"
      assert setting(linked, "selection") == linked.selection
    end

    test "a published record keeps its computed value through the re-fire", ctx do
      {owner, _type} = owner(:dynamic, ctx.admin)
      field = field!(ctx.admin, Map.put(owner, :name, "town"))
      shout = computed!(ctx.admin, owner, "{{ upcase(town) }}")

      entry =
        CMS.create_entry!(
          %{
            title: "Fair",
            type_definition_id: owner.type_definition_id,
            custom_fields: %{"town" => "Leeds"}
          },
          actor: ctx.admin
        )

      CMS.publish_entry!(entry, %{}, actor: ctx.admin)
      KilnCMS.DataCase.drain_oban()
      assert fired(entry)[shout.name] == "LEEDS"

      rename!(field, "city", ctx.admin)
      KilnCMS.DataCase.drain_oban()

      assert %{"city" => "Leeds"} = fields = fired(entry)
      assert fields[shout.name] == "LEEDS"
      refute Map.has_key?(fields, "town")
    end

    defp fired(entry) do
      {:ok, artifact} =
        KilnCMS.Firing.get_artifact(:entry, entry.id, :json,
          authorize?: false,
          tenant: entry.org_id
        )

      artifact.body["custom_fields"]
    end
  end

  describe "a rename from a struct read before another one" do
    test "is refused as stale and moves nothing", ctx do
      type = type!(ctx.admin, %{slug_pattern: "[field:town]"})
      stale = type_field!(ctx.admin, type, %{name: "town"})
      role = role!(%{field_grants: %{type.name => ["custom_fields.town"]}})
      rename!(stale, "city", ctx.admin)

      assert_stale(CMS.update_field_definition(stale, %{name: "place"}, actor: ctx.admin))

      assert CMS.get_field_definition!(stale.id, authorize?: false).name == "city"
      assert raw("type_definitions", type.id, "slug_pattern") == "[field:city]"
      assert raw("roles", role.id, "field_grants") == %{type.name => ["custom_fields.city"]}
    end

    test "does not move what belongs to a field that has taken the old name", ctx do
      type = type!(ctx.admin, %{})
      stale = type_field!(ctx.admin, type, %{name: "town"})

      entry =
        CMS.create_entry!(
          %{title: "Fair", type_definition_id: type.id, custom_fields: %{"town" => "Leeds"}},
          actor: ctx.admin
        )

      rename!(stale, "city", ctx.admin)
      type_field!(ctx.admin, type, %{name: "town"})
      role = role!(%{field_grants: %{type.name => ["custom_fields.town"]}})

      entry = CMS.get_entry!(entry.id, actor: ctx.admin)

      CMS.update_entry!(entry, %{custom_fields: %{"city" => "Leeds", "town" => "York"}},
        actor: ctx.admin
      )

      assert_stale(CMS.update_field_definition(stale, %{name: "place"}, actor: ctx.admin))

      assert raw("roles", role.id, "field_grants") == %{type.name => ["custom_fields.town"]}
      assert raw("entries", entry.id, "custom_fields") == %{"city" => "Leeds", "town" => "York"}
    end

    defp assert_stale(result) do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} = result
    end
  end

  test "a reference that cannot be moved refuses the rename as :references", ctx do
    role = role!(%{field_grants: %{"post" => ["custom_fields.#{ctx.notes.name}"]}})
    # A table of this test's own connection hides the real one, so the views'
    # statement fails after the grants were moved.
    KilnCMS.Repo.query!("CREATE TEMP TABLE saved_views (id uuid) ON COMMIT DROP")

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        CMS.update_field_definition(ctx.notes, %{name: ctx.to}, actor: ctx.admin)
      end)

    assert {:error, %{errors: [%FieldValuesNotSynced{subject: :references} = error]}} = result
    assert Exception.message(error) =~ "could not move the grants"
    assert log =~ "could not move the grants"
    assert CMS.get_field_definition!(ctx.notes.id, authorize?: false).name == ctx.notes.name
    assert raw("roles", role.id, "field_grants") == role.field_grants
  end

  test "a group sub-field rename moves its own entry", ctx do
    group = field!(ctx.admin, %{name: "dosages_#{n()}", field_type: :group, multiple: true})
    unit = field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})

    role =
      role!(%{field_grants: %{"post" => ["custom_fields.#{group.name}.unit", "title"]}})

    rename!(unit, "measure", ctx.admin)

    assert raw("roles", role.id, "field_grants") == %{
             "post" => ["custom_fields.#{group.name}.measure", "title"]
           }
  end

  test "an item type rename moves its entry under the flexible field", ctx do
    flexible = field!(ctx.admin, %{name: "body_#{n()}", field_type: :flexible})

    quote_type =
      field!(ctx.admin, %{
        name: "quote",
        field_type: :group,
        flex_of_id: flexible.id,
        content_type: nil
      })

    role = role!(%{field_grants: %{"post" => ["custom_fields.#{flexible.name}.quote"]}})

    rename!(quote_type, "pullquote", ctx.admin)

    assert raw("roles", role.id, "field_grants") == %{
             "post" => ["custom_fields.#{flexible.name}.pullquote"]
           }
  end

  test "a row with only unrelated grants for the type is not rewritten", ctx do
    # Another field whose name starts with the renamed one's: not under it.
    near = "custom_fields.#{ctx.notes.name}0"
    grants = %{"post" => ["title", "title", near, "custom_fields.#{ctx.secret.name}"]}
    role = role!(%{field_grants: grants, field_read_grants: grants})
    editor = user(:editor, %{field_grants: grants})
    # A membership's insert takes its own user's row `FOR KEY SHARE`, which
    # would show as a lock below, so it hangs off another account.
    member = user(:editor)
    membership = membership!(member, Accounts.default_org_id(), %{field_grants: grants})

    rename!(ctx.notes, ctx.to, ctx.admin)

    assert grants("roles", role) == {grants, grants}
    assert raw("org_memberships", membership.id, "field_grants") == grants
    assert raw("users", editor.id, "field_grants") == grants

    # Nor locked: the test's transaction is still open, so a row the rename
    # locked `FOR NO KEY UPDATE` would still carry its xmax.
    for {table, id} <- [
          {"roles", role.id},
          {"org_memberships", membership.id},
          {"users", editor.id}
        ] do
      assert raw(table, id, "xmax::text") == "0", "#{table} row was locked"
    end
  end

  describe "an account's own grants on a site it is a member of (#3903)" do
    alias KilnCMS.Accounts.Scoping

    setup ctx do
      %{
        old: "custom_fields.#{ctx.notes.name}",
        new: "custom_fields.#{ctx.to}",
        org: Accounts.default_org_id()
      }
    end

    # The test config turns Scoping's memo off, so this is what an open session
    # reads once its memo has run out.
    defp effective(user, org_id, kind \\ :field_grant),
      do: apply(Scoping, kind, [user, org_id, "post"])

    test "are copied onto the membership when it belongs to several sites", ctx do
      editor =
        user(:editor, %{
          field_grants: %{"post" => ["title", ctx.old], "page" => [ctx.old]},
          field_read_grants: %{"post" => [ctx.old]}
        })

      other = other_site!()
      here = membership!(editor, ctx.org, %{field_grants: %{"page" => ["title"]}})
      elsewhere = membership!(editor, other.id, %{})

      rename!(ctx.notes, ctx.to, ctx.admin)

      # The session's struct, loaded before the rename.
      assert effective(editor, ctx.org) == ["title", ctx.new]
      assert effective(editor, ctx.org, :field_read_grant) == [ctx.new]
      assert effective(editor, other.id) == ["title", ctx.old]

      assert grants("org_memberships", here) ==
               {%{"post" => ["title", ctx.new], "page" => ["title"]}, %{"post" => [ctx.new]}}

      assert grants("org_memberships", elsewhere) == {%{}, %{}}

      assert raw("users", editor.id, "field_grants") == %{
               "post" => ["title", ctx.old],
               "page" => [ctx.old]
             }
    end

    test "are copied on a site that is not the default one", ctx do
      site = other_site!()
      field = field!(ctx.admin, %{name: ctx.notes.name}, site.id)
      only = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      membership!(only, site.id, %{})
      pending = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      waiting = membership!(pending, site.id, %{status: :pending})
      none = user(:editor, %{field_grants: %{"post" => [ctx.old]}})

      CMS.update_field_definition!(field, %{name: ctx.to}, actor: ctx.admin, tenant: site.id)

      assert effective(only, site.id) == [ctx.new]
      assert raw("org_memberships", waiting.id, "field_grants") == %{"post" => [ctx.new]}

      for account <- [only, pending, none],
          do: assert(raw("users", account.id, "field_grants") == %{"post" => [ctx.old]})
    end

    test "are not copied under a role that has a list for the type", ctx do
      editor =
        user(:editor, %{
          field_grants: %{"post" => [ctx.old]},
          field_read_grants: %{"post" => [ctx.old]}
        })

      role = role!(%{field_grants: %{"post" => ["title"]}})
      membership = membership!(editor, ctx.org, %{role_id: role.id})

      rename!(ctx.notes, ctx.to, ctx.admin)

      # The read grants, which the role says nothing about, are.
      assert grants("org_memberships", membership) == {%{}, %{"post" => [ctx.new]}}
      assert effective(editor, ctx.org) == ["title"]
      assert effective(editor, ctx.org, :field_read_grant) == [ctx.new]
    end

    test "a role list that names the field moves, and nothing is copied", ctx do
      editor = user(:editor, %{field_grants: %{"post" => ["title", ctx.old]}})
      role = role!(%{field_grants: %{"post" => [ctx.old]}})
      membership = membership!(editor, ctx.org, %{role_id: role.id})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("org_memberships", membership.id, "field_grants") == %{}
      assert effective(editor, ctx.org) == [ctx.new]
    end

    test "leave a membership's own list, an empty one included", ctx do
      grants = %{field_grants: %{"post" => [ctx.old]}, field_read_grants: %{"post" => [ctx.old]}}
      editor = user(:editor, grants)

      membership =
        membership!(editor, ctx.org, %{
          field_grants: %{"post" => []},
          field_read_grants: %{"post" => ["title", ctx.old]}
        })

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert grants("org_memberships", membership) ==
               {%{"post" => []}, %{"post" => ["title", ctx.new]}}
    end

    test "are not copied when they don't name the field", ctx do
      editor =
        user(:editor, %{
          field_grants: %{"post" => ["title"], "page" => [ctx.old]},
          field_read_grants: %{"post" => [ctx.old]}
        })

      membership = membership!(editor, ctx.org, %{})
      rename!(ctx.notes, ctx.to, ctx.admin)

      assert grants("org_memberships", membership) == {%{}, %{"post" => [ctx.new]}}
    end

    test "follow a sub-field's rename", ctx do
      group = field!(ctx.admin, %{name: "dosages_#{n()}", field_type: :group, multiple: true})
      unit = field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})
      old = "custom_fields.#{group.name}.unit"
      editor = user(:editor, %{field_grants: %{"post" => ["title", old]}})
      membership!(editor, ctx.org, %{})
      membership!(editor, other_site!().id, %{})

      rename!(unit, "measure", ctx.admin)

      assert effective(editor, ctx.org) == ["title", "custom_fields.#{group.name}.measure"]
    end

    test "a member of the default site alone keeps writing in an open session", ctx do
      editor = user(:editor, %{field_grants: %{"post" => ["title", "slug", ctx.old]}})
      membership!(editor, ctx.org, %{})

      rename!(ctx.notes, ctx.to, ctx.admin)
      assert raw("users", editor.id, "field_grants") == %{"post" => ["title", "slug", ctx.new]}

      # `editor` is the struct from before the rename.
      assert {:ok, post} =
               CMS.create_post(
                 %{title: "Open", slug: "rfr-#{n()}", custom_fields: %{ctx.to => "kept"}},
                 actor: editor
               )

      assert post.custom_fields[ctx.to] == "kept"
    end

    test "a refused rename copies nothing and ends no session", ctx do
      editor = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      membership = membership!(editor, ctx.org, %{})
      loner = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      listen(loner)

      # A table of this test's own connection hides the real one, so the views'
      # statement fails after the grants have moved.
      KilnCMS.Repo.query!("CREATE TEMP TABLE saved_views (id uuid) ON COMMIT DROP")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Ash.Error.Invalid{errors: [%FieldValuesNotSynced{}]}} =
                 CMS.update_field_definition(ctx.notes, %{name: ctx.to}, actor: ctx.admin)
      end)

      assert raw("org_memberships", membership.id, "field_grants") == %{}
      assert raw("users", loner.id, "field_grants") == %{"post" => [ctx.old]}
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "only an account with no membership whose grants moved is disconnected", ctx do
      moved = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      unrelated = user(:editor, %{field_grants: %{"post" => ["title"]}})

      # Its list columns move, its grants don't name the field.
      columns =
        user(:editor, %{content_list_columns: %{ctx.org => %{"post" => [ctx.notes.name]}}})

      member = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      membership!(member, ctx.org, %{})
      for account <- [moved, unrelated, columns, member], do: listen(account)

      rename!(ctx.notes, ctx.to, ctx.admin)

      topic = KilnCMS.Accounts.SessionEviction.topic(moved.id)
      assert_received %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic}
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "inside a larger transaction the reconnect waits for its commit", ctx do
      loner = user(:editor, %{field_grants: %{"post" => [ctx.old]}})
      listen(loner)

      rename = fn result ->
        KilnCMS.AfterCommit.deferring(fn ->
          field = CMS.get_field_definition!(ctx.notes.id, actor: ctx.admin)
          rename!(field, "renamed_#{n()}", ctx.admin)
          refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
          result
        end)
      end

      rename.({:error, :rolled_back})
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      rename.({:ok, :committed})
      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    defp listen(user),
      do: KilnCMSWeb.Endpoint.subscribe(KilnCMS.Accounts.SessionEviction.topic(user.id))
  end

  describe "content list columns" do
    test "move on the field's site and type, deduped, and nowhere else", ctx do
      org = Accounts.default_org_id()
      other_org = Ecto.UUID.generate()
      old = ctx.notes.name

      columns = %{
        org => %{"post" => ["a", old, ctx.to], "page" => [old]},
        other_org => %{"post" => [old]}
      }

      # A member of another site too: the columns are per site, so they move.
      editor = user(:editor, %{content_list_columns: columns})
      elsewhere = Ash.Seed.seed!(Organization, %{name: "Other #{n()}", slug: "other-#{n()}"})
      membership!(editor, elsewhere.id, %{})
      untouched = user(:editor, %{content_list_columns: %{org => %{"post" => ["a"]}}})

      rename!(ctx.notes, ctx.to, ctx.admin)

      assert raw("users", editor.id, "content_list_columns") == %{
               org => %{"post" => ["a", ctx.to], "page" => [old]},
               other_org => %{"post" => [old]}
             }

      assert raw("users", untouched.id, "content_list_columns") == %{org => %{"post" => ["a"]}}
    end

    test "a sub-field rename moves no column", ctx do
      group = field!(ctx.admin, %{name: "dosages_#{n()}", field_type: :group, multiple: true})
      unit = field!(ctx.admin, %{name: "unit", group_of_id: group.id, content_type: nil})
      columns = %{Accounts.default_org_id() => %{"post" => ["unit"]}}
      editor = user(:editor, %{content_list_columns: columns})

      rename!(unit, "measure", ctx.admin)

      assert raw("users", editor.id, "content_list_columns") == columns
    end
  end

  test "an entry already naming the new key is not duplicated", ctx do
    old = "custom_fields.#{ctx.notes.name}"
    new = "custom_fields.#{ctx.to}"
    role = role!(%{field_grants: %{"post" => [new, "title", old]}})
    editor = user(:editor, %{field_read_grants: %{"post" => [old, new]}})

    view =
      view!(ctx.admin, %{
        "type" => "post",
        "cf" => "#{ctx.notes.name}:eq:a;#{ctx.to}:eq:stale;#{ctx.to}:gte:1"
      })

    rename!(ctx.notes, ctx.to, ctx.admin)

    assert raw("roles", role.id, "field_grants") == %{"post" => [new, "title"]}
    assert raw("users", editor.id, "field_read_grants") == %{"post" => [new]}

    # The moved condition wins its field and op; canonical order (field, op).
    assert raw("saved_views", view.id, "params")["cf"] == "#{ctx.to}:eq:a;#{ctx.to}:gte:1"
  end

  test "a delete leaves every grant and view as it was", ctx do
    old = "custom_fields.#{ctx.notes.name}"
    role = role!(%{field_grants: %{"post" => [old]}, field_read_grants: %{"post" => [old]}})
    editor = user(:editor, %{field_grants: %{"post" => [old]}})
    view = view!(ctx.admin, %{"type" => "post", "sort" => "field:#{ctx.notes.name}"})

    CMS.destroy_field_definition!(ctx.notes, actor: ctx.admin)

    assert grants("roles", role) == {%{"post" => [old]}, %{"post" => [old]}}
    assert raw("users", editor.id, "field_grants") == %{"post" => [old]}
    assert raw("saved_views", view.id, "params") == view.params
  end

  test "a rename refused later in its transaction moves no grant or view", ctx do
    old = "custom_fields.#{ctx.notes.name}"
    role = role!(%{field_grants: %{"post" => [old]}})
    editor = user(:editor, %{field_grants: %{"post" => [old]}})
    view = view!(ctx.admin, %{"type" => "post", "sort" => "field:#{ctx.notes.name}"})

    # A held copy whose base is not a fingerprint makes the value sync, which
    # runs after the grants moved, refuse the rename (#3372).
    post =
      CMS.create_post!(
        %{title: "Live", slug: "rfr-#{n()}", custom_fields: %{ctx.notes.name => "v"}},
        actor: ctx.admin
      )

    CMS.publish_post!(post, %{}, actor: ctx.admin)
    KilnCMS.DataCase.drain_oban()
    post = CMS.get_post!(post.id, authorize?: false, tenant: post.org_id)

    {:ok, _saved} =
      CMS.save_post_working_copy(
        post,
        %{fields: %{"custom_fields" => %{ctx.notes.name => "held"}}},
        actor: ctx.admin,
        tenant: post.org_id
      )

    KilnCMS.Repo.query!(~s(UPDATE posts SET working_base = '"x"'::jsonb WHERE id = $1), [
      Ecto.UUID.dump!(post.id)
    ])

    {result, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        CMS.update_field_definition(ctx.notes, %{name: ctx.to}, actor: ctx.admin)
      end)

    assert {:error, %Ash.Error.Invalid{errors: [%FieldValuesNotSynced{}]}} = result
    assert CMS.get_field_definition!(ctx.notes.id, authorize?: false).name == ctx.notes.name
    assert raw("roles", role.id, "field_grants") == %{"post" => [old]}
    assert raw("users", editor.id, "field_grants") == %{"post" => [old]}
    assert raw("saved_views", view.id, "params") == view.params
  end

  describe "the pure rewrites" do
    test "leave a malformed grant map as it is" do
      plan = %{type: "post", entry: fn _ -> "x" end}

      assert RenameFieldReferences.rewrite_grant_map(%{"post" => "custom_fields"}, plan) ==
               %{"post" => "custom_fields"}

      assert RenameFieldReferences.rewrite_grant_map(%{"post" => [1]}, plan) == %{"post" => [1]}
      assert RenameFieldReferences.rewrite_grant_map(nil, plan) == nil
    end

    test "leave a cf that does not name the field byte for byte" do
      params = %{"cf" => "b:eq:1;a:eq:2", "sort" => "title"}
      assert RenameFieldReferences.rewrite_view_params(params, "c", "d") == params
    end

    test "trim a cf the longer name pushes past what a view stores, from the end" do
      value = String.duplicate("v", 140)
      cf = Enum.map_join(~w(eq gte lte neq), ";", &"a:#{&1}:#{value}")
      assert String.length(cf) <= KilnCMS.CMS.SavedView.max_cf_length()

      to = String.duplicate("b", 30)
      %{"cf" => moved} = RenameFieldReferences.rewrite_view_params(%{"cf" => cf}, "a", to)

      assert String.length(moved) <= KilnCMS.CMS.SavedView.max_cf_length()
      assert moved == Enum.map_join(~w(eq gte lte), ";", &"#{to}:#{&1}:#{value}")
    end

    test "keep a segment that does not parse, after the rest" do
      assert RenameFieldReferences.rewrite_view_params(%{"cf" => "junk;c:eq:x%20y"}, "c", "a") ==
               %{"cf" => "a:eq:x%20y;junk"}
    end
  end
end
