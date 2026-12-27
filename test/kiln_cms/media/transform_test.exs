defmodule KilnCMS.Media.TransformTest do
  @moduledoc """
  In-admin image editing (`KilnCMS.Media.Transform`): rotate/flip writes an
  edited original under a NEW key (the previous file survives for published
  snapshots), updates the item's dimensions and geometry-transformed focal
  point, and re-enqueues variant generation; `set_focal_point/4` clamps and
  regenerates the focal-aware crops.
  """
  # async: false — points Storage.Local at a temp dir via the global app env.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.CMS
  alias KilnCMS.Media.Transform
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  import ExUnit.CaptureLog

  setup do
    root = Path.join(System.tmp_dir!(), "kiln_edit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: root, base_url: "/uploads")

    on_exit(fn ->
      File.rm_rf!(root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root}
  end

  defp stored_png(width, height) do
    src = Path.join(System.tmp_dir!(), "tf-src-#{System.unique_integer([:positive])}.png")
    {:ok, image} = Image.new(width, height, color: :green)
    {:ok, _} = Image.write(image, src)
    key = "orig-#{System.unique_integer([:positive])}.png"
    {:ok, ^key} = Storage.store(key, src)
    File.rm(src)
    key
  end

  defp media_item(key, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.CMS.MediaItem,
      Map.merge(
        %{
          filename: "orig.png",
          url: "/uploads/#{key}",
          storage_key: key,
          width: 1200,
          height: 800
        },
        attrs
      )
    )
  end

  test "rotate writes a new original, swaps dimensions, and keeps the old file" do
    key = stored_png(1200, 800)
    item = media_item(key, %{focal_x: 0.25, focal_y: 0.5})

    assert {:ok, updated} = Transform.apply(item, :rotate_right, authorize?: false)

    # New key + URL, swapped dimensions.
    refute updated.storage_key == key
    assert updated.url == "/uploads/#{updated.storage_key}"
    assert updated.width == 800
    assert updated.height == 1200

    # The focal point rode the rotation: (0.25, 0.5) → (0.5, 0.25).
    assert_in_delta updated.focal_x, 0.5, 0.001
    assert_in_delta updated.focal_y, 0.25, 0.001

    # The previous original still exists (published snapshots reference it),
    # and the edited copy is fetchable.
    assert {:ok, _old} = Storage.fetch(key)
    assert {:ok, _new} = Storage.fetch(updated.storage_key)

    # Variant regeneration is queued for the edited original, under the item's
    # own site (#1658) — a job without `org_id` used to be a silent no-op under
    # strict tenancy.
    assert_enqueued(
      worker: KilnCMS.Media.VariantWorker,
      args: %{media_item_id: item.id, org_id: item.org_id}
    )
  end

  test "flips keep dimensions and mirror the focal point" do
    key = stored_png(600, 600)
    item = media_item(key, %{width: 600, height: 600, focal_x: 0.2, focal_y: 0.3})

    assert {:ok, updated} = Transform.apply(item, :flip_horizontal, authorize?: false)

    assert updated.width == 600
    assert updated.height == 600
    assert_in_delta updated.focal_x, 0.8, 0.001
    assert_in_delta updated.focal_y, 0.3, 0.001
  end

  test "set_focal_point clamps and re-enqueues variants" do
    key = stored_png(1200, 800)
    item = media_item(key)

    assert {:ok, updated} = Transform.set_focal_point(item, 1.7, -0.2, authorize?: false)

    assert updated.focal_x == 1.0
    assert updated.focal_y == 0.0

    assert_enqueued(
      worker: KilnCMS.Media.VariantWorker,
      args: %{media_item_id: item.id, org_id: item.org_id}
    )
  end

  test "the regenerated card crop follows the stored focal point" do
    key = stored_png(1200, 800)
    item = media_item(key, %{focal_x: 0.1, focal_y: 0.1})

    # Run the worker inline: variants (incl. the focal-aware card) generate.
    assert :ok =
             perform_job(KilnCMS.Media.VariantWorker, %{
               "media_item_id" => item.id,
               "org_id" => item.org_id
             })

    reloaded = CMS.get_media_item!(item.id, authorize?: false)
    assert %{"card" => %{"width" => 800, "height" => 450}} = reloaded.variants
  end

  test "a missing original is a graceful error" do
    item = media_item("does-not-exist.png")
    assert {:error, _} = Transform.apply(item, :rotate_left, authorize?: false)
  end

  # #3900: the edited copy is stored before the item is written, so a refused
  # write used to leave a file no row names.
  describe "an edit of an item someone trashed meanwhile" do
    setup do
      key = stored_png(120, 80)
      held = media_item(key)
      CMS.destroy_media_item!(held, authorize?: false)
      %{held: held, key: key}
    end

    test "is refused and leaves only the original", %{held: held, key: key, root: root} do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
               Transform.apply(held, :rotate_right, authorize?: false)

      assert File.ls!(root) == [key]
      refute_enqueued(worker: KilnCMS.Media.VariantWorker)
    end

    test "keeps the refusal, and logs the file, when the store won't delete it",
         %{held: held, key: key, root: root} do
      HookedStorage.install(%{delete: {:error, :store_down}})

      log =
        capture_log(fn ->
          assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
                   Transform.apply(held, :rotate_right, authorize?: false)
        end)

      assert [left] = File.ls!(root) -- [key]
      assert log =~ left
      assert log =~ held.id
      assert log =~ "store_down"
    end
  end

  test "an edit the policies refuse leaves only the original", %{root: root} do
    key = stored_png(120, 80)

    assert {:error, %Ash.Error.Forbidden{}} =
             Transform.apply(media_item(key), :rotate_right, actor: nil)

    assert File.ls!(root) == [key]
  end

  test "moving the focal point through :update_metadata re-derives under the item's org (#1658)" do
    item = media_item(stored_png(1200, 800), %{content_type: "image/png"})

    CMS.update_media_item_metadata!(item, %{focal_x: 0.1, focal_y: 0.9}, authorize?: false)

    assert_enqueued(
      worker: KilnCMS.Media.VariantWorker,
      args: %{media_item_id: item.id, org_id: item.org_id}
    )
  end

  test "the job an edit enqueues produces variants when it runs (#1658)" do
    # End to end through the enqueued args, not a hand-built job: the editor's
    # job must carry the org the worker now requires, or it is cancelled.
    item = media_item(stored_png(1200, 800))

    assert {:ok, _updated} = Transform.apply(item, :flip_vertical, authorize?: false)

    assert [%Oban.Job{args: args}] = all_enqueued(worker: KilnCMS.Media.VariantWorker)
    assert args["org_id"] == item.org_id
    assert :ok = perform_job(KilnCMS.Media.VariantWorker, args)

    assert %{"thumb" => _} = CMS.get_media_item!(item.id, authorize?: false).variants
  end
end
