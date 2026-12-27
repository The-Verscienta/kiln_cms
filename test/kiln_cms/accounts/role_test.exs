defmodule KilnCMS.Accounts.RoleTest do
  @moduledoc "Custom roles + read-through-role scope resolution (#332, slice 4)."
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "role-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp slug, do: "role-#{System.unique_integer([:positive])}"

  defp seed_role(attrs) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.Role,
      Map.merge(
        %{
          name: "Role #{System.unique_integer([:positive])}",
          org_id: Accounts.default_org_id()
        },
        attrs
      )
    )
  end

  defp membership(user, attrs) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.OrgMembership,
      Map.merge(
        %{
          user_id: user.id,
          organization_id: Accounts.default_org_id(),
          role: :editor
        },
        attrs
      )
    )
  end

  describe "role management" do
    test "admins manage roles; editors cannot" do
      admin = user(:admin)
      editor = user(:editor)

      {:ok, role} =
        Accounts.create_role(
          %{name: "Blog editor", editable_types: ["post"], org_id: Accounts.default_org_id()},
          actor: admin
        )

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.create_role(%{name: "Nope", org_id: Accounts.default_org_id()},
                 actor: editor
               )

      assert {:ok, _} = Accounts.update_role(role, %{description: "Posts only"}, actor: admin)
      assert :ok = Accounts.destroy_role(role, actor: admin)
    end

    test "an update from a struct read before its grants moved is refused (#3902)" do
      admin = user(:admin)
      old = %{"post" => ["custom_fields.old"]}
      new = %{"post" => ["custom_fields.new"]}
      editor = user(:editor)

      for {table, record, update} <- [
            {"roles", seed_role(%{field_grants: old, field_read_grants: old}),
             &Accounts.update_role/3},
            {"org_memberships", membership(editor, %{field_grants: old, field_read_grants: old}),
             &Accounts.update_org_membership/3}
          ],
          column <- ["field_grants", "field_read_grants"] do
        write = fn grants ->
          KilnCMS.Repo.query!("UPDATE #{table} SET #{column} = $2 WHERE id = $1", [
            Ecto.UUID.dump!(record.id),
            grants
          ])
        end

        write.(new)

        assert {:error, %{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 update.(record, %{editable_types: ["post"]}, actor: admin)

        write.(old)
      end
    end

    test "an update over untouched grants goes through, empty ones included" do
      admin = user(:admin)
      role = seed_role(%{field_grants: %{"post" => ["title"], "page" => []}})
      assert {:ok, role} = Accounts.update_role(role, %{field_grants: %{}}, actor: admin)
      assert {:ok, role} = Accounts.update_role(role, %{description: "Empty"}, actor: admin)
      assert role.field_grants == %{}
    end

    # The team page's pickers (#2141) only shape what reaches `update_role`;
    # who may send it is still the policy's call.
    test "an editor cannot update a role" do
      role = seed_role(%{field_grants: %{"post" => ["title"]}})

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.update_role(role, %{field_grants: %{}}, actor: user(:editor))
    end

    test "a site admin by membership only, not a platform admin, cannot update a role" do
      role = seed_role(%{editable_types: ["post"]})
      site_admin = user(:editor)
      membership(site_admin, %{role: :admin})

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.update_role(role, %{editable_types: []}, actor: site_admin)

      assert Accounts.get_role!(role.id, authorize?: false).editable_types == ["post"]
    end

    @tag :console_host_declared
    test "a membership cannot be bound to another org's role" do
      admin = user(:admin)

      other_org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Other #{System.unique_integer([:positive])}",
          slug: "other-#{System.unique_integer([:positive])}"
        })

      foreign_role = seed_role(%{org_id: other_org.id})
      editor = user(:editor)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Accounts.create_org_membership(
                 %{
                   user_id: editor.id,
                   organization_id: Accounts.default_org_id(),
                   role: :editor,
                   role_id: foreign_role.id
                 },
                 actor: admin
               )

      assert Exception.message(error) =~ "role of this organization"

      # Same-org roles bind fine.
      home_role = seed_role(%{})

      assert {:ok, _} =
               Accounts.create_org_membership(
                 %{
                   user_id: editor.id,
                   organization_id: Accounts.default_org_id(),
                   role: :editor,
                   role_id: home_role.id
                 },
                 actor: admin
               )
    end

    test "role names are unique per org" do
      admin = user(:admin)
      org_id = Accounts.default_org_id()

      {:ok, _} = Accounts.create_role(%{name: "Twin", org_id: org_id}, actor: admin)
      assert {:error, _} = Accounts.create_role(%{name: "Twin", org_id: org_id}, actor: admin)
    end
  end

  describe "scope resolution through the role" do
    test "a membership's role bundle applies to authoring" do
      blog_editor = seed_role(%{editable_types: ["post"]})
      editor = user(:editor)
      membership(editor, %{role_id: blog_editor.id})

      assert {:ok, _} = CMS.create_post(%{title: "P", slug: slug()}, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.create_page(%{title: "Pg", slug: slug()}, actor: editor)
    end

    test "the role bundles all three axes" do
      admin = user(:admin)
      draft = CMS.create_page!(%{title: "Draft", slug: slug()}, actor: admin)
      post = CMS.create_post!(%{title: "P", slug: slug()}, actor: admin)

      bundle =
        seed_role(%{readable_types: ["post"], field_grants: %{"post" => ["title"]}})

      editor = user(:editor)
      membership(editor, %{role_id: bundle.id})

      # readable_types via role: page drafts invisible.
      refute draft.id in (CMS.list_pages!(actor: editor) |> Enum.map(& &1.id))

      # field_grants via role: only title changes allowed on posts.
      assert {:ok, post} = CMS.update_post(post, %{title: "Renamed"}, actor: editor)

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_post(post, %{excerpt: "Nope"}, actor: editor)
    end

    test "a membership's own scope overrides its role per axis" do
      role = seed_role(%{editable_types: ["post"]})
      editor = user(:editor)
      # The member-level override widens this member to pages despite the role.
      membership(editor, %{role_id: role.id, editable_types: ["page"]})

      assert {:ok, _} = CMS.create_page(%{title: "Pg", slug: slug()}, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.create_post(%{title: "P", slug: slug()}, actor: editor)
    end

    test "deleting a role falls memberships back to their own scope" do
      role = seed_role(%{editable_types: ["post"]})
      admin = user(:admin)
      editor = user(:editor)
      membership(editor, %{role_id: role.id})

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.create_page(%{title: "Pg", slug: slug()}, actor: editor)

      :ok = Accounts.destroy_role(role, actor: admin)

      assert {:ok, _} = CMS.create_page(%{title: "Pg", slug: slug()}, actor: editor)
    end
  end
end
