defmodule KilnCMS.CMS.EditorialAnchorScopeTest do
  @moduledoc """
  Comments and tasks follow the editorial read scope (`readable_types`) by
  their own `content_type` (`KilnCMS.CMS.Checks.EditorialAnchorReadable`): an
  editor scoped to posts neither reads, adds to, resolves, assigns, edits,
  completes nor reopens anything on a page, published or not — and a task on
  a page cannot be handed to them (`Validations.AssigneeReadsContentType`).
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Comment
  alias KilnCMS.CMS.Task

  defp unique, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "anchor-scope-#{unique()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp membership(user, org_id, attrs) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: :editor}, attrs)
    )
  end

  defp tenant, do: Accounts.default_org_id()

  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp blocks do
    [%{"_type" => "quote", "text" => "First"}, %{"_type" => "quote", "text" => "Second"}]
  end

  defp page!(actor, opts \\ []) do
    CMS.create_page!(%{title: "Anchor #{unique()}", slug: "anchor-#{unique()}", blocks: blocks()},
      actor: actor,
      tenant: opts[:tenant]
    )
  end

  defp post!(actor) do
    CMS.create_post!(%{title: "Anchor #{unique()}", slug: "anchor-#{unique()}", blocks: blocks()},
      actor: actor
    )
  end

  defp block_id(record, index \\ 0),
    do: record.blocks |> Enum.at(index) |> Map.fetch!(:value) |> Map.fetch!(:id)

  defp comment!(type, record, actor, opts \\ []) do
    CMS.add_comment!(
      %{
        content_type: type,
        content_id: record.id,
        block_id: Keyword.get(opts, :block_id, block_id(record)),
        body: "On the #{type}"
      },
      actor: actor,
      tenant: opts[:tenant]
    )
  end

  defp task!(type, content_id, assignee, actor, attrs \\ %{}) do
    CMS.assign_task!(
      Map.merge(
        %{content_type: type, content_id: content_id, assignee_id: assignee.id, note: "Do it"},
        attrs
      ),
      actor: actor
    )
  end

  defp types(rows), do: rows |> Enum.map(& &1.content_type) |> Enum.uniq() |> Enum.sort()

  setup do
    drain()
    :ok
  end

  # Every read action the two resources have, through their code interfaces,
  # with whatever arguments each takes. A read action with no interface fails
  # the coverage assertion, so a new read cannot skip this test.
  describe "every read" do
    setup do
      admin = user(:admin)
      refused = user(:editor)
      page = page!(admin)
      yesterday = Date.add(Date.utc_today(), -1)

      root = comment!("page", page, admin)
      # A document-level automation comment (`block_id: nil`, #946).
      CMS.add_comment!(
        %{content_type: "page", content_id: page.id, block_id: nil, body: "Finding"},
        actor: KilnCMS.SystemActor.new(:automation)
      )

      # Assigned while `refused` was unscoped, then their scope narrows: the
      # task is theirs, and still out of their reach.
      task =
        task!("page", page.id, refused, admin, %{
          block_id: block_id(page),
          due_on: yesterday
        })

      membership(refused, tenant(), %{readable_types: ["post"]})
      drain()

      args = %{
        id: nil,
        content_type: "page",
        content_id: page.id,
        block_id: block_id(page),
        assignee_id: refused.id,
        kind: :manual,
        from: Date.add(yesterday, -1),
        to: Date.utc_today()
      }

      %{admin: admin, refused: refused, args: args, ids: %{Comment => root.id, Task => task.id}}
    end

    for resource <- [Comment, Task] do
      test "#{inspect(resource)} shows a scoped editor no row on a page", ctx do
        resource = unquote(resource)
        interfaces = read_interfaces(resource)

        read_actions =
          resource
          |> Ash.Resource.Info.actions()
          |> Enum.filter(&(&1.type == :read))
          |> MapSet.new(& &1.name)

        assert MapSet.new(interfaces, & &1.action) == read_actions,
               "a read action of #{inspect(resource)} has no code interface to test it through"

        for interface <- interfaces do
          args = Map.put(ctx.args, :id, ctx.ids[resource])

          # Not vacuous: the admin reads a page row through every interface.
          assert "page" in types(call(interface, args, ctx.admin)),
                 "#{interface.name} returned no page row to the admin"

          assert call(interface, args, ctx.refused) == [],
                 "#{interface.name} showed a scoped editor a row on a page"
        end
      end
    end
  end

  defp read_interfaces(resource) do
    CMS
    |> Ash.Domain.Info.resource_references()
    |> Enum.find(&(&1.resource == resource))
    |> Map.fetch!(:definitions)
    |> Enum.filter(fn interface ->
      Ash.Resource.Info.action(resource, interface.action).type == :read
    end)
  end

  defp call(interface, args, actor) do
    positional = Enum.map(List.wrap(interface.args) ++ List.wrap(interface.get_by), &args[&1])

    case apply(CMS, interface.name, positional ++ [[actor: actor]]) do
      {:ok, rows} when is_list(rows) -> rows
      {:ok, nil} -> []
      {:ok, %{} = row} -> [row]
      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} -> []
    end
  end

  describe "a scoped editor on a page" do
    setup do
      admin = user(:admin)
      refused = user(:editor, %{readable_types: ["post"]})
      page = page!(admin)
      published = admin |> page!() |> CMS.publish_page!(actor: admin)
      %{admin: admin, refused: refused, page: page, published: published}
    end

    test "is offered neither the composer nor the task form", ctx do
      params = %{content_type: "page", content_id: ctx.page.id}

      refute CMS.can_add_comment?(ctx.refused, params)
      refute CMS.can_assign_task?(ctx.refused, params)
      assert CMS.can_add_comment?(ctx.admin, params)
      assert CMS.can_assign_task?(ctx.admin, params)

      post_params = %{content_type: "post", content_id: Ecto.UUID.generate()}
      assert CMS.can_add_comment?(ctx.refused, post_params)
      assert CMS.can_assign_task?(ctx.refused, post_params)
    end

    test "cannot add a comment, on a block with a thread or without one", ctx do
      comment!("page", ctx.page, ctx.admin)

      for block <- [block_id(ctx.page, 0), block_id(ctx.page, 1)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.add_comment(
                   %{
                     content_type: "page",
                     content_id: ctx.page.id,
                     block_id: block,
                     body: "Let me in"
                   },
                   actor: ctx.refused
                 )
      end

      assert length(CMS.list_comments_for!("page", ctx.page.id, actor: ctx.admin)) == 1
      drain()
    end

    test "reads nothing on a published page either", ctx do
      comment!("page", ctx.published, ctx.admin)
      task!("page", ctx.published.id, ctx.admin, ctx.admin)
      drain()

      assert CMS.list_comments_for!("page", ctx.published.id, actor: ctx.refused) == []
      assert CMS.list_tasks_for!("page", ctx.published.id, actor: ctx.refused) == []
      assert [_] = CMS.list_comments_for!("page", ctx.published.id, actor: ctx.admin)
    end

    test "cannot resolve or reopen a page thread", ctx do
      root = comment!("page", ctx.page, ctx.admin)
      assert {:error, _} = CMS.resolve_comment(root, %{}, actor: ctx.refused)

      resolved = CMS.resolve_comment!(root, %{}, actor: ctx.admin)
      assert {:error, _} = CMS.unresolve_comment(resolved, %{}, actor: ctx.refused)

      assert CMS.get_comment!(root.id, actor: ctx.admin).resolved_at
      drain()
    end

    test "cannot assign, edit, complete or reopen a page task", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.assign_task(
                 %{content_type: "page", content_id: ctx.page.id, assignee_id: ctx.admin.id},
                 actor: ctx.refused
               )

      task = task!("page", ctx.page.id, ctx.admin, ctx.admin)

      assert {:error, _} = CMS.update_task(task, %{note: "Mine now"}, actor: ctx.refused)
      assert {:error, _} = CMS.complete_task(task, %{}, actor: ctx.refused)

      done = CMS.complete_task!(task, %{}, actor: ctx.admin)
      assert {:error, _} = CMS.reopen_task(done, %{}, actor: ctx.refused)

      assert %{status: :done, note: "Do it"} = CMS.get_task!(task.id, actor: ctx.admin)
      assert [_one] = CMS.list_tasks_for!("page", ctx.page.id, actor: ctx.admin)
      drain()
    end

    # The atomic claim the digest makes: editors reach the action, so a scoped
    # one must be refused on a page task, whatever the error says.
    test "cannot claim a page task's overdue notice", ctx do
      task =
        task!("page", ctx.page.id, ctx.admin, ctx.admin, %{
          due_on: Date.add(Date.utc_today(), -2)
        })

      assert {:error, _} = CMS.mark_task_overdue_notified(task, %{}, actor: ctx.refused)
      assert is_nil(CMS.get_task!(task.id, actor: ctx.admin).overdue_notified_on)
      drain()
    end

    test "works on posts as before", ctx do
      post = post!(ctx.admin)
      root = comment!("post", post, ctx.admin)

      reply = comment!("post", post, ctx.refused)
      assert reply.thread_id == root.id
      assert {:ok, _} = CMS.resolve_comment(root, %{}, actor: ctx.refused)

      task = task!("post", post.id, ctx.refused, ctx.refused)
      assert {:ok, _} = CMS.complete_task(task, %{}, actor: ctx.refused)
      assert [_] = CMS.list_tasks_for!("post", post.id, actor: ctx.refused)
      drain()
    end
  end

  describe "who else" do
    test "an explicit editable_types entry admits its type" do
      admin = user(:admin)
      union = user(:editor, %{readable_types: ["post"], editable_types: ["page"]})
      page = page!(admin)

      assert %{} = comment!("page", page, union)
      assert %{} = task!("page", page.id, union, union)
      assert [_] = CMS.list_comments_for!("page", page.id, actor: union)
      drain()
    end

    test "an admin and an unscoped editor read and write everything; a viewer nothing" do
      admin = user(:admin)
      editor = user(:editor)
      viewer = user(:viewer)
      page = page!(admin)

      comment!("page", page, editor)
      task!("page", page.id, editor, admin)
      drain()

      assert [_] = CMS.list_comments_for!("page", page.id, actor: admin)
      assert [_] = CMS.list_comments_for!("page", page.id, actor: editor)
      assert [_] = CMS.list_tasks_for!("page", page.id, actor: editor)

      assert CMS.list_comments_for!("page", page.id, actor: viewer) == []
      assert CMS.list_tasks_for!("page", page.id, actor: viewer) == []

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.add_comment(
                 %{
                   content_type: "page",
                   content_id: page.id,
                   block_id: block_id(page),
                   body: "x"
                 },
                 actor: viewer
               )
    end

    test "\"entry\" covers dynamic types, archived ones included; \"post\" does not" do
      admin = user(:admin)
      live = CMS.create_type_definition!(%{name: "recipe#{unique()}", label: "R"}, actor: admin)
      gone = CMS.create_type_definition!(%{name: "guide#{unique()}", label: "G"}, actor: admin)
      CMS.destroy_type_definition!(gone, actor: admin)

      entry_editor = user(:editor, %{readable_types: ["entry"]})
      post_editor = user(:editor, %{readable_types: ["post"]})

      for definition <- [live, gone] do
        params = %{
          content_type: definition.name,
          content_id: Ecto.UUID.generate(),
          block_id: Ecto.UUID.generate(),
          body: "On an entry"
        }

        assert {:ok, comment} = CMS.add_comment(params, actor: entry_editor)

        assert {:ok, _task} =
                 CMS.assign_task(
                   %{
                     content_type: definition.name,
                     content_id: params.content_id,
                     assignee_id: entry_editor.id
                   },
                   actor: entry_editor
                 )

        assert [_] =
                 CMS.list_comments_for!(definition.name, comment.content_id, actor: entry_editor)

        assert CMS.list_comments_for!(definition.name, comment.content_id, actor: post_editor) ==
                 []

        assert {:error, %Ash.Error.Forbidden{}} = CMS.add_comment(params, actor: post_editor)
      end

      drain()
    end

    test "a name that names no type is readable only without a scope" do
      unscoped = user(:editor)
      scoped = user(:editor, %{readable_types: ["post", "entry"]})
      content_id = Ecto.UUID.generate()

      params = %{
        content_type: "gone_type",
        content_id: content_id,
        block_id: Ecto.UUID.generate(),
        body: "Orphaned"
      }

      assert {:ok, _} = CMS.add_comment(params, actor: unscoped)
      assert {:error, %Ash.Error.Forbidden{}} = CMS.add_comment(params, actor: scoped)
      assert CMS.list_comments_for!("gone_type", content_id, actor: scoped) == []
      assert [_] = CMS.list_comments_for!("gone_type", content_id, actor: unscoped)
      drain()
    end

    test "the scope is the one on the comment's org" do
      scoped_site = KilnCMS.OrgFixtures.org("anchor-scoped")
      free_site = KilnCMS.OrgFixtures.org("anchor-free")
      admin = user(:admin)
      editor = user(:editor)
      membership(editor, scoped_site.id, %{readable_types: ["post"]})
      membership(editor, free_site.id, %{})

      scoped_page = page!(admin, tenant: scoped_site.id)
      free_page = page!(admin, tenant: free_site.id)
      comment!("page", scoped_page, admin, tenant: scoped_site.id)
      comment!("page", free_page, admin, tenant: free_site.id)
      drain()

      assert CMS.list_comments_for!("page", scoped_page.id,
               actor: editor,
               tenant: scoped_site.id
             ) == []

      assert [_] =
               CMS.list_comments_for!("page", free_page.id, actor: editor, tenant: free_site.id)
    end

    # The console's complete/resolve handlers pass the tenant; a record read
    # under its org also carries it, so a call that forgets still resolves
    # the record's org rather than the default one.
    test "an update without a tenant option is judged on the record's org" do
      site = KilnCMS.OrgFixtures.org("anchor-record-org")
      admin = user(:admin)
      editor = user(:editor)
      membership(editor, site.id, %{})
      page = page!(admin, tenant: site.id)

      task =
        CMS.assign_task!(
          %{content_type: "page", content_id: page.id, assignee_id: editor.id},
          actor: admin,
          tenant: site.id
        )

      root = comment!("page", page, admin, tenant: site.id)
      drain()

      [task] = CMS.list_tasks_for!("page", page.id, actor: editor, tenant: site.id)
      [root] = CMS.list_comments_for!("page", page.id, actor: editor, tenant: site.id)

      assert {:ok, _} = CMS.complete_task(task, %{}, actor: editor)
      assert {:ok, _} = CMS.resolve_comment(root, %{}, actor: editor)
      drain()
    end
  end

  describe "threads" do
    test "an in-scope reply joins the thread; an out-of-scope add writes nothing" do
      admin = user(:admin)
      post_editor = user(:editor, %{readable_types: ["post"]})
      post = post!(admin)
      page = page!(admin)

      root = comment!("post", post, admin)
      reply = comment!("post", post, post_editor)
      assert reply.thread_id == root.id

      page_root = comment!("page", page, admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.add_comment(
                 %{
                   content_type: "page",
                   content_id: page.id,
                   block_id: block_id(page),
                   body: "x"
                 },
                 actor: post_editor
               )

      assert [%{id: id}] = CMS.list_comments_for!("page", page.id, actor: admin)
      assert id == page_root.id
      drain()
    end

    test "document-level automation comments still thread" do
      admin = user(:admin)
      page = page!(admin)
      automation = KilnCMS.SystemActor.new(:automation)

      params = %{content_type: "page", content_id: page.id, block_id: nil, body: "Finding"}
      first = CMS.add_comment!(params, actor: automation)
      second = CMS.add_comment!(params, actor: automation)

      assert is_nil(first.thread_id)
      assert second.thread_id == first.id
      drain()
    end
  end

  describe "the assignee" do
    test "must read the task's type, on assign and on reassign" do
      admin = user(:admin)
      post_editor = user(:editor, %{readable_types: ["post"]})
      page = page!(admin)
      post = post!(admin)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               CMS.assign_task(
                 %{content_type: "page", content_id: page.id, assignee_id: post_editor.id},
                 actor: admin
               )

      assert Enum.any?(errors, &(&1.field == :assignee_id))

      assert {:ok, _} =
               CMS.assign_task(
                 %{content_type: "post", content_id: post.id, assignee_id: post_editor.id},
                 actor: admin
               )

      task = task!("page", page.id, admin, admin)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               CMS.update_task(task, %{assignee_id: post_editor.id}, actor: admin)

      assert Enum.any?(errors, &(&1.field == :assignee_id))
      drain()
    end

    test "whose scope narrowed since keeps the task editable by others" do
      admin = user(:admin)
      assignee = user(:editor)
      page = page!(admin)
      task = task!("page", page.id, assignee, admin)

      membership(assignee, tenant(), %{readable_types: ["post"]})

      assert {:ok, moved} =
               CMS.update_task(task, %{due_on: Date.add(Date.utc_today(), 5)}, actor: admin)

      assert {:ok, _} = CMS.complete_task(moved, %{}, actor: admin)
      drain()
    end
  end
end
