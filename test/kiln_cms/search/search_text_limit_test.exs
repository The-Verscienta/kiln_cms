defmodule KilnCMS.Search.SearchTextLimitTest do
  @moduledoc "A search takes 500 characters; Kiln's own longer searches are cut."
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Limits
  alias KilnCMS.Search

  @max Limits.search()

  # Actions whose text no request can reach, or that is not a search.
  @exempt [
    {KilnCMS.Search.BlockEmbedding, :nearest},
    {KilnCMS.Newsletter.Subscriber, :admin_list}
  ]

  test "every search text argument has the limit" do
    resources =
      :kiln_cms
      |> Application.fetch_env!(:ash_domains)
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)

    holders =
      for resource <- resources,
          holder <-
            Ash.Resource.Info.actions(resource) ++ Ash.Resource.Info.calculations(resource),
          argument <- holder.arguments,
          argument.name in [:query, :prefix],
          {resource, holder.name} not in @exempt,
          # Shortens its text in SQL instead; tested below.
          holder.name != :highlight,
          do: {{resource, holder.name}, argument.constraints}

    names = Enum.map(holders, &elem(&1, 0))

    for action <- [:search, :search_published, :search_semantic_published, :autocomplete] do
      assert {KilnCMS.CMS.Page, action} in names
    end

    for {name, constraints} <- holders do
      assert {name, constraints[:max_length], constraints[:length_count]} ==
               {name, @max, :codepoints}
    end
  end

  test "a refused text is not prepared, so the reason is the only error" do
    for {resource, action, argument} <- [
          {KilnCMS.CMS.Page, :search, :query},
          {KilnCMS.CMS.Page, :search_any, :query},
          {KilnCMS.CMS.Page, :search_semantic_published, :query},
          {KilnCMS.CMS.Page, :search_title, :query},
          {KilnCMS.CMS.Page, :search_alias, :query},
          {KilnCMS.CMS.Page, :search_han, :query},
          {KilnCMS.CMS.Page, :autocomplete, :prefix},
          {KilnCMS.CMS.MediaItem, :search, :query},
          {KilnCMS.CMS.Tag, :search, :query}
        ] do
      query =
        Ash.Query.for_read(resource, action, %{argument => at_limit() <> "x"},
          tenant: KilnCMS.Accounts.default_org_id()
        )

      assert {action, [%Ash.Error.Query.InvalidArgument{field: ^argument}]} =
               {action, query.errors}

      assert {action, query.sort, query.limit} == {action, [], nil}
    end
  end

  describe "a signed-out GraphQL search" do
    test "takes text at the limit", %{conn: conn} do
      assert %{"data" => %{"searchPublishedPages" => []}} = search(conn, at_limit())
    end

    test "refuses longer text with the reason", %{conn: conn} do
      assert %{"errors" => [%{"message" => message} | _]} = search(conn, at_limit() <> "x")
      assert message =~ "less than or equal to"
    end

    test "counts what one visible character is made of", %{conn: conn} do
      assert %{"errors" => [_ | _]} = search(conn, "e" <> String.duplicate("\u0301", @max))
    end
  end

  test "a GraphQL highlight shortens longer text and answers", %{conn: conn} do
    page =
      KilnCMS.CMS.create_page!(%{title: "Ginger tea", slug: "ginger-highlight"},
        authorize?: false
      )

    KilnCMS.CMS.publish_page!(page, authorize?: false)

    query = """
    query($q: String!) {
      searchPublishedPages(query: "ginger") { highlight(locale: "en", query: $q) }
    }
    """

    for {text, marked?} <- [{"ginger " <> at_limit(), true}, {at_limit() <> " ginger", false}] do
      assert %{"data" => %{"searchPublishedPages" => [%{"highlight" => highlight}]}} =
               gql(conn, query, text)

      assert {text, highlight =~ "<mark>Ginger</mark>"} == {text, marked?}
    end
  end

  test "JSON:API refuses longer text with a 400", %{conn: conn} do
    conn =
      conn
      |> put_req_header("accept", "application/vnd.api+json")
      |> get("/api/json/pages/search/published?" <> URI.encode_query(query: at_limit() <> "x"))

    assert conn.status == 400
  end

  test "the site's own search pages shorten longer text and answer", %{conn: conn} do
    long = at_limit() <> " extra words"

    assert conn |> get("/search?" <> URI.encode_query(q: long)) |> html_response(200)
    assert conn |> get("/api/search?" <> URI.encode_query(q: long)) |> json_response(200)
  end

  test "Kiln's own searches shorten longer text instead of raising" do
    long = at_limit() <> " extra words"
    opts = [authorize?: true, tenant: KilnCMS.Accounts.default_org_id()]

    assert Search.hybrid(:page, long, opts) == []
    assert %{posts: []} = Search.global(long, opts)
    assert %{categories: _} = Search.facets(long, opts)
    assert Search.suggest(long, opts) == nil

    # A site's own synonym can turn a text at the limit into a longer one.
    assert Search.hybrid(:page, at_limit(), [synonyms: [long]] ++ opts) == []
  end

  test "a recorded search is the text that was searched" do
    org_id = KilnCMS.Accounts.default_org_id()
    Search.record_query(at_limit() <> " extra words", 0, tenant: org_id)

    recorded = KilnCMS.Analytics.zero_result_searches!(tenant: org_id, authorize?: false)
    assert at_limit() in Enum.map(recorded, & &1.query)
  end

  describe "cut_search/1" do
    test "leaves text within the limit alone" do
      assert Limits.cut_search("ginger tea") == "ginger tea"
      assert Limits.cut_search(String.duplicate("茶", @max)) == String.duplicate("茶", @max)
    end

    test "keeps the first 500 codepoints, and never half of one" do
      assert Limits.cut_search(String.duplicate("茶", 9_000)) == String.duplicate("茶", @max)

      cut = Limits.cut_search("a" <> String.duplicate("🍵", 9_000))
      assert String.valid?(cut)
      assert length(String.codepoints(cut)) == @max
    end
  end

  defp at_limit, do: String.duplicate("word ", div(@max, 5) - 1) <> "words"

  defp search(conn, text),
    do: gql(conn, "query($q: String!){ searchPublishedPages(query: $q) { title } }", text)

  defp gql(conn, query, text) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(
      "/gql",
      Jason.encode!(%{query: query, variables: %{q: text}})
    )
    |> json_response(200)
  end
end
