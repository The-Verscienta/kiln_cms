defmodule KilnCMSWeb.PluginHealthController do
  @moduledoc """
  `GET /api/security/plugin-health` (#2571): the installed plugins' health for
  monitoring, from this node's cache, as JSON (`KilnCMSWeb.PluginHealthJSON`
  has the shape and its contract).

  `POST /api/security/plugin-health/check` (#3136): start a forced check on
  the node that answers, in the background, and answer `202` at once with
  `{"version": 1, "state": …}` (`started`, `in_flight`, `floored`,
  `disabled`, `nothing_to_check`). The monitor then polls the GET. Each node
  keeps its own cache, so behind a load balancer automation repeats the
  POST; a node that already ran a forced check in the last minute answers
  `floored` and asks nothing (the floor System's **Check plugins now**
  shares).

  ## Who may read it

  A platform administrator, with a bearer JWT or an API key they own. The
  `KilnCMS.Security.PluginHealthReport` `:cached` action's policy is the only
  gate, so this controller checks no tier itself. A site administrator is
  refused: the report describes the whole deployment, and is the same on
  every site's host.

  ## What a request meets, in order

    1. The host site's admin allowlist (`KilnCMSWeb.Plugs.AdminAllowlist`,
       JSON): `403` `network_not_allowed` off the list, `503`
       `temporarily_unavailable` (`retry-after: 30`) when the list cannot be
       read. First, so an off-list caller learns nothing about its credential.
    2. The `:api` rate limit, per address: `429` with `retry-after`.
    3. The credential: a bearer that does not verify is `401` `invalid_token`
       (`KilnCMSWeb.Plugs.ApiKeyAuth`); none at all is `401`
       `unauthenticated` here, with `www-authenticate: Bearer`.
    4. The policy: anyone but a platform administrator, or a `:draft_write`
       key whoever owns it, is `403` `forbidden`. The POST also refuses a
       read-only key, and a platform administrator while the console shares
       an origin with several organizations' sites (ADR 0093): it makes the
       server send requests.

  Otherwise `200`, from the cache only: this never asks hex.pm or the notices
  feed anything, and never starts a check in the background. A node with no
  fresh check answers `state: "not_checked"`. Every answer, refusals
  included, is `cache-control: private, no-store` (the router's `:no_store`
  pipeline; the allowlist's refusals set `no-store` themselves).
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.PluginHealthJSON

  @doc "The installed plugins' cached health, or the refusal the request has earned."
  def show(conn, _params) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> ApiError.send(
          :unauthorized,
          "unauthenticated",
          "Plugin health needs a platform administrator's bearer token or API key."
        )

      actor ->
        %{}
        |> KilnCMS.Security.cached_plugin_health(actor: actor)
        |> respond(conn)
    end
  end

  @doc "Start a forced check on this node without waiting, or the refusal the request has earned."
  def check(conn, _params) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> ApiError.send(
          :unauthorized,
          "unauthenticated",
          "Starting a plugin health check needs a platform administrator's bearer token " <>
            "or read-write API key."
        )

      actor ->
        %{}
        |> KilnCMS.Security.check_plugin_health(actor: actor)
        |> respond_check(conn, actor)
    end
  end

  defp respond({:ok, report}, conn), do: json(conn, PluginHealthJSON.show(%{report: report}))

  defp respond({:error, %Ash.Error.Forbidden{}}, conn) do
    ApiError.send(
      conn,
      :forbidden,
      "forbidden",
      "Only a platform administrator can read plugin health."
    )
  end

  defp respond({:error, error}, conn), do: failed(conn, error, "read")

  defp respond_check({:ok, state}, conn, _actor) do
    conn
    |> put_status(:accepted)
    |> json(PluginHealthJSON.check(%{state: state}))
  end

  defp respond_check({:error, %Ash.Error.Forbidden{}}, conn, actor) do
    # Told only to a platform administrator whose own power the shared
    # origin withholds (ADR 0093), as `KilnCMS.Backups` does, and only when
    # the credential itself is not what was refused: a read or draft_write
    # key is refused whatever the origin.
    if KilnCMS.Accounts.ConsoleOrigin.withholds?(actor) and write_credential?(actor) do
      ApiError.send(
        conn,
        :forbidden,
        "forbidden",
        "Starting a plugin health check is refused while the console shares an origin " <>
          "with several organizations' sites; set KILN_CONSOLE_HOST. " <>
          "GET /api/security/posture still fills a cold cache."
      )
    else
      forbidden_check(conn)
    end
  end

  defp respond_check({:error, error}, conn, _actor), do: failed(conn, error, "check")

  # A JWT, or a `read_write` key: the credentials the policy accepts.
  defp write_credential?(%{__metadata__: %{using_api_key?: true} = metadata}),
    do: match?(%KilnCMS.Accounts.ApiKey{access: :read_write}, metadata[:api_key])

  defp write_credential?(_actor), do: true

  defp forbidden_check(conn) do
    ApiError.send(
      conn,
      :forbidden,
      "forbidden",
      "Only a platform administrator, with a bearer token or a read-write API key, " <>
        "can start a plugin health check."
    )
  end

  defp failed(conn, error, what) do
    # The error's class only: never the report.
    Logger.error(
      "Plugin health #{what} failed: #{inspect(Ash.Error.to_error_class(error).__struct__)}"
    )

    ApiError.send(
      conn,
      :internal_server_error,
      "internal_server_error",
      if(what == "read",
        do: "Plugin health could not be read.",
        else: "The plugin health check could not be started."
      )
    )
  end
end
