defmodule KilnCMSWeb.McpVersionToolsTest do
  @moduledoc """
  `read_page_versions`, `read_post_versions` and `read_entry_versions` over
  `/mcp` (#3341): one document's history, newest first, through the `:history`
  action in `KilnCMS.CMS.VersionPolicies` and under the version read policy.
  A version's `changes` come only on request, and are never filterable.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMSWeb.McpHelpers

  alias KilnCMS.CMS

  defp slug, do: "mcp-ver-#{System.unique_integer([:positive])}"

  # A post with `edits` updates after its create, written by `actor`.
  defp post_with_history(actor, edits) do
    post = CMS.create_post!(%{title: "v0", slug: slug()}, actor: actor)

    Enum.reduce(1..edits//1, post, fn n, post ->
      CMS.update_post!(post, %{title: "v#{n}"}, actor: actor)
    end)
  end

  defp versions(key, post, extra \\ %{}, conn \\ build_conn()) do
    arguments =
      Map.merge(
        %{input: Map.merge(%{document_id: post.id}, extra[:input] || %{})},
        Map.delete(extra, :input)
      )

    resp = call(key, "read_post_versions", arguments, conn)
    refute refused?(resp), inspect(resp)
    decoded(resp)
  end

  describe "an editor's key" do
    setup do
      editor = user(:editor)
      %{editor: editor, key: mint(editor, :read_write)}
    end

    test "an MCP update shows first, with its action and the owner, and no changes", ctx do
      post = CMS.create_post!(%{title: "Draft", slug: slug()}, actor: ctx.editor)

      resp = call(ctx.key, "update_post", %{id: post.id, input: %{title: "Edited"}})
      refute refused?(resp), inspect(resp)

      for key <- [ctx.key, mint(user(:admin), :read)] do
        %{"results" => [newest, oldest]} = versions(key, post)

        assert newest["version_action_type"] == "update"
        assert newest["version_action_name"] == "update"
        assert newest["user_id"] == ctx.editor.id
        assert newest["version_source_id"] == post.id
        assert oldest["version_action_type"] == "create"

        {:ok, newest_at, _} = DateTime.from_iso8601(newest["version_inserted_at"])
        {:ok, oldest_at, _} = DateTime.from_iso8601(oldest["version_inserted_at"])
        assert DateTime.compare(newest_at, oldest_at) in [:gt, :eq]

        # The masking preparation force-selects `changes`; the payload still
        # leaves it out without include_changes.
        refute Map.has_key?(newest, "changes")
        refute Map.has_key?(oldest, "changes")
      end
    end

    test "include_changes with an id filter returns that one version's delta", ctx do
      post = post_with_history(ctx.editor, 2)
      %{"results" => [newest | _]} = versions(ctx.key, post)

      %{"results" => [one]} =
        versions(ctx.key, post, %{
          input: %{include_changes: true},
          filter: %{id: %{eq: newest["id"]}}
        })

      assert one["id"] == newest["id"]
      assert one["changes"]["title"] == "v2"
    end

    test "changes can be neither filtered nor sorted on", ctx do
      post = post_with_history(ctx.editor, 1)

      resp =
        call(ctx.key, "read_post_versions", %{
          input: %{document_id: post.id},
          filter: %{changes: %{eq: %{"title" => "v1"}}}
        })

      assert refused?(resp)
      assert inspect(resp) =~ "Cannot filter on `changes`"

      resp =
        call(ctx.key, "read_post_versions", %{
          input: %{document_id: post.id},
          sort: [%{field: "changes"}]
        })

      assert refused?(resp)
    end

    test "page 2 follows the keyset cursor, newest first throughout", ctx do
      post = post_with_history(ctx.editor, 4)

      page1 = versions(ctx.key, post, %{limit: 2})
      assert page1["has_more"]
      assert length(page1["results"]) == 2

      page2 = versions(ctx.key, post, %{limit: 2, after: page1["end_keyset"]})
      page3 = versions(ctx.key, post, %{limit: 2, after: page2["end_keyset"]})

      ids =
        Enum.flat_map([page1, page2, page3], fn page -> Enum.map(page["results"], & &1["id"]) end)

      expected =
        post.id
        |> CMS.list_post_history!(actor: ctx.editor)
        |> Enum.map(& &1.id)

      assert length(expected) == 5
      assert ids == expected
    end

    test "an editor's :read key reads history too", ctx do
      post = post_with_history(ctx.editor, 1)
      assert %{"results" => [_, _]} = versions(mint(ctx.editor, :read), post)
    end
  end

  test "the three tools describe include_changes and are listed for an editor's key" do
    %{"result" => %{"tools" => tools}} =
      build_conn() |> rpc(mint(user(:editor), :read), "tools/list") |> json_response(200)

    for name <- ~w(read_page_versions read_post_versions read_entry_versions) do
      tool = Enum.find(tools, &(&1["name"] == name))
      assert tool, "expected #{name}"
      assert tool["description"] =~ "newest first"
      assert get_in(tool, ["inputSchema", "properties", "input", "properties", "include_changes"])
    end
  end

  # AshAi offers a read tool whenever the read *might* return rows: a refused
  # read filters to nothing rather than failing, so `Ash.can?` answers
  # `:maybe` for any actor. The tools are therefore listed for a viewer's
  # key; what holds is that no version comes back, a published document's
  # included.
  test "a viewer's key reads no version, of a draft or a published post" do
    editor = user(:editor)
    draft = post_with_history(editor, 1)
    live = post_with_history(editor, 1) |> CMS.publish_post!(actor: user(:admin))
    key = mint(user(:viewer), :read)

    for post <- [draft, live] do
      resp = call(key, "read_post_versions", %{input: %{document_id: post.id}})
      refute refused?(resp), inspect(resp)
      assert decoded(resp)["results"] == []
    end
  end

  test "an editor scoped to pages reads page history and no post history" do
    editor = user(:editor) |> Ash.Seed.update!(%{readable_types: ["page"]})
    key = mint(editor, :read_write)

    post = post_with_history(user(:editor), 1)
    resp = call(key, "read_post_versions", %{input: %{document_id: post.id}})
    refute refused?(resp), inspect(resp)
    assert decoded(resp)["results"] == []

    page = CMS.create_page!(%{title: "Mine", slug: slug()}, actor: editor)

    resp = call(key, "read_page_versions", %{input: %{document_id: page.id}})
    refute refused?(resp), inspect(resp)
    assert [%{"version_source_id" => id}] = decoded(resp)["results"]
    assert id == page.id
  end

  test "a :draft_write key reads its own draft's history and nobody else's" do
    owner = user(:viewer)
    key = mint(owner, :draft_write)
    s = slug()

    refute refused?(call(key, "create_post", %{input: %{title: "Mine", slug: s}}))
    [mine] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
    refute refused?(call(key, "update_post", %{id: mine.id, input: %{title: "Mine, edited"}}))

    assert "read_post_versions" in tool_names(key)
    assert %{"results" => [_, _]} = versions(key, mine)

    theirs = post_with_history(user(:editor), 1)
    assert %{"results" => []} = versions(key, theirs)
  end

  test "another site's history is not readable on this site's host" do
    # Minted before the second site exists (see McpTaxonomyToolsTest).
    owner = user(:viewer)
    key = mint(owner, :read)
    site = org("mcp-ver")

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: owner.id,
      organization_id: site.id,
      role: :editor
    })

    here = post_with_history(user(:editor), 1)

    assert %{"results" => []} = versions(key, here, %{}, org_conn(build_conn(), site))
  end

  describe "the :history code interface" do
    test "lists one document's versions newest first, paginated on request" do
      editor = user(:editor)
      post = post_with_history(editor, 3)
      other = post_with_history(editor, 1)

      all = CMS.list_post_history!(post.id, actor: editor)
      assert length(all) == 4
      assert Enum.all?(all, &(&1.version_source_id == post.id))
      refute Enum.any?(all, &(&1.version_source_id == other.id))

      times = Enum.map(all, & &1.version_inserted_at)
      assert times == Enum.sort(times, {:desc, DateTime})

      page = CMS.list_post_history!(post.id, actor: editor, page: [limit: 3])
      assert length(page.results) == 3
      assert page.more?

      [last] =
        CMS.list_post_history!(post.id,
          actor: editor,
          page: [limit: 3, after: List.last(page.results).__metadata__.keyset]
        ).results

      assert last.id == List.last(all).id
    end

    # A refused read filters to nothing by default; asked to raise, it does.
    test "a viewer may not read it" do
      post = post_with_history(user(:editor), 1)
      viewer = user(:viewer)

      assert {:ok, []} = CMS.list_post_history(post.id, actor: viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.list_post_history(post.id, actor: viewer, authorize_with: :error)
    end
  end
end
