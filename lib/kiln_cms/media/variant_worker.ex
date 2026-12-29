defmodule KilnCMS.Media.VariantWorker do
  @moduledoc """
  Generates responsive image variants for a freshly-uploaded `MediaItem` in the
  background, off the upload request path.

  `MediaLive` stores the original and creates the `MediaItem`, then enqueues this
  worker with just the item id. Here we **re-fetch the original from storage**
  (`KilnCMS.Storage.fetch/1`) into a temp file, run `KilnCMS.ImageProcessor`
  over it, persist the downscaled variants, and write the intrinsic dimensions +
  variant map back onto the `MediaItem`. Re-fetching (rather than a node-local
  temp hand-off) means the job runs correctly on any node.

  When processing finishes it broadcasts on `"media:updated"` so an open media
  library refreshes live. A non-raster upload, a gated item (its original is
  private), a since-deleted item or an original that is definitely missing
  (`KilnCMS.Storage.missing/3`) is a graceful no-op — the original is still
  served. Any other failed read is
  retried, up to `max_attempts`, and the job is then discarded (#3066). So is
  a variant that could not be stored (the ones the run had already stored are
  deleted again), and an encode cut short by a full disk or an exception. An
  encoder that refuses the image is a result, kept in `variant_failures`.

  A discarded job is not the end of it (#3295): the item stays marked as
  needing derivation until a run completes (`KilnCMS.Media.Derivation`), and
  `KilnCMS.Media.DeriveSweepWorker` asks again. A run whose item moved on
  meanwhile (rotated, or a newer request) deletes what it stored and leaves
  the row to the newer one.

  Re-running the worker for an item that already has variants is safe and is how
  bulk regeneration works (#473): each run writes a fresh set under fresh
  storage keys, replaces the map wholesale, and then **deletes the blobs the old
  map named**. Reclaiming them matters because regeneration is a documented,
  encouraged operation — a single run over a ten-thousand-image library would
  otherwise orphan tens of thousands of unreferenced files that no purge, trash
  or task could ever find. Deleting only after the update commits means a failed
  write leaves the old variants intact and still referenced.

  HTML delivery computes `srcset` live from the current map, and the fired
  `:web` artifact carries a bare `<img src>` of the original. The fired `:json`
  artifact does list variant URLs, so recording a new map re-fires the
  published documents that use the item
  (`KilnCMS.CMS.Changes.RefireMediaReferrers`).

  The **original** itself is never touched — published snapshots point at it.
  """
  use Oban.Worker, queue: :media, max_attempts: 3

  require Logger

  alias KilnCMS.{CMS, ImageProcessor, Media, Storage}
  alias KilnCMS.Media.{Derivation, Ingest, VariantFiles}
  alias KilnCMS.Storage.BackendTarget

  @topic "media:updated"

  @doc "PubSub topic broadcast when an item's variants finish processing."
  def topic, do: @topic

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"media_item_id" => id} = args}) do
    # `org_id` scopes the re-fetch/update to the item's site (epic #336). A job
    # without one is cancelled with a logged error (#1658) — never run with a
    # `nil` tenant, which strict tenancy turns into a silent no-op.
    with {:ok, tenant} <- Ingest.job_tenant(args, __MODULE__) do
      # As the media pipeline's system actor, `authorize_with: :error` (#1659):
      # a gated item is not world-readable, so a refused read would filter to
      # "gone" and the job would succeed having derived nothing. A refusal
      # fails the job instead.
      case CMS.get_media_item(id, actor: Media.system(), authorize_with: :error, tenant: tenant) do
        {:ok, %{storage_key: key} = item} when is_binary(key) -> process(item, key, tenant)
        {:error, %Ash.Error.Forbidden{} = error} -> {:error, error}
        _ -> :ok
      end
    end
  end

  # A gated item's original is in private storage: there is nothing at its
  # public key to derive from, and public variants of it would publish what
  # the gate withholds. Nothing to do, whoever enqueued it (a focal-point
  # re-derive, `regenerate_variants`). Checked before any read, so a public
  # GET refused for a key that isn't there (S3's 403 without ListBucket)
  # can't turn a no-op into retries.
  defp process(%{audience: audience} = item, _key, tenant) when audience != :public,
    do: finish(item, tenant)

  # Every read and write here goes to the item's own store (#1559) — the one
  # its row names — resolved once. One that can't be resolved is retried: the
  # original is there, the way to it is not.
  defp process(item, key, tenant) do
    with {:ok, site} <- Storage.locate(item),
         {:ok, binary} <- Storage.fetch(key, site),
         {:ok, tmp} <- write_temp(binary, Path.extname(key)) do
      result =
        try do
          generate(item, tmp, Path.extname(key), tenant, site)
        after
          rm(tmp)
        end

      broadcast(item.id)
      result
    else
      {:error, {:site_storage, _reason}} = error ->
        error

      # The image backend holding it isn't installed (#1955): the same "the
      # original is there, the way to it is not".
      {:error, {:image_backend, _reason}} = error ->
        error

      # Whatever holds the original is rate-limited — an image backend's API
      # budget, say. A snooze doesn't spend an attempt, so an adoption's
      # hundreds of jobs pace themselves across windows instead of failing.
      {:error, {:rate_limited, retry_after_ms}} ->
        {:snooze, max(1, ceil(retry_after_ms / 1_000))}

      {:error, reason} ->
        unreadable(item, reason, tenant)
    end
  end

  # Only an original that is definitely gone completes the job: nothing to
  # derive from. Any other failed read (a timeout, a `5xx`, a volume or bucket
  # that isn't there) is retried, whatever holds the file (#3066), and leaves
  # the item's request standing for the sweep.
  defp unreadable(item, reason, tenant) do
    gone? = Storage.missing(reason, item, :public) == :object
    reason = Storage.strip_error(reason)

    if gone? do
      Logger.warning(
        "Variant processing for media #{item.id}: original unreadable (#{inspect(reason)}); nothing to derive."
      )

      finish(item, tenant)
    else
      Logger.warning(
        "Variant processing for media #{item.id}: could not read its original " <>
          "(#{inspect(reason)}); will retry."
      )

      {:error, reason}
    end
  end

  defp generate(item, path, ext, tenant, site) do
    focal = %{x: item.focal_x || 0.5, y: item.focal_y || 0.5}

    case rendered_by_backend(site, item.storage_key, path, ext, focal) do
      {:ok, %{width: width, height: height, variants: variants}} ->
        record(
          item,
          %{width: width, height: height, variants: variants, variant_failures: %{}},
          tenant
        )

      :encode_here ->
        with {:ok, %{width: width, height: height, variants: files} = result} <-
               ImageProcessor.process(path, ext, focal),
             {:ok, variants} <- store_variants(files, item, site),
             :ok <- refuse_empty(variants, item) do
          record(
            item,
            %{
              width: width,
              height: height,
              variants: variants,
              # Rewritten every run, not merged (#1000): a libvips upgrade that
              # gains an encoder, or a re-crop that brings the source under a
              # dimension ceiling, has to be able to CLEAR a failure. A merged map
              # would remember "impossible" for ever and permanently opt the item
              # out of the repair it just became eligible for.
              variant_failures: failure_map(result)
            },
            tenant
          )
        else
          {:error, {:store_failed, reason}} ->
            {:error, reason}

          {:error, {:interrupted, reason}} ->
            interrupted(item, reason)

          # Not a processable raster image, or an encoder that refused every
          # variant — keep what is already stored.
          _ ->
            finish(item, tenant)
        end

      {:interrupted, reason} ->
        interrupted(item, reason)

      :error ->
        finish(item, tenant)
    end
  end

  # A full disk, or an exception: the image itself was not judged.
  defp interrupted(item, reason) do
    Logger.warning(
      "Variant processing for media #{item.id}: its variants could not be made " <>
        "(#{inspect(reason)}); will retry."
    )

    {:error, reason}
  end

  # A complete run with nothing to write. Superseded is a finished job too:
  # the row holds a newer request, which has its own job or the sweep.
  defp finish(item, tenant) do
    with :superseded <- Derivation.finish(item, %{}, tenant), do: :ok
  end

  # Superseded, as above: the row moved on and refused the write. Files no row
  # names are deleted either way (`VariantFiles.record/3`).
  defp record(item, attrs, tenant) do
    written =
      VariantFiles.record(item, attrs.variants, fn ->
        Derivation.complete(item, attrs, tenant)
      end)

    case written do
      {:ok, _item} -> :ok
      {:error, error} -> if Derivation.stale?(error), do: :ok, else: {:error, error}
    end
  end

  # An image backend (#1955) that renders every planned variant from a URL
  # gets those URLs — the same labels, sizes and content types the encoder
  # would have written, so the map reads the same to every client, and
  # `Regeneration.current?/1` agrees it is complete. No `"key"`: there is no
  # blob per variant, so nothing for a later run or a purge to delete.
  #
  # A backend that can't render even one of them keeps the whole run here,
  # encoded locally and stored in the backend through `Storage.store/3` — one
  # map is never half URLs and half files.
  defp rendered_by_backend(%BackendTarget{module: backend}, key, path, ext, focal) do
    with {:ok, {width, height}} <- ImageProcessor.dimensions(path),
         {:ok, variants} <- backend_variants(backend, key, {width, height}, ext, focal) do
      {:ok, %{width: width, height: height, variants: variants}}
    else
      :unsupported ->
        :encode_here

      {:error, {:interrupted, _reason} = interrupted} ->
        interrupted

      {:error, _not_an_image} ->
        :error
    end
  end

  defp rendered_by_backend(_store, _key, _path, _ext, _focal), do: :encode_here

  defp backend_variants(backend, key, {width, height}, ext, focal) do
    width
    |> ImageProcessor.plan(height, ext, focal)
    |> Enum.reduce_while({:ok, %{}}, fn planned, {:ok, acc} ->
      spec = %{
        source: {width, height},
        crop: planned.crop,
        width: planned.width,
        height: planned.height,
        format: planned.format,
        quality: quality(planned.format)
      }

      case backend.render_url(key, spec) do
        {:ok, url} when is_binary(url) ->
          entry = %{
            "url" => url,
            "width" => planned.width,
            "height" => planned.height,
            "content_type" => planned.content_type
          }

          {:cont, {:ok, Map.put(acc, planned.label, entry)}}

        _unsupported ->
          {:halt, :unsupported}
      end
    end)
  end

  # Kiln's own encoder settings, so a backend's WebP is the WebP an operator
  # configured. Lossless formats have no quality (see `ImageProcessor.quality/1`).
  defp quality(format) when format in [:jpg, :webp, :avif], do: ImageProcessor.quality(format)
  defp quality(_format), do: nil

  # A run that writes *no* variants for an item that has some is a failure, not
  # a result: an encoder that rejects a misconfigured quality fails every write,
  # and persisting that would empty the library one item at a time (and, with
  # the cleanup after it, delete the blobs too). An item that legitimately has none
  # — a source narrower than every target — is unaffected: it had none before.
  defp refuse_empty(variants, item) do
    if variants == %{} and map_size(item.variants || %{}) > 0 do
      Logger.warning(
        "VariantWorker produced no variants for #{item.id}; keeping the existing set"
      )

      :error
    else
      :ok
    end
  end

  # `tmp` paths are server-built (System.tmp_dir! + a UUID), never user input —
  # so the File traversal warnings are false positives.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_temp(binary, ext) do
    tmp = Path.join(System.tmp_dir!(), "kiln-variant-#{Ecto.UUID.generate()}#{ext}")

    case File.write(tmp, binary) do
      :ok ->
        {:ok, tmp}

      {:error, reason} ->
        rm(tmp)
        {:error, {:temp_file, reason}}
    end
  end

  # Each variant carries its own extension and content type now that one label
  # can exist in several encodings (#473) — the stored `content_type` is what a
  # `<picture>` `<source type=…>` needs, and reconstructing it from the key at
  # render time would put format knowledge in the templates.
  # `try/after` so a storage failure part-way through doesn't strand the
  # remaining temp files: one item now writes up to nine of them, and a bulk
  # regeneration during an S3 outage would otherwise fill the disk.
  #
  # All of them or none: a run that can't store one deletes the ones it had,
  # which no row names, and is retried whole.
  defp store_variants(files, item, site) do
    Enum.reduce_while(files, {:ok, %{}}, fn variant, {:ok, stored} ->
      case store_variant(variant, stored, item, site) do
        {:ok, stored} ->
          {:cont, {:ok, stored}}

        {:error, reason} ->
          reason = Storage.strip_error(reason)

          Logger.warning(
            "Variant processing for media #{item.id}: could not store #{variant.label} " <>
              "(#{inspect(reason)}); will retry."
          )

          VariantFiles.delete_unlisted(stored, %{}, item)
          {:halt, {:error, {:store_failed, reason}}}
      end
    end)
  after
    Enum.each(files, &rm(&1.path))
  end

  # `stored` with this variant added. A store that raises ends the run too, so
  # the ones already `stored` go first.
  # sobelow_skip ["Traversal.FileModule"]
  defp store_variant(variant, stored, item, site) do
    %{label: label, path: tmp, width: w, height: h} = variant
    key = Storage.generate_key("#{label}#{variant.ext}")
    # The encoded size, for an app weighing a rendition before it downloads
    # it (`Media.Snapshot`). Read before the store, which may move the file.
    %File.Stat{size: bytes} = File.stat!(tmp)

    with :ok <- VariantFiles.store(key, tmp, item, site) do
      {:ok,
       Map.put(stored, label, %{
         "key" => key,
         "url" => Storage.url(key, site),
         "width" => w,
         "height" => h,
         "content_type" => variant.content_type,
         "bytes" => bytes
       })}
    end
  catch
    kind, reason ->
      VariantFiles.delete_unlisted(stored, %{}, item)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # `%{"full.webp" => reason}` for every `"<label>.<format>"` this source
  # cannot be encoded to, across every builder (#1000, widened by #1036 from
  # the full-size case alone). The reason is not read by anything —
  # `Regeneration.current?/1` only asks whether a key is present — but an
  # operator looking at why an image has no `thumb.webp` wants more than a
  # boolean.
  #
  # One clause: `ImageProcessor.process/3` always reports `failed`, so a
  # defensive fallback here would be unreachable code that dialyzer (rightly)
  # rejects.
  defp failure_map(%{failed: failed}) when is_list(failed),
    do: Map.new(failed, &{&1, "encoder refused this source"})

  # sobelow_skip ["Traversal.FileModule"]
  defp rm(path), do: File.rm(path)

  defp broadcast(id) do
    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:media_processed, id})
  end
end
