defmodule KilnCMSWeb.FormattedTextReadsTest do
  @moduledoc """
  The APIs serve formatted text as a save would store it, also from a row an
  earlier release wrote (`Preparations.CleanFormattedText`, #3944).
  """
  # async: false — the reads go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3, text: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Preparations.CleanFormattedText

  require Ash.Query

  @typed "<p>Hi<img src=x onerror=alert(1)></p>"
  @json_type "application/vnd.api+json"

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, attrs) do
    base = %{content_type: :post, label: "F", field_type: :text, name: "f#{uniq()}"}
    CMS.create_field_definition!(Map.merge(base, attrs), actor: admin)
  end

  # As an earlier release left it.
  defp store!(post, fields) do
    KilnCMS.Repo.query!("UPDATE posts SET custom_fields = $1 WHERE id = $2", [
      fields,
      Ecto.UUID.dump!(post.id)
    ])
  end

  defp stored(post) do
    %{rows: [[fields]]} =
      KilnCMS.Repo.query!("SELECT custom_fields FROM posts WHERE id = $1", [
        Ecto.UUID.dump!(post.id)
      ])

    fields
  end

  defp request(key) do
    conn = put_req_header(build_conn(), "accept", @json_type)
    if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
  end

  defp graphql(post, selection, actor) do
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

  setup do
    admin = user(:admin)
    body = field!(admin, %{format: :rich})
    code = field!(admin, %{format: :plain})

    post =
      %{title: "Reads", slug: "reads-#{uniq()}"}
      |> CMS.create_post!(actor: admin)
      |> CMS.publish_post!(actor: admin)

    fields = %{body.name => @typed, code.name => "<x>"}
    store!(post, fields)
    %{admin: admin, body: body, code: code, post: post, fields: fields}
  end

  test "JSON:API, for every reader", ctx do
    for key <- [nil, mint(user(:viewer), :read), mint(ctx.admin, :read)] do
      body = key |> request() |> get("/api/json/posts/#{ctx.post.id}") |> response(200)
      attributes = Jason.decode!(body)["data"]["attributes"]
      assert attributes["custom_fields"][ctx.body.name] == "<p>Hi</p>"
      # A plain field is data, and stays as typed.
      assert attributes["custom_fields"][ctx.code.name] == "<x>"
    end

    assert stored(ctx.post) == ctx.fields
  end

  test "GraphQL, the whole map and one field", ctx do
    for actor <- [nil, ctx.admin],
        selection <- ["customFields", ~s|customString(name: "#{ctx.body.name}")|] do
      shown = graphql(ctx.post, selection, actor)
      assert shown =~ "<p>Hi</p>"
      refute shown =~ "onerror"
    end
  end

  test "MCP", ctx do
    shown = ctx.admin |> mint(:read) |> call("read_posts", %{limit: 50}) |> text()
    assert shown =~ "<p>Hi</p>"
    refute shown =~ "onerror"
  end

  test "the answer to a write, which leaves the stored text alone", ctx do
    body =
      %{data: %{type: "post", id: ctx.post.id, attributes: %{title: "New"}}}

    answer =
      ctx.admin
      |> mint(:read_write)
      |> request()
      |> put_req_header("content-type", @json_type)
      |> patch("/api/json/posts/#{ctx.post.id}", Jason.encode!(body))
      |> response(200)

    assert answer =~ "Hi"
    refute answer =~ "onerror"
    assert stored(ctx.post) == ctx.fields
  end

  describe "a write through an API works on the stored values" do
    setup ctx do
      mark = CleanFormattedText.mark(%{})

      # As AshAi and AshGraphql call it, and as AshJsonApi does: with a query
      # that is built already.
      built = &Ash.Query.for_read(&1, :read, %{}, actor: ctx.admin, context: mark)

      save = fn build, input ->
        assert %{status: :success, records: [record]} =
                 CMS.Post
                 |> Ash.Query.filter(id == ^ctx.post.id)
                 |> build.()
                 |> Ash.bulk_update(:save_working_copy, input,
                   actor: ctx.admin,
                   context: mark,
                   strategy: [:atomic, :stream, :atomic_batches],
                   allow_stream_with: :full_read,
                   return_records?: true,
                   return_errors?: true
                 )

        record
      end

      %{save: save, builds: [& &1, built]}
    end

    test "so held changes publish without a conflict nobody made", ctx do
      for build <- ctx.builds do
        fields = Map.put(ctx.fields, ctx.code.name, "new#{uniq()}")
        answer = ctx.save.(build, %{fields: %{"custom_fields" => fields}})
        refute inspect(answer.custom_fields) =~ "onerror"

        post = CMS.get_post!(ctx.post.id, actor: ctx.admin)
        assert KilnCMS.CMS.WorkingCopy.reconcile(post).conflicts == []
      end

      post = CMS.get_post!(ctx.post.id, actor: ctx.admin)
      assert {:ok, _} = CMS.publish_post_changes(post, %{}, actor: ctx.admin)
    end
  end

  test "a connection's own values, by every API", ctx do
    reference =
      field!(ctx.admin, %{field_type: :reference, target_type: "post", multiple: true})

    CMS.create_field_definition!(
      %{link_of_id: reference.id, name: "note", label: "N", field_type: :text, format: :rich},
      actor: ctx.admin
    )

    target =
      %{title: "Target", slug: "target-#{uniq()}"}
      |> CMS.create_post!(actor: ctx.admin)
      |> CMS.publish_post!(actor: ctx.admin)

    source =
      %{
        title: "Source",
        slug: "source-#{uniq()}",
        custom_fields: %{reference.name => [%{"id" => target.id, "link" => %{"note" => "x"}}]}
      }
      |> CMS.create_post!(actor: ctx.admin)
      |> CMS.publish_post!(actor: ctx.admin)

    %{rows: [[edge]]} =
      KilnCMS.Repo.query!(
        "UPDATE content_links SET metadata = $1 WHERE source_id = $2 RETURNING id::text",
        [%{"note" => @typed}, Ecto.UUID.dump!(source.id)]
      )

    for key <- [nil, mint(ctx.admin, :read)] do
      body =
        key
        |> request()
        |> get("/api/json/content-links/#{edge}")
        |> response(200)

      assert %{"attributes" => %{"metadata" => %{"note" => "<p>Hi</p>"}}} =
               Jason.decode!(body)["data"]
    end

    for actor <- [nil, ctx.admin] do
      shown = graphql(source, ~s|references(field: "#{reference.name}") { link }|, actor)
      assert shown =~ "<p>Hi</p>"
      refute shown =~ "onerror"
    end
  end

  test "a reader below editor, and not the console's own read", ctx do
    name = ctx.body.name
    assert CMS.get_post!(ctx.post.id, actor: user(:viewer)).custom_fields[name] == "<p>Hi</p>"

    for actor <- [ctx.admin, user(:editor)] do
      post = CMS.get_post!(ctx.post.id, actor: actor)
      assert post.custom_fields[name] == @typed

      # Named, a load reads the row again, and any other leaves the value alone.
      assert Ash.load!(post, [:custom_fields], actor: actor).custom_fields[name] == @typed
      assert Ash.load!(post, [:tags], actor: actor).custom_fields[name] == @typed

      changed = CMS.update_post!(post, %{title: "T#{uniq()}"}, actor: actor)
      assert changed.custom_fields[name] == @typed
    end

    system = KilnCMS.SystemActor.new(:firing)

    for opts <- [[authorize?: false], [actor: system, authorize?: false]],
        do: assert(CMS.get_post!(ctx.post.id, opts).custom_fields[name] == @typed)
  end
end
