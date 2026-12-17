defmodule KilnCMSWeb.McpHelpers do
  @moduledoc """
  Shared scaffolding for `/mcp` tests: seed a key owner, mint a real `kiln_`
  bearer key for it, and drive JSON-RPC calls against the endpoint.

  `/mcp` authenticates with the raw `AshAuthentication` API-key plug, so these
  go through the whole stack (host → tenant, key → actor, tool → policies)
  rather than calling `AshAi` directly. Pass `org_conn(build_conn(), org)` as
  `conn` to make a call on another site's host.
  """

  import Plug.Conn
  import Phoenix.ConnTest, only: [json_response: 2, dispatch: 5]

  alias KilnCMS.Accounts

  @endpoint KilnCMSWeb.Endpoint

  @doc "Seed a confirmed user with `role` (`:admin`, `:editor`, `:viewer`)."
  @spec user(atom()) :: KilnCMS.Accounts.User.t()
  def user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "mcp-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  @doc """
  Mint an API key for `owner` with `access` (`:read`, `:read_write`,
  `:draft_write`) and return its plaintext. `opts`: `name:` (default
  `"mcp"`) and `live_writes: true` for a `:read_write` key that may make
  the MCP writes that go live at once. A bare string is the name.
  """
  @spec mint(KilnCMS.Accounts.User.t(), atom(), String.t() | keyword()) :: String.t()
  def mint(owner, access, opts \\ [])

  def mint(owner, access, name) when is_binary(name), do: mint(owner, access, name: name)

  def mint(owner, access, opts) do
    attrs = %{access: access, live_writes: Keyword.get(opts, :live_writes, false)}

    owner.id
    |> Accounts.mint_api_key!(
      Keyword.get(opts, :name, "mcp"),
      DateTime.add(DateTime.utc_now(), 30, :day),
      attrs,
      actor: user(:admin)
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  @doc "Send one JSON-RPC request to `/mcp`; `plaintext` nil sends no key."
  @spec rpc(Plug.Conn.t(), String.t() | nil, String.t(), map()) :: Plug.Conn.t()
  def rpc(conn, plaintext, method, params \\ %{}) do
    conn
    |> then(fn conn ->
      if plaintext,
        do: put_req_header(conn, "authorization", "Bearer #{plaintext}"),
        else: conn
    end)
    |> put_req_header("content-type", "application/json")
    |> dispatch(
      @endpoint,
      :post,
      "/mcp",
      Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    )
  end

  @doc "Call tool `name` with `arguments`; returns the decoded JSON-RPC response."
  @spec call(String.t(), String.t(), map(), Plug.Conn.t()) :: map()
  def call(key, name, arguments, conn \\ KilnCMSWeb.ConnCase.build_conn()) do
    conn
    |> rpc(key, "tools/call", %{name: name, arguments: arguments})
    |> json_response(200)
  end

  @doc "The names `tools/list` offers `key`, as a `MapSet` of strings."
  @spec tool_names(String.t(), Plug.Conn.t()) :: MapSet.t(String.t())
  def tool_names(key, conn \\ KilnCMSWeb.ConnCase.build_conn()) do
    %{"result" => %{"tools" => tools}} = conn |> rpc(key, "tools/list") |> json_response(200)
    MapSet.new(tools, & &1["name"])
  end

  @doc "Whether a `call/4` response is a refusal (tool error or JSON-RPC error)."
  @spec refused?(map()) :: boolean()
  def refused?(%{"result" => %{"isError" => true}}), do: true
  def refused?(%{"error" => _}), do: true
  def refused?(_), do: false

  @doc "The text payload of a successful tool call."
  @spec text(map()) :: String.t()
  def text(%{"result" => %{"isError" => false, "content" => [%{"text" => text}]}}), do: text

  @doc "The decoded JSON payload of a successful tool call."
  @spec decoded(map()) :: term()
  def decoded(resp), do: resp |> text() |> Jason.decode!()
end
