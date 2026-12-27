defmodule KilnCMS.Media.VariantWorkerTest do
  @moduledoc """
  The background worker re-fetches the stored original (`Storage.fetch/1`),
  generates + stores responsive variants, writes the dimensions/variant map back
  onto the MediaItem, and broadcasts so the library can refresh.
  """
  # async: false — points Storage.Local at a temp dir via the global app env.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.CMS
  alias KilnCMS.Media.VariantWorker
  alias KilnCMS.Storage

  setup do
    root = Path.join(System.tmp_dir!(), "kiln_variants_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

    on_exit(fn ->
      File.rm_rf!(root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root}
  end

  # Write `content` to a temp file, store it under a fresh key, return the key.
  defp store(write_fun, ext) do
    src = Path.join(System.tmp_dir!(), "vw-src-#{System.unique_integer([:positive])}#{ext}")
    write_fun.(src)
    key = "orig-#{System.unique_integer([:positive])}#{ext}"
    {:ok, ^key} = Storage.store(key, src)
    File.rm(src)
    key
  end

  defp store_png(width, height) do
    store(
      fn path ->
        {:ok, image} = Image.new(width, height, color: :green)
        {:ok, _} = Image.write(image, path)
      end,
      ".png"
    )
  end

  defp media_item(key) do
    Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
      filename: "orig.png",
      url: "/uploads/#{key}",
      storage_key: key
    })
  end

  # Args as every enqueue site builds them: the item's own org (#1658).
  defp job(item), do: %{media_item_id: item.id, org_id: item.org_id}
  defp org_id, do: KilnCMS.Accounts.default_org_id()

  test "fetches the original, stores variants, writes dimensions, broadcasts", %{root: root} do
    item = media_item(store_png(1200, 800))
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, VariantWorker.topic())

    assert :ok = perform_job(VariantWorker, job(item))

    reloaded = CMS.get_media_item!(item.id, authorize?: false)
    assert reloaded.width == 1200
    assert reloaded.height == 800

    # Both responsive targets (400, 1024) are smaller than the 1200px source.
    assert %{"thumb" => thumb, "medium" => medium} = reloaded.variants
    assert thumb["width"] == 400
    assert medium["width"] == 1024
    assert File.exists?(Path.join(root, thumb["key"]))
    assert File.exists?(Path.join(root, medium["key"]))

    assert_receive {:media_processed, processed_id}, 2_000
    assert processed_id == item.id
  end

  test "writes each variant in the source format and every alternate (#473)", %{root: root} do
    item = media_item(store_png(1200, 800))

    assert :ok = perform_job(VariantWorker, job(item))

    variants = CMS.get_media_item!(item.id, authorize?: false).variants

    assert variants["thumb"]["content_type"] == "image/png"
    assert variants["thumb.webp"]["content_type"] == "image/webp"
    assert File.exists?(Path.join(root, variants["thumb.webp"]["key"]))

    # The full-size alternate is what lets a `<picture>` offer this image at its
    # own width — a matching `<source>` replaces the `<img>`'s srcset outright.
    assert variants["full.webp"]["width"] == 1200
  end

  # Regeneration is a documented, encouraged operation, so each run replacing
  # the map wholesale would otherwise orphan the previous blobs permanently —
  # no purge, trash or task reads anything but the *current* map.
  test "re-running reclaims the storage the previous variants held", %{root: root} do
    item = media_item(store_png(1200, 800))

    assert :ok = perform_job(VariantWorker, job(item))
    first = CMS.get_media_item!(item.id, authorize?: false).variants
    old_keys = first |> Map.values() |> Enum.map(& &1["key"])
    assert old_keys != []

    assert :ok = perform_job(VariantWorker, job(item))
    second = CMS.get_media_item!(item.id, authorize?: false).variants
    new_keys = second |> Map.values() |> Enum.map(& &1["key"])

    # Fresh keys, and the superseded blobs are gone rather than orphaned.
    assert MapSet.disjoint?(MapSet.new(old_keys), MapSet.new(new_keys))
    refute Enum.any?(old_keys, &File.exists?(Path.join(root, &1)))
    assert Enum.all?(new_keys, &File.exists?(Path.join(root, &1)))
  end

  # An encoder that rejects a misconfigured quality fails every write, and
  # persisting that result would empty the library one item at a time — and,
  # with the reclaim above, delete the blobs too.
  test "a run that produces nothing keeps the existing variants" do
    # A 150px source is narrower than every responsive target and every crop
    # box, so with no alternates configured the run writes nothing at all —
    # the same shape an encoder rejecting a bad quality produces.
    Application.put_env(:kiln_cms, :image_variants, formats: [])
    on_exit(fn -> Application.delete_env(:kiln_cms, :image_variants) end)

    key = store_png(150, 100)
    stale = %{"key" => "old", "url" => "/uploads/old", "width" => 400, "height" => 267}

    item =
      Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
        filename: "orig.png",
        url: "/uploads/#{key}",
        storage_key: key,
        variants: %{"thumb" => stale}
      })

    assert :ok = perform_job(VariantWorker, job(item))

    assert CMS.get_media_item!(item.id, authorize?: false).variants == %{"thumb" => stale}
  end

  test "an item that legitimately has no variants stays empty" do
    Application.put_env(:kiln_cms, :image_variants, formats: [])
    on_exit(fn -> Application.delete_env(:kiln_cms, :image_variants) end)

    small = media_item(store_png(150, 100))

    assert :ok = perform_job(VariantWorker, job(small))

    reloaded = CMS.get_media_item!(small.id, authorize?: false)
    assert reloaded.variants == %{}
    # …and the run still recorded the intrinsic dimensions.
    assert reloaded.width == 150
  end

  test "is a graceful no-op for a non-raster original" do
    item = media_item(store(&File.write!(&1, "not an image"), ".txt"))

    assert :ok = perform_job(VariantWorker, job(item))

    reloaded = CMS.get_media_item!(item.id, authorize?: false)
    assert reloaded.width == nil
    assert reloaded.variants == %{}
  end

  describe "the job's org (#1658)" do
    import ExUnit.CaptureLog

    test "a job without org_id is cancelled with a logged error and touches nothing" do
      item = media_item(store_png(1200, 800))

      log =
        capture_log(fn ->
          assert {:cancel, "job has no org_id"} =
                   perform_job(VariantWorker, %{media_item_id: item.id})
        end)

      assert log =~ "[error]"
      assert log =~ "KilnCMS.Media.VariantWorker"
      assert log =~ item.id
      assert CMS.get_media_item!(item.id, authorize?: false).variants == %{}
    end

    test "a present org_id scopes the read: another site's job touches nothing" do
      item = media_item(store_png(1200, 800))

      other =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "other",
          slug: "other-#{System.unique_integer([:positive])}",
          status: :active
        })

      assert :ok = perform_job(VariantWorker, %{media_item_id: item.id, org_id: other.id})
      assert CMS.get_media_item!(item.id, authorize?: false).variants == %{}
    end
  end

  test "discards the job when the MediaItem is gone" do
    assert :ok =
             perform_job(VariantWorker, %{media_item_id: Ecto.UUID.generate(), org_id: org_id()})
  end

  test "is a no-op when the stored original is missing" do
    # MediaItem points at a key that was never stored, in a store that holds
    # another item's file (an empty one reads as a volume not mounted).
    store(&File.write!(&1, "other"), ".png")
    item = media_item("orig-#{System.unique_integer([:positive])}.png")

    assert :ok = perform_job(VariantWorker, job(item))
    assert CMS.get_media_item!(item.id, authorize?: false).variants == %{}
  end

  # #3066: only an original that is definitely missing completes the job,
  # whatever store holds it. A read that merely failed is retried, or the row
  # keeps no dimensions or variants until someone regenerates the library.
  describe "reading the original" do
    alias KilnCMS.Test.HookedStorage

    test "a transient read error from the operator's store fails the job for a retry" do
      item = media_item(store_png(1200, 800))
      HookedStorage.install(%{fetch: {:error, :timeout}})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :timeout} = perform_job(VariantWorker, job(item))
        end)

      assert log =~ "will retry"

      reloaded = CMS.get_media_item!(item.id, authorize?: false)
      assert reloaded.variants == %{}
      assert reloaded.width == nil
    end

    # A gated image's original is private: nothing at its public key to
    # derive from, and public variants of it would leak it. The job reads
    # nothing, so a public read refused for the missing key (S3's 403 without
    # ListBucket) can't make it retry.
    test "a gated image completes without reading anything" do
      item =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "members.png",
          url: "/uploads/gated.png",
          storage_key: "gated-#{System.unique_integer([:positive])}.png",
          audience: :member
        })

      test = self()
      HookedStorage.install(%{fetch: fn key -> send(test, {:fetched, key}) end})

      assert :ok = perform_job(VariantWorker, job(item))

      refute_received {:fetched, _key}
      assert CMS.get_media_item!(item.id, authorize?: false).variants == %{}
    end

    test "an object store's NoSuchKey, or a :not_found, completes the job" do
      gone = {:http_error, 404, %{status_code: 404, body: "<Code>NoSuchKey</Code>"}}

      for reason <- [gone, :not_found] do
        item = media_item(store_png(1200, 800))
        HookedStorage.install(%{fetch: {:error, reason}})

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert :ok = perform_job(VariantWorker, job(item))
          end)

        assert log =~ "nothing to derive"
        assert CMS.get_media_item!(item.id, authorize?: false).variants == %{}
      end
    end
  end
end
