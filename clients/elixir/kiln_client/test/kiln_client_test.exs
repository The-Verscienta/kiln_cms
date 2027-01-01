defmodule KilnClientTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  # Every stub records the conn it saw, so tests assert on path/params after
  # the call. The Req.Test plug runs in the test process, so send/1 is safe.
  defp record(conn) do
    conn = Plug.Conn.fetch_query_params(conn)
    send(self(), {:request, conn.request_path, conn.params})
    conn
  end

  defp stub_doc(doc) do
    Req.Test.stub(KilnClient, fn conn -> conn |> record() |> Req.Test.json(doc) end)
  end

  defp empty_doc, do: %{"data" => []}

  # Answers every request with `status` and counts them, so a test can prove
  # how many requests one call made (#2730: Req's own retry stays off).
  defp stub_status(status, body \\ "{}") do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(KilnClient, fn conn ->
      Agent.update(counter, &(&1 + 1))

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, body)
    end)

    counter
  end

  defp requests(counter), do: Agent.get(counter, & &1)

  describe "list/2" do
    test "reads the /published feed by default and flattens the document" do
      stub_doc(%{
        "data" => [
          %{
            "id" => "p1",
            "type" => "post",
            "attributes" => %{"title" => "Hello"},
            "relationships" => %{
              "tags" => %{"data" => [%{"type" => "tag", "id" => "t1", "meta" => %{}}]},
              "category" => %{"links" => %{}}
            }
          }
        ],
        "included" => [%{"id" => "t1", "type" => "tag", "attributes" => %{"name" => "Elixir"}}],
        "meta" => %{"page" => %{"total" => 41}}
      })

      assert {:ok, %{items: [item], included: included, total: 41}} = KilnClient.list("posts")

      assert_received {:request, "/api/json/posts/published", params}
      assert params["page"]["count"] == "true"

      assert item["id"] == "p1"
      assert item["title"] == "Hello"
      assert item["relationships"]["tags"] == [%{"type" => "tag", "id" => "t1"}]
      # A relationship without a "data" key flattens to no refs.
      assert item["relationships"]["category"] == []
      assert included[{"tag", "t1"}]["name"] == "Elixir"

      tags = KilnClient.resolve(item, "tags", included)
      assert [%{"name" => "Elixir"}] = tags
    end

    test "published: false reads the plain (credential-widened) index" do
      stub_doc(empty_doc())

      assert {:ok, _} = KilnClient.list("posts", published: false)
      assert_received {:request, "/api/json/posts", _params}
    end

    test "encodes filters, operators, nested relationship filters, sorts and pagination" do
      stub_doc(empty_doc())

      assert {:ok, %{total: nil}} =
               KilnClient.list("entries",
                 filter: %{type_name: "product", id: {:in, ["a", "b"]}, tags: %{slug: "sale"}},
                 custom_filter: %{price: {:lte, 10}},
                 sort: ["-published_at", "title"],
                 custom_sort: ["-price"],
                 include: ["tags", "category"],
                 fields: %{"entry" => ["title", "slug"]},
                 limit: 5,
                 offset: 10,
                 count: false
               )

      assert_received {:request, "/api/json/entries/published", params}

      assert params["filter"] == %{
               "type_name" => "product",
               "id" => %{"in" => ["a", "b"]},
               "tags" => %{"slug" => "sale"}
             }

      assert params["custom_filter"] == %{"price" => %{"lte" => "10"}}
      assert params["sort"] == "-published_at,title"
      assert params["custom_sort"] == "-price"
      assert params["include"] == "tags,category"
      assert params["fields"] == %{"entry" => "title,slug"}
      assert params["page"] == %{"limit" => "5", "offset" => "10"}
    end
  end

  describe "one/3" do
    test "returns the first match with the included lookup merged in" do
      stub_doc(%{
        "data" => [%{"id" => "p1", "type" => "post", "attributes" => %{"title" => "Hit"}}],
        "included" => [%{"id" => "t1", "type" => "tag", "attributes" => %{}}]
      })

      assert {:ok, item} = KilnClient.one("posts", %{slug: "hit", locale: "en"})
      assert item["title"] == "Hit"
      assert Map.has_key?(item["included"], {"tag", "t1"})

      assert_received {:request, "/api/json/posts/published", params}
      assert params["filter"] == %{"slug" => "hit", "locale" => "en"}
      # one/3 forces limit 1 and drops the count.
      assert params["page"] == %{"limit" => "1"}
    end

    test "returns a :not_found error when nothing matches" do
      stub_doc(empty_doc())

      assert {:error,
              %KilnClient.Error{
                reason: :not_found,
                status: 404,
                method: :get,
                path: "/api/json/posts/published"
              }} = KilnClient.one("posts", %{slug: "missing"})
    end

    test "the not-found error names the route it read" do
      stub_doc(empty_doc())

      assert {:error, %KilnClient.Error{reason: :not_found, path: "/api/json/posts"}} =
               KilnClient.one("posts", %{slug: "missing"}, published: false)
    end
  end

  describe "by_ids/3" do
    test "returns items in the requested order and drops misses" do
      stub_doc(%{
        "data" => [
          %{"id" => "b", "type" => "post", "attributes" => %{}},
          %{"id" => "a", "type" => "post", "attributes" => %{}}
        ]
      })

      assert {:ok, items} = KilnClient.by_ids("posts", ["a", "gone", "b"])
      assert Enum.map(items, & &1["id"]) == ["a", "b"]

      assert_received {:request, "/api/json/posts/published", params}
      assert params["filter"]["id"]["in"] == ["a", "gone", "b"]
    end

    test "short-circuits an empty id list without a request" do
      # No stub installed — a request would raise.
      assert {:ok, []} = KilnClient.by_ids("posts", [])
    end

    test "chunks id lists past the server's 100-row page cap" do
      # 150 ids in one request would be clamped to 100 rows server-side,
      # making the last 50 records indistinguishable from misses.
      stub_doc(%{"data" => [%{"id" => "id-149", "type" => "post", "attributes" => %{}}]})

      ids = Enum.map(0..149, &"id-#{&1}")

      assert {:ok, items} = KilnClient.by_ids("posts", ids)
      # Ordering still follows `ids`, across chunk boundaries.
      assert Enum.map(items, & &1["id"]) == ["id-149"]

      assert_received {:request, "/api/json/posts/published", first}
      assert_received {:request, "/api/json/posts/published", second}
      refute_received {:request, _path, _params}

      assert length(first["filter"]["id"]["in"]) == 100
      assert length(second["filter"]["id"]["in"]) == 50
      assert second["page"]["limit"] == "50"
    end
  end

  describe "per-type search" do
    test "text_search/3 hits the /search/published twin by default" do
      stub_doc(empty_doc())

      assert {:ok, %{items: [], total: nil}} =
               KilnClient.text_search("posts", "elixir",
                 locale: "en",
                 custom_filter: %{price: {:gt, 1}},
                 include: ["tags"],
                 fields: %{"post" => ["title"]}
               )

      assert_received {:request, "/api/json/posts/search/published", params}
      assert params["query"] == "elixir"
      assert params["locale"] == "en"
      assert params["custom_filter"] == %{"price" => %{"gt" => "1"}}
      assert params["include"] == "tags"
      assert params["fields"] == %{"post" => "title"}
    end

    test "text_search/3 forwards :tag_ids alongside :custom_filter" do
      stub_doc(empty_doc())

      assert {:ok, _} =
               KilnClient.text_search("posts", "elixir", tag_ids: ["t1", "t2"])

      assert_received {:request, "/api/json/posts/search/published", params}
      assert params["tag_ids"] == ["t1", "t2"]
    end

    test "text_search/3 published: false uses the base route" do
      stub_doc(empty_doc())

      assert {:ok, _} = KilnClient.text_search("posts", "elixir", published: false)
      assert_received {:request, "/api/json/posts/search", _params}
    end

    # An explicit sort overrides relevance server-side (relevance degrades to
    # the tiebreaker — the contract kiln_cms#310 pinned).
    test "text_search/3 passes an explicit sort through" do
      stub_doc(empty_doc())

      assert {:ok, _} =
               KilnClient.text_search("posts", "elixir", sort: ["-published_at", "title"])

      assert_received {:request, "/api/json/posts/search/published", params}
      assert params["sort"] == "-published_at,title"
    end

    test "text_search/3 and semantic_search/3 forward :custom_sort" do
      stub_doc(empty_doc())

      assert {:ok, _} =
               KilnClient.text_search("posts", "elixir", custom_sort: ["price", "-rating"])

      assert_received {:request, "/api/json/posts/search/published", params}
      assert params["custom_sort"] == "price,-rating"

      assert {:ok, _} = KilnClient.semantic_search("posts", "elixir", custom_sort: ["-price"])
      assert_received {:request, "/api/json/posts/semantic-search/published", params}
      assert params["custom_sort"] == "-price"

      assert {:ok, _} = KilnClient.text_search("posts", "elixir")
      assert_received {:request, "/api/json/posts/search/published", params}
      refute Map.has_key?(params, "custom_sort")
    end

    test "semantic_search/3 and autocomplete/3 hit their published twins" do
      stub_doc(empty_doc())

      assert {:ok, _} = KilnClient.semantic_search("posts", "functional", limit: 6)
      assert_received {:request, "/api/json/posts/semantic-search/published", params}
      assert params["query"] == "functional"
      assert params["page"] == %{"limit" => "6"}

      assert {:ok, _} = KilnClient.autocomplete("posts", "eli", locale: "en")
      assert_received {:request, "/api/json/posts/autocomplete/published", params}
      assert params["prefix"] == "eli"
      assert params["locale"] == "en"
    end
  end

  describe "search/2 (hybrid)" do
    test "hits /api/search with its params and returns the raw payload" do
      Req.Test.stub(KilnClient, fn conn ->
        conn |> record() |> Req.Test.json(%{"results" => %{"posts" => []}, "suggestion" => nil})
      end)

      assert {:ok, %{"results" => _}} =
               KilnClient.search("kiln", limit: 5, locale: "en", category: "news", facets: true)

      assert_received {:request, "/api/search", params}

      assert params == %{
               "q" => "kiln",
               "limit" => "5",
               "locale" => "en",
               "category" => "news",
               "facets" => "true"
             }
    end
  end

  describe "artifact/3" do
    test "retries once after a cold-cache 503" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(KilnClient, fn conn ->
        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(503, "{}")

          _ ->
            Req.Test.json(record(conn), %{"type" => "post", "slug" => "hello"})
        end
      end)

      assert {:ok, %{"slug" => "hello"}} =
               KilnClient.artifact("posts", "hello", surface: "json", retry_delay_ms: 0)

      assert_received {:request, "/api/content/posts/hello", %{"surface" => "json"}}
    end

    test "a persistent 503 costs exactly two requests" do
      counter = stub_status(503)

      assert {:error, %KilnClient.Error{reason: :server, status: 503}} =
               KilnClient.artifact("posts", "hello", retry_delay_ms: 0)

      assert requests(counter) == 2
    end

    test "retry: false fails fast on 503" do
      counter = stub_status(503)

      assert {:error, %KilnClient.Error{reason: :server, status: 503}} =
               KilnClient.artifact("posts", "hello", retry: false)

      assert requests(counter) == 1
    end
  end

  describe "sync/1" do
    @upsert %{"op" => "upsert", "type" => "post", "id" => "p1", "artifact" => %{}}
    @tombstone %{"op" => "delete", "type" => "post", "id" => "p2"}

    test "starts with initial=true and follows has_more to the cursor to store" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(KilnClient, fn conn ->
        conn = record(conn)

        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 ->
            Req.Test.json(conn, %{"items" => [@upsert], "cursor" => "c1", "has_more" => true})

          _ ->
            Req.Test.json(conn, %{"items" => [@tombstone], "cursor" => "c2", "has_more" => false})
        end
      end)

      assert {:ok, %{items: [@upsert, @tombstone], cursor: "c2"}} =
               KilnClient.sync(type: "post", limit: 50)

      assert_received {:request, "/api/sync",
                       %{"initial" => "true", "type" => "post", "limit" => "50"}}

      # A cursor carries its own scope: the follow-up sends only the cursor.
      assert_received {:request, "/api/sync", %{"cursor" => "c1"} = second}
      refute Map.has_key?(second, "type")
      refute Map.has_key?(second, "initial")
    end

    test "resumes from a stored cursor" do
      stub_doc(%{"items" => [], "cursor" => "c9", "has_more" => false})

      assert {:ok, %{items: [], cursor: "c9"}} = KilnClient.sync(cursor: "c8")
      assert_received {:request, "/api/sync", %{"cursor" => "c8"}}
    end

    test "retries a 503 on the same cursor, then gives up" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> record()
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(503, "{}")
      end)

      assert {:error, %KilnClient.Error{reason: :server, status: 503, path: "/api/sync"}} =
               KilnClient.sync(cursor: "c1", retries: 2, retry_delay_ms: 0)

      for _ <- 1..3, do: assert_received({:request, "/api/sync", %{"cursor" => "c1"}})
      refute_received {:request, _, _}
    end
  end

  describe "revisions" do
    @revision %{
      "id" => "v2",
      "action" => "update",
      "action_type" => "update",
      "inserted_at" => "2026-09-19T09:14:03.118220Z",
      "user_id" => "u1",
      "changed_fields" => ["title"]
    }

    test "list_revisions/3 reads a document's history with limit and cursor" do
      stub_doc(%{"data" => [@revision], "meta" => %{"limit" => 1, "next_cursor" => "c2"}})

      assert {:ok, %{"data" => [%{"changed_fields" => ["title"]}], "meta" => meta}} =
               KilnClient.list_revisions("post", "p/1", limit: 1, cursor: "c1")

      assert meta["next_cursor"] == "c2"
      assert_received {:request, "/api/content/post/p%2F1/revisions", params}
      assert params == %{"limit" => "1", "cursor" => "c1"}
    end

    test "revision/4 unwraps the {data} envelope" do
      stub_doc(%{
        "data" =>
          Map.merge(@revision, %{
            "changes" => %{"title" => "Two"},
            "snapshot" => %{"title" => "Two"}
          })
      })

      assert {:ok, %{"changes" => %{"title" => "Two"}, "snapshot" => %{"title" => "Two"}}} =
               KilnClient.revision("page", "p1", "v2")

      assert_received {:request, "/api/content/page/p1/revisions/v2", _params}
    end

    test "restore_revision/4 POSTs with the per-call key and returns the new revision" do
      Req.Test.stub(KilnClient, fn conn ->
        send(self(), {:method, conn.method, conn.request_path})
        send(self(), {:auth, Plug.Conn.get_req_header(conn, "authorization")})

        Req.Test.json(conn, %{
          "data" => %{
            "id" => "p1",
            "type" => "page",
            "state" => "draft",
            "restored_version_id" => "v1",
            "revision" => Map.put(@revision, "action", "restore_version")
          }
        })
      end)

      assert {:ok,
              %{"restored_version_id" => "v1", "revision" => %{"action" => "restore_version"}}} =
               KilnClient.restore_revision("page", "p1", "v1", api_key: "kiln_writer")

      assert_received {:method, "POST", "/api/content/page/p1/revisions/v1/restore"}
      assert_received {:auth, ["Bearer kiln_writer"]}
    end

    test "a read-only key's refusal comes back as a 403 error" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(403, ~s({"errors":[{"code":"forbidden"}]}))
      end)

      assert {:error, %KilnClient.Error{reason: :forbidden, status: 403, code: "forbidden"}} =
               KilnClient.restore_revision("page", "p1", "v1", api_key: "kiln_read_only")
    end

    test "list_revisions/3 and revision/4 send a per-call key" do
      Req.Test.stub(KilnClient, fn conn ->
        send(self(), {:auth, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")})

        # The history is a list, one revision a map.
        data =
          if String.ends_with?(conn.request_path, "/revisions"), do: [@revision], else: @revision

        Req.Test.json(conn, %{"data" => data, "meta" => %{}})
      end)

      assert {:ok, _} = KilnClient.list_revisions("page", "p1", api_key: "kiln_editor")
      assert {:ok, _} = KilnClient.revision("page", "p1", "v2", api_key: "kiln_editor")

      assert_received {:auth, "/api/content/page/p1/revisions", ["Bearer kiln_editor"]}
      assert_received {:auth, "/api/content/page/p1/revisions/v2", ["Bearer kiln_editor"]}
    end
  end

  describe "releases" do
    test "list_releases/1 reads the JSON:API index (no /published feed) with includes" do
      stub_doc(%{
        "data" => [
          %{
            "id" => "r1",
            "type" => "release",
            "attributes" => %{"name" => "Autumn launch", "state" => "scheduled"},
            "relationships" => %{
              "items" => %{"data" => [%{"type" => "release_item", "id" => "i1"}]}
            }
          }
        ],
        "included" => [
          %{
            "id" => "i1",
            "type" => "release_item",
            "attributes" => %{"content_type" => "page", "content_id" => "p1"}
          }
        ]
      })

      assert {:ok, %{items: [release], included: included}} =
               KilnClient.list_releases(filter: %{state: "scheduled"}, include: ["items"])

      assert_received {:request, "/api/json/releases", params}
      assert params["filter"] == %{"state" => "scheduled"}
      assert params["include"] == "items"
      assert release["name"] == "Autumn launch"
      assert [%{"content_id" => "p1"}] = KilnClient.resolve(release, "items", included)
    end

    test "release/2 fetches one release with its included lookup merged in" do
      stub_doc(%{
        "data" => %{"id" => "r1", "type" => "release", "attributes" => %{"name" => "Launch"}},
        "included" => [
          %{"id" => "i1", "type" => "release_item", "attributes" => %{"action" => "unpublish"}}
        ]
      })

      assert {:ok, %{"name" => "Launch", "included" => included}} =
               KilnClient.release("r1", include: ["items"])

      assert included[{"release_item", "i1"}]["action"] == "unpublish"
      assert_received {:request, "/api/json/releases/r1", %{"include" => "items"}}
    end

    test "list_release_items/1 filters by release" do
      stub_doc(empty_doc())

      assert {:ok, %{items: []}} = KilnClient.list_release_items(filter: %{release_id: "r1"})
      assert_received {:request, "/api/json/release-items", params}
      assert params["filter"] == %{"release_id" => "r1"}
    end

    test "list_releases/1, release/2 and list_release_items/1 send a per-call key" do
      Req.Test.stub(KilnClient, fn conn ->
        send(self(), {:auth, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")})

        Req.Test.json(conn, %{"data" => %{"id" => "r1", "type" => "release", "attributes" => %{}}})
      end)

      assert {:ok, _} = KilnClient.list_releases(api_key: "kiln_editor")
      assert {:ok, _} = KilnClient.release("r1", api_key: "kiln_editor")
      assert {:ok, _} = KilnClient.list_release_items(api_key: "kiln_editor")

      assert_received {:auth, "/api/json/releases", ["Bearer kiln_editor"]}
      assert_received {:auth, "/api/json/releases/r1", ["Bearer kiln_editor"]}
      assert_received {:auth, "/api/json/release-items", ["Bearer kiln_editor"]}
    end
  end

  # #2734's twin of the JS client's #2735: a captive portal or CDN answering
  # 200 with an HTML page is an error, not an empty or crashing result.
  describe "a 2xx body that is not JSON" do
    @portal "<!doctype html><html><body>Sign in to the Wi-Fi</body></html>"

    defp stub_html(body \\ @portal) do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(200, body)
      end)
    end

    test "list/2 returns :unexpected_body rather than an empty list" do
      stub_html()

      assert {:error,
              %KilnClient.Error{
                reason: :unexpected_body,
                status: 200,
                method: :get,
                path: "/api/json/posts/published",
                body: @portal
              }} = KilnClient.list("posts")
    end

    test "sync/1 and release/2 return the error instead of crashing" do
      stub_html()

      assert {:error, %KilnClient.Error{reason: :unexpected_body, path: "/api/sync"}} =
               KilnClient.sync(retries: 0)

      assert {:error, %KilnClient.Error{reason: :unexpected_body, path: "/api/json/releases/r1"}} =
               KilnClient.release("r1")
    end

    test "the body is cut to 1 KiB without splitting a UTF-8 character" do
      # 1023 ASCII bytes, then a 2-byte "é" straddling the 1024-byte cut.
      stub_html(String.duplicate("a", 1023) <> String.duplicate("é", 100))

      assert {:error, %KilnClient.Error{reason: :unexpected_body, body: body}} =
               KilnClient.list("posts")

      assert body == String.duplicate("a", 1023)
      assert String.valid?(body)
    end

    test "a JSON:API body is still decoded" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/vnd.api+json")
        |> Plug.Conn.send_resp(200, ~s({"data":[{"id":"p1","type":"post","attributes":{}}]}))
      end)

      assert {:ok, %{items: [%{"id" => "p1"}]}} = KilnClient.list("posts")
    end

    test "artifact/3's llm surface is text by design" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/markdown")
        |> Plug.Conn.send_resp(200, "# Hello")
      end)

      assert {:ok, "# Hello"} = KilnClient.artifact("posts", "hello", surface: "llm")
      assert {:ok, "# Hello"} = KilnClient.artifact("posts", "hello", surface: :llm)

      assert {:error, %KilnClient.Error{reason: :unexpected_body}} =
               KilnClient.artifact("posts", "hello")
    end
  end

  # #3129: an empty 2xx used to pass `request/3` as `{:ok, ""}`, which
  # `list/2` flattened to an empty collection and `sync/1`/`release/2`
  # crashed on. No route a read calls answers an empty body by design.
  describe "an empty 2xx body on a read" do
    defp stub_empty(content_type \\ "application/json") do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type(content_type)
        |> Plug.Conn.send_resp(200, "")
      end)
    end

    test "list/2 returns :unexpected_body rather than an empty list" do
      stub_empty()

      assert {:error,
              %KilnClient.Error{
                reason: :unexpected_body,
                status: 200,
                method: :get,
                path: "/api/json/posts/published",
                body: ""
              }} = KilnClient.list("posts")
    end

    test "one/3 returns :unexpected_body rather than :not_found" do
      stub_empty()

      assert {:error, %KilnClient.Error{reason: :unexpected_body, status: 200, body: ""}} =
               KilnClient.one("posts", %{slug: "hello"})
    end

    test "sync/1 and release/2 return the error instead of crashing" do
      stub_empty()

      assert {:error, %KilnClient.Error{reason: :unexpected_body, body: "", path: "/api/sync"}} =
               KilnClient.sync(retries: 0)

      assert {:error,
              %KilnClient.Error{reason: :unexpected_body, body: "", path: "/api/json/releases/r1"}} =
               KilnClient.release("r1")
    end

    test "a plain-JSON read (menus/1) returns :unexpected_body, not an empty string" do
      stub_empty()

      assert {:error, %KilnClient.Error{reason: :unexpected_body, path: "/api/menus", body: ""}} =
               KilnClient.menus()
    end

    test "artifact/3's llm surface is text, but an empty one is still an error" do
      stub_empty("text/markdown")

      assert {:error, %KilnClient.Error{reason: :unexpected_body, status: 200, body: ""}} =
               KilnClient.artifact("posts", "hello", surface: "llm", retry: false)
    end
  end

  # #3129: a 2xx JSON body of the wrong shape (`null`, `{}`) used to crash
  # `sync/1` (no matching clause) and `release/2` (a failed match).
  describe "a 2xx JSON body of the wrong shape" do
    for {label, json} <- [{"null", "null"}, {"{}", "{}"}] do
      test "sync/1 and release/2 return :unexpected_body on #{label}" do
        stub_status(200, unquote(json))
        decoded = Jason.decode!(unquote(json))

        assert {:error,
                %KilnClient.Error{reason: :unexpected_body, body: ^decoded, path: "/api/sync"}} =
                 KilnClient.sync(retries: 0)

        assert {:error,
                %KilnClient.Error{
                  reason: :unexpected_body,
                  body: ^decoded,
                  method: :get,
                  path: "/api/json/releases/r1"
                }} = KilnClient.release("r1")
      end
    end
  end

  # #3151: every read that promises a shape checks it. A JSON:API index used
  # to flatten `null` or `{}` to an empty collection, `sync_page/2` and
  # `revision/4` returned `{:ok, nil}`, and `"data": "x"` crashed.
  describe "a 2xx JSON body of the wrong shape, on every read that promises one" do
    @json_api_bad [
      "null",
      "{}",
      "[]",
      ~s({"data":"x"}),
      ~s({"data":[1]}),
      ~s({"data":[],"included":null}),
      ~s({"data":[],"included":[1]})
    ]

    @reads [
      {"list/2", "/api/json/posts/published", @json_api_bad, quote(do: KilnClient.list("posts"))},
      {"one/3", "/api/json/posts/published", @json_api_bad,
       quote(do: KilnClient.one("posts", %{slug: "a"}))},
      {"text_search/3", "/api/json/posts/search/published", @json_api_bad,
       quote(do: KilnClient.text_search("posts", "q"))},
      {"semantic_search/3", "/api/json/posts/semantic-search/published", @json_api_bad,
       quote(do: KilnClient.semantic_search("posts", "q"))},
      {"autocomplete/3", "/api/json/posts/autocomplete/published", @json_api_bad,
       quote(do: KilnClient.autocomplete("posts", "q"))},
      {"list_releases/1", "/api/json/releases", @json_api_bad,
       quote(do: KilnClient.list_releases())},
      {"list_release_items/1", "/api/json/release-items", @json_api_bad,
       quote(do: KilnClient.list_release_items())},
      {"release/2", "/api/json/releases/r1",
       @json_api_bad ++ [~s({"data":null}), ~s({"data":[]})],
       quote(do: KilnClient.release("r1"))},
      {"sync_page/2", "/api/sync", ["null", "{}", "[]", ~s({"items":"x","cursor":"c"})],
       quote(do: KilnClient.sync_page())},
      {"sync/1", "/api/sync", ["null", "{}", "[]", ~s({"items":"x","cursor":"c"})],
       quote(do: KilnClient.sync(retries: 0))},
      {"list_revisions/3", "/api/content/post/p1/revisions",
       ["null", "{}", "[]", ~s({"data":{}})], quote(do: KilnClient.list_revisions("post", "p1"))},
      {"revision/4", "/api/content/post/p1/revisions/v1",
       ["null", "{}", "[]", ~s({"data":"x"}), ~s({"data":[]})],
       quote(do: KilnClient.revision("post", "p1", "v1"))},
      {"search/2", "/api/search", ["null", "{}", "[]", ~s({"results":[]})],
       quote(do: KilnClient.search("q"))},
      {"resolve_path/2", "/api/resolve", ["null", "{}", "[]"],
       quote(do: KilnClient.resolve_path("/a"))},
      {"artifact/3", "/api/content/posts/a", ["null", "[]", "1"],
       quote(do: KilnClient.artifact("posts", "a", retry: false))},
      {"content_as_of/3", "/api/content/post", ["null", "[]"],
       quote(do: KilnClient.content_as_of("post", ~D[2026-01-01]))},
      {"schema/1", "/api/schema", ["null", "[]"], quote(do: KilnClient.schema())},
      {"menus/1", "/api/menus", ["null", "[]"], quote(do: KilnClient.menus())},
      {"menu/2", "/api/menus/main", ["null", "[]"], quote(do: KilnClient.menu("main"))},
      {"locales/1", "/api/locales", ["null", "[]", "true"], quote(do: KilnClient.locales())},
      {"related/3", "/api/content/post/a/related", ["null", "[]"],
       quote(do: KilnClient.related("post", "a"))},
      {"open_now/3", "/api/content/post/a/open-now", ["null", "[]"],
       quote(do: KilnClient.open_now("post", "a"))},
      {"form/2", "/api/forms/contact", ["null", "[]"], quote(do: KilnClient.form("contact"))},
      {"restore_revision/4", "/api/content/post/p1/revisions/v1/restore",
       ["null", "{}", "[]", ~s({"data":[]})],
       quote(do: KilnClient.restore_revision("post", "p1", "v1", api_key: "kiln_writer")), :post},
      # #3176: neither a `data` map (or null) nor an error object.
      {"graphql/3", "/gql",
       [
         "null",
         "{}",
         "[]",
         ~s({"errors":[]}),
         ~s({"data":1}),
         ~s({"data":[]}),
         ~s({"data":"x"}),
         ~s({"errors":[null]})
       ], quote(do: KilnClient.graphql("{ a }")), :post}
    ]

    for read <- @reads do
      {name, path, bodies, call, method} =
        case read do
          {name, path, bodies, call} -> {name, path, bodies, call, :get}
          {_, _, _, _, _} = read -> read
        end

      for json <- bodies do
        test "#{name} returns :unexpected_body on #{json}" do
          stub_status(200, unquote(json))
          decoded = Jason.decode!(unquote(json))

          assert {:error,
                  %KilnClient.Error{
                    reason: :unexpected_body,
                    status: 200,
                    body: ^decoded,
                    method: unquote(method),
                    path: unquote(path)
                  }} = unquote(call)
        end
      end
    end

    test "the log line names the wrong shape, not a body that is not JSON" do
      stub_status(200, "{}")

      log = ExUnit.CaptureLog.capture_log(fn -> KilnClient.list("posts") end)

      assert log =~
               "Kiln get /api/json/posts/published returned 200 with a JSON body of the wrong shape"

      refute log =~ "not JSON"
    end

    test "a JSON:API document with no resources is still a valid empty result" do
      stub_status(200, ~s({"data":[]}))
      assert {:ok, %{items: [], included: %{}, total: nil}} = KilnClient.list("posts")
      assert {:ok, %{items: []}} = KilnClient.text_search("posts", "q")
      assert {:ok, %{items: []}} = KilnClient.list_releases()

      stub_status(200, ~s({"data":null}))
      assert {:ok, %{items: []}} = KilnClient.list("posts")
    end

    test "one/3 on a document with no resources is still :not_found" do
      stub_status(200, ~s({"data":[]}))

      assert {:error, %KilnClient.Error{reason: :not_found, status: 404}} =
               KilnClient.one("posts", %{slug: "a"})
    end

    test "the documented shapes still pass" do
      stub_status(200, ~s({"items":[],"cursor":"c","has_more":false}))
      assert {:ok, %{"items" => [], "cursor" => "c"}} = KilnClient.sync_page()
      assert {:ok, %{items: [], cursor: "c"}} = KilnClient.sync(retries: 0)

      stub_status(200, ~s({"results":{},"suggestion":null}))
      assert {:ok, %{"results" => %{}}} = KilnClient.search("q")

      stub_status(200, ~s({"status":"ok","type":"post"}))
      assert {:ok, %{"status" => "ok"}} = KilnClient.resolve_path("/a")

      stub_status(200, ~s({"data":[],"meta":{"next_cursor":null}}))
      assert {:ok, %{"data" => []}} = KilnClient.list_revisions("post", "p1")

      stub_status(200, ~s({}))
      assert {:ok, %{}} = KilnClient.menus()
    end
  end

  describe "transport" do
    test "sends the configured bearer key" do
      Application.put_env(:kiln_client, :api_key, "kiln_secret")
      on_exit(fn -> Application.delete_env(:kiln_client, :api_key) end)

      Req.Test.stub(KilnClient, fn conn ->
        send(self(), {:auth, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, empty_doc())
      end)

      assert {:ok, _} = KilnClient.list("posts")
      assert_received {:auth, ["Bearer kiln_secret"]}
    end

    test "no auth header without a key, JSON:API accept header always" do
      Req.Test.stub(KilnClient, fn conn ->
        send(
          self(),
          {:headers, Plug.Conn.get_req_header(conn, "authorization"),
           Plug.Conn.get_req_header(conn, "accept")}
        )

        Req.Test.json(conn, empty_doc())
      end)

      assert {:ok, _} = KilnClient.list("posts")
      assert_received {:headers, [], ["application/vnd.api+json"]}
    end

    test "non-2xx responses come back as {:error, %KilnClient.Error{}}" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"errors":[]}))
      end)

      assert {:error,
              %KilnClient.Error{
                reason: :server,
                status: 500,
                errors: [],
                body: %{"errors" => []},
                method: :get,
                path: "/api/json/posts/published"
              }} = KilnClient.list("posts")
    end

    test "a read's 429 carries retry-after, as a write's does" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.put_resp_header("retry-after", "7")
        |> Plug.Conn.send_resp(429, ~s({"errors":[{"code":"rate_limited"}]}))
      end)

      assert {:error,
              %KilnClient.Error{reason: :rate_limited, retry_after: 7, code: "rate_limited"}} =
               KilnClient.search("kiln")
    end

    # #2730: Req's default `:safe_transient` retry used to resend every
    # read on 408/429/5xx and transport errors, under the client's own 503
    # loops. A plain read now goes out once.
    for status <- [408, 429, 500, 503] do
      test "a plain read answering #{status} makes exactly one request" do
        counter = stub_status(unquote(status))

        assert {:error, %KilnClient.Error{status: unquote(status)}} = KilnClient.list("posts")
        assert requests(counter) == 1
      end
    end

    test "a caller can opt back into Req's retry per call" do
      counter = stub_status(503)

      assert {:error, %KilnClient.Error{status: 503}} =
               KilnClient.list("posts",
                 req: [retry: :transient, retry_delay: 0, max_retries: 1]
               )

      assert requests(counter) == 2
    end

    test "a read with no response is a :transport error carrying the exception" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(KilnClient, fn conn ->
        Agent.update(counter, &(&1 + 1))
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error,
              %KilnClient.Error{
                reason: :transport,
                exception: %Req.TransportError{reason: :econnrefused}
              }} = KilnClient.list("posts")

      assert requests(counter) == 1
    end

    test "an invalid sync cursor is a :validation error with its code" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(400, ~s({"errors":[{"code":"invalid_cursor"}]}))
      end)

      assert {:error, %KilnClient.Error{reason: :validation, code: "invalid_cursor"}} =
               KilnClient.sync(cursor: "stale")
    end

    test "404 is an error, not a crash" do
      Req.Test.stub(KilnClient, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(404, ~s({"errors":[{"code":"not_found"}]}))
      end)

      assert {:error, %KilnClient.Error{reason: :not_found, status: 404, code: "not_found"}} =
               KilnClient.artifact("posts", "gone")
    end

    # Per-call :req rides Req.merge/2 AFTER the configured req_options, so it
    # can bound one call without dislodging the config seam: the stub plug
    # (from test_helper's req_options) still answers, headers merge additively
    # (the JSON:API accept survives), and the override header arrives.
    test ":req overrides apply per call without clobbering config or defaults" do
      Req.Test.stub(KilnClient, fn conn ->
        send(
          self(),
          {:headers, Plug.Conn.get_req_header(conn, "accept"),
           Plug.Conn.get_req_header(conn, "x-probe")}
        )

        Req.Test.json(conn, empty_doc())
      end)

      assert {:ok, _} =
               KilnClient.semantic_search("posts", "q",
                 req: [headers: [{"x-probe", "1"}], receive_timeout: 1_500, retry: false]
               )

      assert_received {:headers, ["application/vnd.api+json"], ["1"]}
    end
  end

  test "public_url/0 falls back to base_url" do
    assert KilnClient.public_url() == "http://kiln.test"

    Application.put_env(:kiln_client, :public_url, "https://cdn.example.com")
    on_exit(fn -> Application.delete_env(:kiln_client, :public_url) end)

    assert KilnClient.public_url() == "https://cdn.example.com"
  end
end
