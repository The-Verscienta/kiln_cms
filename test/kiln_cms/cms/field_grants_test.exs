defmodule KilnCMS.CMS.FieldGrantsTest do
  @moduledoc "Per-field write grants for editors (granular RBAC #332, slice 3)."
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS

  require Ash.Query

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "grants-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp slug, do: "grants-#{System.unique_integer([:positive])}"

  defp post!(actor), do: CMS.create_post!(%{title: "Post", slug: slug()}, actor: actor)

  describe "enforcement on update" do
    test "a granted editor may change granted fields and nothing else" do
      admin = user(:admin)
      post = post!(admin)
      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})

      assert {:ok, updated} = CMS.update_post(post, %{title: "Renamed"}, actor: editor)

      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.update_post(updated, %{excerpt: "New excerpt"}, actor: editor)

      assert Exception.message(error) =~ "field grant"
    end

    test "resubmitting unchanged values is not a violation (form-style saves)" do
      admin = user(:admin)
      post = post!(admin)
      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})

      # The editor form posts every field; unchanged values must pass.
      assert {:ok, _} =
               CMS.update_post(post, %{title: "Renamed", slug: post.slug, locale: post.locale},
                 actor: editor
               )
    end

    # The lock is written from arguments, which the accept-list check never
    # walked: an editor granted one field could unlock a live page.
    test "setting or removing the passphrase requires the access_password grant" do
      admin = user(:admin)
      post = CMS.update_post!(post!(admin), %{access_password: "shared secret"}, actor: admin)
      title_only = user(:editor, %{field_grants: %{"post" => ["title"]}})

      for params <- [%{remove_access_password: true}, %{access_password: "another secret"}] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 CMS.update_post(post, params, actor: title_only)

        assert Exception.message(error) =~ "field grant"
      end

      reloaded = CMS.get_post!(post.id, actor: admin)
      assert reloaded.access_password_hash == post.access_password_hash

      # What a form posts on every save is not a change to the lock.
      assert {:ok, post} =
               CMS.update_post(post, %{title: "Renamed", remove_access_password: false},
                 actor: title_only
               )

      granted = user(:editor, %{field_grants: %{"post" => ["title", "access_password"]}})

      assert {:ok, unlocked} =
               CMS.update_post(post, %{remove_access_password: true}, actor: granted)

      assert is_nil(unlocked.access_password_hash)
    end

    test "the block_tree argument requires the blocks grant" do
      admin = user(:admin)
      post = post!(admin)

      title_only = user(:editor, %{field_grants: %{"post" => ["title"]}})

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_post(
                 post,
                 %{block_tree: [%{"_type" => "heading", "text" => "hi", "level" => 2}]},
                 actor: title_only
               )

      blocks_granted = user(:editor, %{field_grants: %{"post" => ["title", "blocks"]}})

      assert {:ok, _} =
               CMS.update_post(
                 post,
                 %{block_tree: [%{"_type" => "heading", "text" => "hi", "level" => 2}]},
                 actor: blocks_granted
               )
    end

    test "workflow transitions are unaffected by a narrow grant" do
      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})
      post = CMS.create_post!(%{title: "Mine", slug: slug()}, actor: editor)

      # submit_for_review changes :state internally — no user-supplied content
      # attributes, so the grant does not block the verb.
      assert {:ok, _} = CMS.submit_post_for_review(post, actor: editor)
    end

    test "types without a grant entry, admins, and creates are unrestricted" do
      admin = user(:admin, %{field_grants: %{"post" => ["title"]}})
      editor = user(:editor, %{field_grants: %{"page" => ["title"]}})

      # No "post" entry in the editor's grants → posts unrestricted.
      post = post!(admin)
      assert {:ok, post} = CMS.update_post(post, %{excerpt: "Free"}, actor: editor)

      # Admin grants are ignored.
      assert {:ok, _} = CMS.update_post(post, %{excerpt: "Also free"}, actor: admin)

      # Creating a new post is gated by editable_types, not field grants.
      assert {:ok, _} = CMS.create_post(%{title: "New", slug: slug()}, actor: editor)
    end
  end

  describe "grantable_fields/1 (#2141)" do
    alias KilnCMS.CMS.Changes.EnforceFieldGrants
    alias KilnCMS.CMS.ContentTypes

    # Update actions whose accepted attributes are system bookkeeping, not
    # anything an editor changes from the editor — the picker does not offer
    # them, and a new one landing here must be a decision, not drift.
    @internal ~w(published_version_id published_at author_id type_definition_id)

    defp descriptor(type), do: Enum.find(ContentTypes.all(), &(&1.type == type))

    defp dynamic_descriptor(excerpt?) do
      %{resource: nil, source: :dynamic, excerpt?: excerpt?}
    end

    test "a post's grantable fields lead with title and blocks and hide the working copy" do
      fields = EnforceFieldGrants.grantable_fields(descriptor(:post))

      assert ["title", "blocks" | _] = fields
      assert "custom_fields" in fields
      assert "excerpt" in fields
      assert "parent_id" in fields
      refute "working_title" in fields
      refute "working_blocks" in fields
      assert fields == Enum.uniq(fields)
    end

    test "a dynamic type drops type_definition_id, and excerpt unless it has one" do
      without = EnforceFieldGrants.grantable_fields(dynamic_descriptor(false))
      with_excerpt = EnforceFieldGrants.grantable_fields(dynamic_descriptor(true))

      refute "type_definition_id" in without
      refute "excerpt" in without
      assert "excerpt" in with_excerpt
      assert ["title", "blocks" | _] = without
    end

    test "every field an update action accepts is offered or deliberately internal" do
      for {resource, descriptor} <- [
            {KilnCMS.CMS.Post, descriptor(:post)},
            {KilnCMS.CMS.Page, descriptor(:page)},
            {KilnCMS.CMS.Entry, dynamic_descriptor(true)}
          ],
          action <- Ash.Resource.Info.actions(resource),
          action.type == :update,
          attr <- action.accept do
        name =
          case attr do
            :working_title -> "title"
            :working_blocks -> "blocks"
            attr -> to_string(attr)
          end

        assert name in EnforceFieldGrants.grantable_fields(descriptor) or name in @internal,
               "#{inspect(resource)}.#{action.name} accepts #{name}, which is neither " <>
                 "offered by grantable_fields/1 nor listed as internal"
      end
    end

    test "an offered name, granted alone, lets the editor change that field" do
      admin = user(:admin)
      offered = EnforceFieldGrants.grantable_fields(descriptor(:post))

      for {field, attrs} <- [
            {"title", %{title: "Renamed"}},
            {"slug", %{slug: slug()}},
            {"excerpt", %{excerpt: "Changed"}},
            {"seo_title", %{seo_title: "Changed"}}
          ] do
        assert field in offered
        post = post!(admin)
        editor = user(:editor, %{field_grants: %{"post" => [field]}})

        assert {:ok, _} = CMS.update_post(post, attrs, actor: editor),
               "granting #{field} alone did not allow changing it"
      end
    end
  end

  describe "review fixes" do
    test "a field-granted editor cannot bypass the grant via restore_version" do
      admin = user(:admin)
      post = post!(admin)
      {:ok, post} = CMS.update_post(post, %{title: "Second revision"}, actor: admin)

      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})

      version =
        KilnCMS.CMS.Post.Version
        |> Ash.Query.filter(version_source_id == ^post.id)
        |> Ash.Query.sort(version_inserted_at: :asc)
        |> Ash.read!(authorize?: false)
        |> List.first()

      assert {:error, %Ash.Error.Invalid{} = error} =
               post
               |> Ash.Changeset.for_update(:restore_version, %{version_id: version.id},
                 actor: editor
               )
               |> Ash.update()

      assert Exception.message(error) =~ "full field access"

      # An ungranted editor may still restore.
      free_editor = user(:editor)

      assert {:ok, _} =
               post
               |> Ash.Changeset.for_update(:restore_version, %{version_id: version.id},
                 actor: free_editor
               )
               |> Ash.update()
    end

    test "malformed grant shapes are rejected at write time, not at edit time" do
      admin = user(:admin)
      editor = user(:editor)

      # String instead of list — the admin's write must fail.
      assert {:error, %Ash.Error.Invalid{}} =
               KilnCMS.Accounts.manage_user_access(
                 editor,
                 %{field_grants: %{"post" => "title"}},
                 actor: admin
               )

      assert {:error, %Ash.Error.Invalid{}} =
               KilnCMS.Accounts.create_org_membership(
                 %{
                   user_id: editor.id,
                   organization_id: KilnCMS.Accounts.default_org_id(),
                   role: :editor,
                   field_grants: %{"post" => [1, 2]}
                 },
                 authorize?: false
               )

      assert {:ok, _} =
               KilnCMS.Accounts.manage_user_access(
                 editor,
                 %{field_grants: %{"post" => ["title"]}},
                 actor: admin
               )
    end

    test "grant maps resolve per type key across levels" do
      org =
        Ash.Seed.seed!(Organization, %{
          name: "PerKey #{System.unique_integer([:positive])}",
          slug: "perkey-#{System.unique_integer([:positive])}"
        })

      admin = user(:admin)
      page = CMS.create_page!(%{title: "Pg", slug: slug()}, actor: admin, tenant: org)

      # User level restricts pages; the membership overrides POSTS only — the
      # page restriction must survive the membership's map.
      editor = user(:editor, %{field_grants: %{"page" => ["title"]}})

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: editor.id,
        organization_id: org.id,
        role: :editor,
        field_grants: %{"post" => ["title"]}
      })

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_page(page, %{seo_title: "Nope"}, actor: editor, tenant: org)
    end

    test "an attribute violation and a block_tree violation report together" do
      admin = user(:admin)
      post = post!(admin)
      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})

      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.update_post(
                 post,
                 %{
                   excerpt: "New",
                   block_tree: [%{"_type" => "heading", "text" => "hi", "level" => 2}]
                 },
                 actor: editor
               )

      message = Exception.message(error)
      assert message =~ "excerpt"
      assert message =~ "blocks"
    end
  end

  describe "membership resolution" do
    test "a membership grant wins over the user column for that org" do
      org =
        Ash.Seed.seed!(Organization, %{
          name: "Grants #{System.unique_integer([:positive])}",
          slug: "grants-#{System.unique_integer([:positive])}"
        })

      admin = user(:admin)
      post = CMS.create_post!(%{title: "Org post", slug: slug()}, actor: admin, tenant: org)

      editor = user(:editor)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: editor.id,
        organization_id: org.id,
        role: :editor,
        field_grants: %{"post" => ["title"]}
      })

      assert {:ok, _} = CMS.update_post(post, %{title: "Renamed"}, actor: editor, tenant: org)

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_post(post, %{excerpt: "Nope"}, actor: editor, tenant: org)

      # On the default org (via their backfilled, grant-less membership) the
      # same editor is unrestricted.
      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: editor.id,
        organization_id: KilnCMS.Accounts.default_org_id(),
        role: :editor
      })

      default_post = post!(admin)
      assert {:ok, _} = CMS.update_post(default_post, %{excerpt: "Free"}, actor: editor)
    end
  end

  # Every admin-defined type shares one module (`KilnCMS.CMS.Entry`), so a grant
  # key resolved from the module was `"entry"` for all of them. `field_grant/3`
  # reads a miss as `nil` = NO restriction, so `{"recipe": ["title"]}` was the
  # exact opposite of what the admin configured (#927).
  describe "dynamic content types (#927)" do
    setup do
      admin = user(:admin)
      name = "recipe#{System.unique_integer([:positive])}"

      definition =
        CMS.create_type_definition!(%{name: name, label: "Recipe"}, actor: admin)

      %{admin: admin, name: name, definition: definition}
    end

    defp entry!(actor, definition, attrs \\ %{}) do
      KilnCMS.CMS.ContentTypes.create!(
        definition.name,
        Map.merge(%{title: "A recipe", slug: slug(), blocks: []}, attrs),
        actor: actor
      )
    end

    test "a grant naming the dynamic type binds", %{admin: admin, name: name, definition: d} do
      entry = entry!(admin, d)
      editor = user(:editor, %{field_grants: %{name => ["title"]}})

      assert {:ok, updated} =
               KilnCMS.CMS.ContentTypes.update(name, entry, %{title: "Renamed"}, actor: editor)

      assert updated.title == "Renamed"

      assert {:error, %Ash.Error.Invalid{} = error} =
               KilnCMS.CMS.ContentTypes.update(name, updated, %{excerpt: "Nope"}, actor: editor)

      assert Exception.message(error) =~ "field grant"
    end

    # The bug in the other direction: a grant on one dynamic type must not bind
    # a different one, which is what a shared `"entry"` key produced.
    test "a grant on one dynamic type does not bind another", %{admin: admin, definition: d} do
      other_name = "gadget#{System.unique_integer([:positive])}"
      other = CMS.create_type_definition!(%{name: other_name, label: "Gadget"}, actor: admin)

      entry = entry!(admin, other)
      editor = user(:editor, %{field_grants: %{d.name => ["title"]}})

      # The editor holds no grant for `other_name`, so nothing is restricted.
      assert {:ok, _} =
               KilnCMS.CMS.ContentTypes.update(other_name, entry, %{excerpt: "Fine"},
                 actor: editor
               )
    end

    # Archiving a type keeps its entries editable, so it keeps the grant too.
    test "a grant still binds once the type is archived", %{admin: admin, name: name} = ctx do
      field = %{type_definition_id: ctx.definition.id, label: "F", field_type: :string}

      for key <- ["code", "note"],
          do: CMS.create_field_definition!(Map.put(field, :name, key), actor: admin)

      entry = entry!(admin, ctx.definition, %{custom_fields: %{"code" => "C", "note" => "N"}})
      whole = user(:editor, %{field_grants: %{name => ["title"]}})
      per_key = user(:editor, %{field_grants: %{name => ["title", "custom_fields.note"]}})
      CMS.destroy_type_definition!(ctx.definition, actor: admin)
      entry = CMS.get_entry!(entry.id, actor: admin)
      [version | _] = CMS.list_entry_versions!(actor: admin)

      assert {:ok, entry} = CMS.update_entry(entry, %{title: "Renamed"}, actor: whole)

      for {input, editor} <- [
            {%{seo_title: "Nope"}, whole},
            {%{custom_fields: %{"note" => "Nope"}}, whole},
            {%{custom_fields: %{"code" => "Nope"}}, per_key}
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 CMS.update_entry(entry, input, actor: editor)

        assert Exception.message(error) =~ "field grant"
      end

      assert {:ok, _} =
               CMS.update_entry(entry, %{custom_fields: %{"note" => "Fine"}}, actor: per_key)

      assert {:error, error} =
               CMS.restore_entry_version(entry, %{version_id: version.id}, actor: whole)

      assert Exception.message(error) =~ "full field access"
      opts = [actor: whole, tenant: entry.org_id]
      assert KilnCMS.CMS.ContentCopy.field_grant(entry, opts) == ["title"]
    end

    test "a type nobody knows restricts an editor with any grant, and no other", ctx do
      unknown = Ash.UUID.generate()
      org_id = ctx.definition.org_id
      restricted = user(:editor, %{field_grants: %{"post" => ["title"]}})
      unread = user(:editor, %{field_read_grants: %{"post" => []}})
      open = user(:editor)

      key = KilnCMS.CMS.ContentTypes.grant_key(unknown, org_id)
      assert key == :unknown
      assert Scoping.field_grant(restricted, org_id, key) == []
      assert Scoping.field_read_grant(restricted, org_id, key) == nil
      assert Scoping.field_grant(unread, org_id, key) == nil
      assert Scoping.field_read_grant(unread, org_id, key) == []
      assert Scoping.field_grant(open, org_id, key) == nil
      assert Scoping.field_read_grant(open, org_id, key) == nil
    end

    test "the compiled-type key still resolves", %{admin: admin} do
      post = post!(admin)
      editor = user(:editor, %{field_grants: %{"post" => ["title"]}})

      assert {:error, _} = CMS.update_post(post, %{excerpt: "Nope"}, actor: editor)
    end
  end

  describe "a write that changes the type" do
    setup do
      admin = user(:admin)

      [old, new] =
        for label <- ~w(Old New) do
          name = "t#{String.downcase(label)}#{System.unique_integer([:positive])}"
          type = CMS.create_type_definition!(%{name: name, label: label}, actor: admin)

          for key <- ~w(code note) do
            CMS.create_field_definition!(
              %{type_definition_id: type.id, name: key, label: key, field_type: :string},
              actor: admin
            )
          end

          type
        end

      %{admin: admin, old: old, new: new}
    end

    defp moving!(ctx) do
      attrs = %{custom_fields: %{"code" => "C", "note" => "N"}}
      entry!(ctx.admin, ctx.old, attrs)
    end

    defp move(entry, ctx, input, editor, action \\ :update) do
      entry.id
      |> CMS.get_entry!(actor: ctx.admin)
      |> Ash.Changeset.for_update(action, Map.put(input, :type_definition_id, ctx.new.id),
        actor: editor
      )
      |> Ash.update()
    end

    defp refused_fields({:error, %Ash.Error.Invalid{errors: errors} = error}) do
      assert Exception.message(error) =~ "field grant"
      errors |> Enum.map(& &1.field) |> Enum.sort()
    end

    defp limited(grants), do: user(:editor, %{field_grants: grants})

    test "is held to the grant on the old type", ctx do
      entry = moving!(ctx)
      editor = limited(%{ctx.old.name => ["title"]})

      for action <- [:update, :autosave] do
        assert [:type_definition_id] =
                 entry |> move(ctx, %{title: "T"}, editor, action) |> refused_fields()

        assert [:seo_title, :type_definition_id] =
                 entry |> move(ctx, %{seo_title: "S"}, editor, action) |> refused_fields()
      end

      with_type = limited(%{ctx.old.name => ["title", "type_definition_id"]})
      # What is judged from an argument, too.
      for {input, field} <- [
            {%{seo_title: "S"}, :seo_title},
            {%{body_markdown: "Text"}, :blocks},
            {%{access_password: "a shared secret"}, :access_password},
            {%{custom_fields: %{"note" => "X"}}, :custom_fields}
          ] do
        assert [^field] = entry |> move(ctx, input, with_type) |> refused_fields()
      end

      assert {:ok, moved} = move(entry, ctx, %{title: "T"}, with_type)
      assert moved.type_definition_id == ctx.new.id
    end

    test "is held to the grant on the new type", ctx do
      entry = moving!(ctx)
      editor = limited(%{ctx.new.name => ["title"]})
      assert [:type_definition_id] = entry |> move(ctx, %{title: "T"}, editor) |> refused_fields()

      with_type = limited(%{ctx.new.name => ["title", "type_definition_id"]})
      assert [:seo_title] = entry |> move(ctx, %{seo_title: "S"}, with_type) |> refused_fields()
      assert {:ok, _moved} = move(entry, ctx, %{title: "T"}, with_type)
    end

    test "needs a field in both grants", ctx do
      entry = moving!(ctx)

      editor =
        limited(%{
          ctx.old.name => ["type_definition_id", "title", "seo_title"],
          ctx.new.name => ["type_definition_id", "title", "excerpt"]
        })

      assert [:excerpt, :seo_title] =
               entry |> move(ctx, %{seo_title: "S", excerpt: "E"}, editor) |> refused_fields()

      assert {:ok, _moved} = move(entry, ctx, %{title: "T"}, editor)
    end

    test "is held to it when the old type is archived, or can't be named", ctx do
      entry = moving!(ctx)
      editor = limited(%{ctx.old.name => ["title"]})
      CMS.destroy_type_definition!(ctx.old, actor: ctx.admin)
      assert [:type_definition_id] = entry |> move(ctx, %{title: "T"}, editor) |> refused_fields()

      # The record as handed in decides, so an id nobody knows stands for it.
      unknown = %{
        CMS.get_entry!(entry.id, actor: ctx.admin)
        | type_definition_id: Ash.UUID.generate()
      }

      elsewhere = limited(%{"post" => ["title"]})
      input = %{type_definition_id: ctx.new.id, title: "T"}

      for {editor, valid?} <- [{elsewhere, false}, {user(:editor), true}] do
        changeset = Ash.Changeset.for_update(unknown, :update, input, actor: editor)
        assert changeset.valid? == valid?
      end
    end

    test "is held to it on a live entry with a held working copy", ctx do
      entry = moving!(ctx)

      {:ok, entry} =
        KilnCMS.CMS.ContentTypes.transition(ctx.old.name, "publish", entry, actor: ctx.admin)

      editor = limited(%{ctx.old.name => ["title"]})
      held = CMS.save_entry_working_copy!(entry, %{working_title: "Held"}, actor: editor)
      assert [:type_definition_id] = held |> move(ctx, %{title: "T"}, editor) |> refused_fields()

      # The copy itself takes no type.
      assert {:error, _refused} =
               CMS.save_entry_working_copy(
                 held,
                 %{fields: %{"type_definition_id" => ctx.new.id}},
                 actor: editor
               )
    end

    test "is held to the custom fields either grant names", ctx do
      entry = moving!(ctx)
      note = ["type_definition_id", "custom_fields.note"]
      code = ["type_definition_id", "custom_fields.code"]

      for grants <- [%{ctx.old.name => note}, %{ctx.new.name => note}] do
        editor = limited(grants)
        refused = move(entry, ctx, %{custom_fields: %{"code" => "X"}}, editor)
        assert [:custom_fields] = refused_fields(refused)
        assert Exception.message(elem(refused, 1)) =~ "custom_fields.code"
      end

      both = limited(%{ctx.old.name => note, ctx.new.name => code})

      for key <- ~w(code note) do
        assert [:custom_fields] =
                 entry |> move(ctx, %{custom_fields: %{key => "X"}}, both) |> refused_fields()
      end

      assert {:ok, moved} =
               move(
                 entry,
                 ctx,
                 %{custom_fields: %{"note" => "X"}},
                 limited(%{ctx.old.name => note})
               )

      assert moved.custom_fields == %{"code" => "C", "note" => "X"}
    end

    test "is not limited for an editor without a grant on either", ctx do
      entry = moving!(ctx)
      editor = limited(%{"post" => ["title"]})
      input = %{seo_title: "S", custom_fields: %{"code" => "X"}}
      assert {:ok, moved} = move(entry, ctx, input, editor)
      assert {moved.seo_title, moved.custom_fields["code"]} == {"S", "X"}
    end
  end
end
