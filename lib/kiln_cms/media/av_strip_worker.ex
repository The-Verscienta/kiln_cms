defmodule KilnCMS.Media.AVStripWorker do
  @moduledoc """
  The deferred half of the A/V metadata strip (#1122): takes a **quarantined**
  `MediaItem` — an audio/video upload `KilnCMS.Media.Ingest` staged into
  private storage as it arrived — strips its container metadata with the same
  `KilnCMS.AVProcessor.strip_metadata/2` the synchronous path uses, promotes
  the stripped copy to the item's public key, releases the quarantine, and
  only then enqueues derivation (`AVWorker` — probe, poster).

  ## Why the order is strip → promote → release → derive

  Each step makes the next one safe:

    * **Promote before release.** The row's `url` is `Storage.url(key)` from
      the moment it is created; what keeps that URL from serving the
      unstripped upload is that nothing is at the public key until the
      *stripped* copy is put there. Releasing first would open a window in
      which the policy lets the row through and the URL 404s — harmless — but
      releasing before promoting is the wrong order to get used to.
    * **Release before derive.** `AVWorker` and `VariantWorker` fetch the
      original from *public* storage on any node; enqueued earlier they would
      find nothing (or, worse, be given a private key to read). So derivation
      is this worker's to enqueue, after promotion, and `Ingest.create_item/5`
      deliberately does not do it for a quarantined row.
    * **Delete the private blob last.** A failed promotion must leave the
      upload where it can be retried, not gone. The public copy is read back
      before the release, and never stored into a public directory whose volume
      isn't mounted (`KilnCMS.Media.StoreProbe.public_dir_ready/1`, #4020): it
      would vanish behind the volume, with the private blob already deleted.

  ## Failure, and what each kind does

  The strip's outcomes are the sync path's, applied one step later:

    * The private blob cannot be read at all. If the store is there and says
      it doesn't have the file (`KilnCMS.Storage.missing/3` answers
      `:object`), there is nothing to strip: the job completes and the reaper
      takes the row. Any other read error (a timeout, a `5xx`, a missing
      bucket, a volume that isn't mounted, a `404` that doesn't say what is
      missing, a full temp disk) is returned as `{:error, _}` so Oban retries
      (#2723, #3990); if every attempt fails, the row stays quarantined and
      the sweep asks again.
    * `{:ok, stripped}` — promoted, released, derived. The stripped copy is
      re-checked against the item's size cap first, as `Ingest.persist/4`
      does: a remux is not size-preserving in the safe direction.
    * The public copy can't be stored or read back, or the public volume isn't
      mounted: the job fails and is retried, then the sweep asks again. The
      row stays held.
    * `{:error, :insufficient_space}` / `{:error, :timeout}` — transient;
      returned as `{:error, _}` so Oban retries with backoff, and after that
      the sweep asks again.
    * `{:error, :unavailable}` (no ffmpeg) or another remux failure — a
      standing property of the host or the file, so retrying is pointless.
      Under `require_av_metadata_strip: true` the upload is **refused**: row
      purged, then its files deleted, an error logged naming the item —
      the same answer the sync path gives at upload time, delivered late. If
      the purge fails the blob is kept and the job fails, so Oban redoes the
      refusal (#2835). Otherwise the upload is promoted **as it arrived**,
      with the same warning the sync path logs, because "can never be
      uploaded at all" is the worse of the two bad answers for a host that
      will never remux.
    * The item is gone, or no longer quarantined — someone deleted it, or a
      duplicate job ran — nothing to do.
    * The row is purged **while** the strip runs, after the copy reached the
      public key (#3068): the release comes back stale, and once the table
      holds no row with its id and key, live or trashed, the job deletes
      that public copy and the private upload, logs that it withdrew them, and
      completes. The same goes for a row that is there but names another file:
      a second run of this job, finishing after the first released the item and
      an editor gated it, leaves no public copy behind. A check or delete that
      fails is logged with the key; nothing retries it. The key is never put
      in the job's args for a retry to clean up: a job that names a key to
      delete is a delete primitive.

  ## Tried again, and counted (#3990)

  A job that ran out of attempts leaves the upload held, and
  `KilnCMS.Media.DeriveSweepWorker` enqueues the strip again, with one attempt
  each time. Once `KilnCMS.Media.QuarantineReaper.max_failed_strips/0` of those
  have failed, the reaper may delete the upload, so a strip that failed because
  a **store** did must not count: that says nothing about the file.

  So the sweep's strip is counted on the row only while storage has no part in
  it: from when the whole file has been read until its copy goes to public
  storage. A transfer that fails, raises, hangs until the job's timeout or is
  cut off by a restart is never in the count, nor is a strip whose download
  left it too little of the job's time, nor one that found the temp disk full.
  A remux that hits ffmpeg's time limit or is killed with its node is.

  Everything an Oban retry could double is idempotent: promotion is a `store`
  to a key that either has the stripped copy or nothing; release is a flag;
  the private delete tolerates a missing blob.
  """
  use Oban.Worker, queue: :media, max_attempts: 5

  alias KilnCMS.{AVProcessor, CMS, Media, Storage}
  alias KilnCMS.Media.{Derivation, Ingest, StoreProbe, VariantFiles}

  import Ecto.Query, only: [from: 2]

  require Logger

  # ## How long a promotion may take (#3337)
  #
  # One budget covers three phases: downloading the private upload, the
  # ffmpeg remux, and storing the stripped copy (an S3 multipart upload over
  # 16 MiB). A flat 10 minutes killed a large video on a slow uplink at the
  # same point on every attempt, so it was never promoted.
  #
  # The budget now follows the object's size: both copies of it at the S3
  # part throughput floor (`KilnCMS.Storage.S3.part_min_bytes_per_second/0`),
  # plus the remux's own wall-clock deadline, plus a margin, and never less
  # than the old 10 minutes. The floor is per part and four parts share the
  # uplink, so taking it for the whole object is generous: this is a ceiling
  # for a job that stopped moving, not a pace. A local-disk store uses the
  # same floor; a disk copy finishes far inside it.
  #
  # Capped at 2 hours, the same ceiling as `KilnCMS.Backups.StepWorker`. It
  # has to stay inside `Oban.Lifeline`'s rescue window (3 hours by default,
  # `KILN_OBAN_RESCUE_AFTER_MINUTES`): the rescuer cannot tell a job that is
  # still running from an orphan, so a longer job would be started a second
  # time alongside the first. With the default floor a 500 MB video (the
  # video cap) would be given about 8.5 hours for its two copies, so the cap
  # is what the largest uploads get; 500 MB each way in 2 hours needs an
  # uplink of about 1.1 Mbit/s.
  #
  # The size comes from the job's `"byte_size"`, set at enqueue. A job queued
  # before it existed falls back to `"max_bytes"` (the item's cap, an upper
  # bound on its size), and one with neither to the 10 minutes it had.
  @min_timeout_ms :timer.minutes(10)
  @max_timeout_ms :timer.hours(2)
  @timeout_margin_ms :timer.minutes(5)

  @impl Oban.Worker
  def timeout(%Oban.Job{args: %{} = args}) do
    case job_bytes(args) do
      bytes when is_integer(bytes) and bytes > 0 ->
        transfer_ms = div(2 * bytes * 1_000, Storage.S3.part_min_bytes_per_second())

        (transfer_ms + AVProcessor.wall_clock_ms() + @timeout_margin_ms)
        |> max(@min_timeout_ms)
        |> min(@max_timeout_ms)

      _unknown ->
        @min_timeout_ms
    end
  end

  def timeout(_job), do: @min_timeout_ms

  @doc """
  The most `timeout/1` ever gives a strip, in milliseconds. A strip still
  executing after this has been killed or orphaned, so
  `KilnCMS.Media.QuarantineReaper` stops holding its row off past it.
  """
  @spec max_timeout_ms() :: pos_integer()
  def max_timeout_ms, do: @max_timeout_ms

  defp job_bytes(%{"byte_size" => bytes}) when is_integer(bytes), do: bytes
  defp job_bytes(%{"max_bytes" => bytes}) when is_integer(bytes), do: bytes
  defp job_bytes(_args), do: nil

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"media_item_id" => id} = args} = job) do
    deadline = System.monotonic_time(:millisecond) + timeout(job)

    # The item's site (epic #336); a job without `org_id` is cancelled with a
    # logged error (#1658).
    with {:ok, tenant} <- Ingest.job_tenant(args, __MODULE__) do
      # As the media pipeline's system actor (#1659), and `authorize_with:
      # :error`: a quarantined row is readable by editors and the pipeline
      # only, so a refused read would filter to "gone" — and a job that
      # answered that with `:ok` would leave the upload quarantined with nothing
      # to say why. A refusal fails the job instead.
      case CMS.get_media_item(id, actor: Media.system(), authorize_with: :error, tenant: tenant) do
        {:ok, %{quarantined: true, storage_key: key} = item} when is_binary(key) ->
          strip_if_ready(item, key, args, tenant, deadline)

        {:error, %Ash.Error.Forbidden{} = error} ->
          Logger.error(
            "Deferred metadata strip for media #{id}: refused a read: #{inspect(error)}"
          )

          {:error, error}

        # Gone, or already released — a retried job after success, say.
        _other ->
          :ok
      end
    end
  end

  # Whether `left_ms` of the job's time is enough for ffmpeg to reach its own
  # deadline. Public only so a test needn't wait for hours.
  @doc false
  @spec time_to_strip?(integer()) :: boolean()
  def time_to_strip?(left_ms), do: left_ms >= AVProcessor.wall_clock_ms() + :timer.minutes(1)

  # `{:ok, item}` once this strip is in the upload's count. Only the sweep's
  # are: the upload's own job uses up its attempts within minutes.
  defp count(item, args, tenant),
    do: write_count(item, args, tenant, &CMS.count_media_strip_attempt/3)

  # And out of it again: before anything is sent to public storage, or when the
  # temp disk was full. A failure fails the job before that: the release would
  # need the database too.
  defp excuse(item, args, tenant),
    do: write_count(item, args, tenant, &CMS.excuse_media_strip_attempt/3)

  # `:ok` ends the job: the upload was released or purged since it
  # was read, and nothing has been stored for it yet.
  defp write_count(item, %{"source" => "sweep"}, tenant, write) do
    with {:error, error} <- write.(item, %{}, actor: Media.system(), tenant: tenant) do
      if Derivation.stale?(error), do: :ok, else: {:error, error}
    end
  end

  defp write_count(item, _args, _tenant, _write), do: {:ok, item}

  # Asked here so that an outage doesn't cost a download and a remux on every
  # attempt, and again right before the copy is stored (`store_public/3`).
  defp strip_if_ready(item, key, args, tenant, deadline) do
    case StoreProbe.public_dir_ready(item) do
      :ok ->
        strip(item, key, args, tenant, deadline)

      {:error, :public_volume_away} = error ->
        log_volume_away(item)
        error
    end
  end

  defp strip(item, key, args, tenant, deadline) do
    ext = args["ext"] || Path.extname(key)

    case download(item, key, ext) do
      {:ok, original} ->
        # The store has the file, so it is the right one (#4021).
        Storage.Marker.seen(item)

        # A download that used up the job's time leaves the remux to be killed
        # for it: such a strip is not counted.
        left = deadline - System.monotonic_time(:millisecond)
        args = if time_to_strip?(left), do: args, else: Map.delete(args, "source")

        try do
          with {:ok, item} <- count(item, args, tenant),
               do: strip_downloaded(item, key, original, ext, args, tenant)
        after
          rm(original)
        end

      # The site's store (#1559) could not be resolved: the blob is there, the
      # way to it is not. Retry rather than leave the row to the reaper.
      {:error, {:site_storage, _reason} = reason} ->
        Logger.warning(
          "Deferred metadata strip for media #{item.id}: its store is unavailable (#{inspect(reason)}); will retry."
        )

        {:error, reason}

      # Only a store that is there and says it doesn't have the file ends the
      # job (#3990): an unmounted volume and a missing bucket answer "not
      # found" too, and the upload is still behind them.
      {:error, reason} ->
        gone? = Storage.missing(reason, item, :private) == :object
        reason = Storage.strip_error(reason)

        if gone? do
          Logger.error(
            "Deferred metadata strip for media #{item.id}: private blob unreadable (#{inspect(reason)})"
          )

          :ok
        else
          # Anything else may pass (#2723): a timeout or 5xx from the object
          # store, a missing bucket, rotated credentials, a full temp disk. The
          # sweep asks again after this job's attempts.
          Logger.warning(
            "Deferred metadata strip for media #{item.id}: could not read its private blob " <>
              "(#{inspect(reason)}); will retry."
          )

          {:error, reason}
        end
    end
  end

  defp strip_downloaded(item, key, original, ext, args, tenant) do
    case AVProcessor.strip_metadata(original, ext) do
      {:ok, stripped} ->
        try do
          promote_stripped(item, key, stripped, args, tenant)
        after
          rm(stripped)
        end

      # A full temp disk is the host's, whatever the file: out of the count.
      {:error, :insufficient_space} ->
        log_transient(item, :insufficient_space)

        with {:ok, _item} <- excuse(item, args, tenant), do: {:error, :insufficient_space}

      {:error, :timeout} ->
        log_transient(item, :timeout)
        {:error, :timeout}

      {:error, reason} ->
        promote_unstripped_or_refuse(item, key, original, reason, args, tenant)
    end
  end

  defp log_transient(item, reason) do
    Logger.warning(
      "Deferred metadata strip for media #{item.id} hit #{inspect(reason)}; will retry."
    )
  end

  defp promote_stripped(item, key, stripped, args, tenant) do
    with :ok <- check_size(stripped, args["max_bytes"]),
         {:ok, item} <- excuse(item, args, tenant),
         {:ok, ^key} <- store_public(item, key, stripped),
         {:ok, released} <- release_or_withdraw(item, key, stripped_size(stripped), tenant) do
      Storage.delete_private(key, item)
      Ingest.enqueue_processing(released)
      broadcast(item.id)
      :ok
    else
      # Purged while the strip ran, or held by someone else: see
      # `release_or_withdraw/4`.
      :ok ->
        :ok

      {:error, :too_large} ->
        # Same refusal as the sync path, one step later: the remux grew past
        # the ceiling `max_upload_size/0` advertises.
        refuse(item, key, tenant, "its remuxed copy exceeds the size cap")

      {:error, :public_volume_away} = error ->
        log_volume_away(item)
        error

      {:error, reason} ->
        reason = Storage.strip_error(reason)

        Logger.error(
          "Deferred metadata strip for media #{item.id} could not promote: #{inspect(reason)}"
        )

        {:error, reason}

      other ->
        Logger.error(
          "Deferred metadata strip for media #{item.id} could not promote: #{inspect(other)}"
        )

        {:error, other}
    end
  end

  # `{:ok, key}` once the public copy is there and reads back whole: after it
  # the row is released and the private blob deleted.
  #
  # `:ok` means there is nothing left to do: the store failed, or the copy
  # didn't read back, and the row was purged meanwhile. A store that answers
  # with an error may have the file all the same, and no retry would find the
  # row again, so the copy is withdrawn here, as after a stale release.
  # sobelow_skip ["Traversal.FileModule"]
  defp store_public(item, key, path) do
    with :ok <- StoreProbe.public_dir_ready(item),
         {:ok, %{size: size}} <- File.stat(path) do
      with {:ok, ^key} <- Storage.store(key, path, item),
           :ok <- StoreProbe.confirm_copy(item, key, size, :public) do
        {:ok, key}
      else
        {:error, _reason} = error -> withdraw_or_retry(item, key, error)
      end
    end
  end

  # Asked once: only a row that is certainly gone ends the job. Anything else
  # keeps the store's error, so the job fails and is tried again.
  defp withdraw_or_retry(item, key, error) do
    case key_in_use?(item, key) do
      {:ok, true} ->
        error

      {:ok, false} ->
        withdraw(item, key)

      {:error, reason} ->
        Logger.error(
          "Media #{item.id}: storing its public copy failed, and whether its row still exists " <>
            "could not be checked (#{inspect(reason)}); will retry. If the item is gone, " <>
            "delete #{key} by hand from #{Storage.describe(item, :public)}."
        )

        error
    end
  end

  defp log_volume_away(item) do
    Logger.error(
      "Deferred metadata strip for media #{item.id}: the public media directory looks like the " <>
        "mount point of a volume that isn't mounted: other media items have their files " <>
        "there, and they are missing. The upload stays held; will retry. Mount the volume. If the " <>
        "files are gone for good, see \"An empty public directory\" in docs/media-pipeline.md."
    )
  end

  # The sync path's `store_unstripped_av/6`, one step later.
  defp promote_unstripped_or_refuse(item, key, original, reason, args, tenant) do
    if require_av_strip?() do
      Logger.warning(
        "Refused A/V upload #{item.id} (#{item.filename}): metadata could not be stripped " <>
          "(#{inspect(reason)}) and require_av_metadata_strip is on."
      )

      refuse(item, key, tenant, "its metadata could not be stripped")
    else
      Logger.warning(
        "Storing #{item.filename} with its container metadata intact: #{inspect(reason)}. " <>
          "Set require_av_metadata_strip: true to refuse such uploads instead."
      )

      with {:ok, item} <- excuse(item, args, tenant),
           {:ok, ^key} <- store_public(item, key, original),
           {:ok, released} <- release_or_withdraw(item, key, nil, tenant) do
        Storage.delete_private(key, item)
        Ingest.enqueue_processing(released)
        broadcast(item.id)
        :ok
      else
        :ok ->
          :ok

        {:error, :public_volume_away} = error ->
          log_volume_away(item)
          error

        other ->
          other = Storage.strip_error(other)
          Logger.error("Deferred A/V promotion for media #{item.id} failed: #{inspect(other)}")
          {:error, other}
      end
    end
  end

  # Row and blob both go: a refused upload must not linger as a quarantined
  # row (the reaper would take it eventually, but "refused" should mean now).
  #
  # Row first, blob only once the row is gone (#2835), as the admin purge in
  # `MediaLive` does. The pipeline may purge an item only while it is
  # quarantined (#1659), through `:purge_quarantined` (#2610). A purge that
  # fails, for any reason, keeps the blob with its row and fails the job, so
  # Oban redoes the refusal within minutes; the reaper is the backstop if it
  # never succeeds.
  defp refuse(item, key, tenant, why) do
    Logger.error(
      "Media #{item.id} (#{item.filename}) refused: #{why}. Re-export and upload again."
    )

    case CMS.purge_quarantined_media_item(item, actor: Media.system(), tenant: tenant) do
      :ok ->
        # An earlier attempt can have stored its copy and failed before the
        # release.
        VariantFiles.delete(key, :public, item)
        delete_private(item, key)
        broadcast(item.id)
        :ok

      {:error, reason} = error ->
        Logger.error(
          "Refused media #{item.id} could not be purged: #{inspect(reason)}; its private blob is kept."
        )

        error
    end
  end

  # After a purge: a failure here leaves a private blob with no row, which
  # nothing sweeps. Logged with the key so an operator can remove it.
  defp delete_private(item, key) do
    case Storage.delete_private(key, item) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Purged media #{item.id} left its private blob #{key} behind in " <>
            "#{Storage.describe(item, :private)}: #{inspect(Storage.strip_error(reason))}"
        )
    end
  end

  # The release, unless the row went while the strip ran (#3068). The public
  # copy is already stored by then, so a row the reaper or an admin purged
  # meanwhile would leave that copy served at a URL nothing records. So would
  # one another run of this job released and an editor then gated, which moved
  # its file to a new private key. Both show up as a `StaleRecord` on the
  # release (it takes only a row still quarantined), and the copy is withdrawn
  # only if no row of any kind names it. Anything else fails the job as before.
  #
  # `{:ok, released}` continues the promotion; `:ok` means there is nothing
  # left for this job to do.
  defp release_or_withdraw(item, key, byte_size, tenant) do
    case release(item, byte_size, tenant) do
      {:ok, released} ->
        {:ok, released}

      {:error, error} ->
        if Derivation.stale?(error), do: withdraw_if_gone(item, key), else: {:error, error}
    end
  end

  @doc false
  # After a stale release: withdraw the copy this job promoted to `key`, but
  # only when no row with this id, live or trashed, names `key`. A live row
  # that does is someone else's to finish (a duplicate job released it). A
  # trashed one keeps its blobs too: it can be restored. Every move of an
  # item's file goes to a new key, so a row naming another one is done with
  # this one. Public only so a test can drive each branch.
  #
  # Decided here or never: a retry re-reads the item, finds no row and
  # completes, so it has no key to clean up. That is why a failed check is
  # logged as a leak, not as something a retry will fix.
  @spec withdraw_if_gone(struct(), String.t()) :: :ok | {:error, term()}
  def withdraw_if_gone(item, key) do
    case key_in_use?(item, key) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        withdraw(item, key)

      {:error, reason} ->
        Logger.error(
          "Media #{item.id}'s release was stale, and whether its row still exists could not " <>
            "be checked (#{inspect(reason)}). Its public copy #{key} will not be cleaned up " <>
            "automatically; if the item is gone, delete that key by hand from " <>
            "#{Storage.describe(item, :public)}."
        )

        {:error, reason}
    end
  end

  # Any row with this id that names `key`, trashed included. `:read` hides a
  # trashed row, and `:trashed` is admin-only (the pipeline's actor may not
  # read it), so this asks the table directly. It answers only "is it in use",
  # for an id this job already read under its own org.
  #
  # The rescue is the boundary: a database error here must be logged with
  # the key before the job fails, or the leak goes unrecorded.
  defp key_in_use?(item, key) do
    {:ok,
     KilnCMS.Repo.exists?(
       from(m in "media_items",
         where:
           m.id == type(^item.id, :binary_id) and m.org_id == type(^item.org_id, :binary_id) and
             m.storage_key == ^key
       )
     )}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  # Both copies go: the public one this job stored, and the private upload,
  # in case the purger's own delete of it failed. The key is a write-once
  # UUID no row names, so nothing else can be using it. A failed delete
  # is logged with the key for an operator, as the purge paths do; nothing
  # retries it.
  defp withdraw(item, key) do
    case Storage.delete(key, item) do
      :ok ->
        Logger.warning(
          "Media #{item.id} was purged while its strip ran; withdrew the copy at its public key #{key}."
        )

      {:error, reason} ->
        Logger.error(
          "Media #{item.id} was purged while its strip ran, and the copy at its public key " <>
            "#{key} could not be deleted (#{inspect(Storage.strip_error(reason))}). It stays public until it is " <>
            "deleted by hand from #{Storage.describe(item, :public)}."
        )
    end

    case Storage.delete_private(key, item) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Purged media #{item.id} left its private blob #{key} behind in " <>
            "#{Storage.describe(item, :private)}: #{inspect(Storage.strip_error(reason))}"
        )
    end

    :ok
  end

  defp release(item, byte_size, tenant) do
    attrs = if byte_size, do: %{byte_size: byte_size}, else: %{}

    CMS.release_media_quarantine(item, attrs, actor: Media.system(), tenant: tenant)
  end

  defp download(item, key, ext) do
    tmp = Path.join(System.tmp_dir!(), "kiln-avstrip-#{Ecto.UUID.generate()}#{ext}")

    case Storage.copy_to_file(key, tmp, private?: true, at: item) do
      :ok ->
        {:ok, tmp}

      {:error, reason} ->
        rm(tmp)
        {:error, reason}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp check_size(_path, nil), do: :ok

  defp check_size(path, max) when is_integer(max) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= max -> :ok
      {:ok, _stat} -> {:error, :too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp stripped_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> nil
    end
  end

  defp require_av_strip?,
    do: Application.get_env(:kiln_cms, :require_av_metadata_strip, false) == true

  # Both paths are server-built temp files.
  # sobelow_skip ["Traversal.FileModule"]
  defp rm(path), do: File.rm(path)

  # Same topic `AVWorker`/`VariantWorker` broadcast on, so an open library
  # refreshes as the item leaves quarantine (or is refused).
  defp broadcast(id) do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      KilnCMS.Media.VariantWorker.topic(),
      {:media_processed, id}
    )
  end
end
