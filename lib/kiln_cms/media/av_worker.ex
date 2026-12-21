defmodule KilnCMS.Media.AVWorker do
  @moduledoc """
  Probes a freshly-uploaded video/audio `MediaItem` for duration and
  dimensions, and extracts a poster frame from a video (#494).

  The A/V counterpart of `KilnCMS.Media.VariantWorker`, and deliberately the
  same shape: `MediaLive` stores the original and creates the row, then
  enqueues this worker with just the item id; the worker **re-fetches the
  original from storage** into a temp file (so the job runs correctly on any
  node), runs `KilnCMS.AVProcessor` over it, writes the result back, and
  broadcasts on the shared `"media:updated"` topic so an open media library
  refreshes live.

  ## Everything here is optional

  `AVProcessor` shells out to ffprobe/ffmpeg, which are a *system* dependency
  this application does not declare. With them absent — the default on a bare
  deployment — every step below no-ops and the job succeeds: the upload is
  stored and playable, it just has no duration and no generated poster. That
  is why nothing here returns an error for a missing binary, and why the
  editor can always set a poster image by hand.

  Reading the original is the exception (#3066). An original that is
  definitely missing (`KilnCMS.Storage.missing/3`) completes the job, as
  there is nothing to probe. Any other failed read (a timeout, a `5xx`, a full
  temp disk, a volume or bucket that isn't there) returns `{:error, _}`, so Oban
  retries it up to `max_attempts` and then discards the job.

  So does anything else that may go better later (#3295): a poster that could
  not be stored, and an ffprobe or ffmpeg run that hit its time limit or a full
  disk. What was measured is written first, so it is kept either way.

  A discarded job is not the end of it. The item stays marked as needing
  derivation until a run completes (`KilnCMS.Media.Derivation`), and
  `KilnCMS.Media.DeriveSweepWorker` asks again. A run on a node without
  ffprobe or ffmpeg counts as complete; `mix kiln.media.reprocess_av` is for
  after they are installed.

  ## Running twice

  A poster the item already has is kept, never replaced. The write that adds
  one checks the row itself, so of two runs at once the second deletes the
  frame it stored.

  ## No poster for a gated item

  A poster is written to *public* storage (it renders as a plain `<img>`), so
  it is only generated for a `:public` item. Gating an item later deletes any
  poster it already has — see `KilnCMS.CMS.Changes.MigrateMediaStorage`.
  """
  use Oban.Worker, queue: :media, max_attempts: 3

  alias KilnCMS.{AVProcessor, CMS, Media, Storage}
  alias KilnCMS.Media.{Derivation, Ingest}

  require Logger

  @doc """
  Hard ceiling on a single job, enforced by Oban — so one bad upload can't
  hold a `:media` queue slot indefinitely.

  This bounds the **job**, not the external process. Closing an Erlang port
  does not signal the OS child it spawned; it only closes the pipes, and an
  ffmpeg spinning on CPU without writing to stdout never notices. The bound
  that actually applies to ffmpeg is its own `-timelimit`, passed by
  `KilnCMS.AVProcessor` — see the note there.
  """
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  # Below `timeout/1`: Oban ends a job by killing its process, which runs no
  # `after`, so a download still going then would leave its temp file behind.
  @download_timeout_ms :timer.minutes(4)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"media_item_id" => id} = args}) do
    # The item's site (epic #336); a job without `org_id` is cancelled with a
    # logged error (#1658).
    with {:ok, tenant} <- Ingest.job_tenant(args, __MODULE__) do
      # As the media pipeline's system actor, `authorize_with: :error` (#1659):
      # a gated item is not world-readable, so a refused read would filter to
      # "gone" and the job would succeed having probed nothing. A refusal
      # fails the job instead.
      case CMS.get_media_item(id, actor: Media.system(), authorize_with: :error, tenant: tenant) do
        {:ok, %{storage_key: key} = item} when is_binary(key) -> process(item, key, tenant)
        {:error, %Ash.Error.Forbidden{} = error} -> {:error, error}
        _ -> :ok
      end
    end
  end

  defp process(item, key, tenant) do
    case download(item, key, Path.extname(key)) do
      {:ok, tmp} ->
        result =
          try do
            analyze(item, tmp, tenant)
          after
            rm(tmp)
          end

        broadcast(item.id)
        result

      # Its store (#1559) could not be resolved — retry; the file is there.
      {:error, {:site_storage, _reason} = error} ->
        {:error, error}

      {:error, reason} ->
        unreadable(item, reason, tenant)
    end
  end

  # Only an original that is definitely gone completes the job (#3066):
  # there is nothing to probe. Any other failed read (a timeout, a `5xx`, a
  # full temp disk, a volume or bucket that isn't there) is retried, and
  # leaves the item's request standing for the sweep.
  defp unreadable(item, reason, tenant) do
    if Storage.missing(reason, item, copy(item)) == :object do
      Logger.warning(
        "A/V processing for media #{item.id}: original unreadable (#{inspect(reason)}); nothing to probe."
      )

      finish(item, tenant)
    else
      Logger.warning(
        "A/V processing for media #{item.id}: could not read its original " <>
          "(#{inspect(reason)}); will retry."
      )

      {:error, reason}
    end
  end

  # Copies the original to a temp file via `Storage.copy_to_file/3`, which
  # streams it a chunk at a time rather than materializing the whole blob:
  # `MediaLive` accepts video up to 500 MB and the `:media` queue runs several
  # jobs at once, so a `fetch/1` here would put gigabytes on the background
  # heap for the largest uploads.
  #
  # `tmp` is server-built (System.tmp_dir! + a UUID), never user input — the
  # File traversal warning is a false positive.
  # sobelow_skip ["Traversal.FileModule"]
  defp download(item, key, ext) do
    tmp = Path.join(System.tmp_dir!(), "kiln-av-#{Ecto.UUID.generate()}#{ext}")

    # A gated item's bytes live in private storage; the ordinary case is public.
    case copy_in_time(key, tmp, private?: copy(item) == :private, at: item) do
      :ok ->
        {:ok, tmp}

      {:error, reason} ->
        rm(tmp)
        {:error, reason}
    end
  end

  # In a linked task, so a read that hangs is cut off too, and so the copy
  # ends with this process if that is killed.
  defp copy_in_time(key, tmp, opts) do
    task =
      Task.async(fn ->
        try do
          Storage.copy_to_file(key, tmp, opts)
        rescue
          error -> {:error, error}
        end
      end)

    case Task.yield(task, download_timeout_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :download_timeout}
    end
  end

  # Overridden by tests alone.
  defp download_timeout_ms do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:download_timeout_ms, @download_timeout_ms)
  end

  defp copy(item), do: if(item.audience == :public, do: :public, else: :private)

  defp analyze(item, path, tenant) do
    case AVProcessor.probe(path) do
      {:ok, probed} ->
        # The measurements first, on their own: a poster that then can't be
        # made or stored doesn't cost them. A gated item loses any poster it
        # still has, on every run.
        with {:ok, measured} <- record_measurements(item, probed, tenant),
             :ok <- revoke_poster_if_gated(measured, tenant),
             :ok <- add_poster(item, path, probed, tenant) do
          finish(item, tenant)
        end

      {:error, reason} ->
        with :ok <- failed(item, reason, "probe"), do: finish(item, tenant)
    end
  end

  # What a failed ffprobe or ffmpeg run means. A time limit or a full disk may
  # pass, as may a program that couldn't be started (an exception), so those
  # are retried. Anything else (no binary, a container it couldn't read) has
  # nothing more to give, and the upload stands on its own.
  defp failed(item, reason, step) do
    if reason in [:timeout, :insufficient_space] or is_exception(reason) do
      Logger.warning(
        "A/V processing for media #{item.id}: #{step} failed (#{inspect(reason)}); will retry."
      )

      {:error, reason}
    else
      :ok
    end
  end

  # Superseded is a finished job too: the row holds a newer request, which
  # has its own job or the sweep.
  defp finish(item, tenant) do
    with :superseded <- Derivation.finish(item, %{}, tenant), do: :ok
  end

  defp record_measurements(item, probed, tenant) do
    case %{} |> put_duration(probed) |> put_dimensions(probed) do
      nothing when nothing == %{} -> {:ok, item}
      attrs -> write_measurements(item, attrs, tenant)
    end
  end

  defp write_measurements(item, attrs, tenant) do
    case CMS.record_media_processing(item, attrs, actor: Media.system(), tenant: tenant) do
      {:ok, written} -> {:ok, written}
      # Purged while the probe ran: nothing left to describe.
      {:error, error} -> if Derivation.stale?(error), do: {:ok, item}, else: {:error, error}
    end
  end

  @doc """
  Revokes a poster frame that landed on an item which is (now) gated —
  deleting its public blob and clearing `variants`.

  Public only because it is a security property worth testing directly: with
  no ffmpeg installed there is no other way to reach it, and "a still of a
  members-only video stayed world-readable" is not a thing to leave uncovered.
  Called by this module at the end of every successful write.
  """
  # Closes the race between this job and an editor gating the item.
  #
  # `item.audience` was read when the job started; extracting a poster from a
  # large video takes long enough for someone to gate it in the meantime.
  # `MigrateMediaStorage` clears `variants` from the row it sees, so a gate
  # that lands BEFORE this write clears an empty map and then this write puts
  # a public poster back — a still of a members-only video, world-readable at
  # a URL nothing will ever clean up. That is precisely the leak gating is
  # supposed to prevent.
  #
  # So the write is followed by a re-read: if the item is gated by the time it
  # lands, the poster is revoked and its blob deleted. Ordering it *after* the
  # write is what makes it total — whichever of the two operations went second
  # is the one that fixes it up.
  @spec revoke_poster_if_gated(struct(), String.t() | nil) :: :ok
  def revoke_poster_if_gated(%{audience: :public}, _tenant), do: :ok

  def revoke_poster_if_gated(item, tenant) do
    case item.variants || %{} do
      # Nothing to revoke: the gate already ran and this write added no poster.
      empty when map_size(empty) == 0 ->
        :ok

      variants ->
        for {_label, %{"key" => key}} <- variants, is_binary(key), do: Storage.delete(key, item)

        # A refused write raises here rather than leave a public still of a
        # gated video in place.
        {:ok, _cleared} =
          CMS.record_media_processing(item, %{variants: %{}},
            actor: Media.system(),
            tenant: tenant
          )

        :ok
    end
  end

  # Omitted rather than written as nil when ffprobe couldn't measure it
  # ("N/A" for some streams). This worker has `max_attempts: 3`, so a retry
  # that probes less successfully than the first attempt must not erase a
  # duration the first attempt got right — the same rule the dimensions below
  # follow.
  defp put_duration(attrs, %{duration: seconds}) when is_number(seconds),
    do: Map.put(attrs, :duration_seconds, seconds)

  defp put_duration(attrs, _probed), do: attrs

  # Audio has no dimensions, and writing nil over an existing width/height
  # would be a silent downgrade if this ever re-ran on an item that had them.
  defp put_dimensions(attrs, %{video?: true, width: w, height: h})
       when is_integer(w) and is_integer(h),
       do: Map.merge(attrs, %{width: w, height: h})

  defp put_dimensions(attrs, _probed), do: attrs

  defp add_poster(item, path, %{video?: true} = probed, tenant) do
    if poster_wanted?(item) do
      case AVProcessor.poster(path, probed.duration) do
        {:ok, poster_path} ->
          try do
            store_poster(item, poster_path, probed, tenant)
          after
            rm(poster_path)
          end

        {:error, reason} ->
          failed(item, reason, "its poster")
      end
    else
      :ok
    end
  end

  defp add_poster(_item, _path, _probed, _tenant), do: :ok

  defp poster_wanted?(item) do
    item.audience == :public and not item.quarantined and
      not Map.has_key?(item.variants || %{}, AVProcessor.poster_label())
  end

  # The one place a poster becomes a file and a row. The item is re-read just
  # before the public store: extracting the frame takes long enough for it to
  # be gated, and a frame of a gated video must not be made public even
  # briefly. The write checks the same things again, in the row
  # (`:record_poster`), and a frame it refuses is deleted.
  defp store_poster(item, poster_path, probed, tenant) do
    key = Storage.generate_key_with_ext(".jpg")

    with {:ok, current} <- reread(item, tenant),
         {:wanted, true} <- {:wanted, same_file?(item, current) and poster_wanted?(current)},
         {:ok, site} <- Storage.locate(current),
         {:ok, ^key} <- Storage.store(key, poster_path, site) do
      poster = %{
        "key" => key,
        "url" => Storage.url(key, site),
        "width" => probed.width,
        "height" => probed.height
      }

      case CMS.record_media_poster(current, poster, actor: Media.system(), tenant: tenant) do
        {:ok, written} ->
          revoke_poster_if_gated(written, tenant)

        {:error, error} ->
          discard_poster(current, key, error)
      end
    else
      # Gated, purged, on another file or given a poster meanwhile.
      {:wanted, false} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "A/V processing for media #{item.id}: could not store its poster " <>
            "(#{inspect(reason)}); will retry."
        )

        {:error, reason}
    end
  end

  defp same_file?(item, current), do: current.storage_key == item.storage_key

  # A purged item reads as one that wants no poster.
  defp reread(item, tenant) do
    case CMS.get_media_item(item.id,
           actor: Media.system(),
           authorize_with: :error,
           tenant: tenant,
           not_found_error?: false
         ) do
      {:ok, nil} -> {:wanted, false}
      result -> result
    end
  end

  # The write was refused or failed: the frame is in public storage and no row
  # names it. A delete that fails is logged with the key for an operator.
  defp discard_poster(item, key, error) do
    with {:error, reason} <- Storage.delete(key, item) do
      Logger.error(
        "Media #{item.id}: an unused poster #{key} could not be deleted from " <>
          "#{Storage.describe(item, :public)} (#{inspect(reason)}). Delete it by hand."
      )
    end

    if Derivation.stale?(error), do: :ok, else: {:error, error}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp rm(path), do: File.rm(path)

  # The same topic `Media.VariantWorker` broadcasts on — the media library
  # subscribes once and doesn't care which worker finished.
  defp broadcast(id) do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      KilnCMS.Media.VariantWorker.topic(),
      {:media_processed, id}
    )
  end
end
