defmodule KilnCMS.CMS.EditorialReadScopeTest do
  @moduledoc """
  The editorial read scope as comments and tasks apply it
  (`KilnCMS.CMS.EditorialReadScope`): who reads what hangs off content, by the
  stored type name, and the three shapes of that decision (`allowed/2`,
  `reader?/3`, `readers/3,5`) agreeing with each other and with the content
  read check (`KilnCMS.CMS.Checks.ReadableContentType`).
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Checks.ReadableContentType
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.EditorialReadScope

  defp unique, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "read-scope-#{unique()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp membership(user, org_id, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: :editor}, attrs)
    )
  end

  defp seed_role(org_id, attrs) do
    Ash.Seed.seed!(
      Accounts.Role,
      Map.merge(%{name: "Role #{unique()}", org_id: org_id}, attrs)
    )
  end

  defp tenant, do: Accounts.default_org_id()

  defp dynamic_type!(org_id \\ nil) do
    admin = user(:admin)

    CMS.create_type_definition!(%{name: "recipe#{unique()}", label: "Recipe"},
      actor: admin,
      tenant: org_id
    )
  end

  describe "allowed/2 and reader?/3" do
    test "a platform admin reads every type, known or not" do
      admin = user(:admin)

      assert EditorialReadScope.allowed(admin, tenant()) == :all
      assert EditorialReadScope.reader?(admin, tenant(), "page")
      assert EditorialReadScope.reader?(admin, tenant(), "no_such_type")
    end

    test "an org admin by membership reads every type on that org only" do
      site = KilnCMS.OrgFixtures.org("read-scope-admin")
      elsewhere = KilnCMS.OrgFixtures.org("read-scope-admin-elsewhere")
      member_admin = user(:viewer)
      membership(member_admin, site.id, %{role: :admin})

      assert EditorialReadScope.allowed(member_admin, site.id) == :all
      assert EditorialReadScope.reader?(member_admin, site.id, "page")
      assert EditorialReadScope.allowed(member_admin, elsewhere.id) == :none
      refute EditorialReadScope.reader?(member_admin, elsewhere.id, "page")
    end

    test "an unscoped editor reads every type, an unknown name included" do
      editor = user(:editor)

      assert EditorialReadScope.allowed(editor, tenant()) == :all
      assert EditorialReadScope.reader?(editor, tenant(), "page")
      assert EditorialReadScope.reader?(editor, tenant(), "no_such_type")
    end

    test "readable_types [\"post\"] reads posts and not pages" do
      editor = user(:editor, %{readable_types: ["post"]})

      assert EditorialReadScope.allowed(editor, tenant()) == {:only, ["post"]}
      assert EditorialReadScope.reader?(editor, tenant(), "post")
      refute EditorialReadScope.reader?(editor, tenant(), "page")
    end

    test "an explicit editable_types entry is unioned into a readable scope" do
      editor = user(:editor, %{readable_types: ["post"], editable_types: ["page"]})

      assert {:only, names} = EditorialReadScope.allowed(editor, tenant())
      assert Enum.sort(names) == ["page", "post"]
      assert EditorialReadScope.reader?(editor, tenant(), "page")
      refute EditorialReadScope.reader?(editor, tenant(), "gone_type")
    end

    test "an editable_types scope with an empty readable scope reads every type" do
      editor = user(:editor, %{editable_types: ["post"]})

      assert EditorialReadScope.allowed(editor, tenant()) == :all
      assert EditorialReadScope.reader?(editor, tenant(), "page")
    end

    test "the \"entry\" group covers every admin-defined type's name" do
      definition = dynamic_type!()
      entry_editor = user(:editor, %{readable_types: ["entry"]})
      post_editor = user(:editor, %{readable_types: ["post"]})

      assert ContentTypes.scope_group_for_stored_name(definition.name, tenant()) == "entry"
      assert EditorialReadScope.reader?(entry_editor, tenant(), definition.name)
      refute EditorialReadScope.reader?(entry_editor, tenant(), "page")
      refute EditorialReadScope.reader?(post_editor, tenant(), definition.name)

      assert {:only, names} = EditorialReadScope.allowed(entry_editor, tenant())
      assert definition.name in names
      refute "page" in names
    end

    test "an archived dynamic type stays in the \"entry\" group" do
      definition = dynamic_type!()
      CMS.destroy_type_definition!(definition, actor: user(:admin))
      entry_editor = user(:editor, %{readable_types: ["entry"]})

      refute definition.name in Enum.map(ContentTypes.dynamic_all(tenant()), & &1.type)
      assert ContentTypes.scope_group_for_stored_name(definition.name, tenant()) == "entry"
      assert EditorialReadScope.reader?(entry_editor, tenant(), definition.name)
      assert {:only, names} = EditorialReadScope.allowed(entry_editor, tenant())
      assert definition.name in names
    end

    test "a name that names no type passes only an unrestricted scope" do
      scoped = user(:editor, %{readable_types: ["post", "entry"]})
      unscoped = user(:editor)

      assert ContentTypes.scope_group_for_stored_name("gone_type", tenant()) == nil
      refute EditorialReadScope.reader?(scoped, tenant(), "gone_type")
      assert EditorialReadScope.reader?(unscoped, tenant(), "gone_type")
    end

    test "another site's dynamic type is no type here" do
      site = KilnCMS.OrgFixtures.org("read-scope-foreign-type")
      definition = dynamic_type!(site.id)
      entry_editor = user(:editor, %{readable_types: ["entry"]})

      assert ContentTypes.scope_group_for_stored_name(definition.name, site.id) == "entry"
      assert ContentTypes.scope_group_for_stored_name(definition.name, tenant()) == nil
      refute EditorialReadScope.reader?(entry_editor, tenant(), definition.name)
    end

    test "a viewer, a foreign-org member and a pending registration read nothing" do
      site = KilnCMS.OrgFixtures.org("read-scope-none")
      elsewhere = KilnCMS.OrgFixtures.org("read-scope-none-elsewhere")
      viewer = user(:viewer)
      foreign = user(:editor)
      membership(foreign, elsewhere.id)
      pending = user(:editor)
      membership(pending, site.id, %{status: :pending})

      for {person, org} <- [{viewer, tenant()}, {foreign, site.id}, {pending, site.id}] do
        assert EditorialReadScope.allowed(person, org) == :none
        refute EditorialReadScope.reader?(person, org, "page")
      end

      assert EditorialReadScope.allowed(nil, tenant()) == :none
      refute EditorialReadScope.reader?(nil, tenant(), "page")
    end

    test "a custom role's readable_types scopes its members" do
      site = KilnCMS.OrgFixtures.org("read-scope-role")
      role = seed_role(site.id, %{readable_types: ["post"]})
      editor = user(:editor)
      membership(editor, site.id, %{role_id: role.id})

      assert EditorialReadScope.allowed(editor, site.id) == {:only, ["post"]}
      refute EditorialReadScope.reader?(editor, site.id, "page")
    end

    test "the scope is per org" do
      scoped_site = KilnCMS.OrgFixtures.org("read-scope-per-org")
      free_site = KilnCMS.OrgFixtures.org("read-scope-per-org-free")
      editor = user(:editor)
      membership(editor, scoped_site.id, %{readable_types: ["post"]})
      membership(editor, free_site.id)

      refute EditorialReadScope.reader?(editor, scoped_site.id, "page")
      assert EditorialReadScope.reader?(editor, free_site.id, "page")
    end
  end

  # The content read check and this module answer the same question for
  # different things — content rows, and what hangs off them by type. They
  # must not drift: an editor who reads a type's drafts reads its discussion.
  describe "agrees with ReadableContentType" do
    test "over the same actors and types" do
      site = KilnCMS.OrgFixtures.org("read-scope-parity")
      definition = dynamic_type!(site.id)
      role = seed_role(site.id, %{readable_types: ["page"]})

      role_member = user(:editor)
      membership(role_member, site.id, %{role_id: role.id})
      union_member = user(:editor)
      membership(union_member, site.id, %{readable_types: ["post"], editable_types: ["page"]})
      entry_member = user(:editor)
      membership(entry_member, site.id, %{readable_types: ["entry"]})
      viewer_member = user(:editor)
      membership(viewer_member, site.id, %{role: :viewer})
      pending = user(:editor)
      membership(pending, site.id, %{status: :pending})
      foreign = user(:editor)
      membership(foreign, tenant())

      people = [
        user(:admin),
        user(:editor),
        user(:editor, %{readable_types: ["post"]}),
        user(:editor, %{editable_types: ["post"]}),
        user(:viewer),
        role_member,
        union_member,
        entry_member,
        viewer_member,
        pending,
        foreign
      ]

      types = [
        {CMS.Page, "page"},
        {CMS.Post, "post"},
        {CMS.Entry, definition.name}
      ]

      for org <- [site.id, tenant()], person <- people, {resource, name} <- types do
        expected = ReadableContentType.match?(person, %{resource: resource, subject: org}, [])

        stored =
          if resource == CMS.Entry and org != site.id, do: nil, else: name

        if stored do
          assert EditorialReadScope.reader?(person, org, stored) == expected,
                 "reader?/3 disagrees with ReadableContentType for #{person.email} " <>
                   "on #{name} in #{org}"
        end
      end
    end
  end

  describe "readers/3 and readers/5" do
    test "agree with reader?/3 for every kind of account, without a read per account" do
      site = KilnCMS.OrgFixtures.org("read-scope-bulk")
      elsewhere = KilnCMS.OrgFixtures.org("read-scope-bulk-elsewhere")
      role = seed_role(site.id, %{readable_types: ["post"]})

      role_member = user(:editor)
      membership(role_member, site.id, %{role_id: role.id})
      scoped_member = user(:editor)
      membership(scoped_member, site.id, %{readable_types: ["page"]})
      free_member = user(:viewer)
      membership(free_member, site.id)
      viewer_member = user(:editor)
      membership(viewer_member, site.id, %{role: :viewer})
      admin_member = user(:viewer)
      membership(admin_member, site.id, %{role: :admin})
      pending = user(:editor)
      membership(pending, site.id, %{status: :pending})
      foreign = user(:editor)
      membership(foreign, elsewhere.id)
      platform_admin_elsewhere = user(:admin)
      membership(platform_admin_elsewhere, elsewhere.id)

      people = [
        role_member,
        scoped_member,
        free_member,
        viewer_member,
        admin_member,
        pending,
        foreign,
        platform_admin_elsewhere,
        # Membership-less (legacy) accounts: a tier on the default org only.
        user(:editor),
        user(:editor, %{readable_types: ["post"]}),
        user(:viewer),
        user(:admin)
      ]

      for org <- [site.id, elsewhere.id, tenant()], type <- ["page", "post", "gone_type"] do
        expected =
          people |> Enum.filter(&EditorialReadScope.reader?(&1, org, type)) |> ids()

        assert people |> EditorialReadScope.readers(org, type) |> ids() == expected,
               "readers/3 disagrees with reader?/3 on #{type} in #{org}"
      end

      # Not vacuous: the role scopes its member, and the legacy editor is a
      # reader on the default org only.
      refute role_member.id in ids(EditorialReadScope.readers(people, site.id, "page"))
      assert role_member.id in ids(EditorialReadScope.readers(people, site.id, "post"))
    end

    test "refuse a membership whose custom role was not loaded" do
      site = KilnCMS.OrgFixtures.org("read-scope-not-loaded")
      role = seed_role(site.id, %{readable_types: ["post"]})
      editor = user(:editor)
      membership(editor, site.id, %{role_id: role.id})

      [row] = Accounts.list_memberships_for_org!(site.id, authorize?: false)

      assert_raise ArgumentError, ~r/custom_role loaded/, fn ->
        EditorialReadScope.readers([editor], site.id, "page", %{editor.id => row}, MapSet.new())
      end

      assert_raise ArgumentError, fn ->
        Scoping.editorial_read_for_affiliation(editor, site.id, {:member, row})
      end
    end
  end

  defp ids(users), do: users |> Enum.map(& &1.id) |> Enum.sort()
end
