defmodule KilnCMSWeb.CustomFieldsPathProbeTest do
  @moduledoc """
  A reader the response hides custom fields from cannot filter or sort on a
  path into `custom_fields` either (`at_path`, which parses to
  `get_path(custom_fields, [...])`): the rows that come back would say what the
  hidden key holds. Refused on every route that takes an Ash filter, with the
  one error a filter on the whole map gets, whichever key is named.

  Two published records per type hold the private `secret`: `classified` on
  `a`, `other` on `b`. Every refusal is asserted beside the rows the same
  request gives an admin, so none can be vacuous.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3]

  alias KilnCMS.CMS

  @accept "application/vnd.api+json"
  @schema KilnCMSWeb.GraphqlSchema

  @refusal "cannot be filtered or sorted as a whole: use custom_filter and custom_sort"
  @hidden_refusal "cannot be filtered or sorted as a whole: some of its fields are hidden from you"

  # The four probes that recover the value: two guesses and a binary search.
  @probes [
    {"eq", "classified", [:a]},
    {"eq", "nope", []},
    {"greater_than", "d", [:b]},
    {"less_than", "cm", [:a]}
  ]

  @kinds [:post, :page, :entry]

  defp uniq, do: System.unique_integer([:positive])

  defp api(path, key \\ nil) do
    conn = put_req_header(build_conn(), "accept", @accept)
    conn = if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
    conn = get(conn, path)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # A JSON:API answer as what its reader can tell apart: the ids, or the errors
  # without their per-response id.
  defp answer({200, %{"data" => %{"id" => id}}}), do: {:ok, [id]}
  defp answer({200, %{"data" => data}}), do: {:ok, data |> Enum.map(& &1["id"]) |> Enum.sort()}

  defp answer({status, %{"errors" => errors}}),
    do: {:refused, status, Enum.map(errors, &Map.delete(&1, "id"))}

  defp refused(message) do
    {:refused, 400,
     [
       %{
         "code" => "invalid_argument",
         "detail" => message,
         "meta" => %{},
         "status" => "400",
         "title" => "InvalidArgument"
       }
     ]}
  end

  defp ids(fixture, names), do: {:ok, names |> Enum.map(&fixture[&1].id) |> Enum.sort()}

  defp gql(query, variables, actor) do
    {:ok, result} = Absinthe.run(query, @schema, variables: variables, context: %{actor: actor})

    case result do
      %{errors: errors} -> {:refused, Enum.map(errors, &Map.take(&1, [:message, :code, :fields]))}
      %{data: data} -> {:ok, data}
    end
  end

  defp gql_ids({:ok, data}) do
    [%{"results" => results}] = Map.values(data)
    {:ok, results |> Enum.map(& &1["id"]) |> Enum.sort()}
  end

  defp gql_ids(refused), do: refused

  defp gql_refused(message) do
    {:refused, [%{message: message, code: "invalid_argument", fields: [:custom_fields]}]}
  end

  defp mcp(key, tool, arguments) do
    case call(key, tool, arguments) do
      %{"result" => %{"isError" => false, "structuredContent" => %{"results" => results}}} ->
        {:ok, results |> Enum.map(& &1["id"]) |> Enum.sort()}

      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} ->
        {:refused, text}
    end
  end

  # --- fixtures -----------------------------------------------------------------

  defp fields!(admin, owner) do
    for attrs <- [%{name: "motto"}, %{name: "secret", private: true}] do
      CMS.create_field_definition!(
        attrs |> Map.merge(%{label: "F", field_type: :string}) |> Map.merge(owner),
        actor: admin
      )
    end
  end

  defp values(secret, motto), do: %{"secret" => secret, "motto" => motto}

  # A key no definition declares, as an older release could leave it.
  defp strand!(table, record) do
    KilnCMS.Repo.query!(
      "UPDATE #{table} SET custom_fields = custom_fields || $1 WHERE id = $2",
      [%{"stranded" => "classified"}, Ecto.UUID.dump!(record.id)]
    )
  end

  defp fixture(:post, admin) do
    fields!(admin, %{content_type: :post})

    make = fn secret, motto ->
      %{title: "Post", slug: "probe-#{uniq()}", custom_fields: values(secret, motto)}
      |> CMS.create_post!(actor: admin)
      |> CMS.publish_post!(actor: admin)
    end

    a = make.("classified", "alpha")
    strand!("posts", a)

    %{
      a: a,
      b: make.("other", "beta"),
      published: "/api/json/posts/published?",
      index: "/api/json/posts?",
      list: "publishedPosts",
      tool: "read_posts",
      scope: %{}
    }
  end

  defp fixture(:page, admin) do
    fields!(admin, %{content_type: :page})

    make = fn secret, motto ->
      %{title: "Page", slug: "probe-#{uniq()}", custom_fields: values(secret, motto)}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(actor: admin)
    end

    a = make.("classified", "alpha")
    strand!("pages", a)

    %{
      a: a,
      b: make.("other", "beta"),
      published: "/api/json/pages/published?",
      index: "/api/json/pages?",
      list: "publishedPages",
      tool: "read_pages",
      scope: %{}
    }
  end

  defp fixture(:entry, admin) do
    type = CMS.create_type_definition!(%{name: "probe#{uniq()}", label: "Probe"}, actor: admin)
    fields!(admin, %{type_definition_id: type.id})

    make = fn secret, motto ->
      %{
        title: "Entry",
        slug: "probe-#{uniq()}",
        type_definition_id: type.id,
        custom_fields: values(secret, motto)
      }
      |> CMS.create_entry!(actor: admin)
      |> CMS.publish_entry!(actor: admin)
    end

    a = make.("classified", "alpha")
    strand!("entries", a)

    %{
      a: a,
      b: make.("other", "beta"),
      published: "/api/json/entries/published?filter[type_name]=#{type.name}&",
      index: "/api/json/entries?filter[type_name]=#{type.name}&",
      list: "publishedEntries",
      tool: "read_entries",
      scope: %{"type_definition_id" => type.id}
    }
  end

  setup do
    admin = user(:admin)
    viewer = user(:viewer)
    editor = user(:editor)

    %{
      admin: admin,
      viewer: viewer,
      editor: editor,
      admin_key: mint(admin, :read),
      viewer_key: mint(viewer, :read),
      editor_key: mint(editor, :read)
    }
  end

  # --- the ways one condition on a path can be written ---------------------------

  # `prefix` is `filter` or `custom_filter[_native]`, with any relationships.
  defp at_path(prefix, key, op, value),
    do: "#{prefix}[custom_fields][at_path][]=#{key}&#{prefix}[custom_fields][#{op}]=#{value}"

  # Each with whether it matches the rows the bare condition matches (`not`
  # inverts it; the `or` branch beside it matches nothing).
  defp json_api_spellings(key, op, value) do
    [
      {:same, at_path("filter", key, op, value)},
      {:same, at_path("custom_filter[_native]", key, op, value)},
      {:same, at_path("filter[or][0]", key, op, value) <> "&filter[or][1][slug]=none-such"},
      {:same, at_path("filter[and][0]", key, op, value) <> "&filter[and][1][locale]=en"},
      {:inverse, at_path("filter[not]", key, op, value)},
      {:same,
       at_path("custom_filter[_or][0][_native]", key, op, value) <>
         "&custom_filter[_or][1][_native][slug]=none-such"},
      {:inverse, at_path("custom_filter[_not][_native]", key, op, value)},
      {:inverse, at_path("custom_filter[_native][not]", key, op, value)}
    ]
  end

  defp native(key, op, value), do: %{"custom_fields" => %{"at_path" => [key], op => value}}

  defp graphql_spellings(key, op, value) do
    condition = native(key, op, value)

    [
      {:same, %{"_native" => condition}},
      {:same, %{"_native" => %{"or" => [condition, %{"slug" => "none-such"}]}}},
      {:inverse, %{"_native" => %{"not" => condition}}},
      {:same, %{"_or" => [%{"_native" => condition}, %{"_native" => %{"slug" => "none-such"}}]}},
      {:inverse, %{"_not" => %{"_native" => condition}}}
    ]
  end

  defp expected(fixture, :same, names), do: ids(fixture, names)
  defp expected(fixture, :inverse, names), do: ids(fixture, [:a, :b] -- names)

  defp list_query(fixture) do
    "query ($f: JsonString) { #{fixture.list}(limit: 50, customFilter: $f) { results { id } } }"
  end

  defp list(fixture, custom_filter, actor) do
    custom_filter =
      if fixture.scope == %{},
        do: custom_filter,
        else:
          Map.update(custom_filter, "_native", fixture.scope, &%{"and" => [&1, fixture.scope]})

    fixture
    |> list_query()
    |> gql(%{"f" => Jason.encode!(custom_filter)}, actor)
    |> gql_ids()
  end

  for kind <- @kinds do
    describe "a path into a #{kind}'s custom_fields, below editor" do
      setup ctx, do: %{fixture: fixture(unquote(kind), ctx.admin)}

      test "is refused by JSON:API however the condition is written", ctx do
        for {op, value, names} <- @probes,
            {sense, spelling} <- json_api_spellings("secret", op, value),
            base <- [ctx.fixture.published, ctx.fixture.index] do
          assert answer(api(base <> spelling)) == refused(@refusal), spelling
          assert answer(api(base <> spelling, ctx.viewer_key)) == refused(@refusal), spelling

          # The same request tells an admin which records hold the value.
          assert answer(api(base <> spelling, ctx.admin_key)) ==
                   expected(ctx.fixture, sense, names),
                 spelling
        end
      end

      test "is refused the same for a private, a public, a stranded and a missing key", ctx do
        whole = URI.encode_www_form(Jason.encode!(values("classified", "alpha")))
        known = answer(api(ctx.fixture.published <> "filter[custom_fields]=#{whole}"))
        assert known == refused(@refusal)

        for key <- ~w(secret motto stranded missing),
            {op, value} <- [{"eq", "classified"}, {"eq", "alpha"}, {"is_nil", "true"}],
            {_sense, spelling} <- json_api_spellings(key, op, value),
            reader <- [nil, ctx.viewer_key] do
          assert answer(api(ctx.fixture.published <> spelling, reader)) == known, spelling
        end
      end

      test "is refused by GraphQL however the condition is written", ctx do
        whole = Jason.encode!(values("classified", "alpha"))
        known = list(ctx.fixture, %{"_native" => %{"custom_fields" => %{"eq" => whole}}}, nil)
        assert known == gql_refused(@refusal)

        for {op, value, names} <- @probes,
            {sense, custom_filter} <- graphql_spellings("secret", op, value) do
          assert list(ctx.fixture, custom_filter, nil) == known, inspect(custom_filter)
          assert list(ctx.fixture, custom_filter, ctx.viewer) == known, inspect(custom_filter)

          assert list(ctx.fixture, custom_filter, ctx.admin) ==
                   expected(ctx.fixture, sense, names),
                 inspect(custom_filter)
        end

        for key <- ~w(motto stranded missing),
            {_sense, custom_filter} <- graphql_spellings(key, "eq", "classified") do
          assert list(ctx.fixture, custom_filter, nil) == known, inspect(custom_filter)
        end
      end

      test "is refused by MCP", ctx do
        for {op, value, names} <- @probes, key <- ~w(secret motto stranded missing) do
          filter = Map.merge(native(key, op, value), ctx.fixture.scope)

          assert mcp(ctx.viewer_key, ctx.fixture.tool, %{filter: filter}) ==
                   {:refused, "custom_fields: " <> @refusal}

          if key == "secret" do
            assert mcp(ctx.admin_key, ctx.fixture.tool, %{filter: filter}) ==
                     ids(ctx.fixture, names)
          end
        end
      end

      test "the map is no sort key either", ctx do
        for sort <- ~w(sort=custom_fields sort=-custom_fields custom_sort=_native:custom_fields
                      custom_sort=-_native:custom_fields),
            reader <- [nil, ctx.viewer_key] do
          assert answer(api(ctx.fixture.published <> sort, reader)) == refused(@refusal), sort
        end
      end

      test "a public field is still filtered and sorted by, and so is a built-in one", ctx do
        %{a: a, b: b, published: base} = ctx.fixture

        for reader <- [nil, ctx.viewer_key] do
          assert answer(api(base <> "custom_filter[motto]=alpha", reader)) == {:ok, [a.id]}

          assert answer(api(base <> "custom_filter[motto][gt]=azz", reader)) == {:ok, [b.id]}

          assert answer(api(base <> "custom_filter[_or][0][motto]=alpha", reader)) ==
                   {:ok, [a.id]}

          assert answer(
                   api(
                     base <>
                       "custom_filter[_or][0][motto]=beta&custom_filter[_or][1][_native][slug]=#{a.slug}",
                     reader
                   )
                 ) == ids(ctx.fixture, [:a, :b])

          # In the order asked for, not sorted here.
          for {sort, order} <- [{"motto", [a.id, b.id]}, {"-motto", [b.id, a.id]}] do
            assert {200, %{"data" => data}} =
                     api(base <> "custom_filter[motto][not_eq]=x&custom_sort=#{sort}", reader)

            assert Enum.map(data, & &1["id"]) == order
          end

          assert answer(api(base <> "filter[slug]=#{a.slug}", reader)) == {:ok, [a.id]}

          assert answer(
                   api(
                     base <> "filter[or][0][slug]=#{a.slug}&filter[or][1][slug]=#{b.slug}",
                     reader
                   )
                 ) == ids(ctx.fixture, [:a, :b])

          assert answer(api(base <> "filter[not][slug]=#{a.slug}&filter[slug]=#{b.slug}", reader)) ==
                   {:ok, [b.id]}

          # A calculation named in a filter or a sort reads other columns.
          assert answer(
                   api(
                     base <> "filter[published]=true&filter[slug]=#{a.slug}&sort=health",
                     reader
                   )
                 ) == {:ok, [a.id]}
        end

        assert list(ctx.fixture, %{"motto" => "alpha"}, nil) == {:ok, [a.id]}

        assert list(ctx.fixture, %{"_native" => %{"slug" => b.slug}}, ctx.viewer) ==
                 {:ok, [b.id]}
      end

      test "an editor and an admin filter on a path as before", ctx do
        for key <- [ctx.editor_key, ctx.admin_key], {op, value, names} <- @probes do
          path = ctx.fixture.published <> at_path("filter", "secret", op, value)
          assert answer(api(path, key)) == ids(ctx.fixture, names)
        end

        for actor <- [ctx.editor, ctx.admin] do
          assert list(ctx.fixture, %{"_native" => native("secret", "eq", "other")}, actor) ==
                   ids(ctx.fixture, [:b])
        end

        assert mcp(ctx.editor_key, ctx.fixture.tool, %{
                 filter: Map.merge(native("secret", "eq", "other"), ctx.fixture.scope)
               }) == ids(ctx.fixture, [:b])
      end
    end
  end

  describe "the other reads of a post, below editor" do
    setup ctx, do: %{fixture: fixture(:post, ctx.admin)}

    test "search, autocomplete and a counted page refuse a path into the map", ctx do
      for base <- [
            "/api/json/posts/search?query=Post&locale=en&",
            "/api/json/posts/search/published?query=Post&locale=en&",
            "/api/json/posts/autocomplete?prefix=Po&locale=en&",
            "/api/json/posts/autocomplete/published?prefix=Po&locale=en&",
            "/api/json/posts/published?page[count]=true&page[limit]=1&"
          ],
          {op, value, _names} <- @probes,
          reader <- [nil, ctx.viewer_key] do
        path = base <> at_path("filter", "secret", op, value)
        assert answer(api(path, reader)) == refused(@refusal), path
      end

      # The search itself answers.
      assert answer(api("/api/json/posts/search/published?query=Post&locale=en")) ==
               ids(ctx.fixture, [:a, :b])
    end

    test "MCP refuses a count, an exists and an aggregate as it does the rows", ctx do
      for result_type <- ["count", "exists", %{"aggregate" => "count", "field" => "id"}],
          {op, value, _names} <- @probes,
          key <- ~w(secret motto stranded missing) do
        arguments = %{filter: native(key, op, value), result_type: result_type}

        assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
                 call(ctx.viewer_key, "read_posts", arguments)

        assert text == "custom_fields: " <> @refusal, inspect(arguments)
      end

      # An admin is answered, so the refusal above is not the tool's.
      for {result_type, answer} <- [
            {"count", 1},
            {"exists", true},
            {%{"aggregate" => "count", "field" => "id"}, 1}
          ] do
        arguments = %{filter: native("secret", "eq", "classified"), result_type: result_type}

        assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
                 call(ctx.admin_key, "read_posts", arguments)

        assert Jason.decode!(text) == answer, inspect(arguments)
      end

      # No aggregate hands back the map itself.
      for kind <- ~w(min max) do
        arguments = %{result_type: %{"aggregate" => kind, "field" => "custom_fields"}}

        assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
                 call(ctx.viewer_key, "read_posts", arguments)

        refute text =~ "classified"
      end
    end

    # The cursor of page 2 carries the sort key of page 1's last row. It is a
    # public field's, and the page is cut after the refusal has had its say.
    test "a sort on a public field pages by keyset", ctx do
      %{a: a, b: b} = ctx.fixture

      for reader <- [nil, ctx.viewer_key],
          {sort, order} <- [{"motto", [a, b]}, {"-motto", [b, a]}] do
        first = "/api/json/posts/published?custom_sort=#{sort}&page[limit]=1"

        assert {200, %{"data" => [%{"id" => first_id}], "links" => %{"next" => next}}} =
                 api(first, reader)

        %URI{path: path, query: query} = URI.parse(next)
        assert query =~ "after"
        assert {200, %{"data" => [%{"id" => second_id}]}} = api(path <> "?" <> query, reader)
        assert [first_id, second_id] == Enum.map(order, & &1.id)
      end
    end

    test "a read of one record answers the same whatever the condition", ctx do
      for record <- [ctx.fixture.a, ctx.fixture.b], reader <- [nil, ctx.viewer_key] do
        answers =
          for {op, value, _names} <- @probes do
            answer(
              api(
                "/api/json/posts/#{record.id}?" <> at_path("filter", "secret", op, value),
                reader
              )
            )
          end

        assert Enum.uniq(answers) == [hd(answers)]
      end
    end
  end

  describe "a path into a related record's custom_fields" do
    setup ctx do
      fixture = fixture(:post, ctx.admin)
      group = CMS.create_tag_group!(%{name: "G#{uniq()}", slug: "g-#{uniq()}"}, actor: ctx.admin)

      tag =
        CMS.create_tag!(%{name: "T#{uniq()}", slug: "t-#{uniq()}", tag_group_id: group.id},
          actor: ctx.admin
        )

      category = CMS.create_category!(%{name: "C", slug: "c-#{uniq()}"}, actor: ctx.admin)

      media =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "probe-#{uniq()}.png",
          url: "/uploads/probe-#{uniq()}.png",
          alt: "Alt",
          content_type: "image/png"
        })

      CMS.update_post!(
        fixture.a,
        %{category_id: category.id, tag_ids: [tag.id], featured_image_id: media.id},
        actor: ctx.admin
      )

      # Each route with the id it gives someone who may read the field.
      routes = [
        {"/api/json/categories?", "filter[posts]", category.id},
        {"/api/json/categories?", "filter[posts][category][posts]", category.id},
        {"/api/json/tags?", "filter[posts]", tag.id},
        {"/api/json/tag-groups?", "filter[tags][posts]", group.id},
        {"/api/json/media-items?", "filter[featured_posts]", media.id},
        {"/api/json/posts?", "filter[category][posts]", fixture.a.id},
        {"/api/json/posts/published?", "filter[tags][posts]", fixture.a.id},
        {"/api/json/posts/published?", "custom_filter[_native][category][posts]", fixture.a.id}
      ]

      %{
        fixture: fixture,
        category: category,
        tag: tag,
        group: group,
        media: media,
        routes: routes
      }
    end

    test "is refused below editor through every relationship that reaches it", ctx do
      for {base, prefix, id} <- ctx.routes do
        for {op, value, names} <- @probes do
          path = base <> at_path(prefix, "secret", op, value)
          assert answer(api(path)) == refused(@refusal), path
          assert answer(api(path, ctx.viewer_key)) == refused(@refusal), path

          for key <- [ctx.editor_key, ctx.admin_key] do
            assert answer(api(path, key)) == {:ok, if(:a in names, do: [id], else: [])}, path
          end
        end

        for key <- ~w(motto stranded missing) do
          path = base <> at_path(prefix, key, "eq", "classified")
          assert answer(api(path)) == refused(@refusal), path
        end

        negated =
          base <>
            at_path(
              prefix
              |> String.replace("custom_filter[_native]", "custom_filter[_native][not]")
              |> String.replace(~r/^filter/, "filter[not]"),
              "secret",
              "eq",
              "nope"
            )

        assert answer(api(negated)) == refused(@refusal), negated
      end
    end

    test "is refused below editor on the records an include or a nested list brings", ctx do
      %{a: a, b: b} = ctx.fixture

      parent =
        %{title: "Parent", slug: "parent-#{uniq()}", related_post_ids: [a.id, b.id]}
        |> CMS.create_post!(actor: ctx.admin)
        |> CMS.publish_post!(actor: ctx.admin)

      included = fn {200, %{"data" => [_parent]} = body} ->
        {:ok, body |> Map.get("included", []) |> Enum.map(& &1["id"]) |> Enum.sort()}
      end

      nested = """
      query ($id: ID!, $f: JsonString) {
        publishedPosts(filter: {id: {eq: $id}}) { results { relatedPosts(customFilter: $f) { id } } }
      }
      """

      related = fn
        {:ok, %{"publishedPosts" => %{"results" => [%{"relatedPosts" => posts}]}}} ->
          {:ok, posts |> Enum.map(& &1["id"]) |> Enum.sort()}

        refused ->
          refused
      end

      for {op, value, names} <- @probes do
        path =
          "/api/json/posts/published?filter[id]=#{parent.id}&include=related_posts&" <>
            at_path("filter_included[related_posts]", "secret", op, value)

        assert answer(api(path)) == refused(@refusal), path
        assert answer(api(path, ctx.viewer_key)) == refused(@refusal), path
        assert included.(api(path, ctx.admin_key)) == ids(ctx.fixture, names), path

        variables = %{
          "id" => parent.id,
          "f" => Jason.encode!(%{"_native" => native("secret", op, value)})
        }

        assert related.(gql(nested, variables, nil)) == gql_refused(@refusal)
        assert related.(gql(nested, variables, ctx.viewer)) == gql_refused(@refusal)
        assert related.(gql(nested, variables, ctx.admin)) == ids(ctx.fixture, names)
      end
    end

    test "is refused by MCP through a term", ctx do
      for {tool, id} <- [{"read_categories", ctx.category.id}, {"read_tags", ctx.tag.id}],
          {op, value, names} <- @probes do
        filter = %{posts: native("secret", op, value)}

        assert mcp(ctx.viewer_key, tool, %{filter: filter}) ==
                 {:refused, "custom_fields: " <> @refusal}

        assert mcp(ctx.admin_key, tool, %{filter: filter}) ==
                 {:ok, if(:a in names, do: [id], else: [])}
      end
    end

    test "any other filter through the relationship still answers", ctx do
      slug = ctx.fixture.a.slug

      for reader <- [nil, ctx.viewer_key] do
        assert answer(api("/api/json/categories?filter[posts][slug]=#{slug}", reader)) ==
                 {:ok, [ctx.category.id]}

        assert answer(api("/api/json/tags?filter[posts][slug]=#{slug}", reader)) ==
                 {:ok, [ctx.tag.id]}

        assert answer(api("/api/json/media-items?filter[featured_posts][slug]=#{slug}", reader)) ==
                 {:ok, [ctx.media.id]}
      end
    end
  end

  describe "an editor a read restriction hides a field from" do
    setup ctx do
      fixture = fixture(:post, ctx.admin)
      category = CMS.create_category!(%{name: "C", slug: "c-#{uniq()}"}, actor: ctx.admin)
      CMS.update_post!(fixture.a, %{category_id: category.id}, actor: ctx.admin)

      restricted = :editor |> user() |> Ash.Seed.update!(%{field_read_grants: %{"post" => []}})
      # Restricted on another type only: a filter can still reach a post.
      elsewhere = :editor |> user() |> Ash.Seed.update!(%{field_read_grants: %{"page" => []}})
      fields!(ctx.admin, %{content_type: :page})

      %{
        fixture: fixture,
        category: category,
        restricted: restricted,
        restricted_key: mint(restricted, :read),
        elsewhere_key: mint(elsewhere, :read)
      }
    end

    test "cannot filter on a path into the map", ctx do
      for {op, value, names} <- @probes,
          {sense, spelling} <- json_api_spellings("secret", op, value) do
        path = ctx.fixture.published <> spelling
        assert answer(api(path, ctx.restricted_key)) == refused(@hidden_refusal), path
        # An editor with no restriction is answered.
        assert answer(api(path, ctx.editor_key)) == expected(ctx.fixture, sense, names), path
      end

      # Whichever key: the refusal does not say which ones are hidden.
      for key <- ~w(motto stranded missing) do
        path = ctx.fixture.published <> at_path("filter", key, "eq", "classified")
        assert answer(api(path, ctx.restricted_key)) == refused(@hidden_refusal), path
      end
    end

    test "cannot over GraphQL or MCP", ctx do
      for {op, value, _names} <- @probes do
        assert list(ctx.fixture, %{"_native" => native("secret", op, value)}, ctx.restricted) ==
                 gql_refused(@hidden_refusal)

        assert mcp(ctx.restricted_key, "read_posts", %{filter: native("secret", op, value)}) ==
                 {:refused, "custom_fields: " <> @hidden_refusal}
      end
    end

    test "cannot through a related record, whichever type the restriction is on", ctx do
      for key <- [ctx.restricted_key, ctx.elsewhere_key], {op, value, _names} <- @probes do
        for {base, prefix} <- [
              {"/api/json/categories?", "filter[posts]"},
              {"/api/json/tags?", "filter[posts]"},
              {"/api/json/media-items?", "filter[featured_posts]"}
            ] do
          path = base <> at_path(prefix, "secret", op, value)
          assert answer(api(path, key)) == refused(@refusal), path
        end

        path = "/api/json/posts?" <> at_path("filter[category][posts]", "secret", op, value)
        assert answer(api(path, key)) == refused(@hidden_refusal), path
      end
    end

    test "still filters on the fields it may read", ctx do
      base = ctx.fixture.published

      assert answer(api(base <> "custom_filter[motto]=alpha", ctx.restricted_key)) ==
               {:ok, [ctx.fixture.a.id]}

      assert answer(api(base <> "filter[slug]=#{ctx.fixture.b.slug}", ctx.restricted_key)) ==
               {:ok, [ctx.fixture.b.id]}
    end
  end
end
