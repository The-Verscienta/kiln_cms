defmodule KilnCMSWeb.EntryCustomQueryScopeTest do
  @moduledoc """
  `custom_filter`, `custom_where` and `custom_sort` over the entries of every
  dynamic type read a custom field only on the rows whose own type publicly
  declares it: below editor any other row answers as if the key were absent.

  Three types share the key `code`: `open` declares it public, `closed` declares
  it private, and `bare` does not declare it but has one stored.
  """
  # async: false — the reads go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3, decoded: 1, refused?: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  @accept "application/vnd.api+json"

  defp uniq, do: System.unique_integer([:positive])

  defp type!(admin, label) do
    CMS.create_type_definition!(%{name: "#{label}#{uniq()}", label: label}, actor: admin)
  end

  defp field!(admin, type, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{type_definition_id: type.id, label: "F", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp entry!(admin, type, custom_fields) do
    entry =
      ContentTypes.create!(
        type.name,
        %{title: "Entry", slug: "entry-#{uniq()}", custom_fields: custom_fields},
        actor: admin
      )

    {:ok, entry} = ContentTypes.transition(type.name, "publish", entry, actor: admin)
    entry
  end

  defp store!(entry, values) do
    KilnCMS.Repo.query!(
      "UPDATE entries SET custom_fields = custom_fields || $1 WHERE id = $2",
      [values, Ecto.UUID.dump!(entry.id)]
    )

    entry
  end

  defp json_api(params, key \\ nil) do
    conn = put_req_header(build_conn(), "accept", @accept)
    conn = if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
    conn |> get("/api/json/entries?" <> Plug.Conn.Query.encode(params)) |> json_response(200)
  end

  defp ids(%{"data" => data}), do: Enum.map(data, & &1["id"])
  defp sorted(entries), do: entries |> Enum.map(& &1.id) |> Enum.sort()

  defp found(filter, key \\ nil),
    do: %{custom_filter: filter, page: %{limit: 50}} |> json_api(key) |> ids() |> Enum.sort()

  defp graphql(args, actor) do
    {:ok, result} =
      Absinthe.run(
        "query { publishedEntries(limit: 50, #{args}) { results { id } } }",
        KilnCMSWeb.GraphqlSchema,
        context: %{actor: actor}
      )

    refute Map.has_key?(result, :errors), inspect(result[:errors])
    Enum.map(result.data["publishedEntries"]["results"], & &1["id"])
  end

  defp mcp(key, input) do
    resp = call(key, "read_entries", Map.put(input, :limit, 50))
    refute refused?(resp), inspect(resp)
    Enum.map(decoded(resp)["results"], & &1["id"])
  end

  setup do
    admin = user(:admin)
    [open, closed, bare] = for label <- ~w(open closed bare), do: type!(admin, label)

    field!(admin, open, %{name: "code"})
    field!(admin, closed, %{name: "code", private: true})
    for type <- [closed, bare], do: field!(admin, type, %{name: "note"})

    shown = entry!(admin, open, %{"code" => "mm"})
    unset = entry!(admin, open, %{})
    hidden = entry!(admin, closed, %{"code" => "aa"})
    stranded = admin |> entry!(bare, %{}) |> store!(%{"code" => "zz"})

    %{
      admin: admin,
      open: open,
      shown: shown,
      unset: unset,
      hidden: hidden,
      stranded: stranded,
      absent: [unset, hidden, stranded],
      editor_key: mint(user(:editor), :read),
      viewer: user(:viewer)
    }
  end

  test "a text or range condition does not read another type's value", ctx do
    for filter <- [
          %{code: %{starts_with: "a"}},
          %{code: %{contains: "z"}},
          %{code: %{ilike: "a%"}},
          %{code: "aa"},
          %{code: %{in: ["aa", "zz"]}},
          %{code: %{lt: "b"}},
          %{code: %{gt: "y"}},
          %{code: %{not_eq: "mm"}}
        ] do
      assert found(filter) == [], inspect(filter)
      refute found(filter, ctx.editor_key) == [], inspect(filter)
    end

    assert found(%{code: %{starts_with: "m"}}) == [ctx.shown.id]
    assert found(%{code: "mm"}) == [ctx.shown.id]
    assert found(%{code: %{gte: "a"}}) == [ctx.shown.id]
  end

  test "presence and negation answer for such a row as for one without the key", ctx do
    assert found(%{code: %{null: true}}) == sorted(ctx.absent)
    assert found(%{code: %{null: false}}) == [ctx.shown.id]
    # The row with no value is the reference: whatever it answers, they answer.
    for condition <- [
          %{starts_with: "a"},
          %{eq: "aa"},
          %{eq: "nope"},
          %{in: ["aa", "zz"]},
          %{lt: "b"},
          %{gt: "y"},
          %{ilike: "%"},
          %{not_eq: "aa"},
          %{null: true},
          %{null: false}
        ],
        filter <- [
          %{code: condition},
          %{_not: %{code: condition}},
          %{_or: %{"0" => %{code: condition}, "1" => %{_not: %{code: condition}}}}
        ] do
      found = found(filter)
      answers = for entry <- ctx.absent, do: entry.id in found
      assert length(Enum.uniq(answers)) == 1, inspect({filter, answers})
    end
  end

  test "naming one type under a negation does not scope the fields to it", ctx do
    params = %{
      filter: %{not: %{type_definition_id: ctx.open.id}},
      custom_filter: %{code: %{starts_with: "a"}}
    }

    assert params |> json_api() |> ids() == []
  end

  test "the order and the cursors say nothing about such a row's value", ctx do
    for sort <- ["code", "-code"] do
      page = json_api(%{custom_sort: sort, page: %{limit: 50}})
      assert hd(ids(page)) == ctx.shown.id
      assert Enum.sort(ids(page)) == sorted([ctx.shown | ctx.absent])

      for %{"id" => id, "meta" => %{"keyset" => keyset}} <- page["data"], id != ctx.shown.id do
        cursor = keyset |> Base.url_decode64!(padding: false) |> inspect(limit: :infinity)
        refute cursor =~ ~s("aa")
        refute cursor =~ ~s("zz")
      end
    end

    assert ["" <> first | _] = ids(json_api(%{custom_sort: "code"}, ctx.editor_key))
    assert first == ctx.hidden.id
  end

  test "GraphQL and MCP answer alike", ctx do
    for actor <- [nil, ctx.viewer] do
      assert graphql(~s|customFilter: "{\\"code\\":{\\"starts_with\\":\\"a\\"}}"|, actor) == []

      assert graphql(~s|customWhere: [{name: "code", string: {startsWith: "a"}}]|, actor) == []

      assert graphql(~s|customWhere: [{name: "code", string: {isNull: true}}]|, actor)
             |> Enum.sort() == sorted(ctx.absent)

      assert hd(graphql(~s|customSort: "code"|, actor)) == ctx.shown.id
    end

    key = mint(ctx.viewer, :read)
    assert mcp(key, %{input: %{custom_filter: %{code: %{starts_with: "a"}}}}) == []

    assert mcp(ctx.editor_key, %{input: %{custom_filter: %{code: %{starts_with: "a"}}}}) == [
             ctx.hidden.id
           ]

    assert hd(mcp(key, %{input: %{custom_sort: "code"}})) == ctx.shown.id
  end
end
