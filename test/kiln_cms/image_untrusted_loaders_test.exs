defmodule KilnCMS.ImageUntrustedLoadersTest do
  @moduledoc false
  # `KilnCMS.Application.start/2` blocks libvips' untrusted (unfuzzed) loaders
  # for the whole VM. The suite runs inside that started application, so these
  # tests see exactly what a running instance does.
  use ExUnit.Case, async: true

  alias KilnCMS.ImageProcessor

  setup do
    dir = Path.join(System.tmp_dir!(), "untrusted-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "libvips reports its untrusted loaders as blocked" do
    blocked = Vix.Vips.blocked_operations()

    for loader <- ~w(svgload svgload_buffer svgload_source vipsload csvload) do
      assert loader in blocked, "#{loader} is not blocked"
    end
  end

  test "an SVG never reaches the SVG loader", %{dir: dir} do
    path = Path.join(dir, "probe.svg")

    File.write!(path, """
    <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
      <rect width="10" height="10" fill="red"/>
    </svg>
    """)

    assert {:error, _} = Image.open(path)
    assert {:error, _} = ImageProcessor.validate_upload(path)
  end

  describe "every format Kiln accepts still loads" do
    for {suffix, ext, type} <- [
          {".jpg", ".jpg", "image/jpeg"},
          {".png", ".png", "image/png"},
          {".webp", ".webp", "image/webp"},
          {".gif", ".gif", "image/gif"}
        ] do
      test "#{type}", %{dir: dir} do
        path = Path.join(dir, "upload" <> unquote(suffix))
        {:ok, image} = Image.new(64, 48, color: :blue)
        {:ok, _} = Image.write(image, path)

        assert {:ok, %{ext: unquote(ext), content_type: unquote(type)}} =
                 ImageProcessor.validate_upload(path)
      end
    end

    test "an animated GIF loads with all its frames", %{dir: dir} do
      path = Path.join(dir, "animated.gif")
      {:ok, red} = Image.new(32, 32, color: :red)
      {:ok, green} = Image.new(32, 32, color: :green)
      {:ok, strip} = Vix.Vips.Operation.arrayjoin([red, green], across: 1)
      {:ok, strip} = Image.mutate(strip, &Vix.Vips.MutableImage.set(&1, "page-height", :gint, 32))
      {:ok, _} = Image.write(strip, path)

      assert {:ok, %{content_type: "image/gif"}} = ImageProcessor.validate_upload(path)
      assert {:ok, frames} = Image.open(path, pages: :all)
      assert {:ok, 2} = Vix.Vips.Image.header_value(frames, "n-pages")
    end
  end
end
