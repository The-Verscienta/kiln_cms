defmodule KilnCMS.Security.AdminAllowlistLapseWorker do
  @moduledoc """
  Records admin allowlists that lapsed unconfirmed (#3941). Every 5 minutes
  (`:admin_allowlist_lapse_cron`, `KILN_ADMIN_ALLOWLIST_LAPSE_CRON`; `false`
  turns it off), as the `:admin_allowlist` system actor.

  It only records and tidies. A pending list stops being confirmable the moment
  its 10 minutes are up, because `KilnCMS.CMS.SiteAdminAllowlist.pending/2`
  judges that on every read, and it was never enforced. What the sweep adds is
  the `admin_allowlist_changed` event with `state: "lapsed"` in the site's
  security log, and the cleared columns
  (`KilnCMS.CMS.Changes.LapsePendingAdminAllowlist`, which also says why each
  lapse is recorded once however many sweeps run).

  A site whose row cannot be written is logged and skipped, so it holds up no
  other, and stays due for the next run. The run then returns an error, as it
  does when the rows cannot be read.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteAdminAllowlist

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: sweep()

  @doc "One sweep: `:ok`, or `{:error, reason}` when any part of it failed."
  @spec sweep(DateTime.t()) :: :ok | {:error, term()}
  def sweep(now \\ DateTime.utc_now()) do
    saved_by = DateTime.add(now, -SiteAdminAllowlist.pending_window_seconds(), :second)

    case CMS.list_lapsed_site_admin_allowlists(saved_by,
           actor: system(),
           authorize_with: :error
         ) do
      {:ok, rows} ->
        case Enum.count(rows, &(lapse(&1) == :error)) do
          0 -> :ok
          failed -> {:error, "admin allowlist lapse sweep: #{failed} sites failed"}
        end

      {:error, error} ->
        Logger.warning(
          "Admin allowlist lapse sweep skipped: couldn't read the rows " <>
            "(#{inspect(error.__struct__)})"
        )

        {:error, {:read_rows, error.__struct__}}
    end
  end

  defp lapse(row) do
    case CMS.lapse_site_admin_allowlist_pending(row, actor: system(), tenant: row.org_id) do
      {:ok, _row} -> :ok
      {:error, error} -> failed(row, error)
    end
  rescue
    error -> failed(row, error)
  end

  # The error's kind only: its message can carry the row, addresses included.
  defp failed(row, error) do
    Logger.warning(
      "Admin allowlist lapse not recorded for org_id=#{row.org_id} (#{inspect(error.__struct__)})"
    )

    :error
  end

  defp system, do: KilnCMS.SystemActor.new(:admin_allowlist)
end
