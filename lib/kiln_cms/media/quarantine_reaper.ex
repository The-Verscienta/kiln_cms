defmodule KilnCMS.Media.QuarantineReaper do
  @moduledoc """
  Removes quarantined `MediaItem`s whose deferred metadata strip never
  completed (#1122).

  `KilnCMS.Media.AVStripWorker` retries a transient strip failure and gives up
  after its attempts; a job that was never queued at all (an Oban insert
  failure at upload time), or a node that died mid-strip after the last
  attempt, leaves a row that is `quarantined: true` forever — invisible to
  readers, unservable, and a private blob nobody will ever promote. This
  sweeps them: any quarantined item older than `max_age_hours/0` has its row
  purged (the hard delete; a soft-deleted quarantined row would still be a
  private blob), then its private blob deleted, and with it the copy at its
  public key that a strip which failed before the release can have stored.

  Row first, blob only on a successful purge (#2835), as the admin purge in
  `MediaLive` does: a purge that fails or is refused (the strip released the
  item after the scan read it) keeps the blob with its row. A quarantined
  item has no variants or derivatives to delete: derivation is enqueued only
  on release.

  An item whose strip job is **executing** right now, and started within
  `running_window_ms/0` (the strip's longest timeout, 2 hours, plus 15
  minutes), is skipped until a later sweep (#3068). A strip that is only
  queued, scheduled or waiting to retry does not hold off the reaper. If
  a purge does land while a strip runs, the strip withdraws the public copy
  it promoted (see `KilnCMS.Media.AVStripWorker`).

  Hourly by default (`config :kiln_cms, :media_quarantine_reaper_cron`,
  `KILN_MEDIA_QUARANTINE_REAPER_CRON`; `false` disables). The window is
  generous on purpose — an hour of retries with backoff is nowhere near it —
  because the failure it exists for is "stuck", not "slow", and reaping a
  strip that is still legitimately retrying would be the worse mistake.
  One cross-org read (`CMS.list_expired_quarantined_media`, a `multitenancy
  :bypass` action — a tenant-less read of the primary action is refused under
  strict tenancy), then each row is purged under its own tenant. Both run as
  `KilnCMS.Media.system/0` (#1659), which may purge an item only while it is
  quarantined, through `:purge_quarantined` (#2610).
  """
  use Oban.Worker, queue: :media, max_attempts: 1, unique: [period: 3_000]

  alias KilnCMS.{CMS, Media, Storage}
  alias KilnCMS.Media.{AVStripWorker, VariantFiles}

  import Ecto.Query, only: [from: 2]

  require Logger

  @max_age_hours 24

  # How far past the strip's longest timeout a running strip still holds off
  # the reaper: the same margin `AVStripWorker` keeps inside Lifeline's
  # rescue window.
  @running_margin_ms :timer.minutes(15)

  @doc "How old (in hours) a quarantined item must be before the reaper takes it."
  @spec max_age_hours() :: pos_integer()
  def max_age_hours,
    do: Application.get_env(:kiln_cms, :media_quarantine_max_age_hours, @max_age_hours)

  @doc """
  How recently (in milliseconds) an executing strip must have started to hold
  off the reaper: `KilnCMS.Media.AVStripWorker.max_timeout_ms/0` plus 15
  minutes. A strip that size allows (#3337) may run past any shorter window
  on an item already older than `max_age_hours/0`.
  """
  @spec running_window_ms() :: pos_integer()
  def running_window_ms, do: AVStripWorker.max_timeout_ms() + @running_margin_ms

  @impl Oban.Worker
  def perform(_job) do
    {:ok, run()}
  end

  @doc """
  One sweep. Returns the number of items removed. Public so a deployment that
  drives the schedule itself can call it, and for the test.
  """
  @spec run() :: non_neg_integer()
  def run do
    cutoff = DateTime.add(DateTime.utc_now(), -max_age_hours() * 3600, :second)

    # `authorize_with: :error`: a refused scan would filter to "nothing is
    # stuck", and the reaper would report a clean sweep for ever. It raises.
    cutoff
    |> CMS.list_expired_quarantined_media!(actor: Media.system(), authorize_with: :error)
    |> Enum.count(&reap/1)
  end

  # Public only so a test can hand it a struct the row has moved on from.
  @doc false
  @spec reap(struct()) :: boolean()
  def reap(item) do
    if strip_running?(item) do
      Logger.info("Not reaping quarantined media #{item.id}: its metadata strip is running now.")

      false
    else
      purge(item)
    end
  end

  # A strip that is executing right now is left to finish (#3068): reaping
  # it would throw away an upload whose strip was about to succeed. Only
  # `executing`: a job queued but never run is the stuck case this reaper
  # exists for, and a paused `:media` queue must not hold rows for ever. And
  # only one attempted within `running_window_ms/0`, past the longest
  # timeout the strip can be given, so a job left `executing` by a dead node
  # stops protecting its row even with `Oban.Plugins.Lifeline` off. The
  # window stays inside Lifeline's rescue window
  # (`KilnCMS.Application.oban_rescue_after/0`): a strip still executing
  # past it is one the rescuer would take for an orphan too.
  #
  # Oban's jobs table is not an Ash resource, so this is a plain query, as in
  # `KilnCMS.Firing.FireWorker`. It reads every org's jobs, and answers only
  # whether this item's strip is running.
  defp strip_running?(item) do
    since = DateTime.add(DateTime.utc_now(), -running_window_ms(), :millisecond)

    KilnCMS.Repo.exists?(
      from(j in Oban.Job,
        where:
          j.worker == ^inspect(AVStripWorker) and j.state == "executing" and
            j.attempted_at > ^since and
            fragment("?->>'media_item_id'", j.args) == ^item.id
      )
    )
  end

  defp purge(item) do
    Logger.warning(
      "Reaping quarantined media #{item.id} (#{item.filename}): its metadata strip never " <>
        "completed within #{max_age_hours()}h. Re-upload the file."
    )

    # Taken before the purge, which is what decides whether it may go.
    key = item.storage_key

    case CMS.purge_quarantined_media_item(item, actor: Media.system(), tenant: item.org_id) do
      :ok ->
        delete_files(item, key)

      {:ok, _} ->
        delete_files(item, key)

      {:error, reason} ->
        Logger.error(
          "Could not purge quarantined media #{item.id}: #{inspect(reason)}; its private blob is kept."
        )

        false
    end
  end

  # The row is gone either way, so it counts. A failed delete leaves a private
  # blob with no row, which nothing sweeps; logged with the key.
  defp delete_files(item, key) do
    VariantFiles.delete(key, :public, item)

    case Storage.delete_private(key, item) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Reaped media #{item.id} left its private blob #{key} behind in " <>
            "#{Storage.describe(item, :private)}: #{inspect(reason)}"
        )
    end

    true
  end
end
