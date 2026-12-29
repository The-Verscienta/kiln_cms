defmodule KilnCMS.Security.ApiKeyNetwork do
  @moduledoc """
  An API key's own networks (#2494): `KilnCMS.Accounts.ApiKey`'s
  `allowed_cidrs`, checked wherever a key authenticates.

    * `KilnCMSWeb.Plugs.ApiKeyAuth.verify_key/3`, which every HTTP key surface
      runs: `/api` (JSON:API, the feed, the API docs), `/gql`, and `/mcp`
      (`KilnCMSWeb.Plugs.RequireApiKey`), with
      `KilnCMSWeb.Plugs.ClientIp.access_ip/1`;
    * `KilnCMSWeb.ApiKeyRotationController` (`POST /api/keys/rotate`), which
      verifies the key itself, with the same;
    * `KilnCMSWeb.BridgeSocket`'s connect (`/ws/bridge`), with
      `KilnCMSWeb.Plugs.ClientIp.socket_client/2`. At connect only: the
      socket's address does not change under it.

  `check/2` is pure. A key with no networks (the default) is never refused; a
  bound key is refused when the address is outside every entry, or unknown
  (`nil`: a request or socket whose client is not known, because the proxy did
  not name one or `TRUSTED_PROXIES` does not list it). It fails
  closed on an unknown address, but not on a wrong one: behind a proxy with
  neither `TRUSTED_PROXIES` nor `CLIENT_IP_HEADER` in effect the address is the
  proxy's, on every surface, so a key whose networks include the proxy is
  accepted from anywhere.

  A refusal is the answer an invalid key gets on that surface, so a stolen key
  says nothing about why it stopped working. `refuse/4` records it:
  `api_key_network_refused` in the key owner's site
  (`KilnCMS.Security.ApiKeyTrip.owner_org_id/1`), with the key as the target,
  its name and the surface as metadata, the request's address and user agent,
  and no actor. At most once per key per alert window on each node
  (`KilnCMSWeb.RateLimit`, the gate `KilnCMS.Security.ApiKeyTrip` uses), then
  sampled across the cluster (`Recorder.record_sampled/2`). When the owner's
  site cannot be read it goes to the server log instead of another site's. It
  raises no alert of its own.

  Telemetry: `[:kiln_cms, :security, :api_key_network_refused]`, measurement
  `count: 1`, metadata `result: :noted | :debounced` and `surface`. No key,
  user or address.
  """

  require Logger

  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Security.ApiKeyTrip
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.RateLimit

  @type surface :: :api | :rotate | :bridge

  @doc """
  `:ok` when `actor` may use its key from `ip`, `:refused` when the key is
  bound to networks that do not include it. Any actor that did not
  authenticate with a key is `:ok`: this judges keys only.
  """
  @spec check(term(), :inet.ip_address() | nil) :: :ok | :refused
  def check(%{__metadata__: %{using_api_key?: true, api_key: %ApiKey{} = key}}, ip) do
    case key.allowed_cidrs do
      cidrs when cidrs in [nil, []] -> :ok
      cidrs -> if Cidr.any_contains?(cidrs, ip), do: :ok, else: :refused
    end
  end

  def check(_actor, _ip), do: :ok

  @doc """
  Records a refusal of `actor`'s key on `surface` (see the moduledoc), from
  the request described by `request` (`Recorder.request_context/1`). Always
  `:ok`: the refusal is what matters, and it is sent whatever happens here.
  """
  @spec refuse(term(), surface(), map()) :: :ok
  def refuse(
        %{__metadata__: %{using_api_key?: true, api_key: %ApiKey{} = key}} = owner,
        surface,
        request
      ) do
    case RateLimit.hit("security_key_network:#{key.id}", Alerts.window_ms(), 1) do
      {:allow, _count} ->
        emit(:noted, surface)
        dispatch(%{key: key, owner: owner, surface: surface, request: request})

      {:deny, _retry_after} ->
        emit(:debounced, surface)
    end

    :ok
  rescue
    _error ->
      Logger.warning("ApiKeyNetwork: could not note a refused key; skipped")
      :ok
  end

  def refuse(_actor, _surface, _request), do: :ok

  defp emit(result, surface),
    do:
      :telemetry.execute([:kiln_cms, :security, :api_key_network_refused], %{count: 1}, %{
        result: result,
        surface: surface
      })

  # Off the request path, as `ApiKeyTrip` does: `:async_analytics` is off under
  # test, where a detached task would run outside the SQL sandbox.
  defp dispatch(ctx) do
    if Application.get_env(:kiln_cms, :async_analytics, true) do
      Task.Supervisor.start_child(KilnCMS.TaskSupervisor, fn -> record(ctx) end)
    else
      record(ctx)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp record(%{key: key, owner: owner, surface: surface, request: request}) do
    case ApiKeyTrip.owner_org_id(%{user: owner}) do
      {:ok, org_id} ->
        Recorder.record_sampled(:api_key_network_refused,
          tenant: org_id,
          user: nil,
          target_type: "api_key",
          target_id: key.id,
          sample_key: key.id,
          limit: 1,
          scale: Alerts.window_ms(),
          metadata: %{"name" => key.name, "surface" => Atom.to_string(surface)},
          request: request
        )

      {:error, _unreadable} ->
        ApiKeyTrip.unattributed(:api_key_network_refused, key.id, "surface #{surface}")
    end
  end
end
