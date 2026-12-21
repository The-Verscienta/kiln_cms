defmodule KilnCMS.ImageProcessorTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias KilnCMS.ImageProcessor

  setup do
    path = Path.join(System.tmp_dir!(), "ip-#{System.unique_integer([:positive])}.png")
    {:ok, image} = Image.new(1200, 800, color: :blue)
    {:ok, _} = Image.write(image, path)
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "reads the intrinsic dimensions", %{path: path} do
    assert {:ok, %{width: 1200, height: 800}} = ImageProcessor.process(path, ".png")
  end

  # #1036: every builder (full-size, responsive, crop) now threads its own
  # write failures back to `process/3`, keyed identically to `variants` —
  # asserted here on the happy path (an empty list, not the OLD `failed_full`
  # key) since forcing a genuine encoder failure needs an out-of-range
  # quality, and `quality/1` clamps to a valid 1..100 (or the default) before
  # it ever reaches `Image.write`, same as the "misconfigured quality" test
  # in KilnCMS.ImageProcessorConfigTest already establishes.
  test "a fully successful run reports no failures, under the new key", %{path: path} do
    assert {:ok, %{failed: [], variants: variants}} = ImageProcessor.process(path, ".png")
    Enum.each(variants, &File.rm(&1.path))
  end

  test "generates downscaled variants and never upscales", %{path: path} do
    {:ok, %{variants: variants}} = ImageProcessor.process(path, ".png")

    # Source is 1200px wide: both targets (400, 1024) are smaller, so both
    # run — plus the focal-aware 16:9 card crop (source covers 800×450). Each
    # is written in the source format (bare label) and in every configured
    # alternate (`<label>.<format>`, WebP by default).
    by_label = Map.new(variants, &{&1.label, &1})

    assert Map.keys(by_label) |> Enum.sort() ==
             [
               "card",
               "card.webp",
               "full.webp",
               "medium",
               "medium.webp",
               "thumb",
               "thumb.webp"
             ]

    assert by_label["thumb"].width == 400
    assert by_label["medium"].width == 1024
    assert by_label["card"].width == 800
    assert by_label["card"].height == 450
    assert File.exists?(by_label["thumb"].path)

    Enum.each(variants, &File.rm(&1.path))
  end

  describe "modern formats (#473)" do
    test "each variant is written in the source format and every alternate", %{path: path} do
      {:ok, %{variants: variants}} = ImageProcessor.process(path, ".png")
      by_label = Map.new(variants, &{&1.label, &1})

      # The bare label is the `<img src>` fallback, in the source's own format.
      assert by_label["thumb"].content_type == "image/png"
      assert by_label["thumb"].ext == ".png"

      # …and the alternate carries the type a `<picture>` `<source>` needs.
      assert by_label["thumb.webp"].content_type == "image/webp"
      assert by_label["thumb.webp"].ext == ".webp"
      assert File.exists?(by_label["thumb.webp"].path)

      # Same pixels, different encoding.
      assert by_label["thumb.webp"].width == by_label["thumb"].width
      assert by_label["thumb.webp"].height == by_label["thumb"].height

      Enum.each(variants, &File.rm(&1.path))
    end

    test "a WebP source is written once, not twice under two keys" do
      path = Path.join(System.tmp_dir!(), "ip-#{System.unique_integer([:positive])}.webp")
      {:ok, image} = Image.new(1200, 800, color: :blue)
      {:ok, _} = Image.write(image, path)
      on_exit(fn -> File.rm(path) end)

      {:ok, %{variants: variants}} = ImageProcessor.process(path, ".webp")
      labels = variants |> Enum.map(& &1.label) |> Enum.sort()

      assert labels == ["card", "medium", "thumb"]
      assert Enum.all?(variants, &(&1.content_type == "image/webp"))

      Enum.each(variants, &File.rm(&1.path))
    end

    # A matching `<source>` REPLACES the `<img>`'s srcset, so without a
    # full-size alternate a WebP-capable browser could never reach a candidate
    # wider than the largest downscale — every image would quietly render
    # smaller than it did before.
    test "a full-size alternate is written so <picture> can reach the original width", %{
      path: path
    } do
      {:ok, %{width: width, variants: variants}} = ImageProcessor.process(path, ".png")
      by_label = Map.new(variants, &{&1.label, &1})

      assert by_label["full.webp"].width == width
      assert by_label["full.webp"].content_type == "image/webp"

      # …and no source-format `full`: that is the original, which
      # `Presentation.srcset/1` already appends.
      refute Map.has_key?(by_label, "full")

      Enum.each(variants, &File.rm(&1.path))
    end

    # The tests that configure `:image_variants` are in
    # KilnCMS.ImageProcessorConfigTest, async: false (#2380).

    test "base_label/1 sees through the format suffix" do
      assert ImageProcessor.base_label("card") == "card"
      assert ImageProcessor.base_label("card.webp") == "card"
      assert ImageProcessor.base_label("card.avif") == "card"
    end

    test "variant_content_type/1 reads the suffix, and is nil for a bare label" do
      assert ImageProcessor.variant_content_type("thumb.webp") == "image/webp"
      assert ImageProcessor.variant_content_type("thumb.avif") == "image/avif"
      assert ImageProcessor.variant_content_type("thumb") == nil
      assert ImageProcessor.variant_content_type("thumb.jxl") == nil
    end
  end

  describe "focal-aware card crop" do
    # An 800×800 image, black except a white square at the very top. A 16:9
    # card crop of a square source keeps the full width and crops vertically —
    # so where the window lands shows up as brightness (the mark in or out).
    defp marked_image do
      path = Path.join(System.tmp_dir!(), "focal-#{System.unique_integer([:positive])}.png")
      {:ok, base} = Image.new(800, 800, color: :black)
      {:ok, mark} = Image.new(120, 120, color: :white)
      {:ok, marked} = Image.compose(base, mark, x: 340, y: 0)
      {:ok, _} = Image.write(marked, path)
      path
    end

    defp average_brightness(path) do
      {:ok, image} = Image.open(path)
      {:ok, [luma | _]} = Image.average(image)
      round(luma)
    end

    test "the crop window follows the focal point (clamped to the bounds)" do
      path = marked_image()
      on_exit(fn -> File.rm(path) end)

      # Focal on the top mark (clamped to the top edge)…
      {:ok, %{variants: focused}} = ImageProcessor.process(path, ".png", %{x: 0.5, y: 0.05})
      # …vs the default center, whose 450px window (175..625) misses the mark.
      {:ok, %{variants: centered}} = ImageProcessor.process(path, ".png", %{x: 0.5, y: 0.5})

      focused_card = Enum.find(focused, &(&1.label == "card"))
      centered_card = Enum.find(centered, &(&1.label == "card"))

      assert average_brightness(focused_card.path) > average_brightness(centered_card.path)
      assert average_brightness(centered_card.path) == 0

      Enum.each(focused ++ centered, &File.rm(&1.path))
    end

    test "no crop when the source is smaller than the target box" do
      small = Path.join(System.tmp_dir!(), "small-#{System.unique_integer([:positive])}.png")
      {:ok, image} = Image.new(600, 400, color: :red)
      {:ok, _} = Image.write(image, small)
      on_exit(fn -> File.rm(small) end)

      {:ok, %{variants: variants}} = ImageProcessor.process(small, ".png")
      refute Enum.any?(variants, &(&1.label == "card"))

      Enum.each(variants, &File.rm(&1.path))
    end

    test "cropped labels are published for srcset exclusion" do
      assert "card" in ImageProcessor.cropped_labels()
    end
  end

  describe "transform/3" do
    test "rotation swaps the dimensions", %{path: path} do
      assert {:ok, %{path: out, width: 800, height: 1200}} =
               ImageProcessor.transform(path, ".png", :rotate_right)

      assert File.exists?(out)
      File.rm(out)
    end

    test "flips keep the dimensions", %{path: path} do
      assert {:ok, %{path: out, width: 1200, height: 800}} =
               ImageProcessor.transform(path, ".png", :flip_horizontal)

      File.rm(out)
    end

    test "returns an error for non-image input" do
      bad = Path.join(System.tmp_dir!(), "bad-#{System.unique_integer([:positive])}.png")
      File.write!(bad, "not an image")
      on_exit(fn -> File.rm(bad) end)

      assert {:error, _} = ImageProcessor.transform(bad, ".png", :rotate_left)
    end
  end

  test "validate_upload/1 accepts a readable raster image", %{path: path} do
    assert {:ok, %{ext: ".png", content_type: "image/png"}} = ImageProcessor.validate_upload(path)
  end

  # The pixel-limit refusal is in KilnCMS.ImageProcessorConfigTest: it lowers
  # `:media` VM-wide, async: false (#2380).

  test "validate_upload/1 derives the extension from bytes, not the filename", %{path: path} do
    # PNG bytes written to a `.svg`-named file: the result must reflect the real
    # format (PNG), so a disguised upload can never be stored with an .svg key.
    evil = Path.join(System.tmp_dir!(), "evil-#{System.unique_integer([:positive])}.svg")
    File.cp!(path, evil)
    on_exit(fn -> File.rm(evil) end)

    assert {:ok, %{ext: ".png", content_type: "image/png"}} = ImageProcessor.validate_upload(evil)
  end

  test "validate_upload/1 rejects a well-formed SVG" do
    svg = Path.join(System.tmp_dir!(), "vector-#{System.unique_integer([:positive])}.svg")

    File.write!(
      svg,
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>)
    )

    on_exit(fn -> File.rm(svg) end)

    assert {:error, _} = ImageProcessor.validate_upload(svg)
  end

  test "validate_upload/1 rejects non-image content" do
    fake = Path.join(System.tmp_dir!(), "fake-#{System.unique_integer([:positive])}.png")
    File.write!(fake, "not an image")
    on_exit(fn -> File.rm(fake) end)

    assert {:error, _} = ImageProcessor.validate_upload(fake)
  end

  test "skips variants wider than the source (no upscaling)" do
    small = Path.join(System.tmp_dir!(), "small-#{System.unique_integer([:positive])}.png")
    {:ok, image} = Image.new(150, 100, color: :red)
    {:ok, _} = Image.write(image, small)

    {:ok, %{width: 150, variants: variants}} = ImageProcessor.process(small, ".png")

    # No downscale and no crop — the source is smaller than every target. The
    # full-size alternate is still written: it is what a `<picture>` `<source>`
    # needs in order to offer this image at its own width in WebP (#473).
    assert Enum.map(variants, & &1.label) == ["full.webp"]
    assert hd(variants).width == 150

    Enum.each(variants, &File.rm(&1.path))
    File.rm(small)
  end

  test "returns an error for non-image files (graceful fallback)" do
    path = Path.join(System.tmp_dir!(), "notimg-#{System.unique_integer([:positive])}.txt")
    File.write!(path, "definitely not an image")

    assert {:error, _} = ImageProcessor.process(path, ".txt")

    File.rm(path)
  end

  describe "strip_metadata/2 (#215)" do
    @artist_field "exif-ifd0-Artist"

    # A JPEG carrying an EXIF Artist tag (stands in for GPS/device metadata).
    defp jpeg_with_exif do
      path = Path.join(System.tmp_dir!(), "exif-#{System.unique_integer([:positive])}.jpg")
      {:ok, image} = Image.new(600, 400, color: :green)

      {:ok, with_exif} =
        Vix.Vips.Image.mutate(image, fn mut ->
          :ok = Vix.Vips.MutableImage.set(mut, @artist_field, :gchararray, "Secret Person")
        end)

      {:ok, _} = Image.write(with_exif, path)
      path
    end

    defp field?(path, field) do
      {:ok, image} = Image.open(path)

      case Vix.Vips.Image.header_value(image, field) do
        {:ok, _value} -> true
        _ -> false
      end
    end

    test "removes EXIF metadata from the re-encoded copy" do
      src = jpeg_with_exif()
      on_exit(fn -> File.rm(src) end)
      # Sanity: the source really does carry the EXIF tag.
      assert field?(src, @artist_field)

      assert {:ok, stripped} = ImageProcessor.strip_metadata(src, ".jpg")
      on_exit(fn -> File.rm(stripped) end)

      # The PII-bearing tag is gone (libvips may regenerate a technical-only
      # exif-data blob on save — resolution/colorspace — but no EXIF Artist/GPS).
      refute field?(stripped, @artist_field)
      refute stripped |> File.read!() |> String.contains?("Secret Person")
      # The pixels survive: same dimensions, still a readable image.
      assert {:ok, %{width: 600, height: 400}} = ImageProcessor.process(stripped, ".jpg")
    end

    # #919. `build_full/2` is the one write path that encodes straight from the
    # OPENED SOURCE rather than from a `thumbnail/2` result, so it is the most
    # likely of the three to be handed an un-stripped original — a pre-#215
    # upload, or one where `MediaLive.stripped_source/2` fell back. It was also
    # the only one not calling `strip/1`, so a regeneration run published a
    # full-resolution alternate carrying the original's EXIF.
    test "a full-size alternate carries no EXIF even from an un-stripped source" do
      src = jpeg_with_exif()
      on_exit(fn -> File.rm(src) end)
      assert field?(src, @artist_field)

      # Processed directly, WITHOUT strip_metadata/2 first — standing in for the
      # un-stripped original the sibling paths' comments say to defend against.
      assert {:ok, %{variants: variants}} = ImageProcessor.process(src, ".jpg")
      on_exit(fn -> Enum.each(variants, &File.rm(&1.path)) end)

      full = Enum.filter(variants, &String.starts_with?(&1.label, "full."))

      # If the ladder ever stops producing one, this test must be re-pointed
      # rather than silently passing over an empty list.
      assert full != [], "expected a full.<format> variant to assert on"

      for %{label: label, path: path} <- full do
        refute field?(path, @artist_field), "#{label} still carries the EXIF Artist tag"
        refute path |> File.read!() |> String.contains?("Secret Person")
      end
    end

    # An animated GIF or WebP opened with `pages: :all` is a tall strip of frames that
    # only `page-height` (and `n-pages`) turn back into frames on save. Removing
    # every header field wrote the strip as ONE still frame N times as tall.
    # WebP keeps EXIF where GIF cannot, so the WebP case is the one that proves
    # the Artist tag still goes.
    for ext <- [".gif", ".webp"] do
      test "keeps an animated #{ext}'s frames, delays and loop while dropping EXIF" do
        ext = unquote(ext)
        src = Path.join(System.tmp_dir!(), "anim-#{System.unique_integer([:positive])}#{ext}")
        on_exit(fn -> File.rm(src) end)

        {:ok, red} = Image.new(32, 32, color: :red)
        {:ok, blue} = Image.new(32, 32, color: :blue)
        {:ok, strip} = Vix.Vips.Operation.arrayjoin([red, blue], across: 1)

        {:ok, animated} =
          Vix.Vips.Image.mutate(strip, fn mut ->
            :ok = Vix.Vips.MutableImage.set(mut, "page-height", :gint, 32)
            :ok = Vix.Vips.MutableImage.set(mut, "delay", :VipsArrayInt, [150, 250])
            :ok = Vix.Vips.MutableImage.set(mut, "loop", :gint, 3)
            :ok = Vix.Vips.MutableImage.set(mut, @artist_field, :gchararray, "Secret Person")
          end)

        {:ok, _} = Image.write(animated, src)
        # Sanity: the WebP source really carries the tag (a GIF has nowhere to).
        if ext == ".webp", do: assert(field?(src, @artist_field))

        assert {:ok, stripped} = ImageProcessor.strip_metadata(src, ext)
        on_exit(fn -> File.rm(stripped) end)

        {:ok, reopened} = Image.open(stripped, pages: :all)
        assert {:ok, 2} = Vix.Vips.Image.header_value(reopened, "n-pages")
        assert {:ok, 32} = Vix.Vips.Image.header_value(reopened, "page-height")
        assert {Image.width(reopened), Image.height(reopened)} == {32, 64}
        assert {:ok, [150, 250]} = Vix.Vips.Image.header_value(reopened, "delay")
        assert {:ok, 3} = Vix.Vips.Image.header_value(reopened, "loop")

        refute Vix.Vips.Image.header_value(reopened, @artist_field) |> elem(0) == :ok
        refute stripped |> File.read!() |> String.contains?("Secret Person")
      end
    end

    test "returns an error for non-image input (caller falls back to original)" do
      bad = Path.join(System.tmp_dir!(), "bad-#{System.unique_integer([:positive])}.jpg")
      File.write!(bad, "not an image")
      on_exit(fn -> File.rm(bad) end)

      assert {:error, _} = ImageProcessor.strip_metadata(bad, ".jpg")
    end
  end

  # libvips has no error codes, so its words are matched. The first is what
  # it said for a full volume.
  test "may_pass?/1 knows a full disk from an encoder's refusal" do
    full =
      "operation build: /tmp/a.webp: unable to open for write\n" <>
        "system error: No space left on device\n/tmp/a.webp: write error"

    assert ImageProcessor.may_pass?(%Image.Error{message: full})
    assert ImageProcessor.may_pass?(full)

    # Its own refusal to allocate, and a message a parallel job took: libvips
    # has one error buffer per process.
    for passing <- [
          "operation build: vips_tracked: out of memory -- size == 256MB",
          "operation build:",
          "operation build: ",
          ""
        ] do
      assert ImageProcessor.may_pass?(passing), inspect(passing)
      error = Image.Error.wrap(passing, operation: :write, path: "/tmp/a.webp")
      assert ImageProcessor.may_pass?(error), inspect(error)
    end

    for refusal <- [
          "operation build: webpsave: image too large",
          "Failed to find load",
          "system error: No such file or directory",
          "a comment that says No space left on device",
          :too_many_pixels
        ] do
      refute ImageProcessor.may_pass?(refusal), inspect(refusal)
    end
  end
end
