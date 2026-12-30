defmodule KilnCMS.Backups.RetentionRunTest do
  @moduledoc """
  `Retention.run/2` against a real backup directory and run history (#2219):
  the importer first, the scan, failing closed, the last look before each
  delete, and the run history marking what went. The rules themselves are
  covered pure in `RetentionTest`.
  """
  # `async: false`: points `:kiln_cms, KilnCMS.Backups` at a temp directory
  # (`Application.put_env` is VM-global).
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.BackupSchedules, only: [schedule!: 1, platform_admin: 0]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Importer, Presence, Recorder, Retention}
  alias KilnCMS.Backups.Retention.Policy

  @moduletag :capture_log

  @day 24 * 3600
  @old "20200101-000000"
  @older "20190101-000000"
  @new "20260801-000000"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_retention_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, dir: dir, keep_days: 14)
    )

    on_exit(fn ->
      File.chmod(Path.join(dir, "media"), 0o700)
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
    end)

    %{dir: dir}
  end

  # A file `days` days old under `sub`.
  defp put(dir, sub, name, days, content \\ "x") do
    path = Path.join([dir, sub, name])
    File.write!(path, content)
    File.touch!(path, System.os_time(:second) - round(days * @day))
    path
  end

  defp dump(dir, stamp, days) do
    put(dir, "db", "kiln-db-#{stamp}.dump", days)
    sidecar(dir, :db, stamp, ["kiln-db-#{stamp}.dump"], days)
  end

  # One `restore.sh` takes: an imported backup beside another is failed (#4099).
  defp sidecar(dir, kind, stamp, names, days) do
    lines = Enum.map_join(names, &"#{String.duplicate("a", 64)}  #{&1}\n")
    put(dir, Artifact.subdir(kind), Artifact.sidecar_name(kind, stamp), days, lines)
  end

  defp media_set(dir, stamp, ages, sidecar_age \\ nil) do
    for {age, i} <- Enum.with_index(ages, 1),
        do: put(dir, "media", Artifact.part_name(stamp, i), age)

    names = for {_age, i} <- Enum.with_index(ages, 1), do: Artifact.part_name(stamp, i)
    sidecar(dir, :media, stamp, names, sidecar_age || Enum.max(ages))
  end

  # A complete, settled (imported, so verified) backup of both kinds, a day old.
  defp newest(dir) do
    dump(dir, @new, 1)
    put(dir, "media", "kiln-media-#{@new}.tar.gz", 1)
  end

  # The backups left, without the last-good markers a run now writes (#2219);
  # `goods/1` lists those, and the tests that are about them use it.
  defp left(dir) do
    for sub <- ["db", "media"],
        name <- File.ls!(Path.join(dir, sub)),
        Artifact.parse_good_name(name) == :error,
        Artifact.parse_hold_name(name) == :error,
        do: "#{sub}/#{name}"
  end

  defp holds(dir) do
    for sub <- ["db", "media"],
        name <- Enum.sort(File.ls!(Path.join(dir, sub))),
        String.ends_with?(name, ".hold"),
        do: "#{sub}/#{name}"
  end

  # Sorted: `File.ls!/1` returns directory order, which ext4 hashes, so an
  # unsorted list matched only on some filesystems.
  defp goods(dir) do
    for sub <- ["db", "media"],
        name <- Enum.sort(File.ls!(Path.join(dir, sub))),
        String.ends_with?(name, ".good"),
        do: "#{sub}/#{name}"
  end

  defp stored(stamp), do: Backups.get_run_by_stamp!(stamp, actor: Backups.system())

  describe "run/2" do
    test "imports cron-made backups first, classifies them by their rows, marks the pruned",
         %{dir: dir} do
      for stamp <- [@older, @old, @new], do: put(dir, "db", "kiln-db-#{stamp}.dump", 30)

      assert {:ok, %{deleted: deleted, units: 2, plan: plan}} = Retention.run(dir)

      assert Enum.sort(deleted) == ["kiln-db-#{@older}.dump", "kiln-db-#{@old}.dump"]
      assert left(dir) == ["db/kiln-db-#{@new}.dump"]

      # Kept because its imported row makes it the newest VERIFIED backup.
      assert [%{stamp: @new, reason: :newest_verified}] = plan.keep

      for stamp <- [@older, @old] do
        assert [%{destinations: %{"local" => %{"status" => "pruned"}}}] = stored(stamp).artifacts
      end

      assert [%{destinations: %{"local" => %{"status" => "ok"}}}] = stored(@new).artifacts
    end

    test "a cron dump beside an empty sidecar doesn't cost the older good one (#4099)",
         %{dir: dir} do
      for stamp <- [@older, @old], do: put(dir, "db", "kiln-db-#{stamp}.dump", 30)
      put(dir, "db", "kiln-db-#{@new}.dump", 20)
      put(dir, "db", Artifact.sidecar_name(:db, @new), 20, "")

      assert {:ok, %{deleted: deleted}} = Retention.run(dir)
      assert deleted == ["kiln-db-#{@older}.dump"]

      assert %{status: :failed, error: "empty checksum sidecar"} = stored(@new)
      assert goods(dir) == ["db/kiln-#{@old}.good"]
      # Cron's prune would take one or the other for the newest.
      assert holds(dir) == ["db/kiln-#{@old}.hold", "db/kiln-#{@new}.hold"]
    end

    test "a bad repair leaves the older good dump to both prunes (#4099)", %{dir: dir} do
      put(dir, "db", "kiln-db-#{@old}.dump", 30)
      put(dir, "db", "kiln-db-#{@new}.dump", 20)
      hex = String.duplicate("a", 64)

      for {contents, days} <- [
            {"", 20},
            {"\n", 20},
            {"#{hex}  db/kiln-db-#{@new}.dump\n", 20},
            # Well formed, but still settling.
            {"#{hex}  kiln-db-#{@new}.dump\n", 0}
          ] do
        put(dir, "db", Artifact.sidecar_name(:db, @new), days, contents)
        assert {:ok, %{deleted: []}} = Retention.run(dir)
        assert %{status: :failed} = stored(@new)
        assert goods(dir) == ["db/kiln-#{@old}.good"]
        assert holds(dir) == ["db/kiln-#{@old}.hold", "db/kiln-#{@new}.hold"]

        assert {_out, 0} =
                 System.cmd("bash", ["scripts/backup.sh", "prune"],
                   env: [{"BACKUP_DIR", dir}, {"BACKUP_KEEP_DAYS", "14"}],
                   stderr_to_stdout: true
                 )

        assert "db/kiln-db-#{@old}.dump" in left(dir)
        assert "db/kiln-db-#{@new}.dump" in left(dir)
      end

      # Judged good again, but with a checksum that isn't the dump's, which
      # nobody compared: the older one still stays, for both prunes.
      put(dir, "db", Artifact.sidecar_name(:db, @new), 20, "#{hex}  kiln-db-#{@new}.dump\n")

      for _pass <- 1..2 do
        assert {:ok, %{deleted: []}} = Retention.run(dir)
        assert %{status: :succeeded} = stored(@new)
        assert goods(dir) == ["db/kiln-#{@old}.good"]
        assert holds(dir) == ["db/kiln-#{@old}.hold", "db/kiln-#{@new}.hold"]
      end

      # The next good backup takes the slot, and both go.
      newer = Calendar.strftime(DateTime.add(DateTime.utc_now(), -1, :day), "%Y%m%d-%H%M%S")
      put(dir, "db", "kiln-db-#{newer}.dump", 1)
      assert {:ok, %{deleted: deleted}} = Retention.run(dir)
      assert "kiln-db-#{@old}.dump" in deleted
      assert "kiln-db-#{@new}.dump" in deleted
      assert goods(dir) == ["db/kiln-#{newer}.good"]
      assert holds(dir) == []
    end

    for shape <- [:db, :single, :parts] do
      @shape shape

      test "#{shape}: a malformed sidecar makes neither prune delete what it kept (#4099)",
           %{dir: dir} do
        names = fn stamp ->
          case @shape do
            :db -> ["kiln-db-#{stamp}.dump"]
            :single -> ["kiln-media-#{stamp}.tar.gz"]
            :parts -> for n <- 1..2, do: Artifact.part_name(stamp, n)
          end
        end

        {sub, kind} = if @shape == :db, do: {"db", :db}, else: {"media", :media}
        hex = String.duplicate("a", 64)

        # Three old backups, all recorded as good, the way an earlier release
        # did; then what both prunes leave when the newest one's sidecar has
        # `prefix` before the file names.
        pruned = fn prefix ->
          for {stamp, days} <- [{@older, 60}, {@old, 40}, {@new, 20}] do
            for name <- names.(stamp), do: put(dir, sub, name, days)
            lines = Enum.map_join(names.(stamp), &"#{hex}  #{&1}\n")
            put(dir, sub, Artifact.sidecar_name(kind, stamp), days, lines)
          end

          assert {:ok, %{imported: 3}} = Importer.run()
          lines = Enum.map_join(names.(@new), &"#{hex}  #{prefix}#{&1}\n")
          put(dir, sub, Artifact.sidecar_name(kind, @new), 20, lines)

          assert {:ok, _} = Retention.run(dir)
          app = left(dir)

          assert {_out, 0} =
                   System.cmd("bash", ["scripts/backup.sh", "prune"],
                     env: [{"BACKUP_DIR", dir}, {"BACKUP_KEEP_DAYS", "14"}],
                     stderr_to_stdout: true
                   )

          assert Enum.sort(left(dir)) == Enum.sort(app)
          result = {MapSet.new(app), stored(@new), goods(dir)}

          for sub <- ["db", "media"],
              name <- File.ls!(Path.join(dir, sub)),
              do: File.rm!(Path.join([dir, sub, name]))

          KilnCMS.Repo.query!("DELETE FROM backup_runs")
          result
        end

        {whole, %{status: :succeeded}, [good]} = pruned.("")
        assert good == "#{sub}/kiln-#{@new}.good"
        {kept, run, goods} = pruned.("./")

        assert %{status: :failed, error: "malformed checksum sidecar"} = run
        assert goods == ["#{sub}/kiln-#{@old}.good"]
        assert MapSet.subset?(whole, kept)
        # And the older good one, which went before.
        for name <- names.(@old), do: assert("#{sub}/#{name}" in kept)
        refute Enum.any?(names.(@old), &("#{sub}/#{&1}" in whole))
      end
    end

    test "an Interrupted run that finished beside an empty sidecar keeps its other kind (#4099)",
         %{dir: dir} do
      schedule!(%{keep_count: 1})
      dump(dir, @old, 30)
      put(dir, "media", "kiln-media-#{@old}.tar.gz", 30)
      partial = put(dir, "media", Artifact.sidecar_name(:media, @old) <> ".partial", 30)

      assert {:ok, %{imported: 1}} = Importer.run()
      assert stored(@old).error == Importer.interrupted_message()
      File.rm!(partial)
      put(dir, "media", Artifact.sidecar_name(:media, @old), 30, "")

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)
      assert %{status: :failed, error: "empty checksum sidecar"} = stored(@old)
      assert %{reason: {:keep_count, [_id]}} = Enum.find(plan.keep, &(&1.kind == :db))
    end

    test "a whole old unit goes, sidecars included", %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [400, 380, 365])
      dump(dir, @old, 365)

      assert {:ok, %{deleted: deleted, units: 2}} = Retention.run(dir)

      assert Enum.sort(deleted) ==
               Enum.sort([
                 "kiln-media-#{@old}.part01.tar.gz",
                 "kiln-media-#{@old}.part02.tar.gz",
                 "kiln-media-#{@old}.part03.tar.gz",
                 "kiln-media-#{@old}.sha256",
                 "kiln-db-#{@old}.dump",
                 "kiln-db-#{@old}.sha256"
               ])

      assert Enum.all?(left(dir), &String.contains?(&1, @new))
    end

    test "one very old member does not take a unit with a fresh newest member", %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [365, 0], 365)

      assert {:ok, %{deleted: []}} = Retention.run(dir)
      assert length(left(dir)) == 6
    end

    test "the database and the media of one stamp age independently", %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [365, 365])
      dump(dir, @old, 0.5)

      assert {:ok, %{deleted: deleted}} = Retention.run(dir)
      assert Enum.all?(deleted, &String.starts_with?(&1, "kiln-media-#{@old}"))
      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@old}.dump"]))
    end

    test "the (keep_days + 1) day boundary matches the shell", %{dir: dir} do
      newest(dir)
      media_set(dir, "20200101-000000", [14.9])
      media_set(dir, "20200202-000000", [15.1])

      assert {:ok, %{deleted: deleted}} = Retention.run(dir)

      assert Enum.sort(deleted) == [
               "kiln-media-20200202-000000.part01.tar.gz",
               "kiln-media-20200202-000000.sha256"
             ]
    end

    test "the newest complete unit stays even when it is old and nothing is verified",
         %{dir: dir} do
      # Parts without their sidecar: incomplete, so @new protects nothing and
      # the older complete set is the newest complete one.
      put(dir, "media", Artifact.part_name(@new, 1), 400)
      put(dir, "media", Artifact.part_name(@new, 2), 400)
      put(dir, "media", "kiln-media-#{@old}.tar.gz", 400)

      assert {:ok, %{deleted: deleted, plan: plan}} = Retention.run(dir)

      assert Enum.sort(deleted) == [
               Artifact.part_name(@new, 1),
               Artifact.part_name(@new, 2)
             ]

      assert [%{stamp: @old}] = plan.keep
    end

    test ".partial files are never deleted, and .work/<stamp> keeps its units", %{dir: dir} do
      newest(dir)
      partial = put(dir, "media", "kiln-media-#{@older}.part01.tar.gz.partial", 365)
      dump(dir, @old, 365)
      list = Path.join([dir, ".work", @old, "part01.list"])
      File.mkdir_p!(Path.dirname(list))
      File.write!(list, "x")

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)
      assert File.exists?(partial)
      assert File.exists?(list)
      assert Enum.find(plan.keep, &(&1.stamp == @old)).reason == :in_flight
    end

    # Where a backup step moves a file aside before deleting it (#2818): not a
    # unit, not a stray, never touched.
    test "a .kiln-trash directory is left alone", %{dir: dir} do
      newest(dir)

      inside =
        for {sub, name} <- [
              {"db", "kiln-db-#{@old}.dump"},
              {"media", Artifact.part_name(@old, 1)}
            ] do
          entry = Path.join([dir, sub, ".kiln-trash", "#{@old}.7-1.#{sub}"])
          File.mkdir_p!(entry)
          path = Path.join(entry, name)
          File.write!(path, "x")
          File.touch!(path, System.os_time(:second) - 400 * @day)
          path
        end

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)
      for path <- inside, do: assert(File.exists?(path))
      assert {:ok, inventory} = Retention.scan(dir)
      assert inventory.strays == []
      refute Enum.any?(plan.keep ++ plan.delete, &(&1.stamp == @old))
    end

    test "a fresh .partial keeps its unit in flight", %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [365, 365])
      put(dir, "media", Artifact.part_name(@old, 3) <> ".partial", 0)

      assert {:ok, %{deleted: []}} = Retention.run(dir)
    end

    test "a fresh tagged .partial, a backup step's (#2819), keeps its unit in flight too",
         %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [365, 365])
      put(dir, "media", Artifact.partial_name(Artifact.part_name(@old, 3), "48211-2"), 0)
      dump(dir, @older, 365)
      put(dir, "db", Artifact.partial_name("kiln-db-#{@older}.sha256", 7), 0)

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)
      assert Enum.find(plan.keep, &(&1.stamp == @older)).reason == :in_flight
    end

    test "a recovery point in either directory pins both components", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)
      media_set(dir, @old, [400])
      marker = put(dir, "media", Artifact.keep_name(@old), 400)

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)

      assert %{"db" => :recovery_point, "media" => :recovery_point} =
               for(%{stamp: @old} = e <- plan.keep, into: %{}, do: {e.sub, e.reason})

      assert File.exists?(marker)
    end

    test "a marker is never a stray, never imported, and never removed", %{dir: dir} do
      newest(dir)
      marker = put(dir, "db", Artifact.keep_name(@old), 400)
      odd = put(dir, "db", "kiln-not-a-stamp.keep", 400)
      stray = put(dir, "media", "kiln-media-notes.txt", 400)
      young = put(dir, "media", "kiln-media-other.txt", 0)

      assert {:ok, %{deleted: ["kiln-media-notes.txt"]}} = Retention.run(dir)

      assert File.exists?(marker)
      assert File.exists?(odd)
      assert File.exists?(young)
      refute File.exists?(stray)

      assert {:ok, %{imported: 0}} = Importer.run(dir)
      assert {:ok, nil} = Backups.get_run_by_stamp(@old, actor: Backups.system())
    end

    test "a symlink is never deleted, nor what it points at", %{dir: dir} do
      newest(dir)
      target = Path.join(dir, "elsewhere.dump")
      File.write!(target, "precious")
      link = Path.join([dir, "db", "kiln-db-#{@old}.dump"])
      File.ln_s!(target, link)
      sidecar = put(dir, "db", Artifact.sidecar_name(:db, @old), 400)

      assert {:ok, %{deleted: deleted}} = Retention.run(dir)
      assert deleted == [Path.basename(sidecar)]
      assert {:ok, %{type: :symlink}} = File.lstat(link)
      assert File.read!(target) == "precious"
    end

    test "dry_run plans and deletes nothing", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)

      assert {:ok, %{deleted: [], units: 0, stopped: nil, plan: %{delete: [%{stamp: @old}]}}} =
               Retention.run(dir, dry_run: true)

      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@old}.dump"]))
    end

    test "a policy function's policy is used", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 5)

      assert {:ok, %{deleted: [_, _]}} =
               Retention.run(dir, policy: fn -> {:ok, Policy.legacy(3)} end)
    end
  end

  describe "the last-good marker (#2219)" do
    setup do
      test_pid = self()
      handler = "last-good-failed-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :backups, :last_good, :failed],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:last_good_failed, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok
    end

    test "is written in db/ and media/ for the newest verified unit, empty and 0600",
         %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)

      assert {:ok, %{plan: %{last_good: %{db: @new, media: @new}}}} = Retention.run(dir)

      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@new}.good"]

      for sub <- ["db", "media"] do
        path = Path.join([dir, sub, Artifact.good_name(@new)])
        assert File.read!(path) == ""
        assert File.stat!(path).access == :read_write
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      end
    end

    test "moves: the new marker is written and the kind's old ones removed", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 1)
      put(dir, "db", Artifact.good_name(@old), 1, "")
      put(dir, "db", Artifact.good_name(@older), 1, "")
      put(dir, "media", Artifact.good_name(@old), 1, "")

      assert {:ok, %{deleted: []}} = Retention.run(dir)
      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@new}.good"]
      refute_received {:last_good_failed, _, _}
    end

    test "a stale marker pins nothing in the app: its unit ages as usual", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)
      put(dir, "db", Artifact.good_name(@old), 400, "")

      assert {:ok, %{deleted: deleted, plan: plan}} = Retention.run(dir)
      assert Enum.sort(deleted) == ["kiln-db-#{@old}.dump", Artifact.sidecar_name(:db, @old)]
      refute Enum.any?(plan.delete ++ plan.keep, &(&1.kind == :stray))
      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@new}.good"]
    end

    test "a dry run writes and removes no marker", %{dir: dir} do
      newest(dir)
      put(dir, "db", Artifact.good_name(@old), 1, "")

      assert {:ok, %{plan: %{last_good: %{db: @new}}}} = Retention.run(dir, dry_run: true)
      assert goods(dir) == ["db/kiln-#{@old}.good"]
    end

    test "a kind with no verified unit keeps the marker it has", %{dir: dir} do
      # A part without its sidecar: not complete, so no media unit is verified.
      dump(dir, @new, 1)
      put(dir, "media", Artifact.part_name(@old, 1), 1)
      put(dir, "media", Artifact.good_name(@older), 1, "")

      assert {:ok, %{plan: %{last_good: %{db: @new, media: nil}}}} = Retention.run(dir)
      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@older}.good"]
    end

    test "retention skipped (grant revoked): no marker written or removed", %{dir: dir} do
      newest(dir)
      put(dir, "db", Artifact.good_name(@old), 1, "")

      assert {:error, {:import, _}} = Backups.with_actor(nil, fn -> Retention.run(dir) end)
      assert goods(dir) == ["db/kiln-#{@old}.good"]
    end

    test "a write that fails warns, reports, keeps the old marker, and pruning goes on",
         %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)
      put(dir, "db", Artifact.good_name(@old), 1, "")
      put(dir, "media", Artifact.good_name(@old), 1, "")
      db_marker = Path.join([dir, "db", Artifact.good_name(@new)])

      # Only the db marker's write fails; removing the old one would work.
      create = fn
        ^db_marker -> {:error, :enospc}
        path -> File.write(path, "")
      end

      log =
        capture_log([level: :warning], fn ->
          assert {:ok, %{deleted: deleted}} = Retention.run(dir, create_marker: create)

          assert Enum.sort(deleted) ==
                   Enum.sort(["kiln-db-#{@old}.dump", Artifact.sidecar_name(:db, @old)])
        end)

      assert log =~ "Backup last-good marker db/kiln-#{@new}.good couldn't be written"
      assert_received {:last_good_failed, %{count: 1}, %{kind: :db, stamp: @new, reason: :enospc}}
      assert goods(dir) == ["db/kiln-#{@old}.good", "media/kiln-#{@new}.good"]
    end

    test "a directory it can't write to: the old marker stays, the rest goes on", %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [400])
      put(dir, "db", Artifact.good_name(@old), 1, "")
      db = Path.join(dir, "db")
      File.chmod!(db, 0o500)
      on_exit(fn -> File.chmod(db, 0o700) end)

      if match?({:error, _}, File.write(Path.join(db, "probe"), "")) do
        assert {:ok, %{deleted: deleted}} = Retention.run(dir)
        File.chmod!(db, 0o700)

        assert Enum.sort(deleted) ==
                 Enum.sort([Artifact.part_name(@old, 1), Artifact.sidecar_name(:media, @old)])

        assert_received {:last_good_failed, _, %{kind: :db, reason: :eacces}}
        assert goods(dir) == ["db/kiln-#{@old}.good", "media/kiln-#{@new}.good"]
      else
        # Running as root: permissions don't bind, so there is nothing to test.
        File.chmod!(db, 0o700)
      end
    end

    test "an old marker that is not a regular file is never removed", %{dir: dir} do
      newest(dir)
      File.mkdir_p!(Path.join([dir, "db", Artifact.good_name(@old)]))
      File.ln_s!("/nonexistent", Path.join([dir, "media", Artifact.good_name(@old)]))

      assert {:ok, _} = Retention.run(dir)

      # A marker the app can't clear pins its unit for cron for good: it
      # surfaces in telemetry, not only in the log.
      assert_received {:last_good_failed, %{count: 1}, %{reason: {:not_regular, :directory}}}
      assert_received {:last_good_failed, %{count: 1}, %{reason: {:not_regular, :symlink}}}

      assert goods(dir) == [
               "db/kiln-#{@old}.good",
               "db/kiln-#{@new}.good",
               "media/kiln-#{@old}.good",
               "media/kiln-#{@new}.good"
             ]

      assert File.dir?(Path.join([dir, "db", Artifact.good_name(@old)]))
    end

    test "sync_last_good/1 moves the markers and deletes no backup", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)
      put(dir, "db", Artifact.good_name(@old), 1, "")
      before = Enum.sort(left(dir))

      assert {:ok, %{db: @new, media: @new}} = Retention.sync_last_good(dir)
      assert Enum.sort(left(dir)) == before
      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@new}.good"]
    end

    test "sync_last_good/1 is total: an exit inside it is reported, not raised", %{dir: dir} do
      newest(dir)
      put(dir, "db", Artifact.good_name(@old), 1, "")

      capture_log([level: :warning], fn ->
        assert {:error, {:crashed, :exit}} =
                 Retention.sync_last_good(dir, create_marker: fn _path -> exit(:timeout) end)
      end)

      assert_received {:last_good_failed, %{count: 1}, %{reason: {:crashed, :exit}}}
      assert goods(dir) == ["db/kiln-#{@old}.good"]
    end

    test "sync_last_good/1 fails closed: a refused history writes and removes nothing",
         %{dir: dir} do
      newest(dir)
      put(dir, "db", Artifact.good_name(@old), 1, "")

      log =
        capture_log([level: :warning], fn ->
          assert {:error, {:import, _}} =
                   Backups.with_actor(nil, fn -> Retention.sync_last_good(dir) end)
        end)

      assert log =~ "Backup last-good marker not updated"
      assert_received {:last_good_failed, %{count: 1}, %{reason: {:import, _}}}
      assert goods(dir) == ["db/kiln-#{@old}.good"]
    end
  end

  describe "the schedules' keep rules and hold markers (#2219)" do
    setup %{dir: dir} do
      test_pid = self()
      handler = "hold-failed-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        [[:kiln_cms, :backups, :hold, :failed], [:kiln_cms, :backups, :retention, :skipped]],
        fn event, measurements, metadata, _ ->
          send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Three imported (cron-made) database backups; the newest is also
      # verified, so it holds rules 3 and 4.
      dump(dir, @older, 400)
      dump(dir, @old, 400)
      newest(dir)
      :ok
    end

    test "the default policy reads the schedules: a keep count holds and writes .hold",
         %{dir: dir} do
      schedule!(%{keep_count: 2})

      assert {:ok, %{deleted: deleted, plan: plan}} = Retention.run(dir)

      # Imported backups fill a schedule's keep count ("keep more").
      assert Enum.sort(deleted) == ["kiln-db-#{@older}.dump", Artifact.sidecar_name(:db, @older)]
      assert %{reason: {:keep_count, [_id]}} = Enum.find(plan.keep, &(&1.stamp == @old))
      assert plan.holds == %{db: [@old, @new], media: []}
      assert holds(dir) == ["db/kiln-#{@old}.hold", "db/kiln-#{@new}.hold"]

      for name <- holds(dir) do
        path = Path.join(dir, name)
        assert File.read!(path) == ""
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      end
    end

    test "a paused schedule still holds" do
      admin = platform_admin()
      s = schedule!(%{keep_count: 2})
      Backups.update_backup_schedule!(s, %{enabled: false}, actor: admin)

      assert {:ok, %Policy{schedules: [%{id: id, keep_count: 2, keep_days: 14}]}} =
               Policy.current()

      assert id == s.id
    end

    test "a stale hold is removed; a .hold is never a stray, never imported", %{dir: dir} do
      put(dir, "db", Artifact.hold_name(@older), 1, "")
      put(dir, "media", Artifact.hold_name(@old), 400, "")

      assert {:ok, %{plan: plan}} = Retention.run(dir)

      refute Enum.any?(plan.delete ++ plan.keep, &(&1.kind == :stray))
      assert plan.holds == %{db: [], media: []}
      assert holds(dir) == []
      # Only the backups were imported, one row per stamp, none for a hold.
      runs = Backups.list_runs!(actor: Backups.system())
      assert runs |> Enum.map(& &1.stamp) |> Enum.sort() == [@older, @old, @new]
    end

    test "a dry run writes and removes no hold", %{dir: dir} do
      schedule!(%{keep_count: 2})
      put(dir, "db", Artifact.hold_name(@older), 1, "")

      assert {:ok, %{plan: %{holds: %{db: [@old, @new]}}}} = Retention.run(dir, dry_run: true)
      assert holds(dir) == ["db/kiln-#{@older}.hold"]
    end

    test "unreadable schedules: nothing is deleted, no marker moves", %{dir: dir} do
      schedule!(%{keep_count: 2})
      put(dir, "db", Artifact.hold_name(@older), 1, "")
      before = Enum.sort(left(dir))

      assert {:error, {:read_schedules, Ash.Error.Forbidden}} =
               Backups.with_actor(nil, fn -> Policy.current() end)

      unreadable = fn -> Backups.with_actor(nil, fn -> Policy.current() end) end

      log =
        capture_log([level: :error], fn ->
          assert {:error, {:policy, {:read_schedules, Ash.Error.Forbidden}}} =
                   Retention.run(dir, policy: unreadable)
        end)

      assert log =~ "Backup retention skipped: couldn't read the backup schedules"

      assert_received {[:kiln_cms, :backups, :retention, :skipped], _,
                       %{scope: :local, reason: {:policy, _}}}

      assert Enum.sort(left(dir)) == before
      assert holds(dir) == ["db/kiln-#{@older}.hold"]
    end

    test "sync_last_good/2 syncs the holds too, and deletes no backup", %{dir: dir} do
      schedule!(%{keep_count: 1})
      put(dir, "db", Artifact.hold_name(@older), 1, "")
      before = Enum.sort(left(dir))

      assert {:ok, %{db: @new, media: @new}} = Retention.sync_last_good(dir)
      assert Enum.sort(left(dir)) == before
      assert holds(dir) == ["db/kiln-#{@new}.hold"]
    end

    test "sync_last_good/2 with unreadable schedules: .good still moves, every hold stays",
         %{dir: dir} do
      put(dir, "db", Artifact.hold_name(@older), 1, "")
      put(dir, "db", Artifact.good_name(@old), 1, "")
      unreadable = fn -> Backups.with_actor(nil, fn -> Policy.current() end) end

      log =
        capture_log([level: :warning], fn ->
          assert {:ok, %{db: @new}} = Retention.sync_last_good(dir, policy: unreadable)
        end)

      assert log =~ "Backup hold markers not updated: couldn't read the backup schedules"

      assert_received {[:kiln_cms, :backups, :hold, :failed], %{count: 1},
                       %{reason: {:policy, _}}}

      assert goods(dir) == ["db/kiln-#{@new}.good", "media/kiln-#{@new}.good"]
      assert holds(dir) == ["db/kiln-#{@older}.hold"]
    end

    test "with unreadable schedules, a unit refused over its sidecar keeps its .good (#4099)",
         %{dir: dir} do
      put(dir, "db", Artifact.sidecar_name(:db, @new), 1, "")
      put(dir, "db", Artifact.good_name(@new), 1, "")
      unreadable = fn -> Backups.with_actor(nil, fn -> Policy.current() end) end

      capture_log([level: :warning], fn ->
        assert {:ok, %{db: good}} = Retention.sync_last_good(dir, policy: unreadable)
        assert good != @new
      end)

      assert "db/kiln-#{@new}.good" in goods(dir)
      assert length(Enum.filter(goods(dir), &String.starts_with?(&1, "db/"))) == 2

      # Once the schedules can be read, the hold takes over.
      assert {:ok, _good} = Retention.sync_last_good(dir)
      refute "db/kiln-#{@new}.good" in goods(dir)
      assert "db/kiln-#{@new}.hold" in holds(dir)
    end

    test "a hold that can't be written warns and reports; pruning and the other holds go on",
         %{dir: dir} do
      schedule!(%{keep_count: 2})
      failing = Path.join([dir, "db", Artifact.hold_name(@old)])

      create = fn
        ^failing -> {:error, :enospc}
        path -> File.write(path, "")
      end

      log =
        capture_log([level: :warning], fn ->
          assert {:ok, %{deleted: [_ | _]}} = Retention.run(dir, create_marker: create)
        end)

      assert log =~ "Backup hold marker db/kiln-#{@old}.hold couldn't be written"

      assert_received {[:kiln_cms, :backups, :hold, :failed], %{count: 1},
                       %{kind: :db, stamp: @old, reason: :enospc}}

      assert holds(dir) == ["db/kiln-#{@new}.hold"]
    end

    test "a stale hold that is not a regular file is never removed", %{dir: dir} do
      File.mkdir_p!(Path.join([dir, "db", Artifact.hold_name(@older)]))
      File.ln_s!("/nonexistent", Path.join([dir, "media", Artifact.hold_name(@older)]))

      assert {:ok, _} = Retention.run(dir)

      assert_received {[:kiln_cms, :backups, :hold, :failed], _,
                       %{reason: {:not_regular, :directory}}}

      assert_received {[:kiln_cms, :backups, :hold, :failed], _,
                       %{reason: {:not_regular, :symlink}}}

      assert holds(dir) == ["db/kiln-#{@older}.hold", "media/kiln-#{@older}.hold"]
    end
  end

  describe "fails closed, loudly" do
    setup %{dir: dir} do
      newest(dir)
      dump(dir, @old, 400)
      media_set(dir, @old, [400, 400])

      test_pid = self()
      handler = "retention-skipped-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :backups, :retention, :skipped],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:skipped, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      %{before: Enum.sort(left(dir))}
    end

    test "with the grant revoked: the import fails, nothing is deleted", ctx do
      log =
        capture_log([level: :error], fn ->
          assert {:error, {:import, _}} =
                   Backups.with_actor(nil, fn -> Retention.run(ctx.dir) end)
        end)

      assert log =~ "[error]"
      assert log =~ "Backup retention skipped: couldn't import cron-made backups"
      assert log =~ "; nothing was deleted"
      assert_received {:skipped, %{count: 1}, %{reason: {:import, _}}}
      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "a dry run that can't plan returns its error quietly; a real pass still doesn't " <>
           "(#3457)",
         ctx do
      failing = fn -> {:error, :schedule_unreadable} end

      log =
        capture_log([level: :error], fn ->
          assert {:error, {:policy, :schedule_unreadable}} =
                   Retention.run(ctx.dir, dry_run: true, policy: failing)
        end)

      assert log == ""
      refute_received {:skipped, _, _}

      # The import fails the same way under a dry run.
      error_log =
        capture_log([level: :error], fn ->
          assert {:error, {:import, _}} =
                   Backups.with_actor(nil, fn -> Retention.run(ctx.dir, dry_run: true) end)
        end)

      assert error_log == ""
      refute_received {:skipped, _, _}

      log =
        capture_log([level: :error], fn ->
          assert {:error, {:policy, :schedule_unreadable}} =
                   Retention.run(ctx.dir, policy: failing)
        end)

      assert log =~ "[error]"
      assert log =~ "Backup retention skipped"
      assert_received {:skipped, %{count: 1}, %{reason: {:policy, :schedule_unreadable}}}
      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "a refused run read is an error, never an empty history" do
      assert {:error, {:read_runs, _}} =
               Backups.with_actor(nil, fn -> Retention.read_runs([@old]) end)
    end

    test "a policy function that errors", ctx do
      assert {:error, {:policy, :schedule_unreadable}} =
               Retention.run(ctx.dir, policy: fn -> {:error, :schedule_unreadable} end)

      assert_received {:skipped, _, %{reason: {:policy, :schedule_unreadable}}}
      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "an invalid policy, or a function returning nonsense", ctx do
      assert {:error, {:policy, :invalid_policy}} =
               Retention.run(ctx.dir, policy: Policy.legacy(0))

      assert {:error, {:policy, :invalid_policy}} =
               Retention.run(ctx.dir, policy: fn -> {:ok, %{keep_days: 14}} end)

      assert {:error, {:policy, {:unexpected, :what}}} =
               Retention.run(ctx.dir, policy: fn -> :what end)

      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "a raising policy function is a crash, and still deletes nothing", ctx do
      assert {:error, {:crashed, RuntimeError}} =
               Retention.run(ctx.dir, policy: fn -> raise "boom" end)

      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "a .work that can't be listed (here: a file) rules nothing out", ctx do
      File.write!(Path.join(ctx.dir, ".work"), "not a directory")

      assert {:error, {:ls, ".work", :enotdir}} = Retention.run(ctx.dir)
      assert_received {:skipped, _, %{reason: {:ls, ".work", :enotdir}}}
      assert Enum.sort(left(ctx.dir)) == ctx.before
    end

    test "describe/1 says what went wrong, per reason" do
      assert Retention.describe({:import, :x}) =~ "couldn't import cron-made backups"

      assert Retention.describe({:read_runs, Ash.Error.Forbidden}) =~
               "couldn't read the backup history"

      assert Retention.describe({:policy, :invalid_policy}) =~ "the retention policy is invalid"
      assert Retention.describe({:policy, :down}) =~ "couldn't resolve the retention policy"

      assert Retention.describe({:policy, {:read_schedules, Ash.Error.Forbidden}}) =~
               "couldn't read the backup schedules"

      assert Retention.describe({:ls, "media", :eacces}) =~ "couldn't list media/"

      assert Retention.describe({:lstat, "kiln-db-x.dump", :eio}) =~
               "couldn't read kiln-db-x.dump"

      assert Retention.describe({:crashed, RuntimeError}) =~ "it crashed"
    end

    test "an unreadable media/ directory", ctx do
      media = Path.join(ctx.dir, "media")
      File.chmod!(media, 0o000)

      if File.ls(media) == {:error, :eacces} do
        assert {:error, {:ls, "media", :eacces}} = Retention.scan(ctx.dir)
        assert {:error, _} = Retention.run(ctx.dir)
        File.chmod!(media, 0o700)
        assert Enum.sort(left(ctx.dir)) == ctx.before
      else
        # Running as root: permissions don't bind, so there is nothing to test.
        File.chmod!(media, 0o700)
      end
    end
  end

  # #3041: the prune step passes its lease as `under_lease:` and `discard:`.
  describe "under a backup step's lease" do
    defp holding, do: fn fun -> {:ok, fun.()} end

    # Removes the paths, as the step's move into the trash ends up doing,
    # and remembers each call.
    defp discarding(calls) do
      fn paths ->
        names = Enum.map(paths, &Path.basename/1)
        Agent.update(calls, &(&1 ++ [names]))
        Enum.each(paths, &File.rm/1)
        :ok
      end
    end

    test "every unit goes through discard, data first and the sidecar last", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 365)
      {:ok, calls} = Agent.start_link(fn -> [] end)

      assert {:ok, %{deleted: deleted, units: 1, stopped: nil}} =
               Retention.run(dir, under_lease: holding(), discard: discarding(calls))

      assert deleted == ["kiln-db-#{@old}.dump", Artifact.sidecar_name(:db, @old)]
      assert Agent.get(calls, & &1) == [deleted]
      assert Enum.all?(left(dir), &String.contains?(&1, @new))
      assert goods(dir) != []
    end

    test "a lease gone before the pass deletes nothing and writes no marker", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 365)

      discard = fn _paths -> flunk("a superseded prune must not discard") end

      assert {:error, :superseded} =
               Retention.run(dir,
                 under_lease: fn _fun -> {:error, :superseded} end,
                 discard: discard
               )

      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@old}.dump"]))
      assert goods(dir) == []
      assert holds(dir) == []
    end

    test "a lease lost part-way stops the pass, keeping what went under it", %{dir: dir} do
      for stamp <- ["20180101-000000", @older, @old, @new],
          do: put(dir, "db", "kiln-db-#{stamp}.dump", 30)

      {:ok, seen} = Agent.start_link(fn -> 0 end)

      discard = fn paths ->
        if Agent.get_and_update(seen, &{&1 + 1, &1 + 1}) == 1 do
          Enum.each(paths, &File.rm/1)
          :ok
        else
          {:error, :superseded}
        end
      end

      log =
        capture_log([level: :error], fn ->
          assert {:ok,
                  %{deleted: ["kiln-db-20180101-000000.dump"], units: 1, stopped: :superseded}} =
                   Retention.run(dir, under_lease: holding(), discard: discard)
        end)

      # Not a failure: the step that took over prunes.
      refute log =~ "stopped"
      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@older}.dump"]))
      assert [%{destinations: %{"local" => %{"status" => "ok"}}}] = stored(@older).artifacts
    end

    test "a unit whose move stops part-way counts the files moved before it", %{dir: dir} do
      newest(dir)
      dump(dir, @old, 365)
      dump_name = "kiln-db-#{@old}.dump"
      sidecar = Artifact.sidecar_name(:db, @old)

      discard = fn [first | _] ->
        File.rm!(first)
        {:error, {:move_aside, sidecar, :eacces}}
      end

      assert {:ok, %{deleted: [^dump_name], units: 1, stopped: nil}} =
               Retention.run(dir, under_lease: holding(), discard: discard)

      assert File.exists?(Path.join([dir, "db", sidecar]))
    end
  end

  describe "a delete that stops part-way" do
    test "what was deleted is marked pruned, and nobody is told nothing was", %{dir: dir} do
      for stamp <- ["20180101-000000", @older, @old, @new],
          do: put(dir, "db", "kiln-db-#{stamp}.dump", 30)

      test_pid = self()
      handler = "retention-stopped-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :backups, :retention, :stopped],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:stopped, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Raise ahead of the second unit, once the first is gone.
      {:ok, seen} = Agent.start_link(fn -> 0 end)

      before_unit = fn _entry ->
        if Agent.get_and_update(seen, &{&1 + 1, &1 + 1}) == 2, do: raise("disk went away")
      end

      log =
        capture_log([level: :error], fn ->
          assert {:ok, %{deleted: ["kiln-db-20180101-000000.dump"], units: 1, stopped: stopped}} =
                   Retention.run(dir, before_unit: before_unit)

          assert stopped == {:crashed, RuntimeError}
        end)

      assert log =~ "Backup retention removed 1 file(s), then stopped: it crashed"
      refute log =~ "nothing was deleted"

      assert_received {:stopped, %{deleted: 1},
                       %{scope: :local, reason: {:crashed, RuntimeError}}}

      assert [%{destinations: %{"local" => %{"status" => "pruned"}}}] =
               stored("20180101-000000").artifacts

      # The units after the stop are untouched, and not marked.
      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@older}.dump"]))
      assert [%{destinations: %{"local" => %{"status" => "ok"}}}] = stored(@older).artifacts
    end
  end

  describe "the last look before a delete" do
    setup %{dir: dir} do
      newest(dir)
      media_set(dir, @old, [400, 400])
      {:ok, %{plan: plan}} = Retention.run(dir, dry_run: true)
      assert [%{stamp: @old, kind: :media}] = plan.delete
      %{plan: plan, unit: Enum.sort(Path.wildcard(Path.join([dir, "media", "*#{@old}*"])))}
    end

    defp still_there?(unit), do: Enum.all?(unit, &File.exists?/1)

    test "a .work/<stamp> that appeared keeps the unit", ctx do
      File.mkdir_p!(Path.join([ctx.dir, ".work", @old]))
      assert {[], 0, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert still_there?(ctx.unit)
    end

    test "a marker that appeared keeps the unit", ctx do
      put(ctx.dir, "db", Artifact.keep_name(@old), 0)
      assert {[], 0, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert still_there?(ctx.unit)
    end

    test "a Run now running keeps the unit", ctx do
      # The plan's import recorded @old; no action turns an imported row back
      # to running, so the row is changed out of band.
      KilnCMS.Repo.update_all(
        from(r in "backup_runs", where: r.stamp == ^@old),
        set: [status: "running"]
      )

      assert %{status: :running} = stored(@old)
      assert {[], 0, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert still_there?(ctx.unit)
    end

    test "a Run that can't be read keeps the unit", ctx do
      assert {[], 0, nil} =
               Backups.with_actor(nil, fn -> Retention.apply_plan(ctx.dir, ctx.plan) end)

      assert still_there?(ctx.unit)
    end

    test "with nothing changed, the unit goes", ctx do
      assert {deleted, 1, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert length(deleted) == 3
      refute Enum.any?(ctx.unit, &File.exists?/1)
    end

    test "a file that can't be removed stops the unit; the sidecar stays", ctx do
      part01 = Path.join([ctx.dir, "media", Artifact.part_name(@old, 1)])
      File.rm!(part01)
      File.mkdir_p!(Path.join(part01, "inside"))

      assert {[], 0, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert File.exists?(Path.join([ctx.dir, "media", Artifact.part_name(@old, 2)]))
      assert File.exists?(Path.join([ctx.dir, "media", Artifact.sidecar_name(:media, @old)]))
    end

    test "a file already gone counts as removed", ctx do
      File.rm!(Path.join([ctx.dir, "media", Artifact.part_name(@old, 1)]))

      assert {deleted, 1, nil} = Retention.apply_plan(ctx.dir, ctx.plan)
      assert Artifact.part_name(@old, 1) in deleted
      assert length(deleted) == 3
      refute Enum.any?(ctx.unit, &File.exists?/1)
    end
  end

  describe "the run history" do
    defp run_with(artifacts, stamp \\ @old) do
      run =
        Backups.start_run!(
          %{stamp: stamp, trigger: "manual", started_at: ~U[2020-01-01 00:00:00Z]},
          actor: Backups.system()
        )

      Backups.finish_run!(run, %{artifacts: artifacts}, actor: Backups.system())
    end

    test "marks the whole part set and each part pruned; the sidecar name is ignored" do
      names = Artifact.set_names(@old, 2)
      parts = for name <- names, do: %{"name" => name, "bytes" => 1, "sha256" => nil}

      run_with([
        %{
          kind: :media,
          name: "kiln-media-#{@old}",
          bytes: 2,
          parts: parts,
          destinations: %{"local" => %{"status" => "ok"}, "rclone:r2" => %{"status" => "ok"}}
        }
      ])

      Recorder.mark_pruned(names ++ [Artifact.sidecar_name(:media, @old)])

      assert [artifact] = stored(@old).artifacts

      assert %{"local" => %{"status" => "pruned"}, "rclone:r2" => %{"status" => "ok"}} =
               artifact.destinations

      assert Enum.all?(artifact.parts, &(&1["destinations"]["local"]["status"] == "pruned"))
    end

    test "a set pruned only in part marks those parts, not the artifact" do
      [one, two] = Artifact.set_names(@old, 2)

      run_with([
        %{
          kind: :media,
          name: "kiln-media-#{@old}",
          bytes: 2,
          parts: [%{"name" => one, "bytes" => 1}, %{"name" => two, "bytes" => 1}],
          destinations: %{"local" => %{"status" => "ok"}}
        }
      ])

      Recorder.mark_pruned([one])

      assert [artifact] = stored(@old).artifacts
      assert artifact.destinations["local"]["status"] == "ok"
      assert [%{"destinations" => %{"local" => %{"status" => "pruned"}}}, second] = artifact.parts
      refute Map.has_key?(second, "destinations")
    end

    test "end to end: an app run's legacy single file is marked pruned", %{dir: dir} do
      newest(dir)
      put(dir, "media", "kiln-media-#{@old}.tar.gz", 365)

      {:ok, attrs} =
        Artifact.from_manifest(%{kind: "media", path: "media/kiln-media-#{@old}.tar.gz"})

      run = run_with([attrs])
      assert run.status == :succeeded
      assert {:ok, %{deleted: ["kiln-media-#{@old}.tar.gz"]}} = Retention.run(dir)

      # The run has finished, so the mark goes through `mark_pruned`, which
      # (unlike the chain's `record_progress`, #2218) takes no status filter.
      assert [%{destinations: %{"local" => %{"status" => "pruned"}}}] = stored(@old).artifacts
      assert Presence.for(stored(@old), Presence.context(dir)).state == :pruned
    end
  end
end
