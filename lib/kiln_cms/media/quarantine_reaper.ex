defmodule KilnCMS.Media.QuarantineReaper do
  @moduledoc """
  Removes quarantined `MediaItem`s whose deferred metadata strip can't
  complete (#1122, #3990).

  `KilnCMS.Media.AVStripWorker` strips a held upload and releases it. One it
  can't strip would stay `quarantined: true` for ever: invisible to readers,
  unservable, and a private blob nobody will ever promote. This removes a held
  upload older than `max_age_hours/0`, and only when one of these is true:

    * **its file is gone**: the store is there and says it doesn't have it, and
      it is the store Kiln put it in: its marker is there, and was recorded
      before the upload (`KilnCMS.Storage.Marker`, #4021). The release's own
      private directory has no marker; it must hold a file older than the
      upload;
    * **its strip keeps failing**: `max_failed_strips/0` strips that
      `KilnCMS.Media.DeriveSweepWorker` asked for failed although the stores
      answered, and none is waiting or running.

  Age alone removes nothing. An upload whose store doesn't answer waits,
  however long; so does one whose store won't say whether the file is there (a
  `403`, a bare `404`), one whose store may be another than the one it was put
  in, and one that hasn't failed often enough yet. Each run
  logs how many it kept in each store, and why. An upload that waited out an
  outage is tried again first, whichever of this job and the sweep runs first
  once the store is back: an attempt lost to a store is not counted, so its
  count is still short of the limit.

  The row is purged (the hard delete; a soft-deleted quarantined row would
  still be a private blob), then its private blob deleted, and with it the
  copy at its public key that a strip which failed before the release can have
  stored. Row first, blob only on a successful purge (#2835), as the admin
  purge in `MediaLive` does: a purge that fails or is refused (the strip
  released the item after the scan read it) keeps the blob with its row. A
  quarantined item has no variants or derivatives to delete: derivation is
  enqueued only on release.

  An item whose strip job is **executing** right now, and started within
  `running_window_ms/0` (the strip's longest timeout, 2 hours, plus 15
  minutes), is skipped until a later sweep (#3068). If a purge does land while
  a strip runs, the strip withdraws the public copy it promoted (see
  `KilnCMS.Media.AVStripWorker`).

  Hourly by default (`config :kiln_cms, :media_quarantine_reaper_cron`,
  `KILN_MEDIA_QUARANTINE_REAPER_CRON`; `false` disables). With the sweep's
  schedule off (`KILN_MEDIA_DERIVE_SWEEP_CRON=false`) no strip is tried again
  or counted, so only uploads whose file is gone are removed.

  On the `:media_maintenance` queue, so that a long run holds no `:media` slot,
  which uploads need. A store's uploads are asked about 10 at a time.

  One cross-org read (`CMS.list_expired_quarantined_media`, a `multitenancy
  :bypass` action — a tenant-less read of the primary action is refused under
  strict tenancy), then each row is purged under its own tenant. Both run as
  `KilnCMS.Media.system/0` (#1659), which may purge an item only while it is
  quarantined, through `:purge_quarantined` (#2610).
  """
  use Oban.Worker, queue: :media_maintenance, max_attempts: 1, unique: [period: 3_000]

  alias KilnCMS.{CMS, Media, Storage}
  alias KilnCMS.Media.{AVStripWorker, StoreProbe, VariantFiles}
  alias KilnCMS.Storage.{Local, Marker}

  import Ecto.Query, only: [from: 2]

  require Logger

  @max_age_hours 24
  @max_failed_strips 5
  # How many uploads of one store are asked about at the same time.
  @chunk 10

  # How far past the strip's longest timeout a running strip still holds off
  # the reaper: the same margin `AVStripWorker` keeps inside Lifeline's
  # rescue window.
  @running_margin_ms :timer.minutes(15)

  @doc "How old (in hours) a quarantined item must at least be before the reaper may take it."
  @spec max_age_hours() :: pos_integer()
  def max_age_hours,
    do: Application.get_env(:kiln_cms, :media_quarantine_max_age_hours, @max_age_hours)

  @doc "How many counted strips of an upload must have failed before the reaper may take it."
  @spec max_failed_strips() :: pos_integer()
  def max_failed_strips, do: @max_failed_strips

  @doc """
  How recently (in milliseconds) an executing strip must have started to hold
  off the reaper: `KilnCMS.Media.AVStripWorker.max_timeout_ms/0` plus 15
  minutes. A strip that size allows (#3337) may run past any shorter window
  on an item already older than `max_age_hours/0`.
  """
  @spec running_window_ms() :: pos_integer()
  def running_window_ms, do: AVStripWorker.max_timeout_ms() + @running_margin_ms

  # A run cut off between a purge and the delete of its files would leave them
  # behind, so this is far past any run: 2,000 uploads that all time out.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(45)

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
    |> Enum.group_by(&StoreProbe.store_of/1)
    |> Enum.map(fn {_store, items} -> reap_store(items) end)
    |> Enum.sum()
  end

  # One store's items. Two in a row that find the store away end them: the rest
  # are behind the same store. Not the first, which may be about that one file
  # (a Local file Kiln may not read). `kept` is reason => ids, for one line
  # each: nothing is held without a word.
  defp reap_store([first | _] = items) do
    done =
      items
      |> Enum.chunk_every(@chunk)
      |> Enum.reduce_while(
        %{reaped: 0, kept: %{}, away: 0, left: items, confirmed: nil},
        &reap_chunk/2
      )

    log_kept(first, done.kept)
    done.reaped
  end

  # Asked about together, then decided one at a time. An answer may be some
  # seconds old by then, so whatever could have changed meanwhile (the strip,
  # its count, the row) is read again before anything goes.
  defp reap_chunk(chunk, acc) do
    verdicts = probe(chunk)

    Enum.reduce_while(chunk, {:cont, acc}, fn item, {:cont, acc} ->
      acc = confirm(acc, item, verdicts[item.id])

      case acc |> settle(item, decide(item, verdicts[item.id], acc.confirmed)) do
        %{away: 2} = acc -> {:halt, {:halt, %{acc | kept: keep_rest(acc)}}}
        acc -> {:cont, {:cont, acc}}
      end
    end)
  end

  # A row that names no file has none to ask about, and one whose strip runs
  # now is left alone.
  defp probe(chunk) do
    {asked, not_asked} =
      Enum.split_with(chunk, &(not is_nil(&1.storage_key) and not strip_running?(&1)))

    Map.merge(
      Map.new(not_asked, &{&1.id, :not_asked}),
      Map.new(StoreProbe.check(asked), fn {item, verdict} -> {item.id, verdict} end)
    )
  end

  # Whether this is the store Kiln knows: asked once for a store and run, when
  # its first file reads as gone.
  defp confirm(%{confirmed: nil} = acc, item, :gone), do: %{acc | confirmed: Marker.confirm(item)}
  defp confirm(acc, _item, _verdict), do: acc

  defp settle(%{left: [_item | left]} = acc, item, decision) do
    acc = %{acc | left: left}

    case decision do
      {:reap, why} ->
        %{acc | away: 0, reaped: acc.reaped + if(reap(item, why), do: 1, else: 0)}

      :moved_on ->
        %{acc | away: 0}

      {:keep, why} ->
        %{acc | away: 0, kept: keep(acc.kept, why, [item])}

      {:unreachable, reason} ->
        why = "it did not answer (#{reason}); their metadata strip is tried again once it does"
        Map.merge(acc, %{away: acc.away + 1, why_away: why, kept: keep(acc.kept, why, [item])})
    end
  end

  defp keep_rest(%{left: []} = acc), do: acc.kept
  defp keep_rest(acc), do: keep(acc.kept, acc.why_away, acc.left)

  defp keep(kept, why, items) do
    ids = Enum.map(items, & &1.id)
    Map.update(kept, why, ids, &(ids ++ &1))
  end

  defp log_kept(item, kept) do
    for {why, [first | _] = ids} <- kept do
      Logger.warning(
        "Keeping #{length(ids)} quarantined upload(s) in #{store(item)} past #{max_age_hours()}h " <>
          "(media #{first}#{if length(ids) > 1, do: " and others"}): #{why}."
      )
    end
  end

  defp store(item), do: Storage.describe(item, :private)

  # A row that names no file has none to lose: a scrubbed clone's
  # (`KilnCMS.Staging.Scrub`).
  defp decide(%{storage_key: nil}, _verdict, _confirmed), do: {:reap, "it names no file"}

  defp decide(item, :not_asked, _confirmed) do
    log_running(item)
    {:keep, "their metadata strip is queued or running"}
  end

  defp decide(item, :gone, confirmed) do
    # A strip that finished since the scan deletes the private file itself.
    if is_nil(failed_strips(item)),
      do: :moved_on,
      else: item |> decide_gone(confirmed) |> still_gone(item, confirmed)
  end

  # Present, then: only a strip that keeps failing removes it. The count is
  # read after the check for a job, never taken from the scan: a job that ended
  # in between may have taken its own back (`AVStripWorker`).
  defp decide(item, :present, _confirmed) do
    if strip_waiting?(item),
      do: {:keep, "their metadata strip is queued or running"},
      else: decide_by_failures(item, failed_strips(item))
  end

  defp decide(_item, {:unsure, reason}, _confirmed),
    do: {:keep, "the store would not say whether their files are there (#{reason})"}

  defp decide(_item, {:unreachable, _reason} = verdict, _confirmed), do: verdict

  # Asked again right before the purge, which deletes the file too: it may have
  # read as gone while its volume was away, and the volume be back since.
  defp still_gone({:reap, _why} = decision, item, confirmed) do
    case StoreProbe.check([item]) do
      [{_item, :gone}] -> decision
      [{_item, verdict}] -> decide(item, verdict, confirmed)
    end
  end

  defp still_gone(decision, _item, _confirmed), do: decision

  # Gone from the store Kiln knows, if it was put there: an upload from before
  # the marker may be in the store that was set then.
  defp decide_gone(item, {:ok, since}) do
    if DateTime.compare(item.inserted_at, since) == :gt do
      {:reap, "its file is gone from #{store(item)}"}
    else
      {:keep,
       "their files are not there, but they were uploaded before Kiln marked this store, so " <>
         "they may be in another one. If they are gone for good, delete the items by hand"}
    end
  end

  # The release's own directory (`KilnCMS.Storage.LocalVolume`).
  defp decide_gone(item, :no_marker) do
    if Local.holds_file_from_before?(:private, item.inserted_at) do
      {:reap, "its file is gone from #{store(item)}"}
    else
      {:keep,
       "the private directory doesn't hold their files, nor any older one, as when its " <>
         "volume isn't mounted"}
    end
  end

  defp decide_gone(_item, {:unsure, why}), do: {:keep, why}

  defp decide_by_failures(_item, nil), do: :moved_on

  defp decide_by_failures(_item, failed) when failed >= @max_failed_strips,
    do: {:reap, "its metadata strip failed #{failed} times while storage was answering"}

  defp decide_by_failures(item, _fewer) do
    if strip_orphaned?(item),
      do: {:keep, "their metadata strip was cut off, and its job is still marked running"},
      else: {:keep, "their metadata strip has not failed #{@max_failed_strips} times yet"}
  end

  defp failed_strips(item) do
    case CMS.get_media_item(item.id,
           actor: Media.system(),
           authorize_with: :error,
           tenant: item.org_id,
           not_found_error?: false
         ) do
      {:ok, %{quarantined: true, derive_attempts: failed}} -> failed
      # Released, trashed or purged since the scan.
      {:ok, _moved_on} -> nil
      {:error, error} -> raise error
    end
  end

  # Purges `item` unless its strip runs now. Public only so a test can hand it
  # a struct the row has moved on from.
  @doc false
  @spec reap(struct(), String.t()) :: boolean()
  def reap(item, why) do
    if strip_running?(item) do
      log_running(item)
      false
    else
      purge(item, why)
    end
  end

  defp log_running(item),
    do:
      Logger.info("Not reaping quarantined media #{item.id}: its metadata strip is running now.")

  # A strip that is executing right now is left to finish (#3068): reaping
  # it would throw away an upload whose strip was about to succeed. Only one
  # attempted within `running_window_ms/0`, past the longest timeout the strip
  # can be given, so a job left `executing` by a dead node stops protecting its
  # row even with `Oban.Plugins.Lifeline` off. The window stays inside
  # Lifeline's rescue window (`KilnCMS.Application.oban_rescue_after/0`): a
  # strip still executing past it is one the rescuer would take for an orphan
  # too.
  defp strip_running?(item) do
    since = DateTime.add(DateTime.utc_now(), -running_window_ms(), :millisecond)

    KilnCMS.Repo.exists?(
      from(j in strip_jobs(item), where: j.state == "executing" and j.attempted_at > ^since)
    )
  end

  # Running, or still to run: its outcome isn't in the count yet.
  defp strip_waiting?(item) do
    strip_running?(item) or
      KilnCMS.Repo.exists?(
        from(j in strip_jobs(item),
          where: j.state in ["suspended", "available", "scheduled", "retryable"]
        )
      )
  end

  # Executing, but past the window. The sweep can't add a strip beside it, so
  # nothing is tried again until `Oban.Plugins.Lifeline` or an operator ends it.
  defp strip_orphaned?(item),
    do: KilnCMS.Repo.exists?(from(j in strip_jobs(item), where: j.state == "executing"))

  # Oban's jobs table is not an Ash resource, so this is a plain query, as in
  # `KilnCMS.Firing.FireWorker`. It reads every org's jobs, and answers only
  # about this item's strip.
  defp strip_jobs(item) do
    from(j in Oban.Job,
      where:
        j.worker == ^inspect(AVStripWorker) and
          fragment("?->>'media_item_id'", j.args) == ^item.id
    )
  end

  defp purge(item, why) do
    Logger.warning(
      "Reaping quarantined media #{item.id} (#{item.filename}), held for more than " <>
        "#{max_age_hours()}h: #{why}. Upload the file again."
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

  defp delete_files(_item, nil), do: true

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
            "#{Storage.describe(item, :private)}: #{inspect(Storage.strip_error(reason))}"
        )
    end

    true
  end
end
