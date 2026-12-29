defmodule KilnCMS.Media.DerivedFilesTest do
  @moduledoc """
  A media item's derived files (a video's poster frame, an image's renditions)
  live in public storage, so a row lists them only while it is public, and a
  write that drops a file, or fails after storing one, deletes it. Both hold whichever of the job's
  write and the editor's gate comes first, and however old the record either
  one started from.

  Every test asserts on the row as re-read from the database and on the file
  itself, never on what the write returned.
  """
  # async: false — the storage adapter and its roots are app env, VM-global.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.PostureFixtures, only: [user: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.MigrateMediaStorage
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Media
  alias KilnCMS.Media.{AVStripWorker, AVWorker, VariantWorker}
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_derived_#{System.unique_integer([:positive])}")
    root = Path.join(base, "public")
    private_root = Path.join(base, "private")
    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    Application.put_env(:kiln_cms, Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    on_exit(fn ->
      File.rm_rf!(base)
      Application.delete_env(:kiln_cms, Storage.Local)
    end)

    %{root: root, private_root: private_root}
  end

  defp put!(name, contents) do
    src = Path.join(System.tmp_dir!(), "src_#{System.unique_integer([:positive])}")
    File.write!(src, contents)
    on_exit(fn -> File.rm(src) end)
    key = Storage.generate_key(name)
    {:ok, ^key} = Storage.store(key, src)
    key
  end

  defp video!(attrs \\ %{}) do
    key = attrs[:storage_key] || put!("clip.mp4", "fake mp4 bytes")

    CMS.create_media_item!(
      Map.merge(
        %{
          filename: "clip.mp4",
          content_type: "video/mp4",
          storage_key: key,
          url: Storage.url(key)
        },
        attrs
      ),
      authorize?: false
    )
  end

  defp poster!, do: poster(put!("poster.jpg", "a still frame"))

  defp poster(key),
    do: %{
      "poster" => %{"key" => key, "url" => Storage.url(key), "width" => 64, "height" => 48}
    }

  defp record(item, attrs),
    do: CMS.record_media_processing(item, attrs, actor: Media.system(), tenant: item.org_id)

  defp gate!(item), do: CMS.update_media_item!(item, %{audience: :member}, authorize?: false)
  defp ungate!(item), do: CMS.update_media_item!(item, %{audience: :public}, authorize?: false)
  defp row(item), do: Ash.get!(MediaItem, item.id, authorize?: false)

  defp args(item), do: %{"media_item_id" => item.id, "org_id" => item.org_id}
  defp perform(worker, item), do: worker.perform(%Oban.Job{args: args(item)})

  defp files(root),
    do: root |> Path.join("**") |> Path.wildcard() |> Enum.reject(&File.dir?/1)

  defp public?(root, key), do: File.exists?(Path.join(root, key))

  # Runs `fun` after the first `operation` only: `fun` may store files itself.
  defp after_first(operation, fun) do
    HookedStorage.install(%{
      operation => fn ->
        unless Process.put(:hook_ran, true), do: fun.()
      end
    })
  end

  describe "recording what a job derived" do
    test "a public item lists its poster" do
      item = video!()
      %{"poster" => %{"key" => key}} = poster = poster!()

      assert {:ok, _} = record(item, %{width: 64, variants: poster})

      assert %{width: 64, variants: ^poster} = row(item)
      assert {:ok, "a still frame"} = Storage.fetch(key)
    end

    test "an item gated since it was read gets the measurements and no poster" do
      item = video!()
      gate!(item)

      assert {:ok, written} =
               record(item, %{width: 64, duration_seconds: 1.5, variants: poster!()})

      assert written.audience == :member

      assert %{audience: :member, width: 64, duration_seconds: 1.5, variants: variants} =
               row(item)

      assert variants == %{}
    end

    test "a file the row stops listing is deleted, however old the record written through",
         %{root: root} do
      held = video!()
      %{"poster" => %{"key" => first}} = one = poster!()
      %{"poster" => %{"key" => second}} = two = poster!()

      {:ok, _} = record(held, %{variants: one})
      {:ok, _} = record(held, %{variants: two})

      assert row(held).variants == two
      refute public?(root, first)
      assert public?(root, second)
    end

    test "a write that leaves the variants alone deletes nothing", %{root: root} do
      %{"poster" => %{"key" => key}} = poster = poster!()
      item = video!(%{variants: poster})

      assert {:ok, _} = record(item, %{duration_seconds: 2.0})

      assert row(item).variants == poster
      assert public?(root, key)
    end
  end

  describe "gating" do
    test "from a record loaded before the poster was written", %{root: root} do
      held = video!()
      %{"poster" => %{"key" => key}} = poster = poster!()
      {:ok, _} = record(held, %{variants: poster})
      assert held.variants == %{}

      gate!(held)

      assert %{audience: :member, url: nil, variants: variants} = row(held)
      assert variants == %{}
      refute public?(root, key)
      assert files(root) == []
    end

    test "from a record loaded before the original last moved", %{
      root: root,
      private_root: private_root
    } do
      held = video!()
      held |> gate!() |> ungate!()
      moved = row(held)
      assert moved.storage_key != held.storage_key

      gate!(held)

      gated = row(held)
      assert gated.audience == :member
      assert files(root) == []

      assert private_root |> Path.join(gated.storage_key) |> File.read!() == "fake mp4 bytes"
    end

    test "an item that is already gated leaves its file where it is", %{
      private_root: private_root
    } do
      held = video!()
      gated = gate!(held)

      gate!(held)

      assert row(held).storage_key == gated.storage_key
      assert public?(private_root, gated.storage_key)
    end

    test "a trashed item is refused before any file is copied", %{private_root: private_root} do
      item = video!()
      :ok = CMS.destroy_media_item(item, authorize?: false)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               CMS.update_media_item(item, %{audience: :member}, authorize?: false)

      assert files(private_root) == []
    end

    test "an upload still in quarantine is refused", %{root: root} do
      item = video!(%{quarantined: true})

      assert {:error, error} =
               CMS.update_media_item(item, %{audience: :member}, authorize?: false)

      assert Exception.message(error) =~ "still being processed"
      assert %{audience: :public, storage_key: key} = row(item)
      assert public?(root, key)
    end

    test "making it public again queues a new poster" do
      item = video!(%{variants: poster!()})
      item |> gate!() |> ungate!()

      assert [%{args: %{"media_item_id" => id}}] = all_enqueued(worker: AVWorker)
      assert id == item.id
    end
  end

  describe "a change of audience that fails once its copy is stored" do
    test "keeps no public copy of an item trashed meanwhile", %{
      root: root,
      private_root: private_root
    } do
      gated = gate!(video!())
      assert files(root) == []
      after_first(:store, fn -> :ok = CMS.destroy_media_item(gated, authorize?: false) end)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               CMS.update_media_item(gated, %{audience: :public}, authorize?: false)

      assert files(root) == []
      assert files(private_root) == [Path.join(private_root, gated.storage_key)]
    end

    test "keeps no copy when it raises, in either direction", %{
      root: root,
      private_root: private_root
    } do
      item = video!()
      HookedStorage.install(%{store_private: fn -> raise "lost the connection" end})
      assert_raise Ash.Error.Unknown, fn -> gate!(item) end
      assert files(private_root) == []
      assert files(root) == [Path.join(root, item.storage_key)]

      HookedStorage.install(%{})
      gated = gate!(item)

      HookedStorage.install(%{store: fn -> raise "lost the connection" end})
      assert_raise Ash.Error.Unknown, fn -> ungate!(gated) end
      assert files(root) == []
      assert files(private_root) == [Path.join(private_root, gated.storage_key)]
    end

    test "keeps no copy when the store reports an error with the file in place", %{
      root: root,
      private_root: private_root
    } do
      item = video!()
      HookedStorage.install(%{store_private: fn -> {:error, :timeout} end})

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_media_item(item, %{audience: :member}, authorize?: false)

      assert files(private_root) == []

      HookedStorage.install(%{})
      gated = gate!(item)
      HookedStorage.install(%{store: fn -> {:error, :timeout} end})

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_media_item(gated, %{audience: :public}, authorize?: false)

      assert files(root) == []
      assert files(private_root) == [Path.join(private_root, gated.storage_key)]
    end

    # A connection lost at COMMIT reports an error for a write that landed.
    # Nothing in the sandbox can lose one, so the hooks are run as Ash would.
    test "keeps the copy the row names after all, and deletes the file it replaced", %{
      root: root,
      private_root: private_root
    } do
      %{"poster" => %{"key" => _}} = poster = poster!()
      item = video!(%{variants: poster})

      changeset =
        Ash.Changeset.for_update(item, :update, %{audience: :member}, authorize?: false)

      new_key = changeset.context.media_copy_key
      Process.put({MigrateMediaStorage, new_key}, :private)
      File.mkdir_p!(private_root)
      File.write!(Path.join(private_root, new_key), "fake mp4 bytes")

      Ash.Seed.update!(item, %{audience: :member, storage_key: new_key, url: nil, variants: %{}})

      assert {:error, :closed} =
               Ash.Changeset.run_after_transactions({:error, :closed}, changeset)

      assert files(private_root) == [Path.join(private_root, new_key)]
      assert files(root) == []
    end
  end

  describe "a change of audience refused before anything is copied" do
    setup do
      item = video!()
      test = self()

      HookedStorage.install(
        Map.new([:store, :store_private, :delete, :delete_private], fn operation ->
          {operation, fn key -> send(test, {:storage, operation, key}) end}
        end)
      )

      handler = "media-row-locks-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test and query =~ "media_items" and query =~ "FOR NO KEY UPDATE",
            do: send(test, :row_locked)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      %{item: item}
    end

    test "touches no file and locks no row when it is forbidden", %{item: item} do
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.update_media_item(item, %{audience: :member}, actor: user(:viewer))

      refute_received {:storage, _operation, _key}
      refute_received :row_locked
    end

    test "touches no file and locks no row when it is invalid", %{item: item} do
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_media_item(item, %{audience: :member, filename: nil}, authorize?: false)

      refute_received {:storage, _operation, _key}
      refute_received :row_locked
    end

    test "leaves nothing behind in the process once it is over", %{item: item} do
      gated = gate!(item)
      HookedStorage.install(%{store: fn -> {:error, :timeout} end})
      {:error, _} = CMS.update_media_item(gated, %{audience: :public}, authorize?: false)

      refute Enum.any?(Process.get_keys(), &match?({MigrateMediaStorage, _key}, &1))
    end
  end

  # The update's `after_transaction` hooks run in the order the changes are
  # declared, and one that raises stops the rest.
  test "a referrer lookup that raises does not stop the cleanup of replaced files", %{root: root} do
    item = video!(%{variants: poster!()})
    handler = "derived-files-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    # From the last statement of the gate's transaction on, no table is found.
    # That statement is the insert of the job that deletes the public files
    # (`KilnCMS.Media.PublicCopyRemoval`), which follows the item's UPDATE.
    :ok =
      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if query =~ ~r/INSERT INTO .*"oban_jobs"/,
            do: KilnCMS.Repo.query!("SET LOCAL search_path TO pg_catalog")
        end,
        nil
      )

    capture_log(fn -> assert_raise Ash.Error.Unknown, fn -> gate!(item) end end)
    :telemetry.detach(handler)
    KilnCMS.Repo.query!("SET LOCAL search_path TO public")

    assert %{audience: :member} = row(item)
    assert files(root) == []
  end

  describe "a store that refuses a delete" do
    test "does not fail the gate, and each file is logged", %{root: root} do
      %{"poster" => %{"key" => poster_key}} = poster = poster!()
      item = video!(%{variants: poster})
      HookedStorage.install(%{delete: {:error, :eio}})

      log = capture_log(fn -> gate!(item) end)

      for key <- [item.storage_key, poster_key] do
        # No longer "until it is deleted by hand": the job queued with the gate
        # deletes it (`KilnCMS.Media.PublicCopyRemoval`).
        assert log =~
                 "Media #{item.id} was restricted to an audience, but the file #{key} it used before " <>
                   "in the operator's store, public copy could not be deleted (:eio), so it can " <>
                   "still be fetched at its old address. A queued job tries again."

        assert public?(root, key)
      end

      assert %{audience: :member, url: nil, variants: variants} = row(item)
      assert variants == %{}
    end

    test "does not fail un-gating" do
      gated = gate!(video!())
      HookedStorage.install(%{delete_private: {:error, :eio}})

      log = capture_log(fn -> ungate!(gated) end)

      assert log =~
               "Media #{gated.id}: the file #{gated.storage_key} in the operator's store, private copy"

      assert row(gated).audience == :public
    end

    test "does not fail a write-back" do
      %{"poster" => %{"key" => first}} = poster = poster!()
      item = video!(%{variants: poster})
      HookedStorage.install(%{delete: {:error, :eio}})
      replacement = poster("new-#{System.unique_integer([:positive])}.jpg")

      log = capture_log(fn -> assert {:ok, _} = record(item, %{variants: replacement}) end)

      assert log =~ "Media #{item.id}: the file #{first} in the operator's store, public copy"
      assert row(item).variants == replacement
    end
  end

  test "a purge hands back the files the row named when it went" do
    held = video!()
    :ok = CMS.destroy_media_item(held, authorize?: false)
    [trashed] = CMS.list_trashed_media_items!(authorize?: false, query: [filter: [id: held.id]])
    poster = poster!()
    {:ok, _} = record(held, %{variants: poster})

    assert {:ok, purged} =
             CMS.purge_media_item(trashed, authorize?: false, return_destroyed?: true)

    assert purged.variants == poster
  end

  describe "the A/V worker" do
    # A real clip: ffprobe has to measure it for the job to reach its write.
    defp real_video! do
      src = Path.join(System.tmp_dir!(), "derived-#{System.unique_integer([:positive])}.mp4")

      {_out, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-hide_banner -loglevel error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1
             -pix_fmt yuv420p) ++ [src],
          stderr_to_stdout: true
        )

      on_exit(fn -> File.rm(src) end)
      key = put!("clip.mp4", File.read!(src))
      video!(%{storage_key: key, url: Storage.url(key)})
    end

    @tag :ffmpeg
    test "an item gated while its poster was being made ends with none", %{root: root} do
      item = real_video!()
      after_first(:store, fn -> gate!(item) end)

      assert :ok = perform(AVWorker, item)

      assert %{audience: :member, width: 64, duration_seconds: seconds, variants: variants} =
               row(item)

      assert is_float(seconds)
      assert variants == %{}
      assert files(root) == []
    end

    @tag :ffmpeg
    test "an item purged while its poster was being made leaves no file", %{root: root} do
      item = real_video!()

      after_first(:store, fn ->
        :ok = CMS.destroy_media_item(item, authorize?: false)
        [trashed] = CMS.list_trashed_media_items!(authorize?: false)
        :ok = CMS.purge_media_item(trashed, authorize?: false)
      end)

      # The write is refused, and there is nothing left to retry for.
      assert :ok = perform(AVWorker, item)
      assert files(root) == [Path.join(root, item.storage_key)]
    end

    @tag :ffmpeg
    test "a poster whose store reports an error leaves no file", %{root: root} do
      item = real_video!()
      HookedStorage.install(%{store: fn -> {:error, :timeout} end})

      assert capture_log(fn -> assert {:error, :timeout} = perform(AVWorker, item) end) =~
               "could not store its poster"

      assert %{width: 64, variants: variants} = row(item)
      assert variants == %{}
      assert files(root) == [Path.join(root, item.storage_key)]
    end

    @tag :ffmpeg
    test "a second run keeps the poster and its file; gating then leaves none", %{root: root} do
      item = real_video!()

      assert :ok = perform(AVWorker, item)
      assert %{variants: %{"poster" => %{"key" => first}}} = after_first = row(item)

      assert :ok = perform(AVWorker, item)
      assert %{variants: %{"poster" => %{"key" => ^first}}} = row(item)

      assert Enum.sort(files(root)) ==
               Enum.sort([Path.join(root, item.storage_key), Path.join(root, first)])

      gate!(after_first)
      assert row(item).variants == %{}
      refute public?(root, first)
    end

    @tag :ffmpeg
    test "a video made public again gets a poster back", %{root: root} do
      item = real_video!()
      assert :ok = perform(AVWorker, item)

      item |> gate!() |> ungate!()
      assert row(item).variants == %{}
      assert [job] = all_enqueued(worker: AVWorker)
      assert :ok = AVWorker.perform(job)

      assert %{variants: %{"poster" => %{"key" => key}}} = row(item)
      assert public?(root, key)
    end
  end

  defp image! do
    {:ok, image} = Image.new(900, 600, color: [200, 30, 30])
    src = Path.join(System.tmp_dir!(), "derived-#{System.unique_integer([:positive])}.png")
    Image.write!(image, src)
    on_exit(fn -> File.rm(src) end)
    key = put!("photo.png", File.read!(src))

    CMS.create_media_item!(
      %{
        filename: "photo.png",
        content_type: "image/png",
        storage_key: key,
        url: Storage.url(key)
      },
      authorize?: false
    )
  end

  test "the variant worker leaves no files for an image purged while it ran", %{root: root} do
    item = image!()

    after_first(:store, fn ->
      :ok = CMS.destroy_media_item(item, authorize?: false)
      [trashed] = CMS.list_trashed_media_items!(authorize?: false)
      :ok = CMS.purge_media_item(trashed, authorize?: false)
    end)

    assert :ok = perform(VariantWorker, item)
    assert files(root) == [Path.join(root, item.storage_key)]
  end

  test "the variant worker leaves no files when the store fails partway", %{root: root} do
    item = image!()
    calls = :counters.new(1, [])

    # The third file lands, and the store reports an error for it.
    HookedStorage.install(%{
      store: fn ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == 3, do: {:error, :timeout}
      end
    })

    assert {:error, :timeout} = perform(VariantWorker, item)
    assert :counters.get(calls, 1) == 3
    assert files(root) == [Path.join(root, item.storage_key)]
    assert row(item).variants == %{}
  end

  # A second run of the strip, started before the first released the item. Its
  # copy lands after the item was gated, at a key the row has moved on from.
  test "a strip finishing after the item was released and gated leaves no public copy", %{
    root: root
  } do
    key = Storage.generate_key("clip.mp4")
    src = Path.join(System.tmp_dir!(), "derived-#{System.unique_integer([:positive])}.mp4")
    File.write!(src, "not really a video")
    on_exit(fn -> File.rm(src) end)
    {:ok, ^key} = Storage.store_private(key, src)
    item = video!(%{storage_key: key, url: Storage.url(key), quarantined: true})

    after_first(:store, fn ->
      {:ok, released} =
        CMS.release_media_quarantine(item, %{}, actor: Media.system(), tenant: item.org_id)

      gate!(released)
      # The gate moved the copy stored so far. This run's own lands after it.
      {:ok, ^key} = Storage.Local.store(key, src)
    end)

    log = capture_log(fn -> assert :ok = perform(AVStripWorker, item) end)

    assert log =~ "withdrew the copy at its public key #{key}"
    assert %{audience: :member, storage_key: moved} = row(item)
    assert moved != key
    assert files(root) == []
    assert {:ok, "not really a video"} = Storage.fetch_private(moved)
  end
end
