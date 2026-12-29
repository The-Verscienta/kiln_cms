defmodule KilnCMSWeb.ContentLinkProbeTest do
  @moduledoc """
  A reader below editor learns nothing about a link they may not read: one
  whose other end is a draft (`KilnCMS.CMS.Checks.LinkEndsReadable`).

  Not through a filter on the published end's `content_links` /
  `incoming_links`, which is refused whatever it names, and not from the page
  a read of the links themselves gives: its limit, offset and `has_more` count
  readable links only (`KilnCMS.CMS.Preparations.PageReadableLinks`).

  Three links, all of kind `see_also`: `open` between two published posts
  (label `zzz`), `out` from the published `a` to a draft and `in` from a draft
  to the published `b` (both labelled `classified`, with that as the `note` in
  their metadata). Every answer a reader gets is asserted beside the one an
  admin gets for the same request, so none can be vacuous.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [grant_audiences: 2]
  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Preparations

  @accept "application/vnd.api+json"
  @schema KilnCMSWeb.GraphqlSchema

  @by_label [%{field: "label", direction: "asc"}]

  defp uniq, do: System.unique_integer([:positive])

  defp api(path, key) do
    conn = put_req_header(build_conn(), "accept", @accept)
    conn = if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
    conn = get(conn, path)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # A JSON:API answer as what its reader can tell apart.
  defp answer({200, %{"data" => data} = body}) do
    included = body |> Map.get("included", []) |> Enum.map(& &1["id"]) |> Enum.sort()
    {:ok, data |> Enum.map(& &1["id"]) |> Enum.sort(), included}
  end

  defp answer({status, %{"errors" => errors}}),
    do: {:refused, status, Enum.map(errors, & &1["code"])}

  defp gql(custom_filter, actor) do
    query = "query ($f: JsonString) { publishedPosts(customFilter: $f) { results { id } } }"
    variables = %{"f" => Jason.encode!(custom_filter)}
    {:ok, result} = Absinthe.run(query, @schema, variables: variables, context: %{actor: actor})

    case result do
      %{errors: errors} ->
        {:refused, Enum.map(errors, & &1.code)}

      %{data: %{"publishedPosts" => %{"results" => results}}} ->
        {:ok, Enum.map(results, & &1["id"])}
    end
  end

  # A page of links as its reader sees it: the ids in order, and whether more
  # are said to follow.
  defp page(key, arguments) do
    case call(key, "read_content_links", arguments) do
      %{"result" => %{"isError" => false, "structuredContent" => %{"results" => results} = page}} ->
        {Enum.map(results, & &1["id"]), page["has_more"]}

      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} ->
        {:refused, text}
    end
  end

  defp tool(key, name, arguments) do
    case call(key, name, arguments) do
      %{"result" => %{"isError" => false, "structuredContent" => %{"results" => results}}} ->
        {:ok, Enum.map(results, & &1["id"])}

      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} ->
        {:ok, Jason.decode!(text)}

      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} ->
        {:refused, text}
    end
  end

  defp link!(admin, source, target, attrs) do
    %{source_id: source.id, target_id: target.id, kind: :see_also}
    |> Map.merge(attrs)
    |> CMS.create_content_link!(actor: admin)
  end

  setup do
    admin = user(:admin)
    viewer = user(:viewer)
    editor = user(:editor)

    published = fn ->
      %{title: "Post", slug: "link-probe-#{uniq()}"}
      |> CMS.create_post!(actor: admin)
      |> CMS.publish_post!(actor: admin)
    end

    draft = fn ->
      CMS.create_page!(%{title: "Draft", slug: "link-probe-#{uniq()}"}, actor: admin)
    end

    a = published.()
    b = published.()
    hidden = %{label: "classified", metadata: %{"note" => "classified"}}

    %{
      admin: admin,
      viewer: viewer,
      a: a,
      b: b,
      target: draft.(),
      source: draft.(),
      admin_key: mint(admin, :read),
      editor_key: mint(editor, :read),
      viewer_key: mint(viewer, :read)
    }
    |> then(fn ctx ->
      Map.merge(ctx, %{
        out: link!(admin, a, ctx.target, hidden),
        in: link!(admin, ctx.source, b, hidden),
        open: link!(admin, a, b, %{label: "zzz"})
      })
    end)
  end

  # --- through the published end ---------------------------------------------------

  # Each with the post an admin is given for it (`nil`: none).
  defp conditions(ctx) do
    nowhere = Ash.UUID.generate()
    zero = "00000000-0000-0000-0000-000000000000"

    path = fn relationship, value ->
      "[#{relationship}][metadata][at_path][]=note&PREFIX[#{relationship}][metadata][eq]=#{value}"
    end

    [
      {"[content_links][label]=classified", :a},
      {"[content_links][label]=nope", nil},
      {"[content_links][target_id]=#{ctx.target.id}", :a},
      {"[content_links][target_id]=#{nowhere}", nil},
      {"[content_links][target_id][greater_than]=#{zero}", :a},
      {"[content_links][kind]=see_also", :a},
      {"[content_links][kind]=cites", nil},
      {path.("content_links", "classified"), :a},
      {path.("content_links", "nope"), nil},
      {"[incoming_links][label]=classified", :b},
      {"[incoming_links][label]=nope", nil},
      {"[incoming_links][source_id]=#{ctx.source.id}", :b},
      {"[incoming_links][source_id]=#{nowhere}", nil},
      {"[incoming_links][source_id][less_than]=#{zero}", nil},
      {path.("incoming_links", "classified"), :b},
      {path.("incoming_links", "nope"), nil}
    ]
  end

  defp spelled(condition, prefix),
    do: prefix <> String.replace(condition, "PREFIX", prefix)

  describe "a filter through content_links or incoming_links, below editor" do
    test "is refused by JSON:API whatever it names and whether or not it matches", ctx do
      for {condition, post} <- conditions(ctx),
          prefix <- ["filter", "custom_filter[_native]"] do
        path = "/api/json/posts/published?" <> spelled(condition, prefix)

        for reader <- [nil, ctx.viewer_key] do
          assert answer(api(path, reader)) == {:refused, 403, ["forbidden"]}, path
        end

        expected = if post, do: [ctx[post].id], else: []

        for key <- [ctx.editor_key, ctx.admin_key] do
          assert answer(api(path, key)) == {:ok, expected, []}, path
        end
      end
    end

    test "is refused by GraphQL and by MCP the same", ctx do
      for {relationship, post} <- [{"content_links", :a}, {"incoming_links", :b}],
          {label, matches?} <- [{"classified", true}, {"nope", false}] do
        condition = %{relationship => %{"label" => %{"eq" => label}}}
        expected = if matches?, do: [ctx[post].id], else: []

        for reader <- [nil, ctx.viewer] do
          assert gql(%{"_native" => condition}, reader) == {:refused, ["forbidden"]}
        end

        assert gql(%{"_native" => condition}, ctx.admin) == {:ok, expected}

        assert tool(ctx.viewer_key, "read_posts", %{filter: condition}) ==
                 {:refused, "forbidden"}

        assert tool(ctx.admin_key, "read_posts", %{filter: condition}) == {:ok, expected}
      end
    end

    test "the links are no sort key, for anyone", ctx do
      for sort <- ["content_links.label", "-incoming_links.label"],
          key <- [nil, ctx.viewer_key, ctx.admin_key] do
        assert {:refused, 400, _codes} =
                 answer(api("/api/json/posts/published?sort=#{sort}", key))
      end
    end

    test "an include brings the readable link only, however it is filtered", ctx do
      ids = Enum.sort([ctx.a.id, ctx.b.id])
      base = "/api/json/posts/published?filter[id][in][]=#{ctx.a.id}&filter[id][in][]=#{ctx.b.id}"

      for relationship <- ~w(content_links incoming_links), reader <- [nil, ctx.viewer_key] do
        path = base <> "&include=#{relationship}"
        assert answer(api(path, reader)) == {:ok, ids, [ctx.open.id]}, path

        for label <- ~w(classified nope) do
          filtered = path <> "&filter_included[#{relationship}][label]=#{label}"
          assert answer(api(filtered, reader)) == {:ok, ids, []}, filtered
        end
      end

      for {relationship, hidden} <- [{"content_links", ctx.out}, {"incoming_links", ctx.in}] do
        path =
          base <> "&include=#{relationship}&filter_included[#{relationship}][label]=classified"

        assert answer(api(path, ctx.admin_key)) == {:ok, ids, [hidden.id]}, path
      end
    end
  end

  # --- the links themselves --------------------------------------------------------

  describe "a page of links, below editor" do
    # Conditions that match the readable link and, for an admin, a hidden one
    # that sorts before it by label. `nil`: the readable link only.
    defp guesses(ctx) do
      zero = "00000000-0000-0000-0000-000000000000"
      open = %{label: %{eq: "zzz"}}

      [
        {nil, true},
        {%{or: [open, %{label: %{eq: "classified"}}]}, true},
        {%{or: [open, %{label: %{eq: "nope"}}]}, false},
        {%{or: [open, %{label: %{less_than: "d"}}]}, true},
        {%{or: [open, %{metadata: %{at_path: ["note"], eq: "classified"}}]}, true},
        {%{or: [open, %{metadata: %{at_path: ["note"], eq: "nope"}}]}, false},
        {%{or: [open, %{target_id: %{eq: ctx.target.id}}]}, true},
        {%{or: [open, %{source_id: %{eq: ctx.source.id}}]}, true},
        {%{or: [open, %{source_id: %{eq: Ash.UUID.generate()}}]}, false},
        {%{target_id: %{greater_than: zero}}, true}
      ]
    end

    defp arguments(nil, paging), do: Map.put(paging, :sort, @by_label)

    defp arguments(filter, paging),
      do: paging |> Map.put(:sort, @by_label) |> Map.put(:filter, filter)

    test "is the same whether or not a link they may not read matches", ctx do
      for {filter, hidden_matches?} <- guesses(ctx) do
        first = arguments(filter, %{limit: 1})
        second = arguments(filter, %{limit: 1, offset: 1})
        all = arguments(filter, %{})

        # The readable link, first and alone, with nothing said to follow.
        assert page(ctx.viewer_key, first) == {[ctx.open.id], false}, inspect(first)
        assert page(ctx.viewer_key, second) == {[], false}, inspect(second)
        assert page(ctx.viewer_key, all) == {[ctx.open.id], false}, inspect(all)

        # Someone who reads every link has the hidden ones first, by label.
        for key <- [ctx.editor_key, ctx.admin_key] do
          {[leading], more?} = page(key, first)
          assert more? == hidden_matches?, inspect(first)
          assert leading in [ctx.out.id, ctx.in.id] == hidden_matches?, inspect(first)
        end
      end
    end

    test "pages through the links they may read", ctx do
      middle = link!(ctx.admin, ctx.b, ctx.a, %{label: "mmm"})
      late = link!(ctx.admin, ctx.b, ctx.a, %{label: "ttt", kind: :cites})

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 2}) ==
               {[middle.id, late.id], true}

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 2, offset: 2}) ==
               {[ctx.open.id], false}

      # By cursor as by offset.
      %{"result" => %{"structuredContent" => %{"end_keyset" => cursor}}} =
        call(ctx.viewer_key, "read_content_links", %{sort: @by_label, limit: 2})

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 2, after: cursor}) ==
               {[ctx.open.id], false}

      assert page(ctx.admin_key, %{sort: @by_label, limit: 2}) |> elem(1) == true
      assert {[_, _, _, _, _], false} = page(ctx.admin_key, %{sort: @by_label})
    end

    test "a count, an exists and an aggregate are refused whatever they name", ctx do
      for result_type <- ["count", "exists", %{"aggregate" => "max", "field" => "label"}],
          label <- ~w(classified nope zzz) do
        arguments = %{filter: %{label: %{eq: label}}, result_type: result_type}

        assert tool(ctx.viewer_key, "read_content_links", arguments) ==
                 {:refused, "forbidden"},
               inspect(arguments)
      end

      # An admin is answered, so the refusal is not the tool's.
      assert tool(ctx.admin_key, "read_content_links", %{
               filter: %{label: %{eq: "classified"}},
               result_type: "count"
             }) == {:ok, 2}
    end

    test "one link by its id answers for the readable one only", ctx do
      for reader <- [nil, ctx.viewer_key] do
        assert {200, %{"data" => %{"id" => id}}} =
                 api("/api/json/content-links/#{ctx.open.id}", reader)

        assert id == ctx.open.id

        for hidden <- [ctx.out, ctx.in] do
          {status, _body} = api("/api/json/content-links/#{hidden.id}", reader)
          {missing, _body} = api("/api/json/content-links/#{Ash.UUID.generate()}", reader)
          assert status == missing
          assert status in [403, 404]
        end
      end

      assert {200, _body} = api("/api/json/content-links/#{ctx.out.id}", ctx.admin_key)
    end
  end

  # --- how the page is found ---------------------------------------------------------

  # A page read through the domain, for a reader no API key stands for: the ids
  # in order, and whether more are said to follow.
  defp links(actor, opts \\ []) do
    [actor: actor, page: [limit: 1], query: [sort: [label: :asc]]]
    |> Keyword.merge(opts)
    |> CMS.list_content_links()
    |> case do
      {:ok, page} -> {Enum.map(page.results, & &1.id), page.more?}
      {:error, error} -> {:refused, Exception.message(error)}
    end
  end

  # `count` links from `source` to `target` in one statement, all labelled
  # `label`; a `field` each keeps them apart.
  defp flood!(source, target, label, count) do
    org = Ecto.UUID.dump!(KilnCMS.Accounts.default_org_id())

    rows =
      for index <- 1..count do
        %{
          id: Ecto.UUID.bingenerate(),
          org_id: org,
          source_id: Ecto.UUID.dump!(source.id),
          target_id: Ecto.UUID.dump!(target.id),
          kind: "see_also",
          label: label,
          field: "flood-#{label}-#{index}",
          position: 0,
          metadata: %{}
        }
      end

    {^count, nil} = KilnCMS.Repo.insert_all("content_links", rows)
    :ok
  end

  defp labelled(label), do: %{label: %{eq: label}}

  describe "a page of links, however it is asked for" do
    test "is read backwards from a cursor over the readable links only", ctx do
      middle = link!(ctx.admin, ctx.b, ctx.a, %{label: "mmm"})
      late = link!(ctx.admin, ctx.b, ctx.a, %{label: "ttt", kind: :cites})

      # The cursor of the third link in each reader's own order.
      third = fn key ->
        %{"result" => %{"structuredContent" => %{"results" => results, "end_keyset" => cursor}}} =
          call(key, "read_content_links", %{sort: @by_label, limit: 3})

        {List.last(results)["id"], cursor}
      end

      # The viewer's is `zzz`, and nothing they may read sorts before `mmm`.
      assert {open, cursor} = third.(ctx.viewer_key)
      assert open == ctx.open.id

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 2, before: cursor}) ==
               {[middle.id, late.id], false}

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 1, before: cursor}) ==
               {[late.id], true}

      # An admin's is `mmm`, with the two hidden links before it.
      assert {mmm, cursor} = third.(ctx.admin_key)
      assert mmm == middle.id

      assert {[_out, _in], false} =
               page(ctx.admin_key, %{sort: @by_label, limit: 2, before: cursor})
    end

    test "a cursor that does not read is refused as it is for anyone", ctx do
      arguments = %{sort: @by_label, limit: 1, after: "not-a-cursor"}

      assert {:refused, text} = page(ctx.viewer_key, arguments)
      assert page(ctx.admin_key, arguments) == {:refused, text}
      refute text =~ "too many links"
    end

    test "is the reader's own: no tier, an audience, a preview of one draft", ctx do
      # A registration not yet approved holds no tier on the site.
      pending = user(:viewer)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: KilnCMS.Accounts.default_org_id(),
        user_id: pending.id,
        role: :viewer,
        status: :pending
      })

      for reader <- [nil, pending, ctx.viewer], offset <- [0, 1] do
        expected = if offset == 0, do: {[ctx.open.id], false}, else: {[], false}
        assert links(reader, page: [limit: 1, offset: offset]) == expected
      end

      # A link to a page for members sorts first for the ones who hold it.
      gated =
        Ash.Seed.seed!(CMS.Page, %{
          title: "Members",
          slug: "link-probe-#{uniq()}",
          state: :published,
          audience: :member
        })

      members = link!(ctx.admin, ctx.a, gated, %{label: "aaa"})
      member = grant_audiences(user(:viewer), [:member])

      assert page(mint(member, :read), %{sort: @by_label, limit: 1}) == {[members.id], true}
      assert page(ctx.viewer_key, %{sort: @by_label, limit: 1}) == {[ctx.open.id], false}
      assert links(member) == {[members.id], true}

      # A preview of the draft target brings the one link to it, and no other.
      grant = %KilnCMS.CMS.PreviewGrant{
        type: "page",
        id: ctx.target.id,
        org_id: KilnCMS.Accounts.default_org_id()
      }

      previewed = [context: KilnCMS.CMS.PreviewGrant.context(grant)]
      assert links(nil, previewed) == {[ctx.out.id], true}

      assert links(nil, previewed ++ [page: [limit: 1, offset: 1]]) == {[ctx.open.id], false}
      assert links(nil, previewed ++ [page: [limit: 1, offset: 2]]) == {[], false}
    end

    test "is found past more hidden links than one round reads", ctx do
      flood!(ctx.source, ctx.b, "classified", 205)

      for arguments <- [
            %{sort: @by_label, limit: 1},
            %{sort: @by_label, limit: 1, filter: %{or: [labelled("zzz"), labelled("classified")]}}
          ] do
        assert page(ctx.viewer_key, arguments) == {[ctx.open.id], false}, inspect(arguments)
        assert {[hidden], true} = page(ctx.admin_key, arguments)
        assert hidden != ctx.open.id
      end

      assert page(ctx.viewer_key, %{sort: @by_label, limit: 1, offset: 1}) == {[], false}
      assert page(ctx.viewer_key, %{limit: 1, filter: labelled("classified")}) == {[], false}
    end

    test "is refused the same once the walk runs out, whatever it walked", ctx do
      over = Preparations.PageReadableLinks.budget() + 1
      flood!(ctx.source, ctx.b, "classified", over)
      flood!(ctx.a, ctx.target, "other", over)
      flood!(ctx.a, ctx.b, "readable", over)

      assert {:refused, refusal} =
               page(ctx.viewer_key, %{limit: 1, filter: labelled("classified")})

      assert refusal =~ "matches too many links to page through"

      # Other hidden links, the hidden ones ahead of the readable, and an
      # offset past the budget among links that are all readable.
      for arguments <- [
            %{limit: 1, filter: labelled("other")},
            %{limit: 1, sort: @by_label},
            %{limit: 1, sort: @by_label, filter: %{or: [labelled("zzz"), labelled("other")]}},
            %{limit: 1, offset: over, filter: labelled("readable")}
          ] do
        assert page(ctx.viewer_key, arguments) == {:refused, refusal}, inspect(arguments)
      end

      # A narrower filter is answered, and so is a page the walk can fill.
      assert page(ctx.viewer_key, %{limit: 1, filter: labelled("zzz")}) == {[ctx.open.id], false}
      assert {[_readable], true} = page(ctx.viewer_key, %{limit: 1, filter: labelled("readable")})

      # Someone who reads every link is not walked for.
      assert {[_hidden], true} = page(ctx.admin_key, %{limit: 1, filter: labelled("classified")})
      assert {[_link], true} = page(ctx.editor_key, %{limit: 1, offset: over, sort: @by_label})
    end
  end

  describe "who a page is found for" do
    # `Ash.read/2` on a query built first: the two orders in which a caller may
    # give a read its actor and its `authorize?`, which the domain's interface
    # always gives together.
    defp prepared(opts) do
      KilnCMS.CMS.ContentLink
      |> Ash.Query.for_read(:read, %{}, opts)
      |> Ash.Query.sort(label: :asc)
    end

    defp read_page(query, opts) do
      {:ok, page} = Ash.read(query, Keyword.put(opts, :page, limit: 1))
      {Enum.map(page.results, & &1.id), page.more?}
    end

    test "is decided by the actor the read runs as, not the one it was built with", ctx do
      editor = user(:editor)

      assert {[hidden], true} = read_page(prepared([]), actor: editor)
      assert hidden in [ctx.out.id, ctx.in.id]

      assert read_page(prepared([]), actor: ctx.viewer) == {[ctx.open.id], false}
      assert read_page(prepared(actor: ctx.viewer), []) == {[ctx.open.id], false}
    end

    test "a query built unauthorized and read authorized is walked for", ctx do
      # authorize?: false — the query is only built so: the read below turns
      # authorization back on, which is what is tested.
      query = prepared(authorize?: false)

      assert read_page(query, actor: ctx.viewer, authorize?: true) == {[ctx.open.id], false}
      assert read_page(query, actor: nil, authorize?: true) == {[ctx.open.id], false}
    end

    test "only the bookkeeping system actor reads every link", ctx do
      assert {[hidden], true} = links(KilnCMS.SystemActor.new(:cms_bookkeeping))
      assert hidden in [ctx.out.id, ctx.in.id]

      # Another subsystem's reads content as a visitor does.
      assert links(KilnCMS.SystemActor.new(:firing)) == {[ctx.open.id], false}
    end
  end
end
