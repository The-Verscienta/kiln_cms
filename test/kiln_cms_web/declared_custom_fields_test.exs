defmodule KilnCMSWeb.DeclaredCustomFieldsTest do
  @moduledoc """
  Below editor, `custom_fields` holds only what the type's current definitions
  declare and do not mark private (`KilnCMS.CMS.PrivateFields`): on JSON:API,
  GraphQL and MCP, in history, in a historical artifact and in whatever is
  derived from the map. An editor reads the map as stored.

  Every absence is asserted beside a declared public value on the same record
  and beside the editor's read of the same key, so neither can be vacuous.
  """
  # async: false — turns on the type-registry cache, a VM-global switch, and
  # the keys it fills live in the shared Cachex instance.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3, text: 1, refused?: 1]

  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.PrivateFields

  require Ash.Query

  @accept "application/vnd.api+json"
  @canary "CANARY-4c1d"

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp post!(admin, custom_fields) do
    CMS.create_post!(
      %{title: "Declared", slug: "declared-#{uniq()}", custom_fields: custom_fields},
      actor: admin
    )
  end

  # A value no write path can store any more: one under a key the type does not
  # declare, as an older release could leave it.
  defp store!(record, values) do
    KilnCMS.Repo.query!(
      "UPDATE posts SET custom_fields = custom_fields || $1 WHERE id = $2",
      [values, Ecto.UUID.dump!(record.id)]
    )
  end

  defp stored(id) do
    %{rows: [[fields]]} =
      KilnCMS.Repo.query!("SELECT custom_fields FROM posts WHERE id = $1", [Ecto.UUID.dump!(id)])

    fields
  end

  defp cache_registry! do
    org_id = KilnCMS.Accounts.default_org_id()
    Application.put_env(:kiln_cms, ContentTypes, cache_registry?: true)
    Cache.bust_type_registry(org_id)

    on_exit(fn ->
      Application.put_env(:kiln_cms, ContentTypes, cache_registry?: false)
      Cache.bust_type_registry(org_id)
    end)

    org_id
  end

  # Put back what the cache held before a field write busted it: a node that
  # missed the broadcast.
  defp with_stale_cache(org_id, write) do
    PrivateFields.all(org_id)
    key = Cache.private_fields_key(org_id)
    {:ok, before} = Cachex.get(Cache.cache_name(), key)
    refute is_nil(before)

    result = write.()
    {:ok, _} = Cachex.put(Cache.cache_name(), key, before)
    result
  end

  defp api(path, key \\ nil) do
    conn = put_req_header(build_conn(), "accept", @accept)
    conn = if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
    conn = get(conn, path)
    {conn.status, conn.resp_body}
  end

  defp json_api(post, key \\ nil) do
    {200, one} = api("/api/json/posts/#{post.id}", key)
    {200, list} = api("/api/json/posts?filter[id]=#{post.id}", key)
    assert %{"data" => [_]} = Jason.decode!(list)
    one <> list
  end

  # The whole map, the typed readers beside it, and the typed readers alone
  # (which read the record again).
  defp graphql(post, name, actor) do
    typed = ~s|typed: customString(name: "#{name}") shown: customString(name: "motto")|

    for selection <- ["customFields " <> typed, typed], into: "" do
      {:ok, result} =
        Absinthe.run(
          "query ($slug: String!) { postBySlug(slug: $slug, locale: \"en\") { #{selection} } }",
          KilnCMSWeb.GraphqlSchema,
          variables: %{"slug" => post.slug},
          context: %{actor: actor}
        )

      refute Map.has_key?(result, :errors), inspect(result[:errors])
      inspect(result.data, limit: :infinity, printable_limit: :infinity)
    end
  end

  defp mcp(key) do
    resp = call(key, "read_posts", %{limit: 50})
    refute refused?(resp), inspect(resp)
    text(resp)
  end

  setup do
    admin = user(:admin)
    editor = user(:editor)
    viewer = user(:viewer)

    field!(admin, %{name: "motto"})

    %{
      admin: admin,
      editor: editor,
      viewer: viewer,
      editor_key: mint(editor, :read),
      viewer_key: mint(viewer, :read)
    }
  end

  # `name` is where the canary is stored on `post`.
  defp assert_hidden_below_editor(ctx, post, name) do
    for body <- [
          json_api(post),
          json_api(post, ctx.viewer_key),
          graphql(post, name, nil),
          graphql(post, name, ctx.viewer),
          mcp(ctx.viewer_key)
        ] do
      refute body =~ @canary
      assert body =~ "SHOWN"
    end

    for body <- [
          json_api(post, ctx.editor_key),
          graphql(post, name, ctx.editor),
          mcp(ctx.editor_key)
        ] do
      assert body =~ @canary
      assert body =~ "SHOWN"
    end
  end

  describe "a value under a key no definition declares" do
    setup ctx do
      post = ctx.admin |> post!(%{"motto" => "SHOWN"}) |> CMS.publish_post!(actor: ctx.admin)
      store!(post, %{"stranded" => @canary})
      %{post: post}
    end

    test "is left out of every read below editor, and kept for an editor", ctx do
      assert_hidden_below_editor(ctx, ctx.post, "stranded")
    end

    test "is left out of an Ash read, however the map's keys are spelled", ctx do
      record =
        KilnCMS.CMS.Post
        |> Ash.Query.for_read(:read, %{}, actor: nil, tenant: ctx.post.org_id)
        |> Ash.Query.filter(id == ^ctx.post.id)
        |> Ash.read_one!()

      assert record.custom_fields == %{"motto" => "SHOWN"}

      assert PrivateFields.drop_for(%{motto: "SHOWN", stranded: @canary}, record) ==
               %{motto: "SHOWN"}
    end

    test "is left out of a record loaded through another", ctx do
      category = CMS.create_category!(%{name: "C", slug: "c-#{uniq()}"}, actor: ctx.admin)

      KilnCMS.Repo.query!("UPDATE posts SET category_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(category.id),
        Ecto.UUID.dump!(ctx.post.id)
      ])

      loaded = fn actor ->
        CMS.get_category!(category.id, actor: actor, load: [:posts]).posts
      end

      assert [%{custom_fields: %{"motto" => "SHOWN"} = fields}] = loaded.(ctx.viewer)
      assert map_size(fields) == 1
      assert [%{custom_fields: %{"stranded" => @canary}}] = loaded.(ctx.editor)
    end

    test "is not what an SEO or slug pattern expands", ctx do
      stored = CMS.get_post!(ctx.post.id, actor: ctx.admin)
      assert stored.custom_fields["stranded"] == @canary

      assert PrivateFields.drop_for(stored.custom_fields, stored) == %{"motto" => "SHOWN"}
      refute inspect(KilnCMS.CMS.Slugs.record_context(stored).custom_fields) =~ @canary

      refute inspect(KilnCMS.Seo.Patterns.context(stored, stored.org_id).custom_fields) =~
               @canary
    end

    # No private field on the site: only the key's absence from the definitions
    # says anything about it.
    test "cannot be inferred by filtering or sorting", ctx do
      whole = URI.encode_www_form(Jason.encode!(%{"motto" => "SHOWN", "stranded" => @canary}))

      for query <- [
            "filter[custom_fields]=#{whole}",
            "sort=custom_fields",
            "sort=-custom_fields",
            "custom_filter[stranded]=#{@canary}",
            "custom_filter[_native][custom_fields]=#{whole}",
            "custom_sort=stranded"
          ] do
        assert {400, _} = api("/api/json/posts?" <> query)
        assert {400, _} = api("/api/json/posts?" <> query, ctx.viewer_key)
      end

      assert {200, body} = api("/api/json/posts?filter[custom_fields]=#{whole}", ctx.editor_key)
      assert body =~ @canary
      assert {200, _} = api("/api/json/posts?sort=custom_fields", ctx.editor_key)
      # A declared field is still filtered and sorted by.
      assert {200, body} = api("/api/json/posts?custom_filter[motto]=SHOWN&custom_sort=motto")
      assert body =~ ctx.post.id
    end
  end

  describe "a related record's custom_fields map" do
    test "cannot be filtered on through a term or a media item below editor", ctx do
      category = CMS.create_category!(%{name: "C", slug: "c-#{uniq()}"}, actor: ctx.admin)
      field!(ctx.admin, %{name: "secret", private: true})
      values = %{"motto" => "SHOWN", "secret" => @canary}

      post = post!(ctx.admin, values)

      post
      |> CMS.update_post!(%{category_id: category.id}, actor: ctx.admin)
      |> CMS.publish_post!(actor: ctx.admin)

      whole = URI.encode_www_form(Jason.encode!(values))

      paths = [
        "/api/json/categories?filter[posts][custom_fields]=#{whole}",
        "/api/json/categories?filter[posts][category][posts][custom_fields]=#{whole}",
        "/api/json/categories?filter[not][posts][custom_fields]=#{whole}",
        "/api/json/tags?filter[posts][custom_fields]=#{whole}",
        "/api/json/tag-groups?filter[tags][posts][custom_fields]=#{whole}",
        "/api/json/media-items?filter[featured_posts][custom_fields]=#{whole}"
      ]

      for path <- paths do
        assert {400, _} = api(path)
        assert {400, _} = api(path, ctx.viewer_key)
        assert {200, _} = api(path, ctx.editor_key)
      end

      assert {200, body} = api(hd(paths), ctx.editor_key)
      assert body =~ category.id

      # Any other filter through the relationship still answers.
      assert {200, body} = api("/api/json/categories?filter[posts][slug]=#{post.slug}")
      assert body =~ category.id
    end
  end

  describe "a cached set of names that is behind the definitions" do
    setup ctx do
      org_id = cache_registry!()
      secret = field!(ctx.admin, %{name: "secret", private: true})

      post =
        ctx.admin
        |> post!(%{"motto" => "SHOWN", "secret" => @canary})
        |> CMS.publish_post!(actor: ctx.admin)

      %{org_id: org_id, secret: secret, post: post}
    end

    test "hides a private field that was just renamed", ctx do
      with_stale_cache(ctx.org_id, fn ->
        CMS.update_field_definition!(ctx.secret, %{name: "renamed"}, actor: ctx.admin)
      end)

      assert stored(ctx.post.id)["renamed"] == @canary
      assert_hidden_below_editor(ctx, ctx.post, "renamed")
    end

    test "does not let a formula read a private field that was just renamed", ctx do
      field!(ctx.admin, %{
        name: "echo",
        field_type: :computed,
        compute: "{{ motto }}{{ renamed }}"
      })

      with_stale_cache(ctx.org_id, fn ->
        CMS.update_field_definition!(ctx.secret, %{name: "renamed"}, actor: ctx.admin)
      end)

      ctx.post.id
      |> CMS.get_post!(actor: ctx.admin)
      |> CMS.update_post!(%{title: "Retitled"}, actor: ctx.admin)

      assert stored(ctx.post.id)["renamed"] == @canary
      refute inspect(stored(ctx.post.id)["echo"]) =~ @canary
    end

    test "hides a public field it does not list yet, until the next bust", ctx do
      with_stale_cache(ctx.org_id, fn ->
        field!(ctx.admin, %{name: "late"})
      end)

      store!(ctx.post, %{"late" => "LATE"})
      refute json_api(ctx.post) =~ "LATE"
      assert json_api(ctx.post, ctx.editor_key) =~ "LATE"

      Cache.bust_type_registry(ctx.org_id)
      assert json_api(ctx.post) =~ "LATE"
      refute json_api(ctx.post) =~ @canary
    end

    test "a private field made public, and back, follows the write", ctx do
      refute json_api(ctx.post) =~ @canary
      public = CMS.update_field_definition!(ctx.secret, %{private: false}, actor: ctx.admin)
      assert json_api(ctx.post) =~ @canary
      CMS.update_field_definition!(public, %{private: true}, actor: ctx.admin)
      refute json_api(ctx.post) =~ @canary
    end

    test "a page of records reads the definitions once at most", ctx do
      for _ <- 1..5,
          do: ctx.admin |> post!(%{"motto" => "SHOWN"}) |> CMS.publish_post!(actor: ctx.admin)

      reads = fn ->
        {200, body} = api("/api/json/posts")
        assert length(Jason.decode!(body)["data"]) >= 6
      end

      Cache.bust_type_registry(ctx.org_id)
      assert definition_reads(reads) == 1
      assert definition_reads(reads) == 0
    end
  end

  defp definition_reads(fun) do
    test = self()
    handler = "definition-reads-#{uniq()}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if meta.source == "field_definitions", do: send(test, handler)
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler)
    count(handler, 0)
  end

  defp count(message, n) do
    receive do
      ^message -> count(message, n + 1)
    after
      0 -> n
    end
  end

  describe "history" do
    setup ctx do
      secret = field!(ctx.admin, %{name: "secret", private: true})
      %{secret: secret}
    end

    defp historical(post, as_of) do
      build_conn()
      |> get("/api/content/post/#{post.slug}?as_of=#{DateTime.to_iso8601(as_of)}")
      |> json_response(200)
    end

    test "a historical artifact leaves out a private field renamed or deleted since", ctx do
      post =
        ctx.admin
        |> post!(%{"motto" => "SHOWN", "secret" => @canary})
        |> CMS.publish_post!(actor: ctx.admin)

      then_at = DateTime.utc_now()
      assert historical(post, then_at)["custom_fields"] == %{"motto" => "SHOWN"}

      renamed =
        CMS.update_field_definition!(ctx.secret, %{name: "renamed"}, actor: ctx.admin)

      assert historical(post, then_at)["custom_fields"] == %{"motto" => "SHOWN"}

      CMS.destroy_field_definition!(renamed, actor: ctx.admin)
      assert historical(post, then_at)["custom_fields"] == %{"motto" => "SHOWN"}
    end

    test "a historical artifact keeps a public field under the name it had", ctx do
      motto = Enum.find(CMS.list_field_definitions!(actor: ctx.admin), &(&1.name == "motto"))
      post = ctx.admin |> post!(%{"motto" => "SHOWN"}) |> CMS.publish_post!(actor: ctx.admin)
      then_at = DateTime.utc_now()

      CMS.update_field_definition!(motto, %{name: "slogan"}, actor: ctx.admin)
      assert historical(post, then_at)["custom_fields"] == %{"motto" => "SHOWN"}

      # The name now belongs to a private field: it may be either's.
      field!(ctx.admin, %{name: "motto", private: true})
      assert historical(post, then_at)["custom_fields"] == %{}
    end

    test "a draft-write key's own history leaves out the old name of a private field", ctx do
      key = mint(ctx.viewer, :draft_write)
      slug = "declared-#{uniq()}"

      refute refused?(call(key, "create_post", %{input: %{title: "Mine", slug: slug}}))
      [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: slug]])

      CMS.update_post!(post, %{custom_fields: %{"motto" => "SHOWN", "secret" => @canary}},
        actor: ctx.admin
      )

      CMS.update_field_definition!(ctx.secret, %{name: "renamed"}, actor: ctx.admin)

      history = fn key ->
        resp =
          call(key, "read_post_versions", %{input: %{document_id: post.id, include_changes: true}})

        refute refused?(resp), inspect(resp)
        text(resp)
      end

      refute history.(key) =~ @canary
      assert history.(key) =~ "SHOWN"
      assert history.(ctx.editor_key) =~ @canary
    end
  end
end
