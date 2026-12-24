defmodule KilnCMS.CMS.RenameFieldReferencesTest do
  @moduledoc """
  A custom field rename moves the grants and saved views that name it (#3374,
  `Changes.RenameFieldReferences`): role and membership grants of the field's
  site, the default site's user-column grants, and the `cf` and `sort` of the
  site's saved views of the field's type, or of no type when the name is the
  only one of its kind; and the field's dynamic type's patterns (#3902). In the
  rename's own transaction, so a refused rename moves none of them; a delete
  moves none of them either.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RenameFieldReferences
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
      name = "rfr_type_#{n()}"

      CMS.create_type_definition!(
        Map.merge(%{name: name, label: "Type"}, attrs),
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
