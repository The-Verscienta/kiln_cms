defmodule KilnCMS.Media.HeldUploadRecoveryTest do
  @moduledoc """
  A held audio or video upload outlives its store being away (#3990): the
  sweep asks for its metadata strip again once the store answers, only a strip
  that had the file and failed is counted, and the reaper deletes an upload
  whose file is gone or whose strip failed five times, never one that waited.

  "Hours later" is the sweep's `:now` option or an aged column.
  """
  # async: false: the storage adapter, its roots and hooks, and PATH are
  # VM-global, and the sweep and the reaper read every site.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures

  alias KilnCMS.CMS
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Media
  alias KilnCMS.Media.{AVStripWorker, AVWorker, DeriveSweepWorker, Ingest, QuarantineReaper}
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  @down {:error, {:http_error, 503, %{status_code: 503, body: ""}}}

  setup do
    root = tmp_dir("pub")
    private_root = tmp_dir("priv")

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    # Another item's file, from before any upload here.
    old = Path.join(private_root, "other.bin")
    File.write!(old, "x")
    File.touch!(old, System.os_time(:second) - 90 * 24 * 3600)

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root, private_root: private_root}
  end

  defp tmp_dir(name) do
    dir = Path.join(System.tmp_dir!(), "kiln_held_#{name}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)
  defp later(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)
  defp reload(item), do: Ash.get!(MediaItem, item.id, authorize?: false, tenant: item.org_id)
  defp stored?(item), do: match?({:ok, _}, Ash.get(MediaItem, item.id, authorize?: false))

  # An upload held since `hours` ago, its file in private storage. ffmpeg can't
  # remux the bytes, so a strip that works promotes them as they arrived.
  defp held!(hours, attrs \\ %{}) do
    key = Storage.generate_key_with_ext(".mp4")
    src = Path.join(System.tmp_dir!(), "held-#{key}")
    File.write!(src, "not really a video")
    on_exit(fn -> File.rm(src) end)
    {:ok, ^key} = Storage.Local.store_private(key, src)

    Ash.Seed.seed!(
      MediaItem,
      Map.merge(
        %{
          filename: "clip.mp4",
          content_type: "video/mp4",
          byte_size: 18,
          storage_key: key,
          url: Storage.url(key),
          org_id: KilnCMS.Accounts.default_org_id(),
          quarantined: true,
          inserted_at: hours_ago(hours)
        },
        attrs
      )
    )
  end

  defp file?(item), do: match?({:ok, _}, Storage.Local.fetch_private(item.storage_key))

  defp sweep(opts \\ []) do
    {result, log} = with_log(fn -> DeriveSweepWorker.run(opts) end)
    Map.put(result, :log, log)
  end

  defp reap do
    {count, log} = with_log(fn -> QuarantineReaper.run() end)
    {count, log}
  end

  defp strips, do: all_enqueued(worker: AVStripWorker)

  defp drain do
    {result, _log} = with_log(fn -> Oban.drain_queue(queue: :media) end)
    result
  end

  # The sweep asks, and the strip runs. `:now` lies past any backoff.
  defp sweep_and_strip do
    assert %{strips: 1} = sweep(now: later(48))
    drain()
  end

  # Free space reads as zero, so every strip stops with the file in hand.
  defp no_temp_space do
    header = "Filesystem 1024-blocks Used Available Capacity Mounted"
    stub_bin([{"ffmpeg", "exit 1"}, {"df", "echo '#{header}'; echo 'disk 1 1 0 100% /'"}])
  end

  # The sweep asks, and the strip's process is killed while ffmpeg runs, as a
  # job's timeout or a dying node does.
  defp sweep_and_kill_strip(tmp) do
    assert %{strips: 1} = sweep(now: later(48))
    assert [%Oban.Job{} = job] = strips()
    started = Path.join(tmp, "started")
    File.rm(started)

    {pid, ref} = spawn_monitor(fn -> AVStripWorker.perform(job) end)
    wait_for(fn -> File.exists?(started) end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Oban.cancel_job(job.id)
  end

  defp wait_for(done?, tries \\ 500) do
    cond do
      done?.() -> :ok
      tries == 0 -> flunk("ffmpeg never started")
      true -> Process.sleep(20) && wait_for(done?, tries - 1)
    end
  end

  # An ffmpeg that never ends. Its temp directory is the test's own: a killed
  # strip leaves its download there.
  defp hanging_ffmpeg do
    tmp = tmp_dir("tmp")
    before = System.get_env("TMPDIR")
    System.put_env("TMPDIR", tmp)

    on_exit(fn ->
      if before, do: System.put_env("TMPDIR", before), else: System.delete_env("TMPDIR")
      File.rm_rf!(tmp)
    end)

    stub_bin([{"ffmpeg", "touch '#{tmp}/started'; exec sleep 60"}])
    tmp
  end

  defp stub_bin(programs) do
    bin = tmp_dir("bin")
    path = System.fetch_env!("PATH")

    for {name, body} <- programs do
      File.write!(Path.join(bin, name), "#!/bin/sh\n#{body}\n")
      File.chmod!(Path.join(bin, name), 0o755)
    end

    System.put_env("PATH", bin <> ":/usr/bin:/bin")

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf!(bin)
    end)
  end

  describe "an outage longer than the minimum age" do
    test "the upload waits, with a line in the log on every run, and is then stripped" do
      item = held!(72)
      HookedStorage.install(%{fetch_private_range: @down})

      for _run <- 1..2 do
        assert %{strips: 0, stores_skipped: 1, log: log} = sweep()
        assert log =~ "the operator's store, private copy did not answer (HTTP 503)"
        assert {0, log} = reap()
        assert log =~ "Keeping 1 quarantined upload(s) in the operator's store, private copy"
        assert log =~ "it did not answer (HTTP 503)"
      end

      assert strips() == []
      assert %{quarantined: true, derive_attempts: 0} = reload(item)

      # Back, and the reaper is the first to run.
      HookedStorage.install(%{})
      assert {0, log} = reap()
      assert log =~ "(media #{item.id}): their metadata strip has not failed 5 times yet"

      assert %{strips: 1, stores_skipped: 0} = sweep()
      assert %{success: 1} = drain()

      released = reload(item)
      refute released.quarantined
      assert {:ok, "not really a video"} = Storage.fetch(item.storage_key)
      refute file?(item)
      assert [_] = all_enqueued(worker: AVWorker)
      # Derivation starts its own count.
      assert %{derive_attempts: 0, derive_attempted_at: nil} = released
      assert released.derive_pending_since
    end

    test "a volume that isn't mounted, written to or not, is not a missing file",
         %{private_root: private_root} do
      item = held!(72, %{derive_attempts: 5})
      away = private_root <> "_volume"
      File.rename!(private_root, away)
      File.mkdir_p!(private_root)
      on_exit(fn -> File.rm_rf!(away) end)

      assert {0, log} = reap()
      assert log =~ "it did not answer (no such bucket, or an empty directory)"

      # An upload made meanwhile lands in the bare mount point.
      held!(0)
      assert {0, log} = reap()
      assert log =~ "Kiln has not confirmed yet"

      # The strip sees a missing file there. That isn't counted.
      Ash.Seed.update!(item, %{derive_attempts: 0})
      assert %{strips: 2} = sweep(now: later(48))
      drain()
      assert %{quarantined: true, derive_attempts: 0} = reload(item)
      assert %{derive_attempted_at: %DateTime{}} = reload(item)
    end

    test "one store away holds up neither another nor another site" do
      profile =
        Ash.Seed.update!(held!(72), %{storage_profile_id: Ecto.UUID.generate()})

      there = held!(72, %{org_id: org("held-#{System.unique_integer([:positive])}").id})

      assert %{strips: 1, stores_skipped: 1} = sweep()
      assert [%{args: %{"media_item_id" => id}}] = strips()
      assert id == there.id
      assert {0, log} = reap()
      assert log =~ "storage profile #{profile.storage_profile_id}"
      assert stored?(profile)
    end
  end

  describe "a public directory whose volume isn't mounted (#4020)" do
    # A released item whose file was put in the public directory.
    defp released!(attrs \\ %{}) do
      item = held!(100, Map.merge(%{quarantined: false}, attrs))
      Storage.Local.delete_private(item.storage_key)
      item
    end

    defp unmount(root) do
      File.rename!(root, root <> "_volume")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root <> "_volume") end)
    end

    defp mount(root) do
      File.rm_rf!(root)
      File.rename!(root <> "_volume", root)
    end

    test "holds the upload and its private file, uncounted, until it is back", %{root: root} do
      other = released!()
      File.write!(Path.join(root, other.storage_key), "x")
      unmount(root)
      # What a filesystem or the boot check leaves in a bare mount point.
      File.write!(Path.join(root, ".kiln-write-probe"), "")

      item = held!(72, %{derive_attempts: 4})
      {:ok, _} = Oban.insert(Ingest.strip_job(item))

      # The upload's own job is tried again, and isn't counted.
      {%{failure: 1}, log} = with_log(fn -> Oban.drain_queue(queue: :media) end)
      assert log =~ "the public media directory looks like the mount point"
      assert [%{state: "retryable"} = job] = KilnCMS.Repo.all(Oban.Job)
      Oban.cancel_job(job.id)

      # Nor does the sweep ask, which would only lengthen the wait (#4021).
      for _run <- 1..3 do
        assert %{strips: 0, stores_skipped: 1} = sweep(now: later(48))
        assert %{quarantined: true, derive_attempts: 4} = reload(item)
        assert {0, _log} = reap()
      end

      assert file?(item)
      refute File.exists?(Path.join(root, item.storage_key))

      mount(root)
      assert %{success: 1} = sweep_and_strip()
      refute reload(item).quarantined
      refute file?(item)
      assert File.read!(Path.join(root, item.storage_key)) == "not really a video"
    end

    test "is asked again right before the copy is stored", %{root: root} do
      other = released!()
      File.write!(Path.join(root, other.storage_key), "x")
      item = held!(72)
      stub_bin([{"ffmpeg", "rm -f '#{root}'/*; exit 1"}])

      assert %{discard: 1} = sweep_and_strip()
      assert %{quarantined: true, derive_attempts: 0} = reload(item)
      assert file?(item)
      assert File.ls!(root) == []
    end

    test "a new installation's empty directory takes the first upload", %{root: root} do
      item = held!(72)
      # None of these says there is a file in the public directory.
      held!(0)
      released!(%{audience: :member})
      released!(%{storage_profile_id: Ecto.UUID.generate()})
      released!(%{image_backend: "elsewhere"})
      released!(%{storage_key: nil})

      {:ok, _} = Oban.insert(Ingest.strip_job(item))
      assert %{success: 1} = drain()
      refute reload(item).quarantined
      refute file?(item)
      assert File.exists?(Path.join(root, item.storage_key))
    end

    test "another site's row, and one in the trash, say files should be there" do
      for attrs <- [
            %{org_id: org("held-#{System.unique_integer([:positive])}").id},
            %{archived_at: DateTime.utc_now()}
          ] do
        other = released!(attrs)
        item = held!(0)
        assert {:error, :public_volume_away} = Media.StoreProbe.public_dir_ready(item)
        KilnCMS.Repo.query!("DELETE FROM media_items WHERE id = $1", [Ecto.UUID.dump!(other.id)])
        assert :ok = Media.StoreProbe.public_dir_ready(item)
      end
    end

    test "a public copy that can't be read back whole keeps the private one", %{root: root} do
      item = held!(72)

      cut_short = fn key -> File.write!(Path.join(root, key), "not") end

      for hooks <- [%{fetch_range: @down}, %{fetch_range: {:error, :enoent}}, %{store: cut_short}] do
        HookedStorage.install(hooks)
        assert %{discard: 1} = sweep_and_strip()
        assert %{quarantined: true, derive_attempts: 0} = reload(item)
        assert file?(item)
      end

      HookedStorage.install(%{})
      assert %{success: 1} = sweep_and_strip()
      refute file?(item)
    end
  end

  test "a copy that failed, or can't be read back, is withdrawn if its upload was purged",
       %{root: root} do
    for {stored, read} <- [{:ok, @down}, {{:error, :eio}, @down}] do
      item = held!(72)

      HookedStorage.install(%{
        store: fn ->
          CMS.purge_quarantined_media_item(item, actor: Media.system(), tenant: item.org_id)
          stored
        end,
        fetch_range: read
      })

      assert %{success: 1} = sweep_and_strip()
      assert File.ls!(root) == []
      refute file?(item)
    end
  end

  describe "what counts as a failed strip" do
    test "five killed while ffmpeg ran; then the reaper takes it, and not before" do
      item = held!(72)
      tmp = hanging_ffmpeg()

      for n <- 1..5 do
        assert {0, _log} = reap()
        sweep_and_kill_strip(tmp)
        assert reload(item).derive_attempts == n
      end

      assert {1, log} = reap()
      assert log =~ "its metadata strip failed 5 times while storage was answering"
      refute stored?(item)
      refute file?(item)
    end

    test "not the upload's own job" do
      item = held!(72)
      {:ok, _} = Oban.insert(Ingest.strip_job(item))
      tmp = hanging_ffmpeg()
      assert [job] = strips()

      {pid, ref} = spawn_monitor(fn -> AVStripWorker.perform(job) end)
      wait_for(fn -> File.exists?(Path.join(tmp, "started")) end)
      assert reload(item).derive_attempts == 0
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    test "not one that found the temp disk full, however often" do
      no_temp_space()
      item = held!(72, %{derive_attempts: 4})

      for _run <- 1..6 do
        assert %{discard: 1} = sweep_and_strip()
        assert %{quarantined: true, derive_attempts: 4} = reload(item)
        assert {0, log} = reap()
        assert log =~ "has not failed 5 times yet"
      end

      assert file?(item)
    end

    test "not a private read that fails, raises or finds nothing" do
      item = held!(72)

      for hook <- [
            @down,
            {:error, :eio},
            {:error, {:http_error, 403, %{status_code: 403, body: ""}}},
            {:error, :not_found},
            fn -> raise "the job was killed here" end
          ] do
        assert %{strips: 1} = sweep(now: later(48))
        HookedStorage.install(%{fetch_private_range: hook})
        drain()
        HookedStorage.install(%{})
        assert %{quarantined: true, derive_attempts: 0} = reload(item)
      end

      assert {0, _log} = reap()
    end

    test "not a public store that is away, whether it answers with an error or the job dies in it" do
      item = held!(72)

      for hook <- [
            {:error, :eio},
            fn -> raise "the job was killed here" end,
            {:before, fn _key -> raise "the job was killed here" end}
          ] do
        HookedStorage.install(%{store: hook})
        assert %{discard: 1} = sweep_and_strip()
        assert %{quarantined: true, derive_attempts: 0} = reload(item)
      end

      assert {0, log} = reap()
      assert log =~ "has not failed 5 times yet"
      assert file?(item)
    end

    test "is out of the count again while its copy is being stored" do
      item = held!(72, %{derive_attempts: 4})
      test = self()

      HookedStorage.install(%{
        store: fn ->
          send(test, {:count, reload(item).derive_attempts})
          {:error, :eio}
        end
      })

      sweep_and_strip()
      assert_received {:count, 4}
    end

    test "not one whose download left it no time to run" do
      limit = KilnCMS.AVProcessor.wall_clock_ms()
      refute AVStripWorker.time_to_strip?(limit)
      refute AVStripWorker.time_to_strip?(-1)
      assert AVStripWorker.time_to_strip?(limit + :timer.minutes(1))
      assert AVStripWorker.time_to_strip?(AVStripWorker.timeout(%Oban.Job{}))
    end

    test "a strip whose upload was purged meanwhile ends quietly" do
      item = held!(72)

      HookedStorage.install(%{
        fetch_private_range: fn ->
          CMS.purge_quarantined_media_item(item, actor: Media.system(), tenant: item.org_id)
        end
      })

      {:ok, _} = Oban.insert(Ingest.strip_job(item, source: "sweep"))
      assert %{success: 1} = drain()
      assert {:error, _} = Storage.fetch(item.storage_key)
    end
  end

  describe "the reaper" do
    test "takes an upload whose file is gone, without a failed strip", ctx do
      item = held!(25)
      mark_volume!(ctx)
      Storage.Local.delete_private(item.storage_key)

      assert {1, log} = reap()
      assert log =~ "its file is gone from the operator's store, private copy"
      refute stored?(item)
    end

    test "leaves one younger than the minimum age, whatever else is true" do
      item = held!(23, %{derive_attempts: 9})
      Storage.Local.delete_private(item.storage_key)
      assert {0, ""} = reap()
      assert stored?(item)
    end

    # The directories are volumes, marked before any upload here.
    defp mark_volume!(ctx) do
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
        root: ctx.root,
        private_root: ctx.private_root,
        base_url: "/uploads",
        on_volume?: fn _dir -> true end
      )

      :marked = KilnCMS.Storage.LocalVolume.establish(:private)
      KilnCMS.Repo.query!("UPDATE storage_markers SET updated_at = $1", [hours_ago(1000)])
    end

    # What S3 says without `s3:ListBucket`, and a proxy whose backend is down.
    test "never takes one whose store won't say whether the file is there" do
      item = held!(72, %{derive_attempts: 9})

      for {status, reason} <- [{403, "HTTP 403"}, {404, "doesn't say what is missing"}] do
        HookedStorage.install(%{
          fetch_private_range: {:error, {:http_error, status, %{status_code: status, body: ""}}}
        })

        assert {0, log} = reap()
        assert log =~ "would not say whether their files are there"
        assert log =~ reason
      end

      assert stored?(item)
    end

    test "decides on the count as it is now, not as the scan read it" do
      item = held!(72, %{derive_attempts: 5})

      # The fifth strip failed on a store and took its count back.
      HookedStorage.install(%{
        fetch_private_range: fn -> Ash.Seed.update!(item, %{derive_attempts: 4}) end
      })

      assert {0, _log} = reap()
      assert stored?(item)
    end

    test "leaves an upload whose strip released it after the scan, without a word" do
      item = held!(72)

      HookedStorage.install(%{
        fetch_private_range:
          {:before,
           fn _key ->
             CMS.release_media_quarantine!(item, %{}, actor: Media.system(), tenant: item.org_id)
             {:error, :not_found}
           end}
      })

      assert {0, log} = reap()
      refute log =~ "Reaping"
      refute reload(item).quarantined
    end

    test "one unreadable file doesn't stop the others of its store; a store that is away does" do
      items = for _ <- 1..3, do: held!(72, %{derive_attempts: 5})
      bad = hd(items)

      only_bad = fn key -> if key == bad.storage_key, do: {:error, :eacces} end
      HookedStorage.install(%{fetch_private_range: {:before, only_bad}})
      assert {2, log} = reap()
      assert log =~ "Keeping 1 quarantined upload(s)"
      assert stored?(bad)

      for _ <- 1..12, do: held!(72, %{derive_attempts: 5})
      {:ok, probes} = Agent.start_link(fn -> 0 end)

      down = fn _key ->
        Agent.update(probes, &(&1 + 1))
        @down
      end

      HookedStorage.install(%{fetch_private_range: {:before, down}})
      assert {0, log} = reap()
      assert log =~ "Keeping 13 quarantined upload(s)"
      # One chunk, not all of them.
      assert Agent.get(probes, & &1) == 10
    end

    test "says so when a strip's job was left running by a node that died" do
      item = held!(72)
      {:ok, job} = Oban.insert(Ingest.strip_job(item))
      started = DateTime.add(DateTime.utc_now(), -3, :hour)

      job
      |> Ecto.Changeset.change(state: "executing", attempted_at: started)
      |> KilnCMS.Repo.update!()

      assert {0, log} = reap()
      assert log =~ "its job is still marked running"
    end

    test "drops a row that names no file and touches no storage" do
      item = held!(72)
      key = item.storage_key
      Ash.Seed.update!(item, %{storage_key: nil})
      assert {1, _log} = reap()
      refute stored?(item)
      assert {:ok, _} = Storage.fetch_private(key)
    end
  end

  describe "the sweep" do
    test "leaves an upload to its own job for an hour, and never adds a second" do
      held!(0)
      waiting = held!(72)
      {:ok, _} = Oban.insert(Ingest.strip_job(waiting))

      assert %{strips: 0} = sweep()
      assert reload(waiting).derive_attempted_at == nil
    end

    test "takes neither a trashed upload nor a released item" do
      held!(72, %{archived_at: DateTime.utc_now()})
      held!(72, %{quarantined: false})
      assert %{strips: 0} = sweep()
    end

    # #3901: the upload's own strip ends quietly while the item is in the
    # trash, and nothing is enqueued on restore.
    test "strips an upload that was trashed before its strip ran, once it is restored" do
      item = held!(0)
      {:ok, _} = Oban.insert(Ingest.strip_job(item))
      :ok = CMS.destroy_media_item(item, authorize?: false)

      assert %{success: 1} = drain()
      assert %{strips: 0} = sweep(now: later(48))

      assert [%{quarantined: true} = trashed] = CMS.list_trashed_media_items!(authorize?: false)
      {:ok, _} = CMS.restore_media_item(trashed, authorize?: false)
      assert strips() == []
      assert file?(item)

      assert %{success: 1} = sweep_and_strip()

      refute reload(item).quarantined
      refute file?(item)
      assert {:ok, "not really a video"} = Storage.fetch(item.storage_key)
    end

    test "waits half the time from upload to last attempt, up to a week" do
      # Attempted an hour after the upload, then 24 days after it.
      early = held!(10, %{derive_attempted_at: hours_ago(9)})
      late = held!(24 * 31, %{derive_attempted_at: hours_ago(24 * 7)})

      due = fn at ->
        {:ok, rows} =
          CMS.list_media_strip_due(later(1), at,
            actor: Media.system(),
            tenant: early.org_id,
            authorize_with: :error
          )

        rows |> Enum.map(& &1.id) |> Enum.sort()
      end

      assert due.(DateTime.add(hours_ago(9), 29, :minute)) == []
      assert due.(DateTime.add(hours_ago(9), 31, :minute)) == [early.id]
      assert due.(later(-1)) == [early.id]
      assert due.(later(1)) == Enum.sort([early.id, late.id])
    end

    test "gives the strip its size, cap and one attempt, at the lowest priority" do
      item = held!(72)
      assert %{strips: 1} = sweep()
      assert [%{args: args, max_attempts: 1, priority: 9}] = strips()

      assert args == %{
               "media_item_id" => item.id,
               "org_id" => item.org_id,
               "ext" => ".mp4",
               "max_bytes" => 500_000_000,
               "byte_size" => 18,
               "source" => "sweep"
             }
    end
  end

  describe "who may" do
    defp user(role) do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "held-#{role}-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: role
      })
    end

    test "nobody but the media pipeline runs the actions, an admin included" do
      item = held!(72)
      now = DateTime.utc_now()

      for actor <- [
            nil,
            user(:viewer),
            user(:editor),
            user(:admin),
            KilnCMS.SystemActor.new(:publish_gate)
          ] do
        opts = [actor: actor, tenant: item.org_id]

        for write <- [
              &CMS.record_media_strip_attempt(&1, %{}, opts),
              &CMS.count_media_strip_attempt(&1, %{}, opts),
              &CMS.excuse_media_strip_attempt(&1, %{}, opts)
            ] do
          assert {:error, %Ash.Error.Forbidden{}} = write.(item)
        end

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.list_media_strip_due(now, now, [authorize_with: :error] ++ opts)
      end

      assert %{derive_attempts: 0, derive_attempted_at: nil} = reload(item)
    end

    test "the writes take only a held row, and only the attempt that was read" do
      opts = [actor: Media.system(), tenant: KilnCMS.Accounts.default_org_id()]
      released = held!(72, %{quarantined: false})
      retried = held!(72)
      Ash.Seed.update!(retried, %{derive_attempted_at: hours_ago(1)})

      for item <- [released, retried],
          write <- [
            &CMS.record_media_strip_attempt/3,
            &CMS.count_media_strip_attempt/3,
            &CMS.excuse_media_strip_attempt/3
          ] do
        assert {:error, error} = write.(item, %{}, opts)
        assert Media.Derivation.stale?(error)
      end
    end

    test "the count never goes below zero" do
      item = held!(72)

      assert {:ok, %{derive_attempts: 0}} =
               CMS.excuse_media_strip_attempt(item, %{},
                 actor: Media.system(),
                 tenant: item.org_id
               )
    end

    test "the sweep fails, rather than finding nothing, when its grant is gone" do
      held!(72)

      capture_log(fn ->
        assert_raise RuntimeError, ~r/incomplete for sites/, fn ->
          Media.with_actor(nil, &DeriveSweepWorker.run/0)
        end
      end)
    end
  end

  test "a held upload is not given up on as a missing poster" do
    item = held!(24 * 40, %{derive_pending_since: hours_ago(24 * 40)})
    Ash.Seed.update!(item, %{derive_attempted_at: hours_ago(1)})
    assert %{given_up: 0} = sweep()
  end
end
