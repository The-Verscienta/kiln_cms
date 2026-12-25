defmodule KilnCMS.Security.UpgradeRequestSweepWorker do
  @moduledoc """
  Marks upgrade requests whose time ran out `:expired` (ADR 0121,
  `KilnCMS.Security.UpgradeRequest`). Every 5 minutes
  (`config :kiln_cms, :upgrade_request_sweep_cron`, `false` turns it off),
  as the `:upgrades` system actor (`KilnCMS.Security.upgrades_system/0`).

  It only tidies. A request stops being open the moment its `expires_at`
  passes, because every read and every write judges that time itself, and
  the next request expires a timed-out row before it inserts. What the sweep
  adds is the row's `:expired` state and the `upgrade_request_expired` event
  in the instance security log, for a site nobody asked again on.

  A row that something else moved first (a claim, a report, another node's
  sweep) is refused by the row and skipped. A failed read sweeps nothing.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  alias KilnCMS.Security

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: sweep()

  @doc """
  One sweep. `:ok`, or `{:error, reason}` when the requests can't be read
  (nothing swept).
  """
  @spec sweep() :: :ok | {:error, term()}
  def sweep do
    system = [actor: Security.upgrades_system()]

    case Security.list_timed_out_upgrade_requests(system ++ [authorize_with: :error]) do
      {:ok, requests} ->
        Enum.each(requests, &expire(&1, system))

      {:error, error} ->
        Logger.warning(
          "Upgrade request sweep skipped: couldn't read the requests " <>
            "(#{inspect(error.__struct__)})"
        )

        {:error, {:read_requests, error.__struct__}}
    end
  end

  defp expire(request, system) do
    case Security.expire_upgrade_request(request, system) do
      {:ok, _expired} ->
        Logger.info("Upgrade request #{request.id} expired (was #{request.state})")

      {:error, error} ->
        Logger.info("Upgrade request #{request.id} not swept (#{inspect(error.__struct__)})")
    end
  end
end
