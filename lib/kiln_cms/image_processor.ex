defmodule KilnCMS.ImageProcessor do
  @moduledoc """
  Reads intrinsic dimensions and generates downscaled responsive variants from
  an uploaded image, via libvips (Vix/Image).

  Degrades gracefully: anything that isn't a readable raster image returns
  `{:error, _}`, and callers fall back to storing the original only (no
  dimensions, no variants). Variants are written to temp files; the caller is
  responsible for persisting and cleaning them up.
  """

  require Logger

  # Responsive target widths. A variant is only produced when the source is
  # wider than the target (we never upscale).
  @targets [thumb: 400, medium: 1024]

  @doc """
  The width of the `"thumb"` variant. A source this wide or narrower gets no
  `"thumb"` (variants never upscale), so it is its own thumbnail.
  """
  @spec thumb_width() :: pos_integer()
  def thumb_width, do: Keyword.fetch!(@targets, :thumb)

  # Focal-aware cropped variants: `{label, {width, height}}`. The crop window
  # takes the target's aspect ratio, centers on the focal point (clamped to
  # the source bounds), then downscales — never upscales. Skipped when the
  # source is smaller than the target box.
  @cropped [card: {800, 450}]

  @typedoc """
  A written variant. `label` is the responsive/crop name for the **source**
  format and `"<label>.<format>"` for every alternate one, so one map key names
  exactly one file; `content_type` is what a `<picture>` `<source type=…>` needs.
  """
  @type variant :: %{
          label: String.t(),
          path: Path.t(),
          width: pos_integer,
          height: pos_integer,
          format: atom(),
          content_type: String.t(),
          ext: String.t()
        }
  @type focal :: %{x: float(), y: float()}

  # Alternate encodings every variant is also written in (#473). WebP is on by
  # default — 25-35% smaller than JPEG at equal quality, universally supported
  # for a decade. AVIF is opt-in because encoding it costs roughly an order of
  # magnitude more CPU per image, which is a real bill on a bulk regeneration.
  #
  #     config :kiln_cms, :image_variants, formats: [:webp, :avif]
  @default_formats [:webp]

  # Per-format encoder quality, for the **lossy** formats only. libvips' own
  # defaults are conservative (JPEG 75, WebP 75); these are the widely-used
  # "visually lossless for web" settings. AVIF's scale is not JPEG's — 50 there
  # is roughly WebP 80.
  #
  # PNG and GIF are absent on purpose: libvips has no quality knob for either
  # (PNG is `compression`, GIF is palette quantisation), and `Image.write`
  # discards `:quality` for them outright. Offering a `png_quality` setting that
  # silently does nothing is worse than not offering one.
  @default_quality [webp: 82, avif: 50, jpg: 82]

  # Extension + content type per output format.
  @format_info %{
    webp: {".webp", "image/webp"},
    avif: {".avif", "image/avif"},
    jpg: {".jpg", "image/jpeg"},
    png: {".png", "image/png"},
    gif: {".gif", "image/gif"}
  }

  @doc """
  Alternate formats each variant is additionally written in (default `[:webp]`).

  Unknown names are dropped rather than raising: a typo in deployment config
  should cost the site its WebP variants, not its uploads.
  """
  @spec variant_formats() :: [atom()]
  def variant_formats do
    :kiln_cms
    |> Application.get_env(:image_variants, [])
    |> Keyword.get(:formats, @default_formats)
    |> List.wrap()
    |> Enum.filter(&is_map_key(@format_info, &1))
  end

  # The config key per lossy format, as literals — interpolating
  # `:"#{format}_quality"` would mint an atom from a value that reaches here via
  # a stored variant key.
  @quality_keys %{webp: :webp_quality, avif: :avif_quality, jpg: :jpg_quality}

  @doc """
  Encoder quality for `format`, from `:image_variants` config.

  Clamped to the 1..100 integer range `Image.write/3` accepts. A misconfigured
  value (`"82"` straight out of `System.get_env/1` is the obvious one) falls
  back to the default rather than being passed through: `Image.write` rejects
  anything outside that range, and since a rejected write produces *no* variant
  the alternative is a config typo silently emptying the library.
  """
  @spec quality(atom()) :: pos_integer()
  def quality(format) do
    configured = Application.get_env(:kiln_cms, :image_variants, [])
    default = Keyword.get(@default_quality, format, 82)

    with {:ok, key} <- Map.fetch(@quality_keys, format),
         value when is_integer(value) and value in 1..100 <-
           Keyword.get(configured, key, default) do
      value
    else
      _ -> default
    end
  end

  @doc """
  The content type of a stored variant, given its map key. Alternate formats
  carry their format as a suffix (`"thumb.webp"`); the bare label is the
  source format, whose type the caller already knows from the item.
  """
  @spec variant_content_type(String.t()) :: String.t() | nil
  def variant_content_type(label) when is_binary(label) do
    case String.split(label, ".", parts: 2) do
      [_base, format] -> @format_info |> Map.get(safe_format(format)) |> elem_or_nil()
      _bare -> nil
    end
  end

  defp elem_or_nil(nil), do: nil
  defp elem_or_nil({_ext, content_type}), do: content_type

  # Only ever called with a suffix this module itself wrote, but the value
  # arrives from a stored JSON key, so resolve it against the known set rather
  # than minting an atom.
  defp safe_format(name) do
    Enum.find(Map.keys(@format_info), &(to_string(&1) == name))
  end

  @doc """
  The **base** responsive label of a stored variant key, with any format suffix
  removed — `"card.webp"` is still the `card` crop. Every rule keyed on a label
  (the `srcset` exclusions, most of all) has to ask this rather than compare the
  key, or an alternate encoding of an excluded variant slips back in.
  """
  @spec base_label(String.t()) :: String.t()
  def base_label(label) when is_binary(label), do: label |> String.split(".") |> hd()

  @doc """
  Labels of the focal-aware **cropped** variants. Cropped variants change the
  aspect ratio, so responsive `srcset` builders must exclude them — a browser
  picking the crop for a plain `<img>` would show the wrong framing.
  """
  @spec cropped_labels() :: [String.t()]
  def cropped_labels, do: Enum.map(@cropped, fn {label, _dims} -> to_string(label) end)

  # Canonical {extension, content_type} per allowed libvips loader. Deny-by-default:
  # anything else (svgload, tiffload, pdfload, …) is rejected.
  @allowed_formats %{
    "jpegload" => {".jpg", "image/jpeg"},
    "pngload" => {".png", "image/png"},
    "webpload" => {".webp", "image/webp"},
    "gifload" => {".gif", "image/gif"}
  }

  # Decompression-bomb guard: a small compressed file can expand to a huge
  # pixel buffer (a 10MB PNG can decode to multiple GB). Opening is lazy in
  # libvips — dimensions come from the header — so this cap is checked before
  # any full decode (metadata strip, variants) can happen. 50MP comfortably
  # covers real photography. Runtime-configurable for tests/deployments.
  @default_max_pixels 50_000_000

  @doc "The decompression-bomb cap, in pixels (`config :kiln_cms, :media, max_pixels:`)."
  @spec max_pixels() :: pos_integer()
  def max_pixels do
    :kiln_cms |> Application.get_env(:media, []) |> Keyword.get(:max_pixels, @default_max_pixels)
  end

  @doc """
  Returns `{:ok, %{ext: ".png", content_type: "image/png"}}` when `path` is a
  readable raster image in an allowed format, deriving the canonical extension and
  content-type from the actual bytes (not the client-supplied name/MIME). Rejects
  anything else with `{:error, _}`.
  """
  @spec validate_upload(Path.t()) ::
          {:ok, %{ext: String.t(), content_type: String.t()}} | {:error, term}
  def validate_upload(path) when is_binary(path) do
    with {:ok, image} <- Image.open(path),
         {:ok, loader} <- Vix.Vips.Image.header_value(image, "vips-loader"),
         {:ok, {ext, content_type}} <- allowed_format(loader),
         :ok <- within_pixel_limit(image) do
      {:ok, %{ext: ext, content_type: content_type}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_image}
    end
  rescue
    e ->
      Logger.warning("ImageProcessor.validate_upload failed for #{path}: #{inspect(e)}")
      {:error, :invalid_image}
  end

  # Total pixels across all frames (animated GIF/WebP multiply the buffer).
  defp within_pixel_limit(image) do
    frames =
      case Vix.Vips.Image.header_value(image, "n-pages") do
        {:ok, n} when is_integer(n) and n > 0 -> n
        _ -> 1
      end

    if Image.width(image) * Image.height(image) * frames <= max_pixels(),
      do: :ok,
      else: {:error, :too_many_pixels}
  end

  defp allowed_format(loader) when is_binary(loader) do
    case Map.fetch(@allowed_formats, String.replace_suffix(loader, "_buffer", "")) do
      {:ok, fmt} -> {:ok, fmt}
      :error -> {:error, :unsupported_format}
    end
  end

  defp allowed_format(_), do: {:error, :unsupported_format}

  @doc """
  Re-encodes `path` (already validated, with canonical `ext`) to a temp file
  with **all metadata stripped** — EXIF/GPS, camera info, and the original
  client filename. Returns `{:ok, stripped_tmp_path}`; the caller owns the temp
  file. On any failure returns `{:error, reason}` so the caller can fall back to
  storing the original. Multi-page/animated sources (GIF/WebP) are opened with
  all frames so animation is preserved.

  With `autorotate: true` the pixels are first turned the way the photo's
  orientation says, which goes with the rest of the metadata.

  Privacy (#215): uploaded photos commonly carry GPS and device metadata. Both
  the stored original and (via re-fetch in `Media.VariantWorker`) its variants
  are sourced from this stripped copy.
  """
  # `tmp` is server-built (System.tmp_dir! + a UUID), never user input — the
  # File.rm traversal warning is a false positive.
  # sobelow_skip ["Traversal.FileModule"]
  @spec strip_metadata(Path.t(), String.t(), autorotate: boolean()) ::
          {:ok, Path.t()} | {:error, term}
  def strip_metadata(path, ext, opts \\ []) when is_binary(path) and is_binary(ext) do
    tmp = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}-stripped#{ext}")

    with {:ok, image} <- open_all_pages(path),
         {:ok, image} <- upright(image, Keyword.get(opts, :autorotate, false)),
         {:ok, stripped} <- strip_keeping_frames(image),
         {:ok, _} <- Image.write(stripped, tmp) do
      {:ok, tmp}
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("ImageProcessor.strip_metadata failed for #{path}: #{inspect(e)}")
      {:error, e}
  end

  # No-op for an image that says nothing about its orientation, as every
  # animation does.
  defp upright(image, false), do: {:ok, image}

  defp upright(image, true) do
    with {:ok, {upright, _flags}} <- Image.autorotate(image), do: {:ok, upright}
  end

  # Drop every header field (all EXIF incl. GPS/device/filename, plus XMP/IPTC)
  # so libvips can't regenerate the EXIF blob from leftover `exif-ifd*` fields on
  # save. We remove fields directly rather than via the `strip` save flag (a
  # silent no-op on current libvips) or `minimize_metadata` (which first *reads*
  # EXIF and errors out on a thumbnail's regenerated `:invalid_exif` blob).
  #
  defp strip(image), do: Image.remove_metadata(image, [])

  # `strip/1` for the one image opened with `pages: :all`, which is a single
  # tall strip of frames: only `page-height` (with `n-pages`) lets the GIF/WebP
  # saver cut it back into frames, so removing them wrote an animation as one
  # still N frames tall. `delay` and `loop` carry the timing; the `gif-*` names
  # are libvips' older spellings of the same two. None of them identify a
  # person or a device. Everything else goes, exactly as in `strip/1`.
  #
  # Only here: every other write is a single page that has been resized or
  # cropped, where a leftover `page-height` that happens to divide the new
  # height would slice a still into frames.
  @animation_fields ~w(page-height n-pages delay loop gif-delay gif-loop)

  defp strip_keeping_frames(image) do
    {:ok, fields} = Vix.Vips.Image.header_field_names(image)
    Image.remove_metadata(image, fields -- @animation_fields)
  end

  # Prefer loading every frame (animated GIF/WebP) so stripping doesn't flatten
  # animation; single-page loaders (JPEG/PNG) reject `pages:` so fall back.
  defp open_all_pages(path) do
    case Image.open(path, pages: :all) do
      {:ok, image} -> {:ok, image}
      _ -> Image.open(path)
    end
  end

  @doc """
  Analyzes `path` and writes any applicable variants (with extension `ext`,
  e.g. `".png"`) to the temp dir: the downscaled responsive set plus the
  focal-aware crops (see `@cropped`), cropped around `focal` (fractions of
  the source dimensions, default center). Returns the dimensions and variant
  temp files.

  A file system or memory error that may pass (`may_pass?/1`), and an
  exception, is `{:error, {:interrupted, reason}}` with nothing written, and is
  worth a retry. `failed` holds the keys whose encoder refused the image,
  which would happen again.
  """
  @spec process(Path.t(), String.t(), focal()) ::
          {:ok,
           %{
             width: pos_integer,
             height: pos_integer,
             variants: [variant],
             failed: [String.t()]
           }}
          | {:error, term}
  def process(path, ext, focal \\ %{x: 0.5, y: 0.5}) do
    with {:ok, image} <- Image.open(path),
         # Re-checked here, not just at upload: bulk regeneration (#473) decodes
         # every *existing* original, so an operator who lowers `:max_pixels` to
         # control cost would otherwise still pay full price on every old file.
         :ok <- within_pixel_limit(image) do
      width = Image.width(image)
      height = Image.height(image)

      {full, failed_full} = build_full(image, ext)
      {responsive, failed_responsive} = build_variants(image, width, ext)
      {crops, failed_crops} = build_crops(image, width, height, focal, ext)

      variants = responsive ++ crops ++ full
      failed = failed_full ++ failed_responsive ++ failed_crops

      # Every entry is a `"<label>.<format>"` key (#1036) — `build_full`'s own
      # `alternates/2` and `encodings/3` (shared by `thumb/4` and
      # `focal_crop/7`) both key their failures the same way a written variant
      # is keyed, so `Regeneration.current?/1` can look either map up by the
      # identical key. Per-{label, format} rather than a bare format list
      # (#1000 tracked only `full`'s) because a format's encoder can plausibly
      # reject one label's dimensions and accept another's — collapsing that
      # to "format X failed" would excuse a label whose own write actually
      # succeeds, or would fail to re-attempt one whose failure was really
      # size-specific to a different label.
      with :ok <- uninterrupted(variants, failed) do
        {:ok, %{width: width, height: height, variants: variants, failed: failed}}
      end
    else
      {:error, reason} -> {:error, interrupted(reason)}
    end
  rescue
    e ->
      Logger.warning("ImageProcessor failed for #{path}: #{inspect(e)}")
      {:error, {:interrupted, e}}
  end

  # All of the set or none: one interrupted write drops the others' files.
  defp uninterrupted(variants, failed) do
    case List.keyfind(failed, :interrupted, 0) do
      nil ->
        :ok

      interrupted ->
        Enum.each(variants, &remove_written/1)
        {:error, interrupted}
    end
  end

  # The path is the one `write/4` built, never user input.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_written(%{path: path}), do: File.rm(path)

  # The operating system's words for a full disk or quota, a disk error, and
  # running out of file handles or memory, as libvips quotes them; libvips'
  # own words for a refused allocation; and no words at all.
  @passing [
    ~r/system error: (No space left on device|Disk quota exceeded|Input\/output error|I\/O error|Too many open files|Cannot allocate memory|Out of memory)/,
    ~r/vips_tracked: out of memory/,
    ~r/(\A|operation build:)\s*\z/
  ]

  @doc """
  Whether a libvips error is the machine's (a full disk) rather than a verdict
  on the image.

  libvips has no error codes: the message is the only signal, and only the few
  in `@passing` count. An empty one does too: libvips keeps one error buffer
  for the whole process, so another job can take the text, and nothing then
  says it was a refusal. Any other message is taken as the encoder's refusal.
  """
  @spec may_pass?(term()) :: boolean()
  def may_pass?(%Image.Error{reason: reason}) when is_binary(reason), do: may_pass?(reason)
  def may_pass?(%{message: message}) when is_binary(message), do: may_pass?(message)
  def may_pass?(message) when is_binary(message), do: Enum.any?(@passing, &(message =~ &1))
  def may_pass?(_reason), do: false

  defp interrupted(reason), do: if(may_pass?(reason), do: {:interrupted, reason}, else: reason)

  # A step before the encoder failed. Reported only when it may pass: any
  # other failure keeps the variants that could be made, and names none as
  # refused, so a later bulk run tries again.
  defp step_failed({:error, reason}),
    do: {[], if(may_pass?(reason), do: [{:interrupted, reason}], else: [])}

  # A target that raised, before or between its writes (`write_to/5` handles
  # its own), so that `process/3` still learns what the others wrote.
  defp step_raised(error) do
    Logger.warning("ImageProcessor could not make a variant: #{inspect(error)}")
    {[], [{:interrupted, error}]}
  end

  @typedoc """
  A variant `process/3` would write, described instead of encoded: its map
  key, the output size, the crop window in source pixels (`nil` for the whole
  frame) and the encoding. What an image backend renders (#1955).
  """
  @type planned :: %{
          label: String.t(),
          width: pos_integer(),
          height: pos_integer(),
          crop: {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()} | nil,
          format: atom(),
          content_type: String.t()
        }

  @doc """
  The variants `process/3` would write for a `width`×`height` source with
  extension `ext` and focal point `focal` — the same labels, sizes and
  formats, with nothing decoded or encoded. An image backend
  (`Kiln.ImageBackend`) renders each one from a URL instead, so its items
  carry the variant map every client already reads.
  """
  @spec plan(pos_integer(), pos_integer(), String.t(), focal()) :: [planned()]
  def plan(width, height, ext, focal \\ %{x: 0.5, y: 0.5})
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    source = source_format(ext)

    responsive =
      for {label, target} <- @targets, target < width do
        # `Image.thumbnail/2`'s integer target is the LONGEST side.
        scale = target / max(width, height)
        {to_string(label), nil, {max(1, round(width * scale)), max(1, round(height * scale))}}
      end

    crops =
      for {label, {tw, th}} <- @cropped, width >= tw and height >= th do
        {to_string(label), focal_window(width, height, focal, {tw, th}), {tw, th}}
      end

    full =
      for format <- plan_alternates(source),
          do: planned("full.#{format}", nil, {width, height}, format)

    variants =
      Enum.flat_map(responsive ++ crops, fn {label, crop, dims} ->
        [
          planned(label, crop, dims, source)
          | for(
              format <- plan_alternates(source),
              do: planned("#{label}.#{format}", crop, dims, format)
            )
        ]
      end)

    variants ++ full
  end

  @doc """
  The `{width, height}` of the image at `path`, under the same pixel cap
  `process/3` applies — the header is read, the pixels are not decoded.
  """
  @spec dimensions(Path.t()) :: {:ok, {pos_integer(), pos_integer()}} | {:error, term()}
  def dimensions(path) do
    with {:ok, image} <- Image.open(path),
         :ok <- within_pixel_limit(image) do
      {:ok, {Image.width(image), Image.height(image)}}
    else
      {:error, reason} -> {:error, interrupted(reason)}
    end
  rescue
    e -> {:error, {:interrupted, e}}
  end

  defp plan_alternates(:gif), do: []
  defp plan_alternates(source), do: Enum.reject(variant_formats(), &(&1 == source))

  defp planned(label, crop, {w, h}, format),
    do: %{
      label: label,
      width: w,
      height: h,
      crop: crop,
      format: format,
      content_type: content_type(format)
    }

  @doc """
  Applies a geometric edit to the (validated) image at `path`, writing the
  result to a temp file with extension `ext`. Returns the temp path and the
  resulting dimensions; the caller owns the temp file. Metadata is stripped
  on the way out, like every other write in this module.
  """
  # `tmp` is server-built (System.tmp_dir! + a UUID), never user input — the
  # File.rm traversal warning is a false positive (same as strip_metadata/2).
  # sobelow_skip ["Traversal.FileModule"]
  @spec transform(
          Path.t(),
          String.t(),
          :rotate_left | :rotate_right | :flip_horizontal | :flip_vertical
        ) ::
          {:ok, %{path: Path.t(), width: pos_integer, height: pos_integer}} | {:error, term}
  def transform(path, ext, op)
      when op in [:rotate_left, :rotate_right, :flip_horizontal, :flip_vertical] do
    tmp = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}-edit#{ext}")

    with {:ok, image} <- Image.open(path),
         {:ok, edited} <- apply_op(image, op),
         {:ok, edited} <- strip(edited),
         {:ok, _} <- Image.write(edited, tmp) do
      {:ok, %{path: tmp, width: Image.width(edited), height: Image.height(edited)}}
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("ImageProcessor.transform failed for #{path}: #{inspect(e)}")
      {:error, e}
  end

  @typedoc """
  One on-the-fly transform — what the pixels need of a
  `KilnCMS.Media.ImageTransform.Plan` (which is passed as is, extra keys and
  all): an optional crop window in source pixels, the exact output size, and
  the encoding.
  """
  @type render_spec :: %{
          optional(atom()) => term(),
          crop: {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()} | nil,
          width: pos_integer(),
          height: pos_integer(),
          format: :jpg | :png | :webp | :avif,
          quality: 1..100 | nil,
          ext: String.t()
        }

  @doc """
  Renders one on-the-fly transform of the original at `path` to a temp file
  (the caller owns it): crop to `spec.crop`, resize to exactly
  `spec.width`×`spec.height`, strip metadata, encode.

  The planner has already refused anything over the pixel cap using the
  recorded dimensions; this re-checks the *decoded header*, because the row is
  editable and the file is what actually gets decompressed. Only the first
  frame is opened — an animated source becomes a still — so the check is per
  frame rather than `within_pixel_limit/1`'s all-frames total.

  `autorotate: false` throughout: the planner's geometry is in the stored
  pixel orientation (`width`/`height` were read that way at upload), and an
  EXIF rotation applied here would swap the axes under it.
  """
  # `tmp` is server-built (System.tmp_dir! + a UUID), never user input — the
  # File.rm traversal warning is a false positive (same as strip_metadata/2).
  # sobelow_skip ["Traversal.FileModule"]
  @spec render(Path.t(), render_spec(), keyword()) ::
          {:ok, %{path: Path.t(), width: pos_integer(), height: pos_integer()}}
          | {:error, term()}
  def render(path, spec, opts \\ []) do
    tmp = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}-transform#{spec.ext}")
    max = Keyword.get(opts, :max_pixels, max_pixels())

    with {:ok, image} <- Image.open(path),
         :ok <- frame_within(image, max),
         {:ok, image} <- crop_window(image, spec.crop),
         {:ok, image} <- resize_exact(image, spec.width, spec.height),
         {:ok, image} <- flatten_for(image, spec.format),
         {:ok, image} <- strip(image),
         {:ok, _} <- Image.write(image, tmp, encode_options(spec)) do
      {:ok, %{path: tmp, width: Image.width(image), height: Image.height(image)}}
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("ImageProcessor.render failed for #{path}: #{inspect(e)}")
      {:error, e}
  end

  defp frame_within(image, max) do
    if Image.width(image) * Image.height(image) <= max,
      do: :ok,
      else: {:error, :too_many_pixels}
  end

  defp crop_window(image, nil), do: {:ok, image}

  # Clamped to the decoded frame, in case the recorded dimensions and the file
  # disagree: a crop past the edge is a libvips error, a slightly smaller
  # window is only a slightly different framing.
  defp crop_window(image, {left, top, width, height}) do
    iw = Image.width(image)
    ih = Image.height(image)
    left = min(left, iw - 1)
    top = min(top, ih - 1)
    Image.crop(image, left, top, min(width, iw - left), min(height, ih - top))
  end

  defp resize_exact(image, width, height) do
    if Image.width(image) == width and Image.height(image) == height,
      do: {:ok, image},
      else: Image.thumbnail(image, "#{width}x#{height}", resize: :force, autorotate: false)
  end

  # JPEG has no alpha channel, and libvips' own conversion flattens onto black.
  # White is what a transparent logo on a web page was drawn against.
  # The option is `:background` (Image 1.0); Image ignores a key it does not
  # know, so the old `:background_color` flattened onto black without an error.
  defp flatten_for(image, :jpg) do
    if Image.has_alpha?(image),
      do: Image.flatten(image, background: :white),
      else: {:ok, image}
  end

  defp flatten_for(image, _format), do: {:ok, image}

  defp encode_options(%{quality: quality}) when is_integer(quality), do: [quality: quality]
  defp encode_options(_spec), do: []

  defp apply_op(image, :rotate_left), do: Image.rotate(image, -90.0)
  defp apply_op(image, :rotate_right), do: Image.rotate(image, 90.0)
  defp apply_op(image, :flip_horizontal), do: Image.flip(image, :horizontal)
  defp apply_op(image, :flip_vertical), do: Image.flip(image, :vertical)

  # Each builder returns `{variants, failed_keys}` (#1036) — `merge_built/1`
  # concatenates both halves across every target the builder attempted, the
  # same shape `build_full/2` already reported for the full-size case.
  defp build_variants(image, src_width, ext) do
    @targets
    |> Enum.filter(fn {_label, target} -> target < src_width end)
    |> Enum.map(fn {label, target} -> thumb(image, label, target, ext) end)
    |> merge_built()
  end

  # Focal-aware crops: a window with the target's aspect ratio, as large as the
  # source allows, centered on the focal point and clamped to the bounds — the
  # subject stays in frame wherever it sits.
  defp build_crops(image, w, h, focal, ext) do
    @cropped
    |> Enum.filter(fn {_label, {tw, th}} -> w >= tw and h >= th end)
    |> Enum.map(fn {label, {tw, th}} ->
      focal_crop(image, w, h, focal, label, {tw, th}, ext)
    end)
    |> merge_built()
  end

  defp merge_built(results) do
    Enum.reduce(results, {[], []}, fn {variants, failed}, {acc_variants, acc_failed} ->
      {acc_variants ++ variants, acc_failed ++ failed}
    end)
  end

  # The window `focal_crop/7` cuts — and `plan/4` describes — for a `{tw, th}`
  # target: the target's aspect ratio, as large as the source allows,
  # centered on the focal point and clamped to the bounds.
  defp focal_window(w, h, focal, {tw, th}) do
    aspect = tw / th

    {crop_w, crop_h} =
      if w / h > aspect,
        do: {round(h * aspect), h},
        else: {w, round(w / aspect)}

    left = clamp(round(focal.x * w - crop_w / 2), 0, w - crop_w)
    top = clamp(round(focal.y * h - crop_h / 2), 0, h - crop_h)
    {left, top, crop_w, crop_h}
  end

  defp focal_crop(image, w, h, focal, label, {tw, th}, ext) do
    {left, top, crop_w, crop_h} = focal_window(w, h, focal, {tw, th})

    with {:ok, cropped} <- Image.crop(image, left, top, crop_w, crop_h),
         {:ok, resized} <- Image.thumbnail(cropped, tw),
         {:ok, resized} <- strip(resized) do
      encodings(resized, label, ext)
    else
      # The crop/resize pipeline itself failing is "this run failing", the same
      # as `build_full/2`'s unreadable-source case — not "will never encode",
      # which is `encodings/3`'s per-format concern. Reporting nothing here
      # keeps the item repairable by a later run instead of freezing it on a
      # transient failure.
      {:error, _reason} = error -> step_failed(error)
    end
  rescue
    error -> step_raised(error)
  end

  # A full-size re-encode, in the ALTERNATE formats only (#473).
  #
  # Without this a `<picture>` silently caps delivered resolution. Per the HTML
  # spec a matching `<source>` *replaces* the `<img>`'s srcset — the `<img>` is
  # never consulted — so a WebP-capable browser would only ever see the
  # generated downscales, whose widest is 1024w. A 1600px original would render
  # from `medium.webp`, and an original under 1024px (which produces no `medium`
  # at all) from the 400w thumb, upscaled. Every content image would quietly get
  # worse on exactly the browsers this feature exists to serve.
  #
  # There is deliberately no source-format `full`: that is the original, which
  # `Presentation.srcset/1` already appends.
  defp build_full(image, ext) do
    source = source_format(ext)

    # Stripped for the same reason `thumb/4` and `focal_crop/7` strip (#215/#919):
    # this is the one write path that encodes straight from the OPENED SOURCE
    # rather than from a `thumbnail/2` result, so it is the most likely of the
    # three to be handed an un-stripped original — a pre-#215 upload, or one
    # where `MediaLive.stripped_source/2` fell back to `{path, false}`. Without
    # it, `mix kiln.media.regenerate_variants` published a full-resolution
    # `full.webp` carrying the original's GPS/EXIF, referenced from the
    # `<source srcset>` of every page showing that image.
    case strip(image) do
      {:ok, stripped} -> alternates(stripped, source)
      # Unreadable is not "will never encode" — it is this run failing. Report no
      # failures so the item stays repairable by a later run.
      {:error, _reason} = error -> step_failed(error)
    end
  rescue
    error -> step_raised(error)
  end

  defp alternates(_image, :gif), do: {[], []}

  defp alternates(image, source) do
    variant_formats()
    |> Enum.reject(&(&1 == source))
    |> Enum.map(fn format ->
      {extension, _type} = Map.fetch!(@format_info, format)
      key = "full.#{format}"
      {key, write(image, key, format, extension)}
    end)
    |> split_written()
  end

  # Shared by `alternates/2` and `encodings/3`: pair each write's own key with
  # its result, then split into the written variants and the keys that
  # weren't (#1036) — a `:refused` from `write/4` is a real per-format encode
  # failure, not a hole to silently drop. `{:interrupted, reason}` takes the
  # place of a key: `process/3` then fails the whole run.
  defp split_written(keyed) do
    keyed
    |> Enum.split_with(fn {_key, written} -> is_map(written) end)
    |> then(fn {ok, failed} ->
      {Enum.map(ok, &elem(&1, 1)),
       Enum.map(failed, fn
         {key, :refused} -> key
         {_key, {:interrupted, _reason} = interrupted} -> interrupted
       end)}
    end)
  end

  defp clamp(value, low, high), do: value |> max(low) |> min(high)

  defp thumb(image, label, target, ext) do
    with {:ok, resized} <- Image.thumbnail(image, target),
         # Defense-in-depth: strip metadata on variants too, so they never carry
         # EXIF/GPS even if a future caller processes an un-stripped original (#215).
         {:ok, resized} <- strip(resized) do
      encodings(resized, label, ext)
    else
      # Same reasoning as `focal_crop/7`'s else clause: a resize/strip failure
      # is this run failing, not a permanent per-format verdict.
      {:error, _reason} = error -> step_failed(error)
    end
  rescue
    error -> step_raised(error)
  end

  # Write one already-resized image in the source format and in every configured
  # alternate (#473).
  #
  # The source format is always written and always keyed by the bare label: it
  # is the `<img src>` fallback, and every stored `variants` map that predates
  # this — plus every `srcset` built from one — is keyed that way. Alternates
  # take a `"<label>.<format>"` key so one map key still names one file.
  #
  # A source format that is *also* a configured alternate (a WebP upload with
  # WebP variants) is written once, under the bare label: two identical files
  # under two keys would double storage and put the same bytes in a `<picture>`
  # twice.
  #
  # Animated sources are the exception: `process/3` opens a single page, so a
  # GIF's variants are already flattened stills. Transcoding those to WebP would
  # spend encoder time producing a *second* still of an image whose animation is
  # the point, so alternates are skipped and the source-format variant stands.
  defp encodings(image, label, ext) do
    source = source_format(ext)

    alternates =
      if source == :gif, do: [], else: Enum.reject(variant_formats(), &(&1 == source))

    [{source, to_string(label), ext} | Enum.map(alternates, &alternate(&1, label))]
    |> Enum.map(fn {format, key, extension} -> {key, write(image, key, format, extension)} end)
    |> split_written()
  end

  defp alternate(format, label) do
    {extension, _content_type} = Map.fetch!(@format_info, format)
    {format, "#{label}.#{format}", extension}
  end

  # The name is one `KilnCMS.Media.DeriveSweepWorker` cleans up after a killed
  # job.
  defp write(image, key, format, ext) do
    tmp = Path.join(System.tmp_dir!(), "kiln-encode-#{Ecto.UUID.generate()}#{ext}")
    write_to(tmp, image, key, format, ext)
  end

  # `tmp` is server-built (System.tmp_dir! + a UUID), never user input — the
  # File.rm traversal warning is a false positive (as in strip_metadata/2).
  # sobelow_skip ["Traversal.FileModule"]
  defp write_to(tmp, image, key, format, ext) do
    case writer().(image, tmp, quality: quality(format)) do
      {:ok, _} ->
        %{
          label: key,
          path: tmp,
          width: Image.width(image),
          height: Image.height(image),
          format: format,
          content_type: content_type(format),
          ext: ext
        }

      {:error, reason} ->
        # One format failing (no AVIF encoder in this libvips build, say) must
        # not cost the others — including the source-format fallback. Logged,
        # because the silent version of this is "the library lost its variants
        # and nobody knows why".
        Logger.warning("ImageProcessor could not write #{key} as #{format}: #{inspect(reason)}")
        File.rm(tmp)
        if may_pass?(reason), do: {:interrupted, reason}, else: :refused
    end
  rescue
    error ->
      Logger.warning("ImageProcessor could not write #{key} as #{format}: #{inspect(error)}")
      File.rm(tmp)
      {:interrupted, error}
  end

  # Replaced in tests: a full disk can't be arranged portably.
  defp writer do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:writer, &Image.write/3)
  end

  defp content_type(format) do
    {_ext, content_type} = Map.fetch!(@format_info, format)
    content_type
  end

  @doc """
  The alternate formats a full-size re-encode would write for a source of this
  content type — every configured variant format except the source's own.

  Public so `KilnCMS.Media.Regeneration` can answer "would a run add anything to
  this item?" without re-deriving the rule (#919). Empty for an animated source:
  a GIF gets no alternates by design, since its variants are flattened stills.

  This is the same set `build_full/2` writes, expressed once, so the two cannot
  disagree about whether an item with no variants is already up to date.
  """
  @spec full_alternates(String.t() | nil) :: [atom()]
  def full_alternates("image/gif"), do: []

  def full_alternates(content_type) do
    source =
      Enum.find_value(@format_info, :jpg, fn {format, {_ext, type}} ->
        if type == content_type, do: format
      end)

    Enum.reject(variant_formats(), &(&1 == source))
  end

  # The format a source extension names, for deduping against the alternates.
  # `.jpeg` and `.jpg` are the same encoder.
  defp source_format(ext) do
    case String.downcase(ext) do
      e when e in [".jpg", ".jpeg"] -> :jpg
      ".png" -> :png
      ".webp" -> :webp
      ".avif" -> :avif
      ".gif" -> :gif
      _other -> :jpg
    end
  end
end
