defmodule KilnCMS.Demo.BlobsTest do
  @moduledoc """
  Media blobs across a demo reset (`docs/demo-mode.md`): nothing a visitor does
  deletes a file, and the reset deletes only the demo's own files — never one
  the golden snapshot references.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Demo.Blobs
  alias KilnCMS.Storage

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_demo_blobs_#{System.unique_integer([:positive])}")
    public = Path.join(base, "public")
    private = Path.join(base, "private")
    Enum.each([public, private], &File.mkdir_p!/1)

    restore = [
      {KilnCMS.Storage, Application.get_env(:kiln_cms, KilnCMS.Storage)},
      {KilnCMS.Storage.Local, Application.get_env(:kiln_cms, KilnCMS.Storage.Local)},
      {KilnCMS.Demo, Application.get_env(:kiln_cms, KilnCMS.Demo)}
    ]

    Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.Local)
    Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: public, private_root: private)

    Application.put_env(:kiln_cms, KilnCMS.Demo,
      enabled: true,
      golden_path: Path.join([base, "demo", "golden.dump"])
    )

    on_exit(fn ->
      Enum.each(restore, fn
        {key, nil} -> Application.delete_env(:kiln_cms, key)
        {key, value} -> Application.put_env(:kiln_cms, key, value)
      end)

      File.rm_rf!(base)
    end)

    %{public: public, private: private}
  end

  defp put!(dir, key), do: File.write!(Path.join(dir, key), "bytes of #{key}")
  defp files(dir), do: dir |> File.ls!() |> Enum.sort()

  describe "Storage in demo mode" do
    test "a delete keeps the file and records the key for the reset", %{public: public} do
      put!(public, "golden-hero.jpg")

      assert Storage.delete("golden-hero.jpg") == :ok
      assert Storage.delete_private("quarantined.mp4") == :ok

      assert files(public) == ["golden-hero.jpg"]
      assert File.read!(Blobs.log_path()) == "golden-hero.jpg\nquarantined.mp4\n"
    end

    test "outside demo mode a delete deletes, and nothing is recorded", %{public: public} do
      Application.put_env(:kiln_cms, KilnCMS.Demo, enabled: false)
      put!(public, "upload.jpg")

      assert Storage.delete("upload.jpg") == :ok

      assert files(public) == []
      refute File.exists?(Blobs.log_path())
    end
  end

  describe "reap/2" do
    test "deletes what the demo created and nothing the golden state references",
         %{public: public, private: private} do
      # golden.jpg          — referenced before and after: kept
      # golden-purged.jpg   — a visitor purged a golden image: deferred, but golden
      # visitor.jpg         — a visitor's upload, still referenced at reset time
      # rotated-old.jpg     — an old variant a visitor's rotate replaced: deferred
      # quarantined.mp4     — a private upload whose row was purged: deferred
      Enum.each(~w(golden.jpg golden-purged.jpg visitor.jpg rotated-old.jpg), &put!(public, &1))
      put!(private, "quarantined.mp4")
      Enum.each(~w(golden-purged.jpg rotated-old.jpg quarantined.mp4), &Blobs.defer/1)

      dirty = MapSet.new(~w(golden.jpg visitor.jpg))
      golden = MapSet.new(~w(golden.jpg golden-purged.jpg))

      assert Blobs.reap(dirty, golden) == %{deleted: 3, failed: 0}

      assert files(public) == ["golden-purged.jpg", "golden.jpg"]
      assert files(private) == []
      refute File.exists?(Blobs.log_path())
    end

    test "with nothing to do, does nothing" do
      assert Blobs.reap(MapSet.new(), MapSet.new()) == %{deleted: 0, failed: 0}
    end
  end

  describe "referenced_keys/0" do
    test "names every original and derived file, trashed rows included" do
      Ash.Seed.seed!(MediaItem, %{
        filename: "a.png",
        url: "/uploads/orig-a.png",
        storage_key: "orig-a.png",
        variants: %{
          "small" => %{"key" => "small-a.webp", "url" => "/uploads/small-a.webp"},
          "poster" => %{"key" => "poster-a.jpg"},
          "odd" => "not-an-object"
        }
      })

      # An external item: no key of its own, and a variant without one.
      Ash.Seed.seed!(MediaItem, %{
        filename: "b.png",
        url: "https://images.example/b.png",
        variants: %{"card" => %{"url" => "https://images.example/b-card.png"}}
      })

      # In the trash: its file is still referenced — a restore from trash needs it.
      Ash.Seed.seed!(MediaItem, %{
        filename: "trashed.png",
        url: "/uploads/trashed.png",
        storage_key: "trashed.png",
        archived_at: DateTime.utc_now()
      })

      # A file of a form entry (part of #2263).
      Ash.Seed.seed!(KilnCMS.CMS.FormFile, %{
        field_name: "cv",
        filename: "cv.pdf",
        content_type: "application/pdf",
        byte_size: 1,
        sha256: "abc",
        storage_key: "form-a.pdf",
        scanned_at: DateTime.utc_now()
      })

      assert Blobs.referenced_keys() ==
               {:ok, ~w(form-a.pdf orig-a.png poster-a.jpg small-a.webp trashed.png)}
    end
  end

  describe "check_files/0" do
    test "names files the database references that the store doesn't have",
         %{public: public, private: private} do
      put!(public, "here.png")
      put!(public, "small-here.webp")
      put!(private, "quarantined.mp4")
      File.write!(Path.join(public, "empty.txt"), "")

      Ash.Seed.seed!(MediaItem, %{
        filename: "here.png",
        url: "/uploads/here.png",
        storage_key: "here.png",
        variants: %{
          "small" => %{"key" => "small-here.webp"},
          "card" => %{"key" => "card-gone.webp"}
        }
      })

      Ash.Seed.seed!(MediaItem, %{
        filename: "gone.png",
        url: "/uploads/gone.png",
        storage_key: "gone.png"
      })

      # On the private side only, as a quarantined upload is.
      Ash.Seed.seed!(MediaItem, %{
        filename: "quarantined.mp4",
        url: "/uploads/quarantined.mp4",
        storage_key: "quarantined.mp4"
      })

      # An empty file is there, not missing.
      Ash.Seed.seed!(MediaItem, %{
        filename: "empty.txt",
        url: "/uploads/empty.txt",
        storage_key: "empty.txt"
      })

      # In an image backend: its file was never in this store, so it isn't checked.
      Ash.Seed.seed!(MediaItem, %{
        filename: "remote.png",
        url: "https://images.example/remote.png",
        storage_key: "remote-key",
        image_backend: "cloudinary"
      })

      assert Blobs.check_files() ==
               {:ok, %{missing: ~w(card-gone.webp gone.png), unchecked: []}}
    end

    test "a store that refuses to say is reported by its status" do
      Ash.Seed.seed!(MediaItem, %{
        filename: "a.png",
        url: "/uploads/a.png",
        storage_key: "a.png"
      })

      KilnCMS.Test.HookedStorage.install(%{
        fetch_range: {:error, {:http_error, 403, %{status_code: 403, body: "S3NTINEL"}}}
      })

      assert Blobs.check_files() ==
               {:ok, %{missing: [], unchecked: [{"a.png", {:http_error, 403}}]}}
    end

    test "with no media, nothing is missing" do
      assert Blobs.check_files() == {:ok, %{missing: [], unchecked: []}}
    end
  end
end
