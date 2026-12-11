defmodule KilnCMS.IndexNow.SweepWorker do
  @moduledoc """
  Every ten minutes (cron), queue a flush for each site that has IndexNow URLs
  waiting and is not backing off (#2257).

  The flush job a publish inserts is the fast path. This is what picks up the
  rest, bounded to one job per site:

    * URLs left after a failed submission, once the site's backoff passes;
    * the remainder past the protocol's 10,000-URL cap;
    * URLs queued while that site's flush was already running (the job is
      unique while it runs, so the publish could not add another);
    * URLs a content release committed after a flush had already taken the
      site's queue (a release publishes inside one long transaction).
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 1, unique: [period: 300]

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.IndexNow

  @impl Oban.Worker
  def perform(_job) do
    if IndexNow.submit?() do
      now = DateTime.utc_now()

      [actor: IndexNow.system(), authorize_with: :error]
      |> CMS.list_index_now_pending_orgs!()
      |> Enum.map(& &1.org_id)
      |> Enum.uniq()
      |> Enum.each(&maybe_flush(&1, now))
    end

    :ok
  end

  # One site whose settings can't be read must not stop the sweep for the
  # sites after it.
  defp maybe_flush(org_id, now) do
    do_maybe_flush(org_id, now)
  rescue
    error ->
      Logger.warning(
        "IndexNow sweep skipped org #{org_id}: #{Exception.format_banner(:error, error)}"
      )

      :ok
  end

  defp do_maybe_flush(org_id, now) do
    case IndexNow.settings(org_id) do
      # Turned off with URLs still queued: the flush drops them.
      nil ->
        IndexNow.schedule_flush(org_id, 0)

      %{next_attempt_after: %DateTime{} = at} ->
        if DateTime.compare(at, now) != :gt, do: IndexNow.schedule_flush(org_id, 0)

      _settings ->
        IndexNow.schedule_flush(org_id, 0)
    end
  end
end
