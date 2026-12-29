defmodule KilnCMS.Media.DeriveSweepWorkerTest do
  @moduledoc """
  Derivation that a storage outage left undone is finished once the store
  answers (#3295): the workers say truthfully whether a run completed, the
  item keeps its request until one does, and the hourly sweep asks again.

  "Hours later" is the sweep's `:now` option or an aged column; nothing here
  sleeps through a backoff.
  """
  # async: false — the storage adapter, its root and its hooks are global app
  # env, and the sweep reads every site.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures

  alias KilnCMS.CMS
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Media
  alias KilnCMS.Media.{AVWorker, Derivation, DeriveSweepWorker, Ingest, Transform, VariantWorker}
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  @down {:error, {:http_error, 503, %{status_code: 503, body: ""}}}
  # What a job keeps of it: the status, not the answer.
  @down_kept {:error, {:http_error, 503}}

  setup do
    root = tmp_dir("pub")
    private_root = tmp_dir("priv")

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    # Another item's file: an empty directory reads as a volume not mounted.
    for dir <- [root, private_root], do: File.write!(Path.join(dir, "other.bin"), "x")

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root}
  end

  defp tmp_dir(name) do
    dir = Path.join(System.tmp_dir!(), "kiln_sweep_#{name}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  defp private_root,
    do: Application.fetch_env!(:kiln_cms, KilnCMS.Storage.Local)[:private_root]

  defp org_id, do: KilnCMS.Accounts.default_org_id()
  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)
  defp reload(item), do: Ash.get!(MediaItem, item.id, authorize?: false, tenant: item.org_id)

  # A media row with no file behind it, waiting since `hours` ago.
  defp waiting!(hours, attrs \\ %{}) do
    n = System.unique_integer([:positive])

    Ash.Seed.seed!(
      MediaItem,
      Map.merge(
        %{
          filename: "w-#{n}.mp3",
          content_type: "audio/mpeg",
          storage_key: "w-#{n}.mp3",
          url: "/uploads/w-#{n}.mp3",
          org_id: org_id(),
          derive_pending_since: hours_ago(hours)
        },
        attrs
      )
    )
  end

  defp stored_item!(source, ext, content_type) do
    key = Storage.generate_key("orig#{ext}")
    {:ok, ^key} = Storage.store(key, source)

    Ash.Seed.seed!(MediaItem, %{
      filename: "orig#{ext}",
      content_type: content_type,
      storage_key: key,
      url: Storage.url(key),
      org_id: org_id()
    })
  end

  defp image!(width \\ 1200, height \\ 800) do
    path = Path.join(System.tmp_dir!(), "sweep-#{System.unique_integer([:positive])}.png")
    {:ok, image} = Image.new(width, height, color: :green)
    {:ok, _} = Image.write(image, path)
    on_exit(fn -> File.rm(path) end)
    stored_item!(path, ".png", "image/png")
  end

  defp video!, do: media!(~w(-f lavfi -i testsrc=size=64x48:rate=10:duration=1
         -pix_fmt yuv420p), ".mp4", "video/mp4")

  defp audio!, do: media!(~w(-f lavfi -i sine=duration=1), ".mp3", "audio/mpeg")

  defp media!(args, ext, content_type) do
    path = Path.join(System.tmp_dir!(), "sweep-#{System.unique_integer([:positive])}#{ext}")

    {_out, 0} =
      System.cmd("ffmpeg", ~w(-hide_banner -loglevel error -y) ++ args ++ [path],
        stderr_to_stdout: true
      )

    on_exit(fn -> File.rm(path) end)
    stored_item!(path, ext, content_type)
  end

  defp process_original(item, root),
    do: KilnCMS.ImageProcessor.process(Path.join(root, item.storage_key), ".png")

  defp job(item), do: %{"media_item_id" => item.id, "org_id" => item.org_id}
  defp run(worker, item), do: worker.perform(%Oban.Job{args: job(item)})

  defp enqueued_ids,
    do: Enum.map(all_enqueued(queue: :media), & &1.args["media_item_id"])

  # The request's own job runs out of attempts, as Oban would run it.
  defp exhaust(item) do
    capture_log(fn ->
      for outcome <- [:failure, :failure, :discard] do
        assert %{^outcome => 1} = Oban.drain_queue(queue: :media, with_scheduled: true)
      end
    end)

    assert enqueued_ids() == []
    assert reload(item).derive_pending_since
  end

  defp sweep(opts \\ []) do
    {result, _log} = with_log(fn -> DeriveSweepWorker.run(opts) end)
    result
  end

  # Only these ffprobe/ffmpeg for the rest of the test; PATH is VM-global.
  defp with_programs(scripts) do
    bin = tmp_dir("bin")
    path = System.fetch_env!("PATH")

    for {name, body} <- scripts do
      file = Path.join(bin, name)
      File.write!(file, "#!/bin/sh\n" <> body <> "\n")
      File.chmod!(file, 0o755)
    end

    System.put_env("PATH", bin <> ":/usr/bin:/bin")

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf!(bin)
    end)
  end

  defp later(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)
  defp files(root), do: Enum.sort(File.ls!(root) -- ["other.bin"])

  defp s3_404(code),
    do: {:http_error, 404, %{status_code: 404, body: "<Error><Code>#{code}</Code></Error>"}}

  # The row's encoder fails every write with `message`, as libvips words it.
  defp encoder_says(message) do
    Application.put_env(:kiln_cms, KilnCMS.ImageProcessor,
      writer: fn _image, path, _opts ->
        File.write!(path, "half a file")
        {:error, %Image.Error{message: "write #{path}: #{message}"}}
      end
    )

    on_exit(fn -> Application.delete_env(:kiln_cms, KilnCMS.ImageProcessor) end)
  end

  @disk_full "operation build: unable to open for write\nsystem error: No space left on device"

  describe "after an outage longer than the job's own attempts" do
    @describetag :ffmpeg

    test "a video gets its duration, dimensions and poster" do
      item = video!()
      HookedStorage.install(%{fetch_range: @down})
      :ok = Ingest.enqueue_processing(item)
      exhaust(item)

      # Still down: nothing is enqueued, however often the sweep runs.
      assert %{enqueued: 0, stores_skipped: 1} = sweep(now: later(2))
      assert %{enqueued: 0, stores_skipped: 1} = sweep(now: later(24 * 29))
      assert enqueued_ids() == []

      HookedStorage.install(%{})
      assert %{enqueued: 1} = sweep(now: later(24 * 30))
      assert %{success: 1} = Oban.drain_queue(queue: :media)

      done = reload(item)
      assert_in_delta done.duration_seconds, 1.0, 0.5
      assert {done.width, done.height} == {64, 48}
      assert %{"poster" => %{"key" => key}} = done.variants
      assert {:ok, _bytes} = Storage.fetch(key)
      assert done.derive_pending_since == nil
      assert done.derive_attempted_at == nil
      assert done.derive_attempts == 0
    end

    test "audio gets its duration" do
      item = audio!()
      HookedStorage.install(%{fetch_range: @down})
      :ok = Ingest.enqueue_processing(item)
      exhaust(item)

      HookedStorage.install(%{})
      assert %{enqueued: 1} = sweep(now: later(2))
      assert %{success: 1} = Oban.drain_queue(queue: :media)

      assert_in_delta reload(item).duration_seconds, 1.0, 0.5
      assert reload(item).derive_pending_since == nil
    end
  end

  test "an image gets its variants once the store answers", %{root: root} do
    item = image!()
    HookedStorage.install(%{fetch: @down, fetch_range: @down})
    :ok = Ingest.enqueue_processing(item)
    exhaust(item)

    HookedStorage.install(%{})
    assert %{enqueued: 1} = sweep(now: later(2))
    assert %{success: 1} = Oban.drain_queue(queue: :media)

    done = reload(item)
    assert done.width == 1200
    assert File.exists?(Path.join(root, done.variants["thumb"]["key"]))
    assert done.derive_pending_since == nil
  end

  # #3901: the job ends quietly while its item is in the trash, and nothing is
  # enqueued on restore. The request on the row is what brings the variants.
  test "an image trashed before its job ran gets its variants from the sweep after a restore" do
    item = image!()
    :ok = Ingest.enqueue_processing(item)
    :ok = CMS.destroy_media_item(reload(item), authorize?: false)

    assert %{success: 1} = Oban.drain_queue(queue: :media)

    # In the trash it is left alone, however long it has waited.
    assert %{enqueued: 0, given_up: 0} = sweep(now: later(24 * 40))
    assert [trashed] = CMS.list_trashed_media_items!(authorize?: false)
    assert trashed.variants == %{}
    assert trashed.derive_pending_since

    {:ok, _} = CMS.restore_media_item(trashed, authorize?: false)
    assert enqueued_ids() == []

    assert %{enqueued: 1} = sweep(now: later(24 * 40))
    assert %{success: 1} = Oban.drain_queue(queue: :media)

    assert %{derive_pending_since: nil, variants: %{"thumb" => _}} = reload(item)
  end

  describe "the request" do
    test "is recorded wherever derivation is asked for" do
      item = image!()
      :ok = Ingest.enqueue_processing(item)
      asked = reload(item)
      assert asked.derive_pending_since

      {:ok, _} = Transform.set_focal_point(asked, 0.2, 0.3, authorize?: false)
      moved = reload(item)
      assert DateTime.after?(moved.derive_pending_since, asked.derive_pending_since)

      {:ok, _} = Transform.apply(moved, :rotate_left, authorize?: false)
      rotated = reload(item)
      assert DateTime.after?(rotated.derive_pending_since, moved.derive_pending_since)

      {:ok, _} = CMS.update_media_item_metadata(rotated, %{focal_x: 0.9}, authorize?: false)
      patched = reload(item)
      assert DateTime.after?(patched.derive_pending_since, rotated.derive_pending_since)
    end

    test "is recorded when a video is made public again" do
      item = waiting!(5, %{content_type: "video/mp4", derive_pending_since: nil})
      File.write!(Path.join(System.tmp_dir!(), item.storage_key), "bytes")
      {:ok, _} = Storage.store(item.storage_key, Path.join(System.tmp_dir!(), item.storage_key))

      {:ok, gated} = CMS.update_media_item(item, %{audience: :member}, authorize?: false)
      assert reload(item).derive_pending_since == nil
      {:ok, _} = CMS.update_media_item(gated, %{audience: :public}, authorize?: false)
      assert reload(item).derive_pending_since
    end

    test "a new one starts the backoff over, even from a struct read before the sweep" do
      held = waiting!(5)
      Ash.Seed.update!(held, %{derive_attempted_at: hours_ago(1), derive_attempts: 7})

      :ok = Derivation.request(held)

      assert %{derive_attempted_at: nil, derive_attempts: 0} = reload(held)
    end

    test "is recorded for an image, a video and audio, not for a document" do
      asked =
        for type <- ~w(image/png video/mp4 audio/mpeg application/pdf text/vtt) do
          item = waiting!(5, %{content_type: type, derive_pending_since: nil})
          :ok = Ingest.enqueue_processing(item)
          {type, reload(item).derive_pending_since != nil, item.id in enqueued_ids()}
        end

      assert asked == [
               {"image/png", true, true},
               {"video/mp4", true, true},
               {"audio/mpeg", true, true},
               {"application/pdf", false, false},
               {"text/vtt", false, false}
             ]
    end

    test "is cleared, not asked again, for an item that is a document by now" do
      item = waiting!(5, %{content_type: "application/pdf"})

      assert %{enqueued: 0, given_up: 0} = sweep()
      assert enqueued_ids() == []
      assert %{derive_pending_since: nil, derive_attempts: 0} = reload(item)
    end
  end

  describe "a request made while a job runs" do
    test "a focal point moved mid-run stays pending, and the old crops are discarded",
         %{root: root} do
      item = image!()
      :ok = Derivation.request(item)

      HookedStorage.install(%{
        fetch: fn -> Transform.set_focal_point(reload(item), 0.1, 0.1, authorize?: false) end
      })

      assert :ok = run(VariantWorker, item)

      after_run = reload(item)
      assert after_run.derive_pending_since
      assert after_run.variants == %{}
      assert files(root) == [item.storage_key]

      # Its own job does the work.
      HookedStorage.install(%{})
      assert item.id in enqueued_ids()
      assert :ok = run(VariantWorker, item)
      assert %{derive_pending_since: nil, variants: %{"thumb" => _}} = reload(item)
    end

    test "a run that finishes after the newer one doesn't put the old file's variants back",
         %{root: root} do
      item = image!(1200, 800)
      :ok = Derivation.request(item)

      # The old run has read the original; meanwhile it is rotated and the
      # rotation's own job runs to the end.
      HookedStorage.install(%{
        fetch: fn key ->
          if key == item.storage_key and not Process.get(:rotated, false) do
            Process.put(:rotated, true)
            {:ok, rotated} = Transform.apply(reload(item), :rotate_left, authorize?: false)
            assert :ok = run(VariantWorker, rotated)
          end
        end
      })

      assert :ok = run(VariantWorker, item)

      done = reload(item)
      assert {done.width, done.height} == {800, 1200}
      assert done.derive_pending_since == nil

      kept = for {_label, %{"key" => key}} <- done.variants, do: key
      assert files(root) == Enum.sort([item.storage_key, done.storage_key | kept])
    end

    test "a video gated mid-run keeps its request, rather than completing on a missing file" do
      item = waiting!(5, %{content_type: "video/mp4"})
      path = Path.join(System.tmp_dir!(), item.storage_key)
      File.write!(path, "bytes")
      {:ok, _} = Storage.store(item.storage_key, path)

      HookedStorage.install(%{
        fetch_range:
          {:before,
           fn _key ->
             if Process.get(:gated, false) == false do
               Process.put(:gated, true)
               # Moves the file, reading it through this hook.
               {:ok, _} = CMS.update_media_item(item, %{audience: :member}, authorize?: false)
               # So the job's own read finds its public copy gone.
               {:error, :not_found}
             end
           end}
      })

      capture_log(fn -> assert :ok = run(AVWorker, item) end)

      assert reload(item).audience == :member
      assert reload(item).derive_pending_since == item.derive_pending_since
    end
  end

  describe "two runs of an item with no request" do
    test "the second to finish deletes its files, and the first's stay", %{root: root} do
      item = image!()

      # Both have read the row; the inner one runs to the end first.
      HookedStorage.install(%{
        fetch: fn _key ->
          unless Process.get(:raced) do
            Process.put(:raced, true)
            assert :ok = run(VariantWorker, item)
            Process.put(:first, reload(item).variants)
          end
        end
      })

      assert :ok = run(VariantWorker, item)

      done = reload(item)
      assert done.variants == Process.get(:first)
      kept = for {_label, %{"key" => key}} <- done.variants, do: key
      assert files(root) == Enum.sort([item.storage_key | kept])
    end

    test "one after the other replaces the variants, and reclaims the old", %{root: root} do
      item = image!()
      assert :ok = run(VariantWorker, item)
      first = reload(item).variants
      assert :ok = run(VariantWorker, item)

      done = reload(item)
      assert done.variants != first
      kept = for {_label, %{"key" => key}} <- done.variants, do: key
      assert files(root) == Enum.sort([item.storage_key | kept])
    end
  end

  describe "what counts as complete" do
    test "a missing original, and a file that isn't media" do
      gone = waiting!(5)
      capture_log(fn -> assert :ok = run(AVWorker, gone) end)
      assert reload(gone).derive_pending_since == nil

      junk = waiting!(5, %{content_type: "image/png"})
      path = Path.join(System.tmp_dir!(), junk.storage_key)
      File.write!(path, "not an image")
      {:ok, _} = Storage.store(junk.storage_key, path)
      capture_log(fn -> assert :ok = run(VariantWorker, junk) end)
      assert reload(junk).derive_pending_since == nil

      # So neither is asked about again.
      assert %{enqueued: 0} = sweep(now: later(48))
    end

    test "a file an object store says is gone, but not a missing bucket or a bare 404" do
      for {worker, type} <- [{AVWorker, "video/mp4"}, {VariantWorker, "image/png"}],
          {reason, cleared?} <- [
            {s3_404("NoSuchKey"), true},
            {s3_404("NoSuchBucket"), false},
            {{:http_error, 404, %{status_code: 404, body: ""}}, false},
            {:not_found, true}
          ] do
        item = waiting!(5, %{content_type: type})
        HookedStorage.install(%{fetch: {:error, reason}, fetch_range: {:error, reason}})

        capture_log(fn ->
          # The job keeps the store's status, not its answer.
          expected = if cleared?, do: :ok, else: {:error, {:http_error, 404}}
          assert {worker, reason, run(worker, item)} == {worker, reason, expected}
        end)

        assert {worker, reason, is_nil(reload(item).derive_pending_since)} ==
                 {worker, reason, cleared?}
      end
    end

    # Kiln's own copy can't be made; the original is there. The temp file's
    # name is the longer of the two, and too long.
    test "not a temp file that can't be written" do
      for {worker, type} <- [{AVWorker, "video/mp4"}, {VariantWorker, "image/png"}] do
        key = "a#{System.unique_integer([:positive])}." <> String.duplicate("x", 230)
        source = Path.join(System.tmp_dir!(), "sweep-#{System.unique_integer([:positive])}")
        File.write!(source, "bytes")
        on_exit(fn -> File.rm(source) end)
        {:ok, ^key} = Storage.store(key, source)
        item = waiting!(5, %{content_type: type, storage_key: key})

        capture_log(fn ->
          assert {:error, {:temp_file, :enametoolong}} = run(worker, item)
        end)

        assert reload(item).derive_pending_since
      end
    end

    # The mount point is there and empty; the files are on the volume.
    test "not a file on a volume that isn't mounted", %{root: root} do
      image = image!()
      audio = waiting!(5)
      gated = waiting!(5, %{audience: :member})
      :ok = Derivation.request(image)
      away = root <> "_away"
      File.rename!(root, away)
      on_exit(fn -> File.rm_rf!(away) end)
      File.rm!(Path.join(private_root(), "other.bin"))

      for mount <- [fn -> :ok end, fn -> File.mkdir_p!(Path.join(root, "lost+found")) end] do
        mount.()

        capture_log(fn ->
          assert {:error, :enoent} = run(VariantWorker, image)
          assert {:error, :enoent} = run(AVWorker, audio)
          assert {:error, :enoent} = run(AVWorker, gated)
        end)

        assert %{enqueued: 0, stores_skipped: 2} = sweep(now: later(2))
      end

      for item <- [image, audio, gated], do: assert(reload(item).derive_pending_since)

      File.rm_rf!(root)
      File.rename!(away, root)
      assert %{enqueued: 2, stores_skipped: 1} = sweep(now: later(2))
    end

    test "not variants cut short by a full disk, whose partial files are removed" do
      item = image!()
      :ok = Derivation.request(item)
      before = image_temp_files()
      encoder_says(@disk_full)

      log = capture_log(fn -> assert {:error, %Image.Error{}} = run(VariantWorker, item) end)

      assert log =~ "will retry"
      assert %{derive_pending_since: %DateTime{}, variant_failures: failures} = reload(item)
      assert failures == %{}
      assert image_temp_files() -- before == []
    end

    # One write in the middle: the variants written before it aren't kept.
    test "not a set with one variant cut short", %{root: root} do
      item = image!()
      :ok = Derivation.request(item)
      before = image_temp_files()
      {:ok, count} = Agent.start_link(fn -> 0 end)

      Application.put_env(:kiln_cms, KilnCMS.ImageProcessor,
        writer: fn image, path, opts ->
          if Agent.get_and_update(count, &{&1, &1 + 1}) == 2,
            do: {:error, %Image.Error{message: @disk_full}},
            else: Image.write(image, path, opts)
        end
      )

      on_exit(fn -> Application.delete_env(:kiln_cms, KilnCMS.ImageProcessor) end)

      capture_log(fn -> assert {:error, _} = run(VariantWorker, item) end)

      assert %{derive_pending_since: %DateTime{}, variants: variants} = reload(item)
      assert variants == %{}
      assert files(root) == [item.storage_key]
      assert image_temp_files() -- before == []
    end

    # On every write in turn, so whatever was written before it is there to
    # be left behind.
    test "not an exception while encoding, which leaves no file behind", %{root: root} do
      item = image!()
      before = image_temp_files()
      {:ok, count} = Agent.start_link(fn -> 0 end)

      # How many writes a whole run makes.
      Application.put_env(:kiln_cms, KilnCMS.ImageProcessor,
        writer: fn image, path, opts ->
          Agent.update(count, &(&1 + 1))
          Image.write(image, path, opts)
        end
      )

      on_exit(fn -> Application.delete_env(:kiln_cms, KilnCMS.ImageProcessor) end)
      assert {:ok, %{variants: written}} = process_original(item, root)
      for %{path: path} <- written, do: File.rm!(path)
      writes = Agent.get(count, & &1)
      assert writes > 3

      for failing <- 1..writes do
        :ok = Derivation.request(item)
        Agent.update(count, fn _ -> 0 end)

        Application.put_env(:kiln_cms, KilnCMS.ImageProcessor,
          writer: fn image, path, opts ->
            result = Image.write(image, path, opts)

            if Agent.get_and_update(count, &{&1 + 1, &1 + 1}) == failing,
              do: raise("no more threads"),
              else: result
          end
        )

        capture_log(fn -> assert {:error, %RuntimeError{}} = run(VariantWorker, item) end)
        assert reload(item).derive_pending_since
        assert {failing, image_temp_files() -- before} == {failing, []}
      end
    end

    test "not an encoder that ran out of memory, or whose words were lost" do
      item = image!()
      :ok = Derivation.request(item)

      for words <- [
            "operation build: vips_tracked: out of memory -- size == 512MB",
            "operation build:"
          ] do
        encoder_says(words)
        capture_log(fn -> assert {:error, %Image.Error{}} = run(VariantWorker, item) end)
        assert reload(item).derive_pending_since
      end
    end

    test "an encoder that refuses the image, which is remembered" do
      item = image!()
      :ok = Derivation.request(item)
      encoder_says("operation build: webpsave: image too large")

      capture_log(fn -> assert :ok = run(VariantWorker, item) end)

      assert %{derive_pending_since: nil, variant_failures: failures} = reload(item)
      assert Map.has_key?(failures, "thumb.webp")
    end

    test "an encoder that refuses every variant of an item that has some, which it keeps" do
      item = image!()
      assert :ok = run(VariantWorker, item)
      %{variants: kept} = done = reload(item)
      :ok = Derivation.request(done)
      encoder_says("operation build: webpsave: image too large")

      capture_log(fn -> assert :ok = run(VariantWorker, item) end)
      assert %{derive_pending_since: nil, variants: ^kept} = reload(item)
    end

    test "a gated image, without reading it" do
      item = waiting!(5, %{content_type: "image/png", audience: :member})
      HookedStorage.install(%{fetch: @down, fetch_range: @down, fetch_private_range: @down})

      assert :ok = run(VariantWorker, item)
      assert reload(item).derive_pending_since == nil
    end

    test "not a failed read" do
      item = waiting!(5)
      HookedStorage.install(%{fetch_range: @down})

      capture_log(fn -> assert @down_kept = run(AVWorker, item) end)
      assert reload(item).derive_pending_since == item.derive_pending_since
    end

    test "not a variant that couldn't be stored; the ones before it are deleted",
         %{root: root} do
      item = image!()
      :ok = Derivation.request(item)
      {:ok, count} = Agent.start_link(fn -> 0 end)

      HookedStorage.install(%{
        store:
          {:before,
           fn _key ->
             if Agent.get_and_update(count, &{&1 + 1, &1 + 1}) == 3, do: @down, else: :ok
           end}
      })

      capture_log(fn -> assert @down_kept = run(VariantWorker, item) end)

      assert Agent.get(count, & &1) == 3
      assert files(root) == [item.storage_key]
      assert %{variants: variants, derive_pending_since: %DateTime{}} = reload(item)
      assert variants == %{}
    end

    @tag :ffmpeg
    test "not a poster that couldn't be stored; the duration is kept" do
      item = video!()
      :ok = Derivation.request(item)
      HookedStorage.install(%{store: @down})

      capture_log(fn -> assert @down_kept = run(AVWorker, item) end)

      half = reload(item)
      assert half.duration_seconds
      assert half.variants == %{}
      assert half.derive_pending_since

      HookedStorage.install(%{})
      assert :ok = run(AVWorker, item)
      assert %{variants: %{"poster" => _}, derive_pending_since: nil} = reload(item)
    end

    @tag :ffmpeg
    test "not a poster cut short by a full disk" do
      item = video!()
      :ok = Derivation.request(item)

      with_programs(%{
        "ffprobe" => ~s(exec "#{System.find_executable("ffprobe")}" "$@"),
        "ffmpeg" => "echo 'No space left on device'; exit 1"
      })

      capture_log(fn -> assert {:error, :insufficient_space} = run(AVWorker, item) end)
      assert %{duration_seconds: seconds, derive_pending_since: %DateTime{}} = reload(item)
      assert seconds
    end

    test "a node without ffprobe or ffmpeg, which are optional" do
      item = waiting!(5)
      path = Path.join(System.tmp_dir!(), item.storage_key)
      File.write!(path, "bytes")
      {:ok, _} = Storage.store(item.storage_key, path)
      with_programs(%{})

      assert :ok = run(AVWorker, item)
      assert reload(item).derive_pending_since == nil
    end

    @tag :ffmpeg
    test "a gated video: its duration, and no poster", %{root: root} do
      {:ok, item} = CMS.update_media_item(video!(), %{audience: :member}, authorize?: false)
      :ok = Derivation.request(item)

      assert :ok = run(AVWorker, item)

      done = reload(item)
      assert done.duration_seconds
      assert done.variants == %{}
      assert done.derive_pending_since == nil
      assert files(root) == []
    end
  end

  describe "a poster in public storage" do
    @describetag :ffmpeg

    test "an existing one is kept, not replaced" do
      item = video!()
      assert :ok = run(AVWorker, item)
      %{variants: first} = reload(item)

      assert :ok = run(AVWorker, item)
      assert reload(item).variants == first
    end

    test "a gated item that still has one loses it on the next run", %{root: root} do
      item = video!()
      assert :ok = run(AVWorker, item)
      Ash.Seed.update!(reload(item), %{audience: :member})
      File.rename!(Path.join(root, item.storage_key), Path.join(private_root(), item.storage_key))

      assert :ok = run(AVWorker, item)

      assert reload(item).variants == %{}
      assert files(root) == []
    end

    # Gated between the job's first read and the store: nothing is stored. The
    # row alone, so the job still finds the bytes to make a frame from.
    test "is never stored for an item gated while the frame was made" do
      item = video!()
      test = self()

      HookedStorage.install(%{
        fetch_range: fn -> Ash.Seed.update!(item, %{audience: :member}) end,
        store: fn key -> send(test, {:stored, key}) end
      })

      assert :ok = run(AVWorker, item)

      assert reload(item).duration_seconds
      assert reload(item).variants == %{}
      refute_received {:stored, _key}
    end

    # The trash hides an item from the job's second read. It can be restored, so
    # it must not lose its request.
    test "is still asked for after the item was in the trash while it was made" do
      item = video!()
      asked = DateTime.utc_now()
      Ash.Seed.update!(item, %{derive_pending_since: asked})

      HookedStorage.install(%{
        fetch_range: fn ->
          unless Process.put(:trashed, true),
            do: :ok = CMS.destroy_media_item(reload(item), authorize?: false)
        end
      })

      assert :ok = run(AVWorker, item)

      [trashed] = CMS.list_trashed_media_items!(authorize?: false)
      {:ok, _} = CMS.restore_media_item(trashed, authorize?: false)
      assert %{derive_pending_since: ^asked, variants: variants} = reload(item)
      assert variants == %{}

      HookedStorage.install(%{})
      assert :ok = run(AVWorker, item)
      assert %{derive_pending_since: nil, variants: %{"poster" => _}} = reload(item)
    end

    # Gated at the moment the frame lands: the write refuses it, and the frame
    # is deleted.
    test "is deleted when the item is gated as it lands", %{root: root} do
      item = video!()

      HookedStorage.install(%{
        store: fn _key ->
          {:ok, _} = CMS.update_media_item(reload(item), %{audience: :member}, authorize?: false)
        end
      })

      assert :ok = run(AVWorker, item)

      done = reload(item)
      assert done.audience == :member
      assert done.variants == %{}
      assert files(root) == []
    end

    # The audience alone, with the file still at its key: the write asks for
    # both.
    test "is deleted when only the audience changed as it lands", %{root: root} do
      item = video!()

      HookedStorage.install(%{
        store: fn _key -> Ash.Seed.update!(reload(item), %{audience: :member}) end
      })

      assert :ok = run(AVWorker, item)

      assert reload(item).variants == %{}
      assert files(root) == [item.storage_key]
    end

    test "is deleted when another run's poster got there first", %{root: root} do
      item = video!()

      HookedStorage.install(%{
        store: fn _key ->
          unless Process.get(:raced) do
            Process.put(:raced, true)
            assert :ok = run(AVWorker, item)
          end
        end
      })

      assert :ok = run(AVWorker, item)

      assert %{"poster" => %{"key" => key}} = reload(item).variants
      assert files(root) == Enum.sort([item.storage_key, key])
    end
  end

  describe "what the sweep takes" do
    test "only items pending for over an hour, live and out of quarantine" do
      due = waiting!(2)
      _fresh = waiting!(0)
      _before_the_upgrade = waiting!(2, %{derive_pending_since: nil})
      _quarantined = waiting!(2, %{quarantined: true})
      trashed = waiting!(2)
      :ok = CMS.destroy_media_item(trashed, authorize?: false)

      assert %{enqueued: 1} = sweep()
      assert enqueued_ids() == [due.id]
      assert [%{priority: 9, worker: "KilnCMS.Media.AVWorker"}] = all_enqueued(queue: :media)
      assert %{derive_attempts: 1, derive_attempted_at: %DateTime{}} = reload(due)
    end

    test "never a second job beside the upload's own, and no attempt is counted" do
      item = waiting!(2)
      {:ok, _} = item |> job() |> AVWorker.new() |> Oban.insert()

      assert %{enqueued: 0} = sweep()
      assert enqueued_ids() == [item.id]
      assert %{derive_attempts: 0, derive_attempted_at: nil} = reload(item)
    end

    test "items whose job is only waiting don't take the places of the others" do
      for n <- 1..55 do
        item =
          waiting!(24 * 5, %{
            content_type: if(rem(n, 2) == 0, do: "image/png", else: "audio/mpeg")
          })

        worker = if rem(n, 2) == 0, do: VariantWorker, else: AVWorker
        {:ok, _} = item |> job() |> worker.new() |> Oban.insert()
      end

      failed = waiting!(2)

      assert %{enqueued: 1} = sweep()
      assert reload(failed).derive_attempts == 1

      # A job that is over is not in the way.
      KilnCMS.Repo.update_all(Oban.Job, set: [state: "discarded"])
      assert %{enqueued: 50} = sweep()
    end

    test "backs off from an hour to a day" do
      item = waiting!(24 * 20)

      for {attempts, wait} <- [{1, 1}, {2, 2}, {4, 8}, {5, 16}, {6, 24}, {30, 24}] do
        Ash.Seed.update!(item, %{derive_attempts: attempts, derive_attempted_at: hours_ago(0)})

        assert %{enqueued: 0} = sweep(now: DateTime.add(later(wait), -10, :minute))
        assert %{enqueued: 1} = sweep(now: later(wait))
        KilnCMS.Repo.delete_all(Oban.Job)
      end
    end

    test "items that keep failing don't keep the others waiting" do
      stuck =
        for n <- 1..55,
            do: waiting!(24 * 10, %{derive_attempted_at: hours_ago(30 + n), derive_attempts: 9})

      new = waiting!(2)

      assert %{enqueued: 50} = sweep()
      assert new.id in enqueued_ids()

      # And they take turns among themselves: the five left over are first.
      left = Enum.map(stuck, & &1.id) -- enqueued_ids()
      assert length(left) == 6
      KilnCMS.Repo.delete_all(Oban.Job)
      assert %{enqueued: 6} = sweep()
      assert Enum.sort(enqueued_ids()) == Enum.sort(left)
    end

    # Restored from the trash or an old backup, or the sweep was off.
    test "tries an item past the age before giving it up" do
      never_tried = waiting!(24 * 400)
      tried_young = waiting!(24 * 33, %{derive_attempts: 9, derive_attempted_at: hours_ago(48)})

      assert %{enqueued: 2, given_up: 0} = sweep()
      assert Enum.sort(enqueued_ids()) == Enum.sort([never_tried.id, tried_young.id])

      # Not while that attempt's job is still to run.
      assert %{enqueued: 0, given_up: 0} = sweep(now: later(48))

      KilnCMS.Repo.update_all(Oban.Job, set: [state: "discarded"])
      assert %{enqueued: 0, given_up: 2} = sweep()
      assert reload(never_tried).derive_pending_since == nil
      assert reload(tried_young).derive_pending_since == nil
    end

    test "gives up on an old item with no file, which nothing can try" do
      old = waiting!(24 * 33, %{storage_key: nil})
      young = waiting!(24 * 31, %{storage_key: nil})

      assert %{enqueued: 0, given_up: 1} = sweep()
      assert reload(old).derive_pending_since == nil
      assert reload(young).derive_pending_since
    end

    test "an attempt whose job can't be inserted is not counted" do
      item = waiting!(2)
      invalid = item |> job() |> AVWorker.new(max_attempts: 0)

      assert {:error, %Ecto.Changeset{}} = Derivation.attempt_with_job(item, invalid, org_id())
      assert %{derive_attempts: 0, derive_attempted_at: nil} = reload(item)
    end

    test "gives up after the 32 days, once, and says so" do
      last_chance = waiting!(24 * 31)
      item = waiting!(24 * 33, %{derive_attempts: 34, derive_attempted_at: hours_ago(2)})

      {result, log} = with_log(fn -> DeriveSweepWorker.run() end)

      assert result.given_up == 1
      assert log =~ item.id
      assert log =~ "reprocess_av"
      assert log =~ "the operator's store"
      assert enqueued_ids() == [last_chance.id]
      assert reload(item).derive_pending_since == nil

      {result, log} = with_log(fn -> DeriveSweepWorker.run() end)
      assert result.given_up == 0
      refute log =~ item.id
    end
  end

  describe "a store that doesn't answer" do
    test "keeps its items however old they are, and they keep no other waiting" do
      gone = Ecto.UUID.generate()
      kept = for _ <- 1..55, do: waiting!(24 * 400, %{storage_profile_id: gone})
      # As old, but its store is there: it is tried.
      here = waiting!(24 * 400)

      assert %{enqueued: 1, given_up: 0, stores_skipped: 1} = sweep()
      assert enqueued_ids() == [here.id]

      for item <- kept do
        assert %{derive_pending_since: %DateTime{}, derive_attempts: 0} = reload(item)
      end
    end

    test "holds up neither another store of the site nor another site" do
      # A site's own store that can't be resolved, and more of its items than
      # one run takes, all due before the others.
      other = org("sweep")
      gone = Ecto.UUID.generate()
      for _ <- 1..55, do: waiting!(24 * 5, %{storage_profile_id: gone})
      here = waiting!(2)
      there = waiting!(2, %{org_id: other.id})

      {result, log} = with_log(fn -> DeriveSweepWorker.run() end)

      assert result == %{enqueued: 2, given_up: 0, strips: 0, stores_skipped: 1}
      assert Enum.sort(enqueued_ids()) == Enum.sort([here.id, there.id])
      assert log =~ gone
      assert length(String.split(log, "did not answer")) == 2
    end

    test "is cut off when it hangs" do
      gated = waiting!(2, %{audience: :member})
      public = waiting!(2)
      HookedStorage.install(%{fetch_range: fn -> Process.sleep(:infinity) end})

      {micros, result} = :timer.tc(fn -> sweep(probe_timeout_ms: 200) end)

      assert micros < 10_000_000
      assert %{enqueued: 1, stores_skipped: 1} = result
      assert enqueued_ids() == [gated.id]
      # Not an attempt: it is due again as soon as the store answers.
      assert %{derive_attempts: 0, derive_attempted_at: nil} = reload(public)
    end

    test "is one that times out, answers 5xx or limits the rate; a refusal is an answer" do
      item = waiting!(2)

      for reason <-
            [:timeout, {:http_error, 503, %{}}, {:http_error, 429, %{}}] ++
              [{:rate_limited, 1_000}, %{reason: :econnrefused}, s3_404("NoSuchBucket")] do
        HookedStorage.install(%{fetch_range: {:error, reason}})
        assert %{enqueued: 0, stores_skipped: 1} = sweep()
      end

      for reason <-
            [{:http_error, 403, %{}}, {:http_error, 404, %{}}, {:http_error, 416, %{}}] ++
              [s3_404("NoSuchKey"), :enoent, {:range_not_satisfiable, 0}, :range_not_satisfiable] do
        KilnCMS.Repo.delete_all(Oban.Job)
        :ok = Derivation.request(item)
        HookedStorage.install(%{fetch_range: {:error, reason}})
        assert %{enqueued: 1, stores_skipped: 0} = sweep(now: later(2))
      end
    end

    test "an image backend is not probed" do
      item = waiting!(2, %{content_type: "image/png", image_backend: "nobody"})
      assert %{enqueued: 1, stores_skipped: 0} = sweep()
      assert enqueued_ids() == [item.id]
    end
  end

  describe "temporary files" do
    defp temp_file!(name, hours) do
      path = Path.join(System.tmp_dir!(), name)
      File.write!(path, "x")
      File.touch!(path, System.os_time(:second) - hours * 3600)
      on_exit(fn -> File.rm_rf(path) end)
      path
    end

    test "of a killed job are removed after a day; nothing else is" do
      id = Ecto.UUID.generate()

      stale = [
        temp_file!("kiln-av-#{id}.mp4", 25),
        temp_file!("kiln-av-#{id}", 25),
        temp_file!("kiln-avstrip-#{id}.mp4", 25),
        temp_file!("kiln-variant-#{id}.png", 25),
        temp_file!("kiln-encode-#{id}.webp", 25),
        temp_file!("kiln-poster-#{id}.jpg", 25)
      ]

      kept = [
        temp_file!("kiln-av-#{Ecto.UUID.generate()}.mp4", 23),
        temp_file!("kiln-avstrip-#{Ecto.UUID.generate()}.mp4", 23),
        temp_file!("kiln-av-notes.txt", 25),
        temp_file!("my-kiln-av-#{id}.mp4", 25),
        temp_file!("kiln-encode-#{id}-thumb.webp", 25),
        temp_file!("#{id}-stripped.png", 25)
      ]

      link = Path.join(System.tmp_dir!(), "kiln-av-#{Ecto.UUID.generate()}.mp4")
      File.ln_s!(hd(kept), link)
      dir = Path.join(System.tmp_dir!(), "kiln-variant-#{Ecto.UUID.generate()}")
      File.mkdir!(dir)

      for path <- [link, dir],
          do: {_, 0} = System.cmd("touch", ["-h", "-t", "202001010000", path])

      on_exit(fn -> for path <- [link, dir], do: File.rm_rf(path) end)

      sweep()

      assert Enum.filter(stale, &File.exists?/1) == []
      assert Enum.reject(kept, &File.exists?/1) == []
      assert {:ok, %{type: :symlink}} = File.lstat(link)
      assert File.dir?(dir)
    end

    test "a download that hangs is cut off before the job is, and removed" do
      Application.put_env(:kiln_cms, AVWorker, download_timeout_ms: 100)
      on_exit(fn -> Application.delete_env(:kiln_cms, AVWorker) end)
      item = waiting!(2)
      test = self()

      HookedStorage.install(%{
        fetch_range: fn ->
          send(test, {:downloads, av_temp_files()})
          Process.sleep(:infinity)
        end
      })

      before = av_temp_files()
      capture_log(fn -> assert {:error, :download_timeout} = run(AVWorker, item) end)

      assert_received {:downloads, during}
      assert length(during -- before) == 1
      assert av_temp_files() -- before == []
      assert reload(item).derive_pending_since
    end
  end

  defp av_temp_files, do: Path.wildcard(Path.join(System.tmp_dir!(), "kiln-av-*"))

  # The encoder's own, and the worker's download.
  defp image_temp_files do
    for prefix <- ["kiln-variant-*", "kiln-encode-*"],
        path <- Path.wildcard(Path.join(System.tmp_dir!(), prefix)),
        do: path
  end

  describe "who may" do
    defp user(role) do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "sweep-#{role}-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: role
      })
    end

    test "nobody but the media pipeline runs the actions, an admin included" do
      item = waiting!(5)
      now = DateTime.utc_now()

      strangers = [
        nil,
        user(:viewer),
        user(:editor),
        user(:admin),
        KilnCMS.SystemActor.new(:publish_gate)
      ]

      for actor <- strangers do
        opts = [actor: actor, tenant: org_id()]

        for write <- [
              &CMS.request_media_derivation(&1, %{}, opts),
              &CMS.complete_media_derivation(&1, %{width: 1}, opts),
              &CMS.record_media_poster(&1, %{"key" => "x.jpg"}, opts),
              &CMS.record_media_derivation_attempt(&1, %{}, opts),
              &CMS.abandon_media_derivation(&1, %{}, opts)
            ] do
          assert {:error, %Ash.Error.Forbidden{}} = write.(item)
        end

        closed = [authorize_with: :error] ++ opts

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.list_media_derivation_due(now, 32, now, closed)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.list_media_derivation_given_up(32, now, closed)
      end

      unchanged = reload(item)
      assert unchanged.derive_pending_since == item.derive_pending_since
      assert unchanged.width == nil
    end

    test "an editor's own update can't set them" do
      item = waiting!(5)

      for field <- [:derive_pending_since, :derive_attempts, :derive_attempted_at] do
        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.update_media_item(item, %{field => nil}, actor: user(:admin))
      end
    end

    test "the sweep fails, rather than finding nothing, when its grant is gone" do
      waiting!(5)

      capture_log(fn ->
        assert_raise RuntimeError, ~r/incomplete for sites/, fn ->
          Media.with_actor(nil, &DeriveSweepWorker.run/0)
        end
      end)
    end
  end

  test "is scheduled hourly, on a queue of its own that is configured" do
    assert DeriveSweepWorker.__opts__()[:queue] == :media_maintenance
    assert Application.fetch_env!(:kiln_cms, Oban)[:queues][:media_maintenance] == 1
    assert KilnCMS.Application.cron_expression(:media_derive_sweep_cron) == "35 * * * *"
    assert :ok = perform_job(DeriveSweepWorker, %{})
  end
end
