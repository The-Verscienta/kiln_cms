defmodule KilnCMSWeb.Plugs.McpMembershipCheck do
  @moduledoc """
  Answers an MCP request with **503** `temporarily_unavailable` when the
  membership of the key's owner cannot be read
  (`KilnCMS.Accounts.Scoping.LookupError`).

  AshAi asks the policies which tools the caller may use, and takes a check that
  raised for a refusal: `tools/list` would come back empty and a call would say
  the tool does not exist, which a client may remember. The answer is memoized
  (`KilnCMS.Accounts.Scoping`), so the checks after it cost no second read. It
  decides nothing: with the membership read, the policies do.
  """
  @behaviour Plug

  import Plug.Conn

  alias KilnCMS.Accounts.Scoping

  require Logger

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case Scoping.fetch_tier(Ash.PlugHelpers.get_actor(conn), Ash.PlugHelpers.get_tenant(conn)) do
      {:ok, _tier} ->
        conn

      {:error, error} ->
        Logger.warning("MCP request not answered: #{Exception.message(error)}")

        conn
        |> put_resp_header("retry-after", "5")
        |> KilnCMSWeb.ApiError.send(
          :service_unavailable,
          "temporarily_unavailable",
          KilnCMSWeb.AshLookupErrors.message()
        )
        |> halt()
    end
  end
end
