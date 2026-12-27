defmodule KilnCMS.Media.Regeneration do
  @moduledoc """
  Bulk re-enqueues `KilnCMS.Media.VariantWorker` over existing media (#473) —
  the "Regenerate Thumbnails" analogue.

  Needed twice over: once to roll modern formats out to media uploaded before
  #473, and then every time the variant configuration changes (a new target
  width, a different quality, AVIF switched on). Without it, a config change
  only ever reaches images uploaded after it.

  ## Why this enqueues rather than processes

  Every job re-fetches its original from storage, decodes it, and writes one
  file per label per format. Doing that inline would hold a request (or a Mix
  task's single process) for as long as the library is large, with no retry and
  no visibility. Enqueuing puts the work on the `:media` Oban queue, whose
  concurrency is what actually throttles it — so a regeneration of ten thousand
  images competes politely with live uploads instead of starving them.

  Jobs are enqueued **unique per media item** for an hour, so double-clicking
  the admin button, or running the task twice, doesn't double the work. The
  uniqueness key carries a `"source" => "regenerate"` marker so it dedupes
  against *other regeneration runs* only — Oban's default unique states include
  `:completed`, so without the marker every image uploaded in the previous hour
  would collide with its own upload job and be silently skipped.

  They also run at the lowest Oban priority. `:media` is a concurrency-3 queue
  shared with upload processing and video probes, and jobs are otherwise fetched
  in id order — so a ten-thousand-image run would sit ahead of every subsequent
  upload, leaving new images thumbnail-less for hours.

  ## What it never touches

  The stored original. Published snapshots and fired artifacts point at it by
  key, and a regeneration that rewrote originals would silently change what
  already-published documents serve. Variants are replaced wholesale by the worker,
  under fresh keys.

  ## Audio and video

  `run_av/1` is the same for `KilnCMS.Media.AVWorker` (#3295): it asks again
  for every item without a duration, and every public video without a poster.
  `KilnCMS.Media.DeriveSweepWorker` does that by itself for items whose
  request is on record; this is for the ones that have none (uploaded before
  there was one, given up on after 32 days, or processed on a node without
  ffmpeg). A file that never yields either is asked for again on every run.
  """

  require Ash.Query

  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Media.{AVWorker, Derivation, VariantWorker}

  # Rows pulled from the DB per round. Bounds the enqueuer's memory on a large
  # library; the Oban queue's own concurrency is what bounds the *work*.
  @batch 500

  # Long enough that a second run while the first is still draining is a no-op,
  # short enough that a genuine re-run after a config change isn't refused.
  @unique_period 3600

  # Distinguishes a regeneration job from the upload's own, so uniqueness
  # doesn't collide with a *completed* upload job (Oban's default unique states
  # include `:completed`).
  @source "regenerate"

  @doc """
  Enqueue a variant regeneration for every image in `org_id`. Returns
  `%{enqueued: n, scanned: n, over_pixel_cap: n}`.

  An image whose recorded dimensions are over the pixel cap
  (`KilnCMS.ImageProcessor.max_pixels/0`) is counted in `over_pixel_cap` and
  not enqueued: its job would read the original only to refuse it, as the
  transform route refuses it from the same recorded dimensions. Reading the
  original is a download for an image backend's item (#1955), and the
  missing-only run would otherwise repeat it on every run.

  ## Options

    * `:only_missing?` — skip items that already carry every configured
      alternate format. This is the safe default for a rollout: it does the
      work that is actually missing and costs nothing for media already
      converted. Pass `false` after a *quality* or *width* change, where the
      existing variants are present but wrong.
  """
  @spec run(Ash.UUID.t(), keyword()) :: %{
          enqueued: non_neg_integer(),
          scanned: non_neg_integer(),
          over_pixel_cap: non_neg_integer()
        }
  def run(org_id, opts \\ []) do
    only_missing? = Keyword.get(opts, :only_missing?, true)
    max_pixels = KilnCMS.ImageProcessor.max_pixels()

    org_id
    |> stream_media(&fetch_batch/2)
    |> Enum.reduce(%{enqueued: 0, scanned: 0, over_pixel_cap: 0}, fn item, acc ->
      acc = %{acc | scanned: acc.scanned + 1}

      cond do
        only_missing? and current?(item) -> acc
        over_pixel_cap?(item, max_pixels) -> %{acc | over_pixel_cap: acc.over_pixel_cap + 1}
        true -> %{acc | enqueued: acc.enqueued + enqueue(item, org_id)}
      end
    end)
  end

  # From the recorded size, one frame: an animated source's frames only make
  # it larger, so this never skips one the job would accept.
  defp over_pixel_cap?(%{width: width, height: height}, max_pixels)
       when is_integer(width) and is_integer(height),
       do: width * height > max_pixels

  defp over_pixel_cap?(_item, _max_pixels), do: false

  @doc """
  Whether `item` already carries every configured alternate format for each of
  its responsive labels — i.e. whether a rollout run would skip it.

  "Current" has to mean *nothing a run would add*, not *has every format*, or
  the missing-only mode never converges: two shapes the pipeline itself produces
  can never carry an alternate, and a run that re-decodes them every time is a
  standing tax rather than a one-off rollout.
  """
  @spec current?(map()) :: boolean()
  # An animated source gets no alternates by design — its variants are already
  # flattened stills, so transcoding would spend encoder time on a second still
  # of an image whose animation is the point.
  def current?(%{content_type: "image/gif"}), do: true

  def current?(%{variants: variants} = item) when is_map(variants) and map_size(variants) > 0 do
    formats = KilnCMS.ImageProcessor.variant_formats()
    failures = loaded_map(Map.get(item, :variant_failures))

    # `full` is deliberately excluded: `full_present?/2` below owns it, and the
    # two rules disagree. This sweep asks "does every label carry every format",
    # but `build_full/2` never writes a SOURCE-format full (the original is the
    # source-format full). So a WebP upload with `formats: [:webp, :avif]` gets
    # a `full.avif`, which makes `full` a base label, and the sweep then demands
    # a `full.webp` that will never exist — re-enqueuing it for ever.
    base_labels =
      variants
      |> Map.keys()
      |> Enum.map(&KilnCMS.ImageProcessor.base_label/1)
      |> Enum.reject(&(&1 == "full"))
      |> Enum.uniq()

    Enum.all?(base_labels, fn label ->
      Enum.all?(formats, fn format ->
        # The source format has no suffix, so a label whose source *is* this
        # format counts as present under its bare key. A format recorded as
        # impossible for THIS label (#1036) counts too, the same "present OR
        # recorded as impossible" rule `full_present?/2` already applies to
        # `full` — otherwise a label whose encoder genuinely can't produce a
        # format (not just `full`'s) re-enqueues for ever.
        key = "#{label}.#{format}"

        Map.has_key?(variants, key) or Map.has_key?(failures, key) or
          source_format?(variants, label, format)
      end)
    end)
    |> Kernel.and(full_present?(item, failures))
  end

  # No variants at all. Before #473 that was a legitimate terminal state: an
  # image narrower than every responsive target produced none, and re-decoding it
  # forever to produce none again is exactly the non-convergence above.
  #
  # `build_full/2` changed that and this clause did not follow (#919). A full-size
  # re-encode is unconditional on size, so any non-GIF source now yields at least
  # one `full.<format>` — and declaring such an item current made the
  # missing-only run, the documented rollout default, skip it for ever. A 150px
  # JPEG never got its WebP.
  #
  # So an empty map is current only when a run genuinely would add nothing.
  # `full_alternates/1` is `ImageProcessor`'s own answer to that, not a second
  # copy of the rule. (GIFs never reach here — the `content_type` clause above
  # matches first.)
  def current?(%{variants: variants, width: width} = item)
      when is_map(variants) and map_size(variants) == 0 and is_integer(width),
      do: full_present?(item, loaded_map(Map.get(item, :variant_failures)))

  # Unprocessed (`width` still nil: mid-flight, or a failed run) is enqueued,
  # which is the case a rollout most wants to catch.
  def current?(%{width: width}) when is_integer(width), do: true
  def current?(_item), do: false

  # The `base_labels` sweep above only asks whether the labels that ALREADY
  # exist carry every format — so an item missing the `full` label entirely
  # passes it without ever being asked about the one write that is
  # unconditional (#1000).
  #
  # `build_full/2` writes a full-size alternate whatever the source's size, so
  # every non-GIF item should have one per configured alternate format. An item
  # that lost only `full.webp` — the largest write, and the first to fail on
  # ENOSPC or an encoder OOM — therefore read as current, and the missing-only
  # run (the documented rollout default) reported `enqueued: 0` for it for ever.
  # Since #919 that also costs the item its whole `<picture>` `<source>`.
  #
  # A bare key check would break the convergence this module exists to protect:
  # a panorama past libvips' WebP dimension ceiling can never gain one, and
  # re-decoding it every run is the standing tax the moduledoc warns about. So a
  # format counts as satisfied when it is present OR recorded as impossible —
  # which is what `variant_failures` is for.
  defp full_present?(item, failures) do
    variants = loaded_map(Map.get(item, :variants))

    item
    |> Map.get(:content_type)
    |> KilnCMS.ImageProcessor.full_alternates()
    |> Enum.all?(fn format ->
      key = "full.#{format}"
      Map.has_key?(variants, key) or Map.has_key?(failures, key)
    end)
  end

  # `%Ash.NotLoaded{}` is a struct, so it passes both `is_map/1` and a `%{} = x`
  # match — the two ways this would otherwise be mistaken for an empty map. Named
  # explicitly so a future `select/2` that forgets an attribute fails visibly in
  # a test rather than silently answering "nothing recorded".
  defp loaded_map(%Ash.NotLoaded{}), do: %{}
  defp loaded_map(map) when is_map(map), do: map
  defp loaded_map(_other), do: %{}

  defp source_format?(variants, label, format) do
    content_type = KilnCMS.ImageProcessor.variant_content_type("x.#{format}")

    case Map.get(variants, label) do
      %{"content_type" => ^content_type} -> true
      _other -> false
    end
  end

  @type av_report :: %{
          scanned: non_neg_integer(),
          missing: non_neg_integer(),
          enqueued: non_neg_integer()
        }

  @doc """
  Enqueue `KilnCMS.Media.AVWorker` for every audio or video item in `org_id`
  that lacks what it derives, whatever its age. `missing` counts those;
  `enqueued` leaves out the ones that already had a job waiting or running.
  """
  @spec run_av(Ash.UUID.t()) :: av_report()
  def run_av(org_id) do
    org_id
    |> stream_media(&fetch_av_batch/2)
    |> Enum.reduce(%{scanned: 0, missing: 0, enqueued: 0}, fn item, acc ->
      acc = %{acc | scanned: acc.scanned + 1}

      if av_missing?(item),
        do: %{
          acc
          | missing: acc.missing + 1,
            enqueued: acc.enqueued + enqueue_av(item, org_id)
        },
        else: acc
    end)
  end

  @doc "The one-line report `mix kiln.media.reprocess_av` and its release twin print."
  @spec describe_av(av_report(), Ash.UUID.t()) :: String.t()
  def describe_av(%{scanned: scanned, missing: missing, enqueued: enqueued}, org_id) do
    "Enqueued #{enqueued} of #{missing} audio/video item(s) missing a duration or a poster " <>
      "(#{scanned} scanned) in org #{org_id}. Watch the :media queue."
  end

  @doc """
  What to tell an operator when this node can't probe or extract a frame, or
  `nil`. A warning only: the jobs run wherever the `:media` queue does, which
  may be another node that can.
  """
  @spec av_tools_warning() :: String.t() | nil
  def av_tools_warning do
    unless KilnCMS.AVProcessor.available?() do
      "ffprobe or ffmpeg is not installed on this node. The jobs are enqueued anyway; they " <>
        "add nothing unless the node running the :media queue has both."
    end
  end

  defp av_missing?(%{duration_seconds: nil}), do: true

  defp av_missing?(%{audience: :public, content_type: type} = item),
    do:
      KilnCMS.MediaKind.of(type) == :video and
        not Map.has_key?(loaded_map(item.variants), KilnCMS.AVProcessor.poster_label())

  defp av_missing?(_gated), do: false

  # One waiting or running job per item, its upload's own included. A finished
  # one doesn't count: a run after installing ffmpeg must not be refused by
  # the job that found it missing.
  defp enqueue_av(item, org_id) do
    job =
      AVWorker.new(%{media_item_id: item.id, org_id: org_id, source: @source},
        priority: 9,
        unique: [
          period: :infinity,
          keys: [:media_item_id],
          states: Oban.Job.unique_states(:incomplete)
        ]
      )

    if Derivation.request_with_job(item, job, org_id) == :enqueued, do: 1, else: 0
  end

  # A quarantined item is its strip's: it derives once the item is released.
  defp fetch_av_batch(org_id, cursor) do
    MediaItem
    |> Ash.Query.filter(
      (ilike(content_type, "video/%") or ilike(content_type, "audio/%")) and
        quarantined == false and not is_nil(storage_key)
    )
    |> after_cursor(cursor)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(@batch)
    |> Ash.Query.select([:id, :variants, :content_type, :duration_seconds, :audience])
    # As the media pipeline's system actor, `authorize_with: :error`: see
    # `fetch_batch/2`.
    |> Ash.read!(actor: KilnCMS.Media.system(), authorize_with: :error, tenant: org_id)
  end

  # Keyset-free batching by id: media rows are immutable enough for this, and
  # ordering by id keeps the scan stable while jobs are being enqueued.
  defp stream_media(org_id, fetch_batch) do
    Stream.resource(
      fn -> nil end,
      fn
        :done ->
          {:halt, :done}

        cursor ->
          case fetch_batch.(org_id, cursor) do
            [] -> {:halt, :done}
            rows when length(rows) < @batch -> {rows, :done}
            rows -> {rows, List.last(rows).id}
          end
      end,
      fn _ -> :ok end
    )
  end

  defp fetch_batch(org_id, cursor) do
    MediaItem
    |> Ash.Query.filter(like(content_type, "image/%"))
    |> after_cursor(cursor)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(@batch)
    # `:variant_failures` is not optional here. An UNSELECTED Ash attribute
    # arrives as `%Ash.NotLoaded{}`, which is truthy — so a `|| %{}` fallback
    # does not fire, `Map.has_key?/2` answers false for every format, and every
    # recorded failure silently reads as "never recorded". That made the whole
    # of #1000 inert on this path, which is the only path `run/2` uses.
    |> Ash.Query.select([:id, :variants, :variant_failures, :content_type, :width, :height])
    # As the media pipeline's system actor, `authorize_with: :error` (#1659): a
    # refused read would silently drop every row the grant alone admits (a
    # gated or quarantined one), and the run would report a library it never
    # saw. A refusal raises instead, failing the run where it shows.
    |> Ash.read!(actor: KilnCMS.Media.system(), authorize_with: :error, tenant: org_id)
  end

  defp after_cursor(query, nil), do: query
  defp after_cursor(query, cursor), do: Ash.Query.filter(query, id > ^cursor)

  defp enqueue(item, org_id) do
    %{media_item_id: item.id, org_id: org_id, source: @source}
    |> VariantWorker.new(
      priority: 9,
      unique: [period: @unique_period, fields: [:args, :worker]]
    )
    |> then(&Derivation.request_with_job(item, &1, org_id))
    |> case do
      :enqueued -> 1
      # Inside the unique window: already scheduled, so it isn't counted as
      # newly enqueued.
      :duplicate -> 0
      {:error, _reason} -> 0
    end
  end
end
