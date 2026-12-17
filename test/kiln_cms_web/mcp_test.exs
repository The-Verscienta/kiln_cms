defmodule KilnCMSWeb.McpTest do
  @moduledoc """
  The `/mcp` endpoint — API-key-only authentication and tool execution under
  the key's `access` scope (see docs/mcp.md).
  """
  use KilnCMSWeb.ConnCase, async: true

  # `call/4` here is this file's own (conn first); the shared one is not imported.
  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, mint: 3, rpc: 3, rpc: 4, tool_names: 1]

  test "rejects requests without an API key", %{conn: conn} do
    conn = rpc(conn, nil, "tools/list")
    assert conn.status == 401
  end

  test "rejects a non-key bearer token (no JWT access here)", %{conn: conn} do
    conn = rpc(conn, "not-a-kiln-key", "tools/list")
    assert conn.status == 401
  end

  # The scheme is case-insensitive (#2632), and the key may sit in any
  # `authorization` value, as on `/api` (`ApiKeyAuth.presented_key/1`).
  test "a key under a lower-case scheme, or in a second value, authenticates", %{conn: conn} do
    plaintext = mint(user(:viewer), :read)

    for values <- [
          ["bearer #{plaintext}"],
          ["BEARER   #{plaintext} "],
          ["Basic dXNlcjpwYXNz", "bearer #{plaintext}"]
        ] do
      conn =
        conn
        |> recycle()
        |> Map.update!(:req_headers, &(Enum.map(values, fn v -> {"authorization", v} end) ++ &1))
        |> put_req_header("content-type", "application/json")
        |> post(~p"/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list"}))

      assert %{"result" => %{"tools" => [_ | _]}} = json_response(conn, 200)
      # The normalized header the key plug saw is not left behind.
      assert get_req_header(conn, "authorization") == values
    end
  end

  test "a bare or lower-case non-key bearer is still a 401", %{conn: conn} do
    for value <- ["bearer", "bearer not-a-kiln-key", "bearer kiln_bogus_x"] do
      conn =
        conn
        |> recycle()
        |> put_req_header("authorization", value)
        |> put_req_header("content-type", "application/json")
        |> post(~p"/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list"}))

      assert conn.status == 401
    end
  end

  test "initialize handshake succeeds and issues a session id", %{conn: conn} do
    plaintext = mint(user(:viewer), :read)

    conn =
      rpc(conn, plaintext, "initialize", %{
        protocolVersion: "2024-11-05",
        capabilities: %{},
        clientInfo: %{name: "test", version: "0"}
      })

    assert %{"result" => %{"protocolVersion" => _}} = json_response(conn, 200)
    assert [_session_id] = get_resp_header(conn, "mcp-session-id")
  end

  test "tools/list scopes the toolset to what the key may do", %{conn: conn} do
    # A read-write editor key sees the full authoring toolset…
    plaintext = mint(user(:editor), :read_write)

    conn = rpc(conn, plaintext, "tools/list")
    %{"result" => %{"tools" => tools}} = json_response(conn, 200)
    names = Enum.map(tools, & &1["name"]) |> MapSet.new()

    for name <- ~w(read_pages read_posts read_entries read_type_definitions
                   create_page update_page submit_page_for_review create_post
                   create_entry create_tag create_category) do
      assert name in names, "expected tool #{name} to be exposed"
    end

    # …but publishing and destroying are never exposed as tools, for anyone.
    refute "publish_page" in names
    refute "destroy_page" in names

    # A read-only key sees the read tools and none of the authoring ones
    # (exposed_tools filters by what the actor is authorized to do).
    plaintext = mint(user(:viewer), :read)

    conn = rpc(build_conn(), plaintext, "tools/list")
    %{"result" => %{"tools" => tools}} = json_response(conn, 200)
    names = Enum.map(tools, & &1["name"]) |> MapSet.new()

    assert "read_pages" in names
    refute "create_page" in names
    refute "update_page" in names
  end

  # The `tools` block on the domain declares a tool; `config :kiln_cms,
  # :mcp_tools` is what the `/mcp` forward actually serves. A tool present in
  # only the first is dead code that no client can reach, and the inclusion
  # assertions above can't catch it — they only check names someone remembered
  # to list. This compares the two sets directly.
  test "every tool declared on the domain is served by the /mcp forward" do
    declared = KilnCMS.CMS |> AshAi.Info.tools() |> Enum.map(& &1.name) |> MapSet.new()
    served = :kiln_cms |> Application.fetch_env!(:mcp_tools) |> MapSet.new()

    assert MapSet.difference(declared, served) |> Enum.to_list() == [],
           "declared on KilnCMS.CMS but missing from config :kiln_cms, :mcp_tools"

    assert MapSet.difference(served, declared) |> Enum.to_list() == [],
           "listed in config :kiln_cms, :mcp_tools but not declared on KilnCMS.CMS"
  end

  # Listing invariants, derived from the declared tools rather than a list of
  # names, so a tool added later is held to them without anyone remembering to
  # add it here.
  describe "listing invariants" do
    # Tools that are not a `:read` action but write nothing: generic actions
    # that only read.
    @read_only_generic ~w(search_content read_menus)

    # name => {resource, action type}, for every tool the forward serves.
    defp served_tools do
      served = :kiln_cms |> Application.fetch_env!(:mcp_tools) |> MapSet.new(&to_string/1)

      for tool <- AshAi.Info.tools(KilnCMS.CMS), to_string(tool.name) in served, into: %{} do
        {to_string(tool.name),
         {tool.resource, Ash.Resource.Info.action(tool.resource, tool.action).type}}
      end
    end

    defp read_only?({name, {_resource, type}}), do: type == :read or name in @read_only_generic

    test "no served tool destroys or publishes" do
      for {name, {_resource, type}} <- served_tools() do
        refute type == :destroy, "#{name} is a destroy action"
        refute String.starts_with?(name, ["publish_", "destroy_", "delete_"]), "#{name} is served"
      end
    end

    test "a :read key lists only reads, even on an admin account" do
      tools = served_tools()
      names = tool_names(mint(user(:admin), :read))

      assert "read_pages" in names

      for name <- names do
        assert read_only?({name, Map.fetch!(tools, name)}), "#{name} is listed for a :read key"
      end
    end

    test "a :draft_write key lists reads plus content create_*/update_* only" do
      tools = served_tools()
      names = tool_names(mint(user(:viewer), :draft_write))
      content = [KilnCMS.CMS.Page, KilnCMS.CMS.Post, KilnCMS.CMS.Entry]

      assert "create_post" in names

      for name <- names do
        {resource, type} = Map.fetch!(tools, name)

        assert read_only?({name, {resource, type}}) or
                 (type in [:create, :update] and resource in content),
               "#{name} is listed for a :draft_write key"
      end
    end
  end

  # #521 — the MCP surface is the sharpest case: a model asked to "tag this as
  # Elixir" sends the one id it knows. The merge verbs have to be in the tool's
  # input schema, and the description has to point at them, or the model keeps
  # reaching for the replacing `tag_ids`.
  test "update_* tools offer the tag merge verbs and say so", %{conn: conn} do
    plaintext = mint(user(:editor), :read_write)

    conn = rpc(conn, plaintext, "tools/list")
    %{"result" => %{"tools" => tools}} = json_response(conn, 200)

    # Derived, not a literal list: the file already learned this lesson for the
    # declared-vs-served check below — a hand-kept list only proves the names
    # someone remembered, so a future `update_<type>` tool would ship without
    # the hint and stay green. Taggable resources only: `update_tag` and
    # `update_category` edit taxonomy itself, which carries no tags.
    update_tools =
      KilnCMS.CMS
      |> AshAi.Info.tools()
      |> Enum.filter(
        &(&1.action == :update and Ash.Resource.Info.relationship(&1.resource, :tags))
      )
      |> Enum.map(&to_string(&1.name))

    assert length(update_tools) >= 3

    for name <- update_tools do
      tool = Enum.find(tools, &(&1["name"] == name))
      assert tool, "expected tool #{name} to be exposed"

      properties = get_in(tool, ["inputSchema", "properties", "input", "properties"]) || %{}

      for arg <- ~w(tag_ids add_tag_ids remove_tag_ids) do
        assert Map.has_key?(properties, arg), "#{name} is missing the #{arg} input"
      end

      assert tool["description"] =~ "add_tag_ids"
      assert tool["description"] =~ "REPLACES"
    end
  end

  # The schema/description assertions above pass even if the manage does
  # nothing, so drive a real merge through tools/call.
  test "update_post over MCP merges tags instead of replacing them", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)
    admin = user(:admin)

    a =
      KilnCMS.CMS.create_tag!(%{name: "a", slug: "mcp-a-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    b =
      KilnCMS.CMS.create_tag!(%{name: "b", slug: "mcp-b-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    post =
      KilnCMS.CMS.create_post!(
        %{title: "Tagged", slug: "mcp-p-#{System.unique_integer([:positive])}", tag_ids: [a.id]},
        actor: editor
      )

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{add_tag_ids: [b.id]}}
      })

    assert %{"result" => %{"isError" => false}} = json_response(conn, 200)

    reloaded = KilnCMS.CMS.get_post!(post.id, actor: admin, load: [:tags])
    assert MapSet.new(reloaded.tags, & &1.id) == MapSet.new([a.id, b.id])
  end

  # A regression pin for #2332, not proof of it: this already passed before
  # the fix, because the tool re-reads the record through the trash-filtered
  # read. The read-to-write race #2332 closed is covered by the domain guard
  # (`KilnCMS.CMS.TrashedRowGuardTest`).
  test "update_post on a trashed post is an error and writes nothing (regression pin)",
       %{conn: conn} do
    admin = user(:admin)
    plaintext = mint(admin, :read_write)

    post =
      KilnCMS.CMS.create_post!(
        %{title: "Trashed", slug: "mcp-t-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    KilnCMS.CMS.destroy_post!(post, actor: admin)

    row = fn ->
      KilnCMS.Repo.query!(
        "SELECT title, lock_version, updated_at, archived_at FROM posts WHERE id = $1",
        [Ecto.UUID.dump!(post.id)]
      ).rows
    end

    before = row.()

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{title: "Into the trash"}}
      })

    assert %{"result" => %{"isError" => true}} = json_response(conn, 200)
    assert row.() == before
  end

  # #640. `remove_tag_ids` is `on_no_match: :ignore` so removal stays
  # idempotent, which means it is silent about an id matching no tag at all — a
  # hallucinated uuid returns the same 200 as a real detach. The tool result is
  # the record's public attributes, and `tags` is a relationship, so a model had
  # nothing in the response to check its work against and would report a
  # removal that never happened.
  test "an update_* result carries the tags, so a no-op removal is visible", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)
    admin = user(:admin)

    keeper =
      KilnCMS.CMS.create_tag!(
        %{name: "keeper", slug: "mcp-k-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    post =
      KilnCMS.CMS.create_post!(
        %{
          title: "Verifiable",
          slug: "mcp-v-#{System.unique_integer([:positive])}",
          tag_ids: [keeper.id]
        },
        actor: editor
      )

    # An id that matches no tag at all — what a model sends when it guesses.
    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{remove_tag_ids: [Ecto.UUID.generate()]}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    # The removal was a no-op, and the response says so by still listing the
    # tag. Before this the payload was indistinguishable from a real detach.
    assert text =~ "keeper"
    assert text =~ keeper.id

    # And a real detach is distinguishable from that.
    conn =
      build_conn()
      |> rpc(plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{remove_tag_ids: [keeper.id]}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => after_text}]}} =
             json_response(conn, 200)

    refute after_text =~ keeper.id
  end

  # #996 — the same defect one relationship over. `remove_related_post_ids`
  # shares `merge_changes`'s `on_no_match: :ignore`, so a hallucinated uuid
  # returned the same 200 as a real detach, and the payload carried no related
  # links at all to check against.
  test "an update_* result carries the related links when the call touched them", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)

    sibling =
      KilnCMS.CMS.create_post!(
        %{title: "Sibling", slug: "mcp-sib-#{System.unique_integer([:positive])}"},
        actor: editor
      )

    post =
      KilnCMS.CMS.create_post!(
        %{
          title: "Anchor",
          slug: "mcp-anch-#{System.unique_integer([:positive])}",
          related_post_ids: [sibling.id]
        },
        actor: editor
      )

    # A uuid matching no post — what a model sends when it guesses.
    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{remove_related_post_ids: [Ecto.UUID.generate()]}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    # The no-op says so by still listing the link.
    assert text =~ "related_links"
    assert text =~ sibling.id
    assert text =~ "Sibling"

    # …and a real detach is distinguishable from it.
    conn =
      build_conn()
      |> rpc(plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{remove_related_post_ids: [sibling.id]}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => after_text}]}} =
             json_response(conn, 200)

    refute after_text =~ sibling.id
  end

  # The other half of #996's acceptance: a write that never mentioned related
  # links must not pay for them. `load` on an `AshAi.Tool` takes a function of
  # the client input, which is what makes that expressible — see
  # `KilnCMS.CMS.McpLoads`.
  test "a write that does not touch related links does not carry them", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)

    sibling =
      KilnCMS.CMS.create_post!(
        %{title: "Unmentioned", slug: "mcp-unm-#{System.unique_integer([:positive])}"},
        actor: editor
      )

    post =
      KilnCMS.CMS.create_post!(
        %{
          title: "Anchor",
          slug: "mcp-anch2-#{System.unique_integer([:positive])}",
          related_post_ids: [sibling.id]
        },
        actor: editor
      )

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{title: "Retitled"}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    assert text =~ "Retitled"
    refute text =~ "related_links"
    refute text =~ sibling.id

    # Tags and category still come unconditionally — they are small and always
    # relevant to a content write (#640).
    assert text =~ "tags"
  end

  # The projection. Loading the relationship instead would have put whole
  # related posts — bodies and all — into every write response, because `load`
  # cannot project (see below). A calculation serializes as its own value, so
  # this stays three fields and cannot widen when a content attribute is added.
  test "the related links are projected, not whole records", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)

    sibling =
      KilnCMS.CMS.create_post!(
        %{
          title: "Bulky",
          slug: "mcp-bulk-#{System.unique_integer([:positive])}",
          excerpt: "SENTINEL_EXCERPT_TEXT"
        },
        actor: editor
      )

    post =
      KilnCMS.CMS.create_post!(
        %{title: "Anchor", slug: "mcp-anch3-#{System.unique_integer([:positive])}"},
        actor: editor
      )

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{add_related_post_ids: [sibling.id]}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    # Enough to identify and name it…
    assert text =~ sibling.id
    assert text =~ "Bulky"
    # …and nothing else off the related record.
    refute text =~ "SENTINEL_EXCERPT_TEXT"
  end

  # `load` cannot project: `AshAi.Serializer` emits
  # `default_attributes(resource) ++ load_fields`, an APPEND, and Ash's load of
  # an attribute is an ensure-selected no-op. So a nested `[:id, :name, :slug]`
  # would read like a contract while the payload carried every public attribute
  # of Tag and Category regardless — and a later attribute on
  # `KilnCMS.CMS.Taxonomy` would widen every write response with no test
  # failing. `@link_load` is written as it behaves; this pins that, so the
  # discovery is not re-lost.
  test "the loaded links carry the whole related record, not a chosen few fields", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)
    admin = user(:admin)

    category =
      KilnCMS.CMS.create_category!(
        %{
          name: "Described",
          slug: "mcp-c-#{System.unique_integer([:positive])}",
          description: "a field no load list mentions"
        },
        actor: admin
      )

    post =
      KilnCMS.CMS.create_post!(
        %{title: "Wide", slug: "mcp-w-#{System.unique_integer([:positive])}"},
        actor: editor
      )

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "update_post",
        arguments: %{id: post.id, input: %{category_id: category.id}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    assert text =~ "a field no load list mentions"
  end

  # The three `create_*` tools deliberately do NOT load the links: `tag_ids` on
  # a create hard-errors on an unknown id and `category_id` is echoed back as an
  # attribute, so a create's links are fully determined by the request that made
  # it — and an unconditional load costs every write response the full tag set
  # (measured at 530 B -> 5.3 kB on a 60-tag post) to tell a model something it
  # already knows.
  test "a create_* result does not carry the tag records", %{conn: conn} do
    editor = user(:editor)
    plaintext = mint(editor, :read_write)

    tag =
      KilnCMS.CMS.create_tag!(
        %{name: "uncarried", slug: "mcp-u-#{System.unique_integer([:positive])}"},
        actor: user(:admin)
      )

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "create_post",
        arguments: %{
          input: %{
            title: "Created",
            slug: "mcp-cr-#{System.unique_integer([:positive])}",
            tag_ids: [tag.id]
          }
        }
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    refute text =~ "uncarried"
  end

  test "a :read_write key on an editor account can create a draft page", %{conn: conn} do
    plaintext = mint(user(:editor), :read_write)
    slug = "mcp-#{System.unique_integer([:positive])}"

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "create_page",
        arguments: %{input: %{title: "Written over MCP", slug: slug}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    assert text =~ slug

    # The page really exists, as a draft.
    admin = user(:admin)
    [page] = KilnCMS.CMS.list_pages!(actor: admin, query: [filter: [slug: slug]])
    assert page.state == :draft
    assert page.title == "Written over MCP"
  end

  test "a :read key cannot write through a tool, even on an admin account", %{conn: conn} do
    plaintext = mint(user(:admin), :read)
    slug = "mcp-ro-#{System.unique_integer([:positive])}"

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "create_page",
        arguments: %{input: %{title: "Should be forbidden", slug: slug}}
      })

    # The authoring tool isn't even exposed to a read-scoped key (and the
    # content policy would forbid the write regardless — see ApiKeyTest).
    assert %{"error" => %{"message" => "Tool not found: create_page"}} =
             json_response(conn, 200)

    # Nothing was created.
    admin = user(:admin)
    assert [] = KilnCMS.CMS.list_pages!(actor: admin, query: [filter: [slug: slug]])
  end

  test "read tools work with a :read key and scope to the owner's visibility", %{conn: conn} do
    editor = user(:editor)

    draft =
      KilnCMS.CMS.create_page!(
        %{title: "Draft only", slug: "mcp-draft-#{System.unique_integer([:positive])}"},
        actor: editor
      )

    # A viewer-owned key can't see the draft; an editor-owned key can.
    for {owner, expect_draft?} <- [{user(:viewer), false}, {editor, true}] do
      plaintext = mint(owner, :read)

      conn =
        rpc(build_conn(), plaintext, "tools/call", %{
          name: "read_pages",
          arguments: %{input: %{}, filter: %{slug: %{eq: draft.slug}}}
        })

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      if expect_draft? do
        assert text =~ draft.slug
      else
        refute text =~ draft.slug
      end
    end

    _ = conn
  end

  # #954 — a model editing a page that carries an admin-set nested value must
  # send each child back under the id that held it (`EnforceBlockFieldPolicy`
  # requires the binding), and the read tool result is the only surface an MCP
  # client has to learn those ids from. `block_ids` rides on every content
  # read: ids and types in render positions, no field values.
  test "read_pages carries block_ids so a model can round-trip nested child ids", %{conn: conn} do
    editor = user(:editor)
    child = Ecto.UUID.generate()

    page =
      KilnCMS.CMS.create_page!(
        %{
          title: "Ids over MCP",
          slug: "mcp-ids-#{System.unique_integer([:positive])}",
          block_tree: [
            %{
              "_type" => "columns",
              "columns" => [
                %{"blocks" => [%{"_type" => "quote", "id" => child, "text" => "A"}]}
              ]
            }
          ]
        },
        actor: editor
      )

    plaintext = mint(editor, :read)

    conn =
      rpc(conn, plaintext, "tools/call", %{
        name: "read_pages",
        arguments: %{input: %{}, filter: %{slug: %{eq: page.slug}}}
      })

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    assert text =~ "block_ids"
    assert text =~ child
  end

  # #2743: an object sent for a field that holds one value is a tool error
  # naming the field, not a 500 out of `to_string/1`.
  test "update_page with an object for a plain custom field is a tool error", %{conn: conn} do
    admin = user(:admin)
    name = "subtitle#{System.unique_integer([:positive])}"

    KilnCMS.CMS.create_field_definition!(
      %{content_type: :page, name: name, label: "Subtitle", field_type: :string},
      actor: admin
    )

    page =
      KilnCMS.CMS.create_page!(
        %{title: "Shapes", slug: "mcp-s-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    conn =
      rpc(conn, mint(admin, :read_write), "tools/call", %{
        name: "update_page",
        arguments: %{id: page.id, input: %{custom_fields: %{name => %{"en" => "x"}}}}
      })

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(conn, 200)

    assert text =~ "Subtitle (#{name}) must be a single value, not an object or a list"
    assert KilnCMS.CMS.get_page!(page.id, actor: admin).custom_fields == %{}
  end

  # #2739: a read tool takes `custom_filter` / `custom_where` as JSON, so an
  # operand can be an object; it is a tool error naming the field, not a 500.
  test "read_pages with an object operand is a tool error", %{conn: conn} do
    admin = user(:admin)
    name = "subtitle#{System.unique_integer([:positive])}"
    count = "count#{System.unique_integer([:positive])}"

    for {field, type} <- [{name, :string}, {count, :integer}] do
      KilnCMS.CMS.create_field_definition!(
        %{content_type: :page, name: field, label: field, field_type: type},
        actor: admin
      )
    end

    key = mint(admin, :read)

    for {input, expected} <- [
          {%{custom_filter: %{name => %{"ilike" => %{"x" => 1}}}},
           ~s(ilike on custom field "#{name}" takes a value, not a nested filter)},
          {%{custom_where: [%{"name" => count, "int" => %{"eq" => %{"a" => 1}}}]},
           ~s(eq on custom field "#{count}" takes a value, not a nested filter)}
        ] do
      conn =
        rpc(conn, key, "tools/call", %{name: "read_pages", arguments: %{input: input}})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ expected
    end
  end

  # #2913: a read tool takes `custom_where` in snake_case, so its refusals name
  # `custom_where`, `custom_filter`, `date_time`, `not_eq` and `is_null`, not
  # GraphQL's `customWhere`, `dateTime`, `notEq`: a client that follows the
  # message sends a key this surface accepts.
  test "read_pages refuses a bad custom_where in snake_case", %{conn: conn} do
    admin = user(:admin)
    suffix = System.unique_integer([:positive])

    {at, count, tagged, spot} =
      {"at#{suffix}", "count#{suffix}", "tagged#{suffix}", "spot#{suffix}"}

    for {field, type, extra} <- [
          {at, :datetime, %{}},
          {count, :integer, %{}},
          {tagged, :string, %{multiple: true}},
          {spot, :geolocation, %{}}
        ] do
      KilnCMS.CMS.create_field_definition!(
        Map.merge(%{content_type: :page, name: field, label: field, field_type: type}, extra),
        actor: admin
      )
    end

    key = mint(admin, :read)

    for {where, expected} <- [
          {%{"name" => at, "date" => %{"eq" => "2026-01-01"}},
           ~s(custom field "#{at}" is a date_time field, not date; use the date_time condition)},
          {%{"name" => count, "string" => %{"eq" => "1"}},
           ~s(custom field "#{count}" is an int field, not string; use the int condition)},
          {%{"name" => count},
           ~s(the condition on "#{count}" needs exactly one of string, int, float, boolean, ) <>
             "date, date_time, got none"},
          {%{"name" => count, "int" => %{"notEq" => 1}},
           ~s(unknown operator "notEq" for an int condition on "#{count}")},
          {%{"name" => tagged, "string" => %{"contains" => "a"}},
           ~s(custom field "#{tagged}" is a list: custom_where supports only eq, not_eq, in ) <>
             "and is_null on it (custom_filter also takes has, has_all, has_none and count)"},
          {%{"name" => spot, "string" => %{"eq" => "x"}},
           ~s(custom field "#{spot}" has kind geolocation, which custom_where does not ) <>
             "support; use custom_filter"}
        ] do
      conn =
        rpc(conn, key, "tools/call", %{
          name: "read_pages",
          arguments: %{input: %{custom_where: [where]}}
        })

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn, 200)

      assert text =~ expected
      refute text =~ ~r/customWhere|customFilter|dateTime|isNull/
    end
  end

  # #2523: `/mcp` authenticates with its own plugs; the key's use is noted too.
  test "a request records the key's last use", %{conn: conn} do
    plaintext = mint(user(:viewer), :read)
    {:ok, actor} = KilnCMS.Accounts.actor_from_api_key(plaintext)
    key_id = actor.__metadata__.api_key.id
    on_exit(fn -> KilnCMS.Accounts.ApiKeyUse.forget(key_id) end)

    assert %{"result" => _} = conn |> rpc(plaintext, "tools/list") |> json_response(200)

    assert %DateTime{} =
             KilnCMS.Accounts.get_api_key!(key_id, authorize?: false).last_used_at
  end

  describe "content link tools" do
    defp draft_post(editor, title) do
      KilnCMS.CMS.create_post!(
        %{title: title, slug: "mcp-link-#{System.unique_integer([:positive])}"},
        actor: editor
      )
    end

    defp call(conn, key, name, arguments) do
      conn
      |> rpc(key, "tools/call", %{name: name, arguments: arguments})
      |> json_response(200)
    end

    test "are listed for a live-writes key, never with a destroy, and not for a read key",
         %{conn: conn} do
      write = mint(user(:editor), :read_write, live_writes: true)
      %{"result" => %{"tools" => tools}} = conn |> rpc(write, "tools/list") |> json_response(200)
      names = MapSet.new(tools, & &1["name"])

      for name <- ~w(read_content_links create_content_link update_content_link),
          do: assert(name in names, "expected tool #{name} to be exposed")

      refute "destroy_content_link" in names

      read = mint(user(:viewer), :read)

      %{"result" => %{"tools" => tools}} =
        build_conn() |> rpc(read, "tools/list") |> json_response(200)

      names = MapSet.new(tools, & &1["name"])

      assert "read_content_links" in names
      refute "create_content_link" in names
      refute "update_content_link" in names
    end

    test "an editor key with live writes links two records, reads the link back and relabels it",
         %{conn: conn} do
      editor = user(:editor)
      key = mint(editor, :read_write, live_writes: true)
      source = draft_post(editor, "Source")
      target = draft_post(editor, "Target")

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => created}]}} =
               call(conn, key, "create_content_link", %{
                 input: %{
                   source_id: source.id,
                   target_id: target.id,
                   kind: "see_also",
                   position: 2,
                   label: "Background"
                 }
               })

      %{"id" => link_id} = Jason.decode!(created)

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => listed}]}} =
               call(build_conn(), key, "read_content_links", %{
                 filter: %{field: "source_id", operator: "eq", value: source.id}
               })

      assert [%{"id" => ^link_id, "target_id" => target_id, "kind" => "see_also"}] =
               listed |> Jason.decode!() |> Map.fetch!("results")

      assert target_id == target.id

      assert %{"result" => %{"isError" => false}} =
               call(build_conn(), key, "update_content_link", %{
                 id: link_id,
                 input: %{label: "Further reading", position: 0}
               })

      [link] =
        KilnCMS.CMS.list_content_links!(
          actor: user(:admin),
          query: [filter: [source_id: source.id]]
        )

      assert {link.kind, link.label, link.position} == {:see_also, "Further reading", 0}
    end

    test "a reference link is refused, so a reference field and its edge never disagree",
         %{conn: conn} do
      editor = user(:editor)
      key = mint(editor, :read_write, live_writes: true)
      source = draft_post(editor, "Source")
      target = draft_post(editor, "Target")

      assert %{"result" => %{"isError" => true}} =
               call(conn, key, "create_content_link", %{
                 input: %{source_id: source.id, target_id: target.id, kind: "reference"}
               })

      assert [] =
               KilnCMS.CMS.list_content_links!(
                 actor: user(:admin),
                 query: [filter: [source_id: source.id]]
               )
    end
  end

  # MCP authoring is draft-only (docs/mcp.md, "Live records"). `:update` writes
  # a published record in front of readers and re-fires it, so over `/mcp` it is
  # refused there (`Validations.McpDraftOnly`); `save_*_working_copy` stages
  # the edit for a person to publish instead.
  describe "live records" do
    defp published_page(admin) do
      page =
        KilnCMS.CMS.create_page!(
          %{
            title: "Live title",
            slug: "mcp-live-#{System.unique_integer([:positive])}",
            body_markdown: "The published text."
          },
          actor: admin
        )

      KilnCMS.CMS.publish_page!(page, actor: admin)
    end

    defp tool(conn, key, name, arguments) do
      conn
      |> rpc(key, "tools/call", %{name: name, arguments: arguments})
      |> json_response(200)
    end

    defp reload(page), do: KilnCMS.CMS.get_page!(page.id, authorize?: false)

    test "update_page refuses a published page and writes nothing", %{conn: conn} do
      page = published_page(user(:admin))
      key = mint(user(:editor), :read_write)

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}} =
               tool(conn, key, "update_page", %{
                 id: page.id,
                 input: %{title: "Rewritten by a model", seo_description: "Spam"}
               })

      assert text =~ "save_*_working_copy"

      after_call = reload(page)
      assert after_call.title == "Live title"
      assert after_call.seo_description == page.seo_description
      assert after_call.lock_version == page.lock_version
    end

    test "an admin key is refused too: the rule is the surface, not the role", %{conn: conn} do
      admin = user(:admin)
      page = published_page(admin)

      assert %{"result" => %{"isError" => true}} =
               tool(conn, mint(admin, :read_write), "update_page", %{
                 id: page.id,
                 input: %{title: "Rewritten"}
               })

      assert reload(page).title == "Live title"
    end

    test "save_page_working_copy holds the edit; readers keep the published text",
         %{conn: conn} do
      page = published_page(user(:admin))
      key = mint(user(:editor), :read_write)

      assert %{"result" => result} =
               tool(conn, key, "save_page_working_copy", %{
                 id: page.id,
                 input: %{
                   title: "Held title",
                   body_markdown: "A **held** paragraph.",
                   fields: %{seo_description: "Held description"}
                 }
               })

      refute result["isError"]

      saved = reload(page)
      assert saved.title == "Live title"
      assert saved.blocks == page.blocks
      assert saved.seo_description == page.seo_description
      assert %DateTime{} = saved.working_copy_at

      view = KilnCMS.CMS.WorkingCopy.view(saved)
      assert view.title == "Held title"
      assert view.seo_description == "Held description"
      refute KilnCMS.CMS.WorkingCopy.same_blocks?(KilnCMS.CMS.Page, view.blocks, page.blocks)
    end

    test "save_page_working_copy refuses a block_tree and body_markdown together",
         %{conn: conn} do
      page = published_page(user(:admin))

      assert %{"result" => %{"isError" => true}} =
               tool(conn, mint(user(:editor), :read_write), "save_page_working_copy", %{
                 id: page.id,
                 input: %{block_tree: [], body_markdown: "Both"}
               })

      assert reload(page).working_copy_at == nil
    end

    test "save_page_working_copy refuses a draft (update_page is the draft tool)",
         %{conn: conn} do
      editor = user(:editor)

      draft =
        KilnCMS.CMS.create_page!(
          %{title: "Draft", slug: "mcp-draft-#{System.unique_integer([:positive])}"},
          actor: editor
        )

      key = mint(editor, :read_write)

      assert %{"result" => %{"isError" => true}} =
               tool(conn, key, "save_page_working_copy", %{
                 id: draft.id,
                 input: %{title: "Held"}
               })

      refute tool(conn, key, "update_page", %{id: draft.id, input: %{title: "Edited draft"}})[
               "result"
             ]["isError"]

      assert reload(draft).title == "Edited draft"
    end

    test "the working-copy tools are offered to a write key, not a read key", %{conn: conn} do
      names = fn key ->
        conn
        |> recycle()
        |> rpc(key, "tools/list")
        |> json_response(200)
        |> get_in(["result", "tools"])
        |> MapSet.new(& &1["name"])
      end

      write = names.(mint(user(:editor), :read_write))
      read = names.(mint(user(:editor), :read))

      for name <- ~w(save_page_working_copy save_post_working_copy save_entry_working_copy) do
        assert name in write
        refute name in read
      end
    end

    # The gate is MCP's alone: the same edit through the code interface (the
    # path JSON:API, GraphQL and in-context editing take) still writes the live
    # row, as docs/working-copy.md says it does on purpose.
    test "an :update outside /mcp still edits the live record" do
      page = published_page(user(:admin))

      updated = KilnCMS.CMS.update_page!(page, %{title: "Edited live"}, actor: user(:editor))

      assert updated.title == "Edited live"
    end
  end
end
