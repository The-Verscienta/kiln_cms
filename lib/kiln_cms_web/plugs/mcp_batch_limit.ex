defmodule KilnCMSWeb.Plugs.McpBatchLimit do
  @moduledoc """
  Limits a batched `/mcp` request, both in how many messages it may carry and
  in what it costs against the rate limit.

  `AshAi.Mcp.Server` runs a JSON array body (which Plug parses into
  `params["_json"]`) as a JSON-RPC batch when the client's
  `MCP-Protocol-Version` is missing or older than 2025-06-18. Each message may
  be a tool call, and there is no maximum on the array. The client picks that
  header, so the version alone limits nothing.

  This plug runs after `KilnCMSWeb.Plugs.RateLimit`, as
  `KilnCMSWeb.Plugs.GraphqlBatchLimit` does for `/gql`:

    * A batch of more than `max_messages/0` is refused with a 400 before any of
      it runs, in the JSON-RPC error shape the endpoint uses for its own errors.
    * A batch within the limit is charged once per message, notifications and
      malformed messages included. The rate-limit plug has already charged the
      first, so this charges the rest. Over budget, the client gets the
      rate-limit plug's 429, and a verified API key's refusal is noted like
      that plug's (`KilnCMS.Security.ApiKeyTrip`).

  It counts the list ash_ai would run: `_json` in the merged params, whatever
  else they hold. It does not look at the protocol version. ash_ai refuses a
  batch from a newer client by itself, and a copy of its rule here could come
  apart from it.
  """
  @behaviour Plug

  import Plug.Conn

  alias AshAi.Mcp.Server
  alias KilnCMSWeb.RateLimit

  @max_messages 10

  # JSON-RPC 2.0's "Invalid Request".
  @invalid_request -32_600

  @doc "The most messages one batched request may carry."
  @spec max_messages() :: pos_integer()
  def max_messages, do: @max_messages

  @impl Plug
  def init(bucket) when is_atom(bucket), do: bucket

  @impl Plug
  def call(conn, bucket) do
    case message_count(conn) do
      count when count > @max_messages -> refuse(conn, count)
      count when count > 1 -> charge(conn, bucket, count - 1)
      _one -> conn
    end
  end

  defp charge(conn, bucket, extra) do
    case RateLimit.check(bucket, RateLimit.client_key(conn.remote_ip), extra) do
      :allow ->
        conn

      {:deny, retry_after_ms} ->
        KilnCMS.Security.ApiKeyTrip.note(conn, bucket)
        KilnCMSWeb.Plugs.RateLimit.deny(conn, retry_after_ms)
    end
  end

  defp refuse(conn, count) do
    conn
    |> Server.send_error_without_id(
      400,
      @invalid_request,
      "Invalid Request: a batch may carry at most #{@max_messages} messages; this one carries #{count}"
    )
    |> halt()
  end

  # `AshAi.Mcp.Server.unwrap_json_params/1`: a `_json` list is the batch.
  defp message_count(conn) do
    case fetch_query_params(conn).params do
      %{"_json" => messages} when is_list(messages) -> length(messages)
      _single -> 1
    end
  end
end
