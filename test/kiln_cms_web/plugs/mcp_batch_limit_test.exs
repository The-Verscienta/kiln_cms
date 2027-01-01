defmodule KilnCMSWeb.Plugs.McpBatchLimitTest do
  @moduledoc """
  A batched `/mcp` body (a JSON array of JSON-RPC messages) has a maximum size,
  and every message in it is charged to the `:api` bucket.
  """
  # async: false — `put_limit/3` changes the global RateLimit env.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.RateLimitHelpers,
    only: [put_limit: 3, restore_limits_on_exit: 0, spent: 2, test_config: 0]

  import KilnCMSWeb.McpHelpers, only: [mint: 2, user: 1]

  alias KilnCMS.Test.BudgetWindow
  alias KilnCMSWeb.Plugs.McpBatchLimit
  alias KilnCMSWeb.RateLimit

  # No header counts as 2025-03-26 for ash_ai; the router states 2024-11-05.
  @batching_versions [nil, "2025-03-26", "2024-11-05"]

  setup %{conn: conn} do
    restore_limits_on_exit()

    # One window for the whole test; see `GraphqlBatchLimitTest`.
    window = BudgetWindow.fresh_window_ms()
    {limit, _scale} = test_config()[:limits][:api]
    put_limit(:api, limit, window)

    key = mint(user(:viewer), :read)
    %{conn: put_req_header(conn, "authorization", "Bearer #{key}"), window: window}
  end

  defp post_json(conn, body, version \\ nil, path \\ "/mcp") do
    conn = put_req_header(conn, "content-type", "application/json")
    conn = if version, do: put_req_header(conn, "mcp-protocol-version", version), else: conn
    post(conn, path, Jason.encode!(body))
  end

  defp batch(n), do: for(id <- 1..n, do: %{jsonrpc: "2.0", id: id, method: "ping"})

  defp notifications(n),
    do: List.duplicate(%{jsonrpc: "2.0", method: "notifications/initialized"}, n)

  # Each test's conn has an address of its own (`ConnCase`).
  defp charged(conn), do: spent(:api, RateLimit.client_key(conn.remote_ip))

  defp max, do: McpBatchLimit.max_messages()

  defp too_many(count),
    do: "Invalid Request: a batch may carry at most #{max()} messages; this one carries #{count}"

  for version <- @batching_versions do
    test "version #{inspect(version)}: a batch over the maximum is refused whole", %{conn: conn} do
      refused = post_json(conn, batch(max() + 1), unquote(version))

      assert json_response(refused, 400) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => too_many(max() + 1)}
             }

      assert refused.halted
      assert charged(conn) == 1
    end

    test "version #{inspect(version)}: a batch at the maximum runs, charged per message", %{
      conn: conn
    } do
      results = conn |> post_json(batch(max()), unquote(version)) |> json_response(200)

      assert Enum.map(results, & &1["id"]) == Enum.to_list(1..max())
      assert Enum.all?(results, &is_map_key(&1, "result"))
      assert charged(conn) == max()
    end
  end

  test "a single message, and a batch of one, are charged once", %{conn: conn} do
    assert %{"result" => _} = conn |> post_json(hd(batch(1))) |> json_response(200)
    assert charged(conn) == 1

    assert [%{"result" => _}] = conn |> post_json(batch(1)) |> json_response(200)
    assert charged(conn) == 2
  end

  test "notifications count, although they get no answer", %{conn: conn} do
    assert post_json(conn, notifications(3)).status == 202
    assert charged(conn) == 3

    assert %{"error" => %{"message" => message}} =
             conn |> post_json(notifications(max() + 1)) |> json_response(400)

    assert message == too_many(max() + 1)
  end

  test "malformed and nested items count as one message each", %{conn: conn} do
    assert post_json(conn, [nil, 1, "x", [], batch(50)]).status == 200
    assert charged(conn) == 5

    assert post_json(conn, List.duplicate([], max() + 1)).status == 400
  end

  test "an empty batch is ash_ai's to refuse", %{conn: conn} do
    assert %{"error" => %{"message" => "Invalid Request: a batch must not be empty"}} =
             conn |> post_json([]) |> json_response(200)

    assert charged(conn) == 1
  end

  # ash_ai reads the merged params, so the list need not be the whole body.
  test "a list beside other keys, or in the query string, is the batch", %{conn: conn} do
    body = Map.put(hd(batch(1)), :_json, batch(max() + 1))
    assert post_json(conn, body).status == 400

    query = Enum.map_join(1..(max() + 1), "&", fn _ -> "_json[]=x" end)

    assert %{"error" => %{"message" => message}} =
             conn |> post_json(%{}, nil, "/mcp?" <> query) |> json_response(400)

    assert message == too_many(max() + 1)
  end

  test "a version without batches is still refused by ash_ai", %{conn: conn} do
    assert %{"error" => %{"message" => message}} =
             conn |> post_json(batch(2), "2025-06-18") |> json_response(400)

    assert message =~ "batch requests are not supported"
  end

  test "a batch that would spend past the budget gets the rate limit's 429", %{
    conn: conn,
    window: window
  } do
    put_limit(:api, 3, window)

    assert post_json(conn, batch(3)).status == 200

    refused = post_json(build_conn() |> Map.put(:remote_ip, {10, 200, 1, 9}), batch(4))
    assert refused.status == 429
    assert get_resp_header(refused, "retry-after") != []
  end
end
