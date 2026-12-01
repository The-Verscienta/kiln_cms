defmodule KilnCMS.Backups.OperationHoldKeepTest do
  @moduledoc """
  A hold and its one `.keep` (#2228, ADR 0099): `Before.claim/2` saving the
  token before the file exists, creating the file and checking it, here and
  on another node; every other file there left alone; and the removal that
  ends it, decided from the row when its job runs.

  Where the order matters, the hard link is the place the test stops at
  (`KilnCMS.Test.OperationHoldFiles`). What needs two real connections is in
  `OperationHoldKeepRaceTest`.

  `async: false`: points the VM-wide backup directory at a temporary one,
  and sets `Application` env (the override, the hard link).
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.Test.OperationHoldFiles
  import KilnCMS.Test.OperationHolds

  alias KilnCMS.Backups

  alias KilnCMS.Backups.{
    Before,
    DirId,
    OperationHold,
    OperationHoldKeepWorker,
    OperationHoldSweepWorker,
    Retention
  }

  alias KilnCMS.Backups.Before.{Holds, Keep}
  alias KilnCMS.Repo

  @moduletag :capture_log

  @stamp "20261101-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_holdk_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))
    {:ok, dir_id} = DirId.local(dir)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    original_before = Application.get_env(:kiln_cms, Before, [])
    original_hold = Application.get_env(:kiln_cms, OperationHold, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.merge(original, dir: dir))

    on_exit(fn ->
      File.chmod(Path.join(dir, "db"), 0o700)
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      Application.put_env(:kiln_cms, Before, original_before)
      Application.put_env(:kiln_cms, OperationHold, original_hold)
    end)

    %{
      dir: dir,
      dir_id: dir_id,
      keep: Keep.path(dir, @stamp),
      admin: KilnCMS.Test.BackupSchedules.platform_admin()
    }
  end

  defp sys, do: [actor: Backups.system()]

  defp allow_failure!(ops), do: put_before!(:allow_failure, ops)

  defp status!(dir, attrs) do
    File.write!(
      Before.Migrate.status_path(dir),
      Jason.encode!(Map.merge(%{"version" => 1, "stamp" => @stamp}, attrs))
    )
  end

  defp release_args(hold),
    do: %{"op" => "release", "hold" => hold.id, "dir" => hold.dir_id}

  # The release jobs waiting, each run once.
  defp run_releases! do
    for %{args: %{"op" => "release"} = args} <- all_enqueued(worker: OperationHoldKeepWorker),
        do: perform_job(OperationHoldKeepWorker, args)
  end

  # Resolving or ending a hold also queues a marker sync in `default`
  # (`OperationHoldTest`, "the marker sync"), and finishing the set's run
  # queues a report: not what is drained here.
  defp drain_hold_jobs!(opts \\ []) do
    import Ecto.Query, only: [from: 2]
    worker = inspect(OperationHoldKeepWorker)
    Repo.delete_all(from(j in Oban.Job, where: j.worker != ^worker))
    Oban.drain_queue([queue: :default] ++ opts)
  end

  # `pid` let go at each of its stops until it answers.
  defp go(pid), do: send(pid, :go)

  describe "claim/2, on the directory's node" do
    test "saves the token, creates the file, then starts", %{keep: keep, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp)
      pause_links!()
      claim = Task.async(fn -> Before.claim(hold) end)

      # The token is on the row before the file exists.
      assert_receive {:linking, pid, ^keep}, 5_000
      assert %{status: :ready, keep_token: token, claim_started_at: %DateTime{}} = stored(hold)
      assert token =~ ~r/\Akiln-keep:v1:hold:[0-9a-f]{32}\z/
      refute File.exists?(keep)
      go(pid)

      # And the file before the hold is running.
      assert_receive {:linked, pid, ^keep}, 5_000
      assert File.read!(keep) == token
      assert %{status: :ready} = stored(hold)
      go(pid)

      assert {:ok, %{status: :running, keep_token: ^token} = running} = Task.await(claim)
      assert %DateTime{} = running.operation_started_at
      assert File.lstat!(keep, time: :posix).mtime == Keep.mtime()
    end

    test "the row's token says nothing about the file: each claim checks it",
         %{keep: keep, dir_id: dir_id} do
      # Finding 1: the row says the file was made, and it wasn't.
      hold = dir_id |> ready!(@stamp) |> token!()
      refute File.exists?(keep)

      assert {:ok, %{status: :running, keep_token: token}} = Before.claim(hold)
      assert token == hold.keep_token
      assert File.read!(keep) == token
    end

    test "a file that was made and then deleted is made again by the next claim",
         %{dir: dir, keep: keep, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp)

      # The first claim makes its file. Then the pre-migrate status names the
      # stamp, so the claim is refused, and someone deletes the file.
      pause_links!()
      claim = Task.async(fn -> Before.claim(hold) end)
      assert_receive {:linking, pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, pid, ^keep}, 5_000
      status!(dir, %{"outcome" => "running"})
      go(pid)
      assert {:error, {:keep, :pre_migrate}} = Task.await(claim)
      File.rm!(keep)
      File.rm!(Before.Migrate.status_path(dir))
      put_link!(&File.ln/2)

      %{keep_token: token} = stored(hold)
      assert {:ok, %{status: :running, keep_token: ^token}} = Before.claim(hold)
      assert File.read!(keep) == token
    end

    test "a crash after the file was made: the retry knows its own by the saved token",
         %{keep: keep, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp)
      crash_after_link!(hold, keep)
      %{status: :ready, keep_token: token} = stored(hold)
      assert File.read!(keep) == token
      inode = File.lstat!(keep).inode

      assert {:ok, %{status: :running, keep_token: ^token}} = Before.claim(hold)
      assert File.lstat!(keep).inode == inode
    end

    test "a crash after the file was made, failed and released: the saved token is enough",
         %{keep: keep, dir_id: dir_id, admin: admin} do
      hold = ready!(dir_id, @stamp)
      crash_after_link!(hold, keep)

      assert :ok =
               OperationHoldSweepWorker.sweep(DateTime.add(DateTime.utc_now(), 3601, :second))

      assert %{status: :operation_failed, error: "swept:claim"} = failed = stored(hold)
      assert File.exists?(keep)

      Backups.release_backup_operation_hold!(failed, actor: admin)
      assert [:ok] = run_releases!()
      refute File.exists?(keep)
    end

    test "a remount that changes the file's device number changes nothing",
         %{dir: dir, keep: keep, dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      old = File.lstat!(keep)

      # No test can change a device number. What a restored or remounted
      # volume also changes is the inode, and the row records neither.
      File.rename!(keep, keep <> ".moved")
      File.cp!(keep <> ".moved", keep)
      File.touch!(keep, Keep.mtime())
      File.rm!(keep <> ".moved")
      refute File.lstat!(keep).inode == old.inode
      fields = OperationHold |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
      refute Enum.any?([:keep_inode, :keep_major, :keep_minor, :keep_pinned], &(&1 in fields))

      assert {:ok, _} = Before.succeed(running)
      assert [:ok] = run_releases!()
      refute File.exists?(Keep.path(dir, @stamp))
    end

    test "every other file there is left alone, and the claim is refused",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      for {name, put!, owner} <- markers() do
        Repo.delete_all("backup_operation_holds")
        File.rm_rf!(Path.join(dir, "db"))
        File.mkdir_p!(Path.join(dir, "db"))
        put!.(keep)
        before = snapshot!(keep)
        hold = ready!(dir_id, @stamp)

        reason = if match?({:unreadable, _}, owner), do: :eacces, else: :set_taken
        assert within(fn -> Before.claim(hold) end) == {:error, {:keep, reason}}, name
        assert snapshot!(keep) == before, name
        assert %{status: :ready, error: "keep:" <> _} = stored(hold)

        # With the override it starts without one, and ending it deletes
        # nothing either.
        allow_failure!([:empty_trash])
        assert {:ok, running} = within(fn -> Before.claim(hold) end)
        assert {:ok, %{status: :succeeded}} = Before.succeed(running)
        within(&run_releases!/0)
        Repo.delete_all(Oban.Job)
        allow_failure!([])
        assert match?({:ok, _}, File.lstat(keep)), "#{name} was deleted"
      end
    end

    test "without hard links it fails closed, and leaves nothing", %{
      dir: dir,
      dir_id: dir_id
    } do
      put_link!(fn _tmp, _keep -> {:error, :enotsup} end)
      hold = ready!(dir_id, @stamp)
      set = File.ls!(Path.join(dir, "db"))
      assert {:error, {:keep, :enotsup}} = Before.claim(hold)
      assert File.ls!(Path.join(dir, "db")) == set
      assert %{status: :ready, error: "keep:enotsup"} = stored(hold)
    end

    test "a file that keeps appearing and going is given up on, not tried for ever",
         %{dir_id: dir_id, keep: keep} do
      test = self()

      put_link!(fn _tmp, _keep ->
        send(test, :tried)
        {:error, :eexist}
      end)

      hold = ready!(dir_id, @stamp)
      assert within(fn -> Before.claim(hold) end) == {:error, {:keep, :unstable}}
      for _ <- 1..3, do: assert_received(:tried)
      refute_received :tried
      refute File.exists?(keep)
    end

    test "an error after the link was made is still its own file", %{keep: keep, dir_id: dir_id} do
      put_link!(fn tmp, keep ->
        :ok = File.ln(tmp, keep)
        {:error, :eio}
      end)

      assert {:ok, %{status: :running, keep_token: token}} = Before.claim(ready!(dir_id, @stamp))
      assert File.read!(keep) == token
    end

    test "a .keep that can't be written blocks; only the override starts without one",
         %{dir: dir, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp)
      File.chmod!(Path.join(dir, "db"), 0o500)

      assert {:error, {:keep, :eacces}} = Before.claim(hold)
      assert %{status: :ready, error: "keep:eacces"} = stored(hold)

      allow_failure!([:delete_form])
      assert {:error, {:keep, :eacces}} = Before.claim(hold)

      allow_failure!([:empty_trash])
      assert {:ok, %{status: :running}} = Before.claim(hold)
    end

    test "a hold with no known directory can't be pinned", %{keep: keep} do
      hold = hold!(:ready, @stamp)
      assert {:error, {:keep, :no_directory}} = Before.claim(hold)
      refute File.exists?(keep)
      assert %{keep_token: nil} = stored(hold)
    end

    test "never inside a caller's transaction, which could undo the token or the start",
         %{keep: keep, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp)

      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn -> Before.claim(hold) end)

      refute File.exists?(keep)
      assert %{status: :ready, keep_token: nil, claim_started_at: nil} = stored(hold)
    end

    test "a hold that is not ready any more can't be claimed", %{dir_id: dir_id, keep: keep} do
      hold = ready!(dir_id, @stamp)
      {:ok, _} = Backups.abandon_backup_operation_hold(hold, %{}, sys())
      assert {:error, :not_ready} = Before.claim(hold)
      refute File.exists?(keep)
    end

    test "start_operation itself needs the token, unless the override is explicit" do
      hold = hold!(:ready)
      assert {:error, %Ash.Error.Invalid{}} = Backups.start_backup_operation_hold(hold, sys())

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.start_backup_operation_hold(hold, %{allow_unpinned: false}, sys())

      assert {:ok, %{status: :running}} =
               Backups.start_backup_operation_hold(hold, %{allow_unpinned: true}, sys())

      assert {:ok, %{status: :running}} =
               Backups.start_backup_operation_hold(token!(hold!(:ready)), sys())
    end

    test "the token is written once: another one given later is dropped" do
      hold = hold!(:ready)
      first = Keep.token(:hold)

      assert {:ok, %{keep_token: ^first}} =
               Backups.record_backup_operation_hold_keep(hold, %{keep_token: first}, sys())

      # With the stale struct, which has none, and with a fresh one.
      for struct <- [hold, stored(hold)] do
        assert {:ok, %{keep_token: ^first}} =
                 Backups.record_backup_operation_hold_keep(
                   struct,
                   %{keep_token: Keep.token(:hold)},
                   sys()
                 )
      end

      assert %{keep_token: ^first} = stored(hold)
    end

    # The claiming process dies between making the file and starting.
    defp crash_after_link!(hold, keep) do
      pause_links!()
      {pid, ref} = spawn_monitor(fn -> Before.claim(hold) end)
      assert_receive {:linking, ^pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      put_link!(&File.ln/2)
    end
  end

  describe "the pre-migrate status file" do
    test "naming the stamp running or failed refuses the claim, its marker gone or not",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = ready!(dir_id, @stamp)

      for outcome <- ["running", "failed", "later"],
          marker <- [nil, Keep.token(:pre_migrate)] do
        File.rm(keep)
        if marker, do: plant!(keep, marker)
        status!(dir, %{"outcome" => outcome})

        assert {:error, {:keep, :pre_migrate}} = Before.claim(hold)
        if marker, do: assert(File.read!(keep) == marker), else: refute(File.exists?(keep))
      end

      assert %{status: :ready, error: "keep:pre_migrate"} = stored(hold)
    end

    test "one that can't be read refuses it too, without blocking", %{
      dir: dir,
      dir_id: dir_id,
      keep: keep
    } do
      hold = ready!(dir_id, @stamp)
      status = Before.Migrate.status_path(dir)

      for {name, put!} <- [
            {"not JSON", &File.write!(&1, "{")},
            {"empty", &File.write!(&1, "")},
            {"a version this release doesn't know",
             &File.write!(&1, Jason.encode!(%{"version" => 2, "stamp" => "20200101-000000"}))},
            {"no stamp", &File.write!(&1, Jason.encode!(%{"version" => 1}))},
            {"oversized",
             &File.write!(
               &1,
               Jason.encode!(%{
                 "version" => 1,
                 "stamp" => "20200101-000000",
                 "pad" => String.duplicate("x", 2_000_000)
               })
             )},
            {"unreadable",
             fn path ->
               File.write!(path, "{}")
               File.chmod!(path, 0o000)
             end},
            {"a FIFO", &fifo!/1},
            {"a directory", &File.mkdir!/1},
            {"a dangling symlink", &File.ln_s!("nowhere", &1)}
          ] do
        File.rm_rf!(status)
        put!.(status)
        assert within(fn -> Before.claim(hold) end) == {:error, {:keep, :pre_migrate}}, name
        refute File.exists?(keep), name
      end
    end

    test "missing, done with the stamp, or on another one, it doesn't", %{
      dir: dir,
      dir_id: dir_id
    } do
      for attrs <- [
            nil,
            %{"outcome" => "succeeded"},
            %{"outcome" => "failed", "stamp" => "20200101-000000"}
          ] do
        Repo.delete_all("backup_operation_holds")
        File.rm(Keep.path(dir, @stamp))
        if attrs, do: status!(dir, attrs)
        assert {:ok, %{status: :running}} = Before.claim(ready!(dir_id, @stamp))
      end
    end

    test "a migrate run's marker is never a hold's, before or after it is released",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      # Finding 2: the migration succeeds and deletes its own marker. No
      # hold's operation is running behind it.
      theirs = Keep.token(:pre_migrate)
      {:ok, :created} = Keep.publish(keep, theirs)
      hold = ready!(dir_id, @stamp)
      assert {:error, {:keep, :set_taken}} = Before.claim(hold)
      assert %{status: :ready} = stored(hold)

      status!(dir, %{"outcome" => "succeeded"})
      assert Keep.remove(keep, theirs) == :released
      assert {:ok, %{keep_token: token}} = Before.claim(hold)
      assert File.read!(keep) == token
    end

    test "naming the stamp between the two checks: refused, and our file stays",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      for {name, change!} <- [
            {"named", fn -> status!(dir, %{"outcome" => "running"}) end},
            {"unreadable", fn -> File.write!(Before.Migrate.status_path(dir), "{") end}
          ] do
        Repo.delete_all("backup_operation_holds")
        File.rm(Before.Migrate.status_path(dir))
        hold = ready!(dir_id, @stamp)

        pause_links!()
        claim = Task.async(fn -> Before.claim(hold) end)
        assert_receive {:linking, pid, ^keep}, 5_000
        go(pid)
        assert_receive {:linked, pid, ^keep}, 5_000
        assert File.exists?(keep)
        change!.()
        go(pid)

        assert Task.await(claim) == {:error, {:keep, :pre_migrate}}, name
        assert %{status: :ready, keep_token: token} = stored(hold)
        assert File.read!(keep) == token, name
        File.rm!(keep)
      end
    end

    # One pin made the file and is paused; the other finds it, passes every
    # check and starts the operation; then the status names the stamp. The
    # first pin is refused, and must leave the file the other relies on.
    test "a refused pin never takes the file another one has passed on",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = dir_id |> ready!(@stamp) |> token!()
      paused = paused_at_checks!(hold, keep)

      assert Holds.pin_here(hold.id) == :ok
      status!(dir, %{"outcome" => "running"})

      # Still `:ready`: the other claim's `:start_operation` hasn't committed.
      assert finish(paused) == {:error, {:keep, :pre_migrate}}
      assert File.read!(keep) == hold.keep_token

      assert {:ok, %{status: :running}} =
               KilnCMS.Backups.start_backup_operation_hold(stored(hold),
                 actor: KilnCMS.Backups.system()
               )

      assert File.read!(keep) == hold.keep_token
    end

    # Paused right after its link, before the checks that follow it.
    defp paused_at_checks!(hold, keep) do
      pause_links!()
      task = Task.async(fn -> Holds.pin_here(hold.id) end)
      assert_receive {:linking, pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      {task, pid}
    end

    defp finish({task, pid}) do
      go(pid)
      Task.await(task)
    end

    test "naming it between the checks, with the file replaced: the replacement stays",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = ready!(dir_id, @stamp)
      pause_links!()
      claim = Task.async(fn -> Before.claim(hold) end)
      assert_receive {:linking, pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, pid, ^keep}, 5_000
      File.rm!(keep)
      File.write!(keep, "operator")
      status!(dir, %{"outcome" => "running"})
      go(pid)

      assert Task.await(claim) == {:error, {:keep, :set_taken}}
      assert File.read!(keep) == "operator"
    end

    test "naming it between the checks: a file another attempt made meanwhile stays",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = dir_id |> ready!(@stamp) |> token!()

      # At this call's link: the other attempt's file (the same token) is
      # there first, and the status names the stamp.
      put_link!(fn tmp, keep ->
        plant!(keep, hold.keep_token)
        status!(dir, %{"outcome" => "running"})
        File.ln(tmp, keep)
      end)

      assert Holds.pin_here(hold.id) == {:error, {:keep, :pre_migrate}}
      assert File.read!(keep) == hold.keep_token
    end

    test "a file an earlier attempt made, or a running hold's, is not removed for it",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = dir_id |> ready!(@stamp) |> token!()
      {:ok, :created} = Keep.publish(keep, hold.keep_token)

      status!(dir, %{"outcome" => "running"})
      assert {:error, {:keep, :pre_migrate}} = Before.claim(hold)
      assert File.read!(keep) == hold.keep_token

      File.rm!(Before.Migrate.status_path(dir))
      {:ok, running} = Before.claim(hold)
      status!(dir, %{"outcome" => "running"})
      assert {:error, {:keep, :pre_migrate}} = Holds.pin_here(running.id)
      assert File.read!(keep) == hold.keep_token
    end
  end

  describe "the set the hold is on" do
    # Both components, the media in three parts: its files, by what they are.
    @whole [components: [:db, :media], parts: 3]

    defp set_files(dir) do
      media = Path.join(dir, "media")

      [
        {"the dump", Path.join([dir, "db", "kiln-db-#{@stamp}.dump"])},
        {"the dump's sidecar", Path.join([dir, "db", "kiln-db-#{@stamp}.sha256"])},
        {"the first media part", Path.join(media, "kiln-media-#{@stamp}.part01.tar.gz")},
        {"the last media part", Path.join(media, "kiln-media-#{@stamp}.part03.tar.gz")},
        {"the media's sidecar", Path.join(media, "kiln-media-#{@stamp}.sha256")}
      ]
    end

    defp fresh!(dir) do
      Repo.delete_all("backup_operation_holds")
      for sub <- ["db", "media"], do: File.rm_rf!(Path.join(dir, sub))
      for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(dir, sub))
    end

    test "whole, in one file or several, is claimed", %{dir: dir, dir_id: dir_id} do
      for opts <- [@whole, [components: [:db, :media]], [components: [:media], parts: 12]] do
        fresh!(dir)
        assert {:ok, %{status: :running}} = Before.claim(ready!(dir_id, @stamp, opts))
      end
    end

    test "with any file missing, truncated or not regular: refused, and no .keep is made",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      for {file, path} <- set_files(dir), {how, break!} <- breaks() do
        name = "#{file}, #{how}"
        fresh!(dir)
        hold = ready!(dir_id, @stamp, @whole)
        break!.(path)

        assert within(fn -> Before.claim(hold) end) == {:error, {:keep, :set_missing}}, name
        assert %{status: :ready, error: "keep:set_missing"} = stored(hold)
        refute File.exists?(keep), name
      end
    end

    test "through another node: the same files are looked at there, and refused the same",
         %{dir: dir, keep: keep} do
      elsewhere = Ash.UUID.generate()

      for {file, path} <- set_files(dir), {how, break!} <- breaks() do
        name = "#{file}, #{how}"
        fresh!(dir)
        Repo.delete_all(Oban.Job)
        hold = ready!(elsewhere, @stamp, @whole)
        break!.(path)

        claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
        await_pin_job!(1)
        assert %{cancelled: 1} = within(fn -> run_there!(dir, elsewhere) end)
        assert Task.await(claim, 15_000) == {:error, {:keep, :set_missing}}, name
        assert %{status: :ready} = stored(hold)
        refute File.exists?(keep), name
      end
    end

    test "only the components the hold asked for count", %{dir: dir, dir_id: dir_id} do
      run = backup_set!(dir_id, @stamp, @whole)
      File.rm_rf!(Path.join(dir, "media"))

      hold =
        Backups.resolve_backup_operation_hold!(
          hold!(:waiting),
          %{stamp: @stamp, dir_id: dir_id, run_id: run.id},
          sys()
        )

      assert {:ok, %{status: :running}} = Before.claim(hold)
    end

    test "that can't be looked at: refused, as its own kind", %{dir: dir, dir_id: dir_id} do
      hold = ready!(dir_id, @stamp, @whole)
      media = Path.join(dir, "media")
      on_exit(fn -> File.chmod(media, 0o700) end)
      File.chmod!(media, 0o000)

      assert {:error, {:keep, :set_unreadable}} = Before.claim(hold)
      assert %{status: :ready, error: "keep:set_unreadable"} = stored(hold)
    end

    test "a .keep failure like any other: only the override starts without it",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = ready!(dir_id, @stamp)
      File.rm!(Path.join([dir, "db", "kiln-db-#{@stamp}.dump"]))

      allow_failure!([:delete_form])
      assert {:error, {:keep, :set_missing}} = Before.claim(hold)
      allow_failure!([:empty_trash])
      assert {:ok, %{status: :running}} = Before.claim(hold)
      refute File.exists?(keep)
    end

    # The check that counts is the one with the `.keep` there.
    test "a file deleted as the .keep is linked, before or after: refused, and our file stays",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      for {file, path} <- set_files(dir), at <- [:linking, :linked] do
        name = "#{file}, at #{at}"
        fresh!(dir)
        hold = ready!(dir_id, @stamp, @whole)
        content = File.read!(path)

        pause_links!()
        claim = Task.async(fn -> Before.claim(hold) end)
        assert_receive {:linking, pid, ^keep}, 5_000
        if at == :linking, do: File.rm!(path)
        go(pid)
        assert_receive {:linked, ^pid, ^keep}, 5_000
        if at == :linked, do: File.rm!(path)
        go(pid)

        assert Task.await(claim) == {:error, {:keep, :set_missing}}, name
        assert %{status: :ready, keep_token: token} = stored(hold)
        assert File.read!(keep) == token, name

        # Whole again, the next claim finds its own file.
        File.write!(path, content)
        put_link!(&File.ln/2)
        assert {:ok, %{status: :running, keep_token: ^token}} = Before.claim(hold), name
      end
    end

    test "gone after its hold ended too: the hold's own file still goes",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = dir_id |> ready!(@stamp) |> token!()
      pause_links!()
      pin = Task.async(fn -> Holds.pin_here(hold.id) end)
      assert_receive {:linking, pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      force_status!(hold, "released")
      File.rm!(Path.join([dir, "db", "kiln-db-#{@stamp}.dump"]))
      go(pid)

      assert Task.await(pin) == {:error, :not_ready}
      refute File.exists?(keep)
    end

    test "is the hold's own run's, with everything recorded: anything else is refused",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      import Ecto.Query, only: [from: 2]
      run_id = &Ecto.UUID.dump!(&1.run_id)

      set_hold = fn fields ->
        fn hold ->
          Repo.update_all(
            from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id)),
            set: fields
          )
        end
      end

      set_run = fn fields ->
        fn hold ->
          Repo.update_all(from(r in "backup_runs", where: r.id == ^run_id.(hold)), set: fields)
        end
      end

      for {name, change!} <- [
            {"no run", set_hold.(run_id: nil)},
            {"a run that is gone",
             fn hold ->
               Repo.delete_all(from(r in "backup_runs", where: r.id == ^run_id.(hold)))
             end},
            {"another run's id", set_hold.(run_id: Ecto.UUID.dump!(Ash.UUID.generate()))},
            {"a run of another stamp", set_run.(stamp: "20200101-000000")},
            {"a run in another directory",
             set_run.(dir_id: Ecto.UUID.dump!(Ash.UUID.generate()))},
            {"a run in no known directory", set_run.(dir_id: nil)}
          ] do
        fresh!(dir)
        Repo.delete_all("backup_runs")
        hold = ready!(dir_id, @stamp, @whole)
        change!.(hold)
        assert Before.claim(hold) == {:error, {:keep, :set_missing}}, name
        refute File.exists?(keep), name
      end

      on = fn kind, change ->
        &Enum.map(&1, fn a -> if a.kind == kind, do: change.(a), else: a end)
      end

      part = fn change ->
        on.(:media, fn a -> Map.update!(a, :parts, &List.update_at(&1, 1, change)) end)
      end

      for {name, artifacts} <- [
            {"no media", &Enum.reject(&1, fn a -> a.kind == :media end)},
            {"an unverified dump", on.(:db, &Map.put(&1, :verified, false))},
            {"a dump of another stamp", on.(:db, &%{&1 | name: "kiln-db-20200101-000000.dump"})},
            {"a path for a name", on.(:db, &%{&1 | name: "../db/" <> &1.name})},
            {"a dump of another size", on.(:db, &%{&1 | bytes: &1.bytes + 1})},
            {"a part with no size", part.(&Map.delete(&1, "bytes"))},
            {"a part of another size", part.(&Map.update!(&1, "bytes", fn n -> n - 1 end))},
            {"parts out of order",
             on.(:media, &Map.update!(&1, :parts, fn p -> Enum.reverse(p) end))},
            {"a dump retention pruned",
             on.(:db, &Map.put(&1, :destinations, %{"local" => %{"status" => "pruned"}}))}
          ] do
        fresh!(dir)
        hold = ready!(dir_id, @stamp, [artifacts: artifacts] ++ @whole)
        assert Before.claim(hold) == {:error, {:keep, :set_missing}}, name
        refute File.exists?(keep), name
      end
    end

    # A run whose own files are all there, so only whose run it is refuses it.
    test "another whole set's run is not this hold's", %{dir: dir, dir_id: dir_id, keep: keep} do
      import Ecto.Query, only: [from: 2]
      hold = ready!(dir_id, @stamp)
      other = backup_set!(dir_id, "20261101-031709")

      Repo.update_all(
        from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id)),
        set: [run_id: Ecto.UUID.dump!(other.id)]
      )

      assert File.exists?(Path.join([dir, "db", "kiln-db-#{other.stamp}.dump"]))
      assert {:error, {:keep, :set_missing}} = Before.claim(hold)
      refute File.exists?(keep)
    end

    test "a component this release doesn't know is never there", %{dir_id: dir_id, keep: keep} do
      name = "component_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      for components <- [["db", name], [name]] do
        Repo.delete_all("backup_operation_holds")
        hold = ready!(dir_id, @stamp)
        Repo.update_all("backup_operation_holds", set: [components: components])
        assert {:error, {:keep, :set_missing}} = Before.claim(hold)
        refute File.exists?(keep)
      end
    end

    # Not a `.keep` failure, so never the override's.
    test "whose run can't be read: refused, whatever the override says, here and elsewhere",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      allow_failure!([:empty_trash])
      here = ready!(dir_id, @stamp)
      unreadable_run!()

      assert {:error, {:read_runs, module} = reason} = Before.claim(here)
      assert is_atom(module)
      refute File.exists?(keep)
      assert %{status: :ready} = stored(here)

      fresh!(dir)
      elsewhere = Ash.UUID.generate()
      there = ready!(elsewhere, @stamp)
      unreadable_run!()
      claim = Task.async(fn -> Before.claim(there, timeout: 10_000) end)
      await_pin_job!(1)
      assert %{cancelled: 1} = run_there!(dir, elsewhere)
      assert Task.await(claim, 15_000) == {:error, reason}
      refute File.exists?(keep)
      assert %{status: :ready} = stored(there)
    end

    # A component no atom exists for: `Run.components` is a plain atom
    # list, so every read that meets it fails.
    defp unreadable_run! do
      component = "component_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      Repo.update_all("backup_runs", set: [components: [component]])
    end
  end

  describe "a pin paused while its hold moves" do
    # Paused right before the link, so whatever ends the hold finds no file.
    defp paused_pin!(hold, keep, opts \\ []) do
      pause_links!()

      task =
        Task.async(fn ->
          if opts[:unreadable_after?], do: unreadable_after_link()
          Holds.pin_here(hold.id)
        end)

      assert_receive {:linking, pid, ^keep}, 5_000
      {task, pid}
    end

    defp resume_pin!({task, pid}, keep) do
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      go(pid)
      Task.await(task)
    end

    # From the link on, this process reads as no one, as inside
    # `Backups.with_actor(nil, ...)`.
    defp unreadable_after_link do
      link = Application.get_env(:kiln_cms, Before)[:keep_link]

      put_link!(fn tmp, keep ->
        result = link.(tmp, keep)
        Process.put({Backups, :actor_override}, nil)
        nil = Backups.system()
        result
      end)
    end

    test "ended and released meanwhile: the file it then makes goes", %{
      dir_id: dir_id,
      keep: keep,
      admin: admin
    } do
      hold = dir_id |> ready!(@stamp) |> token!()
      paused = paused_pin!(hold, keep)

      {:ok, failed} =
        Backups.fail_backup_operation_hold(hold, %{error: "swept:claim"}, sys())

      {:ok, %{status: :released}} = Backups.release_backup_operation_hold(failed, actor: admin)
      # The release ran first, and found nothing.
      assert [:ok] = run_releases!()
      refute File.exists?(keep)

      assert resume_pin!(paused, keep) == {:error, :not_ready}
      refute File.exists?(keep)
    end

    test "ended meanwhile, with an operator's touch on its file: the file stays", %{
      dir_id: dir_id,
      keep: keep
    } do
      hold = dir_id |> ready!(@stamp) |> token!()
      {task, pid} = paused_pin!(hold, keep)
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      force_status!(hold, "released")
      File.touch!(keep)
      go(pid)

      assert Task.await(task) == {:error, :not_ready}
      assert File.exists?(keep)
    end

    test "the second read of the row fails: the file stays, and it isn't a pin", %{
      dir_id: dir_id,
      keep: keep,
      admin: admin
    } do
      hold = dir_id |> ready!(@stamp) |> token!()
      paused = paused_pin!(hold, keep, unreadable_after?: true)

      {:ok, failed} =
        Backups.fail_backup_operation_hold(hold, %{error: "swept:claim"}, sys())

      {:ok, _} = Backups.release_backup_operation_hold(failed, actor: admin)
      assert [:ok] = run_releases!()

      assert {:error, {:read_hold, Ash.Error.Forbidden}} = resume_pin!(paused, keep)
      assert File.read!(keep) == hold.keep_token
    end

    test "missing, or in a status this release doesn't know: the file stays, not a pin", %{
      dir_id: dir_id,
      keep: keep
    } do
      for change! <- [
            &force_status!(&1, "paused_by_newer_release"),
            fn _hold -> Repo.delete_all("backup_operation_holds") end
          ] do
        Repo.delete_all("backup_operation_holds")
        File.rm(keep)
        hold = dir_id |> ready!(@stamp) |> token!()
        paused = paused_pin!(hold, keep)
        change!.(hold)

        assert resume_pin!(paused, keep) == {:error, :not_ready}
        assert File.read!(keep) == hold.keep_token
      end
    end

    test "running or failed by now, and the status names its set: the file stays", %{
      dir: dir,
      dir_id: dir_id,
      keep: keep
    } do
      for status <- ["running", "operation_failed"] do
        Repo.delete_all("backup_operation_holds")
        File.rm(keep)
        File.rm(Before.Migrate.status_path(dir))
        hold = dir_id |> ready!(@stamp) |> token!()
        paused = paused_pin!(hold, keep)
        force_status!(hold, status)
        status!(dir, %{"outcome" => "running"})

        # Not a pin, but the operation's only protection all the same.
        assert resume_pin!(paused, keep) == {:error, {:keep, :pre_migrate}}
        assert File.read!(keep) == hold.keep_token, status
      end
    end

    test "started or failed meanwhile: a late pin protects it", %{dir_id: dir_id, keep: keep} do
      for status <- ["running", "operation_failed"] do
        Repo.delete_all("backup_operation_holds")
        File.rm(keep)
        hold = dir_id |> ready!(@stamp) |> token!()
        paused = paused_pin!(hold, keep)
        force_status!(hold, status)

        assert resume_pin!(paused, keep) == :ok
        assert File.read!(keep) == hold.keep_token
      end
    end
  end

  describe "claim/2, through another node" do
    setup do
      elsewhere = Ash.UUID.generate()
      %{elsewhere: elsewhere, hold: ready!(elsewhere, @stamp)}
    end

    defp pin_jobs do
      Repo.all(Ecto.Query.from(j in Oban.Job, order_by: j.id))
      |> Enum.filter(&(&1.args["op"] == "pin"))
    end

    defp await_pin_job!(count, tries \\ 100) do
      case pin_jobs() do
        jobs when length(jobs) == count -> List.last(jobs)
        _fewer when tries > 0 -> Process.sleep(20) && await_pin_job!(count, tries - 1)
        jobs -> flunk("expected #{count} pin jobs, got #{length(jobs)}")
      end
    end

    # This node becomes the directory's, and runs its queue.
    defp run_there!(dir, dir_id) do
      {:ok, here} = DirId.current(dir)
      File.write!(DirId.path(dir), dir_id <> "\n")
      result = drain_hold_jobs!(with_scheduled: true)
      File.write!(DirId.path(dir), here <> "\n")
      result
    end

    test "each attempt queues one job, with ids only, and waits for that job's answer",
         %{dir: dir, hold: hold, elsewhere: elsewhere, keep: keep} do
      claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
      job = await_pin_job!(1)
      assert %{"op" => "pin", "hold" => id, "dir" => ^elsewhere, "attempt" => attempt} = job.args
      assert map_size(job.args) == 4
      assert id == hold.id and is_binary(attempt)
      refute File.exists?(keep)
      assert %{status: :ready, keep_token: token} = stored(hold)
      refute inspect(job.args) =~ token

      assert %{success: 1} = run_there!(dir, elsewhere)
      assert {:ok, %{status: :running, keep_token: ^token}} = Task.await(claim, 15_000)
      assert File.read!(keep) == token
      assert %{state: "completed", meta: %{"pin" => "ok"}} = Repo.get!(Oban.Job, job.id)
    end

    test "an earlier attempt's success is not this one's: the next claim checks again",
         %{dir: dir, hold: hold, elsewhere: elsewhere, keep: keep} do
      # Attempt one times out, then succeeds. Its file is deleted after that.
      assert {:error, :keep_timeout} = Before.claim(hold, timeout: 50)
      assert %{success: 1} = run_there!(dir, elsewhere)
      assert [%{state: "completed", meta: %{"pin" => "ok"}} = old] = pin_jobs()
      token = File.read!(keep)
      File.rm!(keep)

      # Attempt two takes nothing from it.
      assert {:error, :keep_timeout} = Before.claim(hold, timeout: 300)
      assert %{status: :ready} = stored(hold)
      assert [^old, second] = Enum.map(pin_jobs(), &Repo.reload!/1)
      refute second.args["attempt"] == old.args["attempt"]

      # Attempt three waits for its own job (two's runs as well), which
      # makes the same file again.
      claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
      await_pin_job!(3)
      assert %{success: 2} = run_there!(dir, elsewhere)
      assert {:ok, %{status: :running, keep_token: ^token}} = Task.await(claim, 15_000)
      assert File.read!(keep) == token
    end

    test "a job that failed is never a pin, and says why", %{
      dir: dir,
      hold: hold,
      elsewhere: elsewhere,
      keep: keep
    } do
      File.write!(keep, "operator")
      claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
      await_pin_job!(1)
      assert %{cancelled: 1} = run_there!(dir, elsewhere)

      assert Task.await(claim, 15_000) == {:error, {:keep, :set_taken}}
      assert %{status: :ready} = stored(hold)
      assert File.read!(keep) == "operator"
    end

    test "only that job, completed, for that hold and attempt, with a success recorded",
         %{hold: hold} do
      attempt = Ash.UUID.generate()

      insert! = fn state, meta, args ->
        Repo.insert!(%Oban.Job{
          state: state,
          queue: "default",
          worker: inspect(OperationHoldKeepWorker),
          args: Map.merge(%{"op" => "pin", "hold" => hold.id, "attempt" => attempt}, args),
          meta: meta
        }).id
      end

      result = &OperationHoldKeepWorker.pin_result(&1, hold.id, attempt)
      ok = %{"pin" => "ok"}

      assert result.(insert!.("completed", ok, %{})) == :ok

      for state <- ["available", "scheduled", "executing", "retryable"],
          do: assert(result.(insert!.(state, ok, %{})) == :waiting)

      # An end with no failure recorded says nothing of why, so it is never a
      # `.keep` failure.
      for {state, why} <- [
            {"completed", :completed},
            {"cancelled", :cancelled},
            {"discarded", :discarded}
          ] do
        for meta <- [
              %{},
              %{"pin" => "eacces"},
              %{"pin" => 1, "pin_failure" => "keep"},
              %{"pin" => "eacces", "pin_failure" => "later"}
            ] do
          id = insert!.(state, meta, %{})
          Repo.update_all(Ecto.Query.where(Oban.Job, id: ^id), set: [attempt: 1])
          assert result.(id) == {:error, {:pin_job, why}}, inspect({state, meta})
        end
      end

      for state <- ["cancelled", "discarded"] do
        id = insert!.(state, ok, %{})
        Repo.update_all(Ecto.Query.where(Oban.Job, id: ^id), set: [attempt: 1])
        assert {:error, {:pin_job, _}} = result.(id)
      end

      # Canceled before it ever ran: no node with the directory took it.
      assert result.(insert!.("cancelled", %{}, %{"attempt" => attempt})) ==
               {:error, {:keep, :backup_dir_elsewhere}}

      keep = %{"pin" => "eacces", "pin_failure" => "keep"}
      assert result.(insert!.("cancelled", keep, %{})) == {:error, {:keep, :eacces}}

      other = %{"pin" => "not_ready", "pin_failure" => "other"}
      assert result.(insert!.("cancelled", other, %{})) == {:error, :not_ready}

      for args <- [
            %{"attempt" => Ash.UUID.generate()},
            %{"hold" => Ash.UUID.generate()},
            %{"op" => "release"}
          ],
          do: assert(result.(insert!.("completed", ok, args)) == {:error, {:pin_job, :gone}})

      assert result.(-1) == {:error, {:pin_job, :gone}}
    end

    # Each is what a pin on this node comes to, and only a `.keep` failure
    # is the override's.
    test "a failure is the same one a pin here would be, and the override covers no more",
         %{dir: dir, hold: hold, elsewhere: elsewhere, keep: keep} do
      hold = token!(hold)
      db = Path.join(dir, "db")
      {:ok, here} = DirId.current(dir)

      for {name, break!, mend!, expected} <- [
            {"another file", fn -> File.write!(keep, "operator") end, fn -> File.rm!(keep) end,
             {:keep, :set_taken}},
            {"the pre-migrate status", fn -> status!(dir, %{"outcome" => "running"}) end,
             fn -> File.rm!(Before.Migrate.status_path(dir)) end, {:keep, :pre_migrate}},
            {"db/ can't be written", fn -> File.chmod!(db, 0o500) end,
             fn -> File.chmod!(db, 0o700) end, {:keep, :eacces}},
            {"its row can't be read", fn -> :ok end, fn -> :ok end,
             {:read_hold, Ash.Error.Forbidden}},
            {"it isn't ready", fn -> force_status!(hold, "waiting") end,
             fn -> force_status!(hold, "ready") end, :not_ready}
          ] do
        as = if match?({:read_hold, _}, expected), do: nil, else: Backups.system()
        attempt = Ash.UUID.generate()
        job = hold |> OperationHoldKeepWorker.pin_job(attempt) |> Oban.insert!()

        File.write!(DirId.path(dir), elsewhere <> "\n")
        break!.()

        Backups.with_actor(as, fn ->
          assert Holds.pin_here(hold.id) == {:error, expected}, name
          assert {:cancel, _kind} = OperationHoldKeepWorker.perform(job)
        end)

        mend!.()
        File.write!(DirId.path(dir), here <> "\n")
        ended!(job, %{})
        assert OperationHoldKeepWorker.pin_result(job.id, hold.id, attempt) == {:error, expected}

        # Kinds only: no token, path or message.
        %{meta: meta} = Repo.get!(Oban.Job, job.id)
        assert Enum.sort(Map.keys(meta)) == ["pin", "pin_failure"], name
        refute inspect(meta, limit: :infinity, printable_limit: :infinity) =~ hex(hold.keep_token)
        for {_key, value} <- meta, do: assert(value =~ ~r/\A[A-Za-z0-9_.:]+\z/)

        # A claim that job was for.
        for override <- [[], [:empty_trash]] do
          Repo.delete_all(Oban.Job)
          force_status!(hold, "ready")
          allow_failure!(override)
          claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
          ended!(await_pin_job!(1), meta)

          if override != [] and match?({:keep, _}, expected),
            do: assert({:ok, %{status: :running}} = Task.await(claim, 15_000), name),
            else: assert(Task.await(claim, 15_000) == {:error, expected}, name)
        end

        force_status!(hold, "ready")
      end
    end

    # As Oban leaves a job whose `perform/1` canceled it.
    defp ended!(job, meta) do
      {1, _} =
        Repo.update_all(
          Ecto.Query.from(j in Oban.Job,
            where: j.id == ^job.id,
            update: [
              set: [state: "cancelled", attempt: 1, meta: fragment("? || ?", j.meta, ^meta)]
            ]
          ),
          []
        )
    end

    test "a pin that crashed is never the override's, as a crash here isn't",
         %{dir: dir, hold: hold, elsewhere: elsewhere, keep: keep} do
      allow_failure!([:empty_trash])
      put_link!(fn _tmp, _keep -> raise "boom" end)

      claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
      await_pin_job!(1)
      assert %{discard: 1} = run_there!(dir, elsewhere)
      assert Task.await(claim, 15_000) == {:error, {:pin_job, :discarded}}
      assert %{status: :ready} = stored(hold)
      refute File.exists?(keep)
    end

    test "a timeout blocks, unless overridden; the hold still holds", %{hold: hold} do
      assert {:error, :keep_timeout} = Before.claim(hold, timeout: 50)
      assert %{status: :ready} = stored(hold)

      allow_failure!([:empty_trash])
      assert {:ok, %{status: :running}} = Before.claim(hold, timeout: 50)
    end

    test "the wait is claim_timeout_ms when no :timeout is given", %{hold: hold} do
      put_before!(:claim_timeout_ms, 50)
      {micros, result} = :timer.tc(fn -> Before.claim(hold) end)
      assert result == {:error, :keep_timeout}
      assert micros < 5_000_000
    end

    test "a hold that ends while it waits stops the claim", %{hold: hold} do
      claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
      await_pin_job!(1)
      force_status!(hold, "released")
      assert Task.await(claim, 15_000) == {:error, :not_ready}
    end

    test "a pin on a node with another directory snoozes at most 10 minutes", %{
      hold: hold,
      elsewhere: elsewhere
    } do
      args = %{"op" => "pin", "hold" => hold.id, "dir" => elsewhere, "attempt" => "a"}
      job = %Oban.Job{args: args, meta: %{}, queue: "default"}
      assert {:snooze, 30} = OperationHoldKeepWorker.perform(job)

      assert {:cancel, :backup_dir_elsewhere} =
               OperationHoldKeepWorker.perform(%{job | meta: %{"snoozed" => 20}})
    end

    test "one that gave up is a .keep failure, as its claim's own timeout is", %{hold: hold} do
      for override <- [[], [:empty_trash]] do
        Repo.delete_all(Oban.Job)
        allow_failure!(override)
        claim = Task.async(fn -> Before.claim(hold, timeout: 10_000) end)
        job = await_pin_job!(1)
        Repo.update_all(Oban.Job, set: [meta: %{"snoozed" => 20}])
        assert %{cancelled: 1} = drain_hold_jobs!()
        assert %{attempt: 1} = Repo.reload!(job)

        if override == [],
          do: assert(Task.await(claim, 15_000) == {:error, {:keep, :backup_dir_elsewhere}}),
          else: assert({:ok, %{status: :running}} = Task.await(claim, 15_000))
      end
    end

    test "a job for a directory the row doesn't name does nothing", %{
      dir_id: dir_id,
      keep: keep,
      hold: hold
    } do
      hold = token!(hold)
      args = %{"op" => "pin", "hold" => hold.id, "dir" => dir_id, "attempt" => "a"}
      assert {:cancel, "not_here"} = perform_job(OperationHoldKeepWorker, args)
      refute File.exists?(keep)
    end
  end

  describe "ending a hold" do
    setup %{dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      %{running: running}
    end

    test "succeed queues the removal in its transaction, with ids only, into default",
         %{running: running, dir_id: dir_id, keep: keep} do
      # As if a live node ran the directory's queue: not looked at.
      assert {:ok, %{status: :succeeded}} = Before.succeed(running)
      assert [job] = all_enqueued(worker: OperationHoldKeepWorker)
      assert job.args == %{"op" => "release", "hold" => running.id, "dir" => dir_id}
      assert job.queue == "default"
      assert File.exists?(keep)

      assert [:ok] = run_releases!()
      refute File.exists?(keep)
    end

    test "fail keeps the file; release queues its removal", %{
      running: running,
      keep: keep,
      admin: admin
    } do
      {:ok, failed} = Before.fail(running, {:raised, RuntimeError})
      assert failed.error == "raised:RuntimeError"
      assert all_enqueued(worker: OperationHoldKeepWorker) == []
      assert File.exists?(keep)

      assert {:ok, %{status: :released}} =
               Backups.release_backup_operation_hold(failed, actor: admin)

      assert [:ok] = run_releases!()
      refute File.exists?(keep)
    end

    test "a rolled-back end leaves no removal behind", %{running: running, keep: keep} do
      assert {:error, :undo} =
               Repo.transaction(fn ->
                 {:ok, _} = Before.succeed(running)
                 Repo.rollback(:undo)
               end)

      assert all_enqueued(worker: OperationHoldKeepWorker) == []
      assert %{status: :running} = stored(running)
      assert File.exists?(keep)
    end

    test "a removal that can't be queued rolls back every transition that ends a hold",
         %{running: running, admin: admin, keep: keep} do
      ready = hold!(:ready)
      failed = hold!(:operation_failed)
      events = length(released_events(admin))

      Application.put_env(:kiln_cms, OperationHold, insert_job: fn _job -> {:error, :boom} end)

      assert {:error, _} = Before.succeed(running)
      assert {:error, _} = Backups.abandon_backup_operation_hold(ready, %{}, sys())
      assert {:error, _} = Backups.release_backup_operation_hold(failed, actor: admin)

      assert %{status: :running, finished_at: nil} = stored(running)
      assert %{status: :ready, finished_at: nil} = stored(ready)
      assert %{status: :operation_failed} = stored(failed)
      assert length(released_events(admin)) == events
      assert all_enqueued(worker: OperationHoldKeepWorker) == []
      assert File.exists?(keep)

      Application.put_env(:kiln_cms, OperationHold, [])
      assert {:ok, _} = Backups.release_backup_operation_hold(failed, actor: admin)
      assert length(released_events(admin)) == events + 1
    end

    test "an insert that raises rolls back the release and its audit event too", %{admin: admin} do
      failed = hold!(:operation_failed)
      events = length(released_events(admin))

      Application.put_env(:kiln_cms, OperationHold,
        insert_job: fn _job -> raise DBConnection.ConnectionError, "gone" end
      )

      result =
        try do
          Backups.release_backup_operation_hold(failed, actor: admin)
        rescue
          error -> {:error, error}
        end

      assert {:error, _} = result
      assert %{status: :operation_failed} = stored(failed)
      assert length(released_events(admin)) == events
    end

    test "an operator's touch adopts the file, and it stays", %{running: running, keep: keep} do
      {_, 0} = System.cmd("touch", [keep])
      {:ok, _} = Before.succeed(running)

      assert capture_log(fn -> assert [:ok] = run_releases!() end) =~ "touched since"
      assert File.read!(keep) == running.keep_token
    end

    test "any other file there by then stays", %{running: running, dir: dir, keep: keep} do
      {:ok, _} = Before.succeed(running)

      for {name, put!, owner} <- markers() do
        File.rm_rf!(Path.join(dir, "db"))
        File.mkdir_p!(Path.join(dir, "db"))
        put!.(keep)
        result = within(fn -> perform_job(OperationHoldKeepWorker, release_args(running)) end)

        # Unreadable may still be ours: it is tried again, not decided.
        if match?({:unreadable, _}, owner),
          do: assert({:snooze, 30} = result, name),
          else: assert(:ok = result, name)

        assert match?({:ok, _}, File.lstat(keep)), "#{name} was deleted"
      end
    end
  end

  describe "a release job, by id only" do
    setup %{dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      %{hold: running}
    end

    test "deletes for succeeded, abandoned and released, and for nothing else",
         %{hold: hold, keep: keep} do
      for status <-
            ~w(waiting ready running operation_failed backup_failed paused_by_newer_release) do
        force_status!(hold, status)

        assert {:cancel, :not_ended} =
                 perform_job(OperationHoldKeepWorker, release_args(hold)),
               status

        assert File.exists?(keep), status
      end

      for status <- ~w(succeeded abandoned released) do
        plant!(keep, hold.keep_token)
        force_status!(hold, status)
        assert :ok = perform_job(OperationHoldKeepWorker, release_args(hold))
        refute File.exists?(keep), status
      end
    end

    test "a missing row deletes nothing", %{hold: hold, keep: keep} do
      Repo.delete_all("backup_operation_holds")
      assert {:cancel, :not_ended} = perform_job(OperationHoldKeepWorker, release_args(hold))
      assert File.exists?(keep)
    end

    test "an unreadable row deletes nothing, and is tried again", %{hold: hold, keep: keep} do
      force_status!(hold, "succeeded")

      Backups.with_actor(nil, fn ->
        assert {:snooze, 30} = perform_job(OperationHoldKeepWorker, release_args(hold))
      end)

      assert File.exists?(keep)
      assert :ok = perform_job(OperationHoldKeepWorker, release_args(hold))
      refute File.exists?(keep)
    end

    test "a row in another directory deletes nothing", %{hold: hold, keep: keep} do
      force_status!(hold, "succeeded")

      Repo.update_all("backup_operation_holds",
        set: [dir_id: Ecto.UUID.dump!(Ash.UUID.generate())]
      )

      assert {:cancel, :not_ended} = perform_job(OperationHoldKeepWorker, release_args(hold))
      assert File.exists?(keep)
    end

    test "a directory id lost after the job looked is tried again, never dropped",
         %{dir: dir, hold: hold, keep: keep} do
      force_status!(hold, "succeeded")
      File.rm!(DirId.path(dir))
      assert Holds.release_here(hold.id, hold.dir_id) == {:retry, :elsewhere}
      assert {:snooze, 30} = perform_job(OperationHoldKeepWorker, release_args(hold))
      assert File.exists?(keep)
    end

    test "a file that can't be deleted yet is tried again", %{dir: dir, hold: hold, keep: keep} do
      force_status!(hold, "succeeded")
      File.chmod!(Path.join(dir, "db"), 0o500)
      assert {:snooze, 30} = perform_job(OperationHoldKeepWorker, release_args(hold))
      File.chmod!(Path.join(dir, "db"), 0o700)
      assert :ok = perform_job(OperationHoldKeepWorker, release_args(hold))
      refute File.exists?(keep)
    end

    # Finding 6d: wrong-node waits ran out after 20 snoozes (10 minutes).
    test "outlasts an outage of its directory's node, for a day, then gives up and says so",
         %{dir: dir, hold: hold, keep: keep, dir_id: dir_id} do
      force_status!(hold, "succeeded")
      elsewhere = Ash.UUID.generate()
      File.write!(DirId.path(dir), elsewhere <> "\n")

      perform = fn age_s, snoozed ->
        OperationHoldKeepWorker.perform(%Oban.Job{
          args: release_args(hold),
          queue: "default",
          meta: %{"snoozed" => snoozed},
          inserted_at: DateTime.add(DateTime.utc_now(), -age_s, :second)
        })
      end

      assert {:snooze, 30} = perform.(11 * 60, 22)
      assert {:snooze, 30} = perform.(86_000, 5_000)

      assert capture_log(fn -> assert {:cancel, :gave_up} = perform.(86_401, 5_000) end) =~
               "Gave up removing the .keep of backup hold #{hold.id}"

      assert File.exists?(keep)

      # The node is back within the day.
      File.write!(DirId.path(dir), dir_id <> "\n")
      assert :ok = perform.(86_000, 5_000)
      refute File.exists?(keep)
    end
  end

  describe "a release job and the pre-migrate status file" do
    setup %{dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      {:ok, _} = Before.succeed(running)
      %{hold: running}
    end

    # What can hold a set that has a hold's `.keep`: Migrate staying on it
    # (its moduledoc), with no `.keep` of its own.
    test "naming the stamp running or failed, or unreadable: the file stays, and it is retried",
         %{dir: dir, hold: hold, keep: keep} do
      status = Before.Migrate.status_path(dir)

      for {name, put!} <- [
            {"running", fn -> status!(dir, %{"outcome" => "running"}) end},
            {"failed", fn -> status!(dir, %{"outcome" => "failed"}) end},
            {"an outcome of a later release", fn -> status!(dir, %{"outcome" => "later"}) end},
            {"not JSON", fn -> File.write!(status, "{") end},
            {"a directory", fn -> File.mkdir!(status) end},
            {"a FIFO", fn -> fifo!(status) end}
          ] do
        File.rm_rf!(status)
        put!.()

        assert within(fn -> Holds.release_here(hold.id, hold.dir_id) end) ==
                 {:retry, :pre_migrate},
               name

        assert {:snooze, 30} =
                 within(fn -> perform_job(OperationHoldKeepWorker, release_args(hold)) end),
               name

        assert File.read!(keep) == hold.keep_token, name
      end

      # It clears: the next look removes the file.
      File.rm_rf!(status)
      status!(dir, %{"outcome" => "succeeded"})
      assert :ok = perform_job(OperationHoldKeepWorker, release_args(hold))
      refute File.exists?(keep)
    end

    test "missing, done with the stamp, or on another one: the file goes",
         %{dir: dir, hold: hold, keep: keep} do
      for attrs <- [
            nil,
            %{"outcome" => "succeeded"},
            %{"outcome" => "running", "stamp" => "20200101-000000"},
            %{"outcome" => "failed", "stamp" => "20200101-000000"}
          ] do
        File.rm(Before.Migrate.status_path(dir))
        if attrs, do: status!(dir, attrs)
        plant!(keep, hold.keep_token)
        assert :ok = perform_job(OperationHoldKeepWorker, release_args(hold))
        refute File.exists?(keep), inspect(attrs)
      end
    end

    test "still naming it after a day: given up on, and the file stays",
         %{dir: dir, hold: hold, keep: keep} do
      status!(dir, %{"outcome" => "failed"})

      perform = fn age_s ->
        OperationHoldKeepWorker.perform(%Oban.Job{
          args: release_args(hold),
          meta: %{},
          inserted_at: DateTime.add(DateTime.utc_now(), -age_s, :second)
        })
      end

      assert {:snooze, 30} = perform.(86_000)

      assert capture_log(fn -> assert {:cancel, :gave_up} = perform.(86_401) end) =~
               "after a day (pre_migrate)"

      assert File.read!(keep) == hold.keep_token
    end

    # The same removal, by the pin that finds its hold ended.
    test "a late pin that finds its hold ended leaves the file while the status names it too",
         %{dir: dir, dir_id: dir_id, keep: keep} do
      for change! <- [
            fn -> status!(dir, %{"outcome" => "running"}) end,
            fn -> File.write!(Before.Migrate.status_path(dir), "{") end
          ] do
        Repo.delete_all("backup_operation_holds")
        File.rm(keep)
        File.rm(Before.Migrate.status_path(dir))
        hold = dir_id |> ready!(@stamp) |> token!()

        pause_links!()
        pin = Task.async(fn -> Holds.pin_here(hold.id) end)
        assert_receive {:linking, pid, ^keep}, 5_000
        go(pid)
        assert_receive {:linked, ^pid, ^keep}, 5_000
        force_status!(hold, "released")
        change!.()

        log =
          capture_log(fn ->
            go(pid)
            assert Task.await(pin) == {:error, :not_ready}
          end)

        assert log =~ "Left the .keep for backup #{@stamp} in place"
        assert File.read!(keep) == hold.keep_token
      end
    end
  end

  describe "a boot that names the set while a late pin reads its ended hold" do
    # Right after the pin's own read of the hold, so after its look at the
    # status file: telemetry handlers run in the process that queried.
    defp after_hold_read!(pid, fun) do
      handler = "hold-read-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measures, meta, _config ->
          if self() == pid and meta[:source] == "backup_operation_holds", do: fun.()
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "the file stays", %{dir: dir, dir_id: dir_id, keep: keep} do
      hold = dir_id |> ready!(@stamp) |> token!()
      status = Before.Migrate.status_path(dir)

      pause_links!()
      pin = Task.async(fn -> Holds.pin_here(hold.id) end)
      assert_receive {:linking, pid, ^keep}, 5_000
      go(pid)
      assert_receive {:linked, ^pid, ^keep}, 5_000
      force_status!(hold, "released")
      refute File.exists?(status)
      after_hold_read!(pid, fn -> status!(dir, %{"outcome" => "running"}) end)

      log =
        capture_log(fn ->
          go(pid)
          assert Task.await(pin) == {:error, :not_ready}
        end)

      assert File.exists?(status)
      assert File.read!(keep) == hold.keep_token
      assert log =~ "Left the .keep for backup #{@stamp} in place"
    end
  end

  describe "a release job that crashes" do
    import Ecto.Query, only: [from: 2]

    setup %{dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      {:ok, _} = Before.succeed(running)
      %{hold: running}
    end

    defp release_job do
      [job] = Repo.all(from(j in Oban.Job, where: fragment("?->>'op'", j.args) == "release"))
      job
    end

    # Every read of the backup directory's setting raises.
    defp broken_dir!(fun) do
      env = Application.get_env(:kiln_cms, KilnCMS.Backups)
      Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(env, :dir, :not_a_path))
      result = fun.()
      Application.put_env(:kiln_cms, KilnCMS.Backups, env)
      result
    end

    test "is tried again, looks at everything afresh, and removes the file", %{keep: keep} do
      assert %{failure: 1} = broken_dir!(fn -> drain_hold_jobs!() end)
      assert %{state: "retryable", attempt: 1, errors: [_]} = release_job()
      assert File.exists?(keep)

      assert %{success: 1} = drain_hold_jobs!(with_scheduled: true)
      assert %{state: "completed", attempt: 2} = release_job()
      refute File.exists?(keep)
    end

    test "a hold that isn't ended by then: the retry deletes nothing", %{hold: hold, keep: keep} do
      assert %{failure: 1} = broken_dir!(fn -> drain_hold_jobs!() end)
      force_status!(hold, "operation_failed")
      assert %{cancelled: 1} = drain_hold_jobs!(with_scheduled: true)
      assert File.exists?(keep)
    end

    test "has several attempts, and a snooze uses none; a pin has one",
         %{dir: dir, hold: hold, keep: keep} do
      assert %{max_attempts: max} = release_job()
      assert max >= 5
      pin = OperationHoldKeepWorker.pin_job(hold, Ash.UUID.generate())
      assert Ecto.Changeset.apply_changes(pin).max_attempts == 1

      # Snoozed more often than it has attempts, crashing in between.
      status!(dir, %{"outcome" => "running"})
      snooze = fn -> assert %{snoozed: 1} = drain_hold_jobs!(with_scheduled: true) end
      for _ <- 1..max, do: snooze.()
      assert %{state: "scheduled", attempt: 0, max_attempts: ^max} = release_job()
      assert %{failure: 1} = broken_dir!(fn -> drain_hold_jobs!(with_scheduled: true) end)
      for _ <- 1..max, do: snooze.()
      assert %{state: "scheduled", attempt: 1, max_attempts: ^max} = release_job()
      assert File.exists?(keep)

      # And the day is counted from when it was queued, whatever it has left.
      day_ago = DateTime.add(DateTime.utc_now(), -86_401, :second)
      Repo.update_all(Oban.Job, set: [inserted_at: day_ago])
      assert %{cancelled: 1} = drain_hold_jobs!(with_scheduled: true)
      assert %{state: "cancelled"} = release_job()
      assert File.exists?(keep)
    end
  end

  describe "restoring a later dump" do
    # Finding 4: a dump of another operation, taken while this hold was
    # being claimed, brings the row back `:ready` with its token, after the
    # hold had failed. Its file is still there.
    setup %{dir_id: dir_id} do
      {:ok, running} = Before.claim(ready!(dir_id, @stamp))
      {:ok, failed} = Before.fail(running, :raised)

      Repo.update_all("backup_operation_holds",
        set: [status: "ready", error: nil, operation_started_at: nil, finished_at: nil]
      )

      backdate!(failed, [:claim_started_at, :resolved_at, :updated_at], 7200)
      %{hold: failed}
    end

    test "the sweeper deletes nothing, and only a platform admin can end it",
         %{hold: hold, keep: keep, admin: admin, dir: dir} do
      assert :ok = OperationHoldSweepWorker.sweep(DateTime.utc_now())
      assert %{status: :operation_failed, error: "swept:claim"} = swept = stored(hold)
      assert all_enqueued(worker: OperationHoldKeepWorker) == []
      assert File.read!(keep) == hold.keep_token
      assert Retention.recheck(dir, @stamp) == {:skip, :recovery_point}

      # Swept again, and again, and reported a success: still held.
      assert :ok = OperationHoldSweepWorker.sweep(DateTime.add(DateTime.utc_now(), 30, :day))
      assert {:error, _} = Before.succeed(swept)
      assert {:error, _} = Backups.abandon_backup_operation_hold(swept, %{}, sys())
      assert {:error, _} = Before.fail(swept, :again)
      assert {:error, :not_ready} = Before.claim(swept)
      assert {:error, _} = Backups.release_backup_operation_hold(swept, sys())
      assert %{status: :operation_failed, error: "swept:claim"} = stored(hold)
      assert File.read!(keep) == hold.keep_token

      assert {:ok, %{status: :released}} =
               Backups.release_backup_operation_hold(swept, actor: admin)

      assert [:ok] = run_releases!()
      refute File.exists?(keep)
    end

    test "not even before the sweep: abandoning or failing it is refused", %{
      hold: hold,
      keep: keep
    } do
      assert {:error, _} = Backups.abandon_backup_operation_hold(hold, %{}, sys())
      assert {:error, _} = Before.succeed(hold)
      assert {:error, _} = Before.fail(hold, :raised)
      assert %{status: :ready} = stored(hold)
      assert File.exists?(keep)
    end

    test "back from before its token was saved: abandoning it deletes nothing", %{
      hold: hold,
      keep: keep
    } do
      Repo.update_all("backup_operation_holds", set: [keep_token: nil, claim_started_at: nil])
      assert :ok = OperationHoldSweepWorker.sweep(DateTime.utc_now())
      assert %{status: :abandoned} = stored(hold)
      assert [{:cancel, :not_ended}] = run_releases!()
      assert File.read!(keep) == hold.keep_token
    end

    test "back from before its token was saved: a new claim never takes the old file", %{
      hold: hold,
      keep: keep
    } do
      Repo.update_all("backup_operation_holds", set: [keep_token: nil, claim_started_at: nil])
      assert {:error, {:keep, :set_taken}} = Before.claim(stored(hold))
      assert File.read!(keep) == hold.keep_token
    end
  end

  describe "the token" do
    test "is in no job, log, telemetry event or inspected row", %{
      dir: dir,
      admin: admin
    } do
      elsewhere = Ash.UUID.generate()
      hold = ready!(elsewhere, @stamp)
      test = self()
      handler = "hold-token-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        [[:oban, :job, :start], [:oban, :job, :stop], [:oban, :job, :exception]],
        fn _event, _measurements, meta, _config ->
          send(test, {:telemetry, whole(Map.delete(meta, :conf))})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Oban's own logger, as the application attaches it (at `:info`,
      # below the test level), put back the same way afterwards.
      :ok = Oban.Telemetry.detach_default_logger()
      :ok = Oban.Telemetry.attach_default_logger(level: :error)

      on_exit(fn ->
        Oban.Telemetry.detach_default_logger()
        Oban.Telemetry.attach_default_logger(level: :info)
      end)

      log =
        capture_log(fn ->
          assert {:error, :keep_timeout} = Before.claim(hold, timeout: 50)
          File.write!(DirId.path(dir), elsewhere <> "\n")

          # A pin that crashes in the middle of making its file, in a call
          # that has no clause for what it was given, the arguments of which
          # an error's text can show.
          put_link!(fn tmp, keep when tmp == keep -> :ok end)
          assert %{discard: 1} = drain_hold_jobs!()
          put_link!(&File.ln/2)

          assert {:error, :keep_timeout} = claim_elsewhere(hold, dir, elsewhere)
          assert %{success: 1} = drain_hold_jobs!()

          {:ok, running} = Before.claim(stored(hold))
          {:ok, failed} = Before.fail(running, :raised)
          {:ok, _} = Backups.release_backup_operation_hold(failed, actor: admin)

          # A release that crashes after it read the row and its token.
          crash_after_row_read!()
          assert %{failure: 1} = drain_hold_jobs!()

          File.touch!(Keep.path(dir, @stamp))
          assert %{success: 1} = drain_hold_jobs!(with_scheduled: true)
        end)

      %{keep_token: token} = row = stored(hold)
      assert is_binary(token)
      hex = hex(token)

      # The capture did see the jobs, and what crashed them.
      assert log =~ hold.id
      assert log =~ "FunctionClauseError"
      refute log =~ hex

      events = telemetry_events()
      assert length(events) >= 8
      assert Enum.any?(events, &(&1 =~ "FunctionClauseError"))
      refute Enum.any?(events, &(&1 =~ hex))

      jobs = Repo.all(Oban.Job)
      assert length(jobs) == 3

      # Oban recorded both crashes, in full.
      errors = jobs |> Enum.flat_map(& &1.errors) |> whole()
      assert errors =~ "FunctionClauseError"
      assert errors =~ "not_a_path"
      refute whole(Enum.map(jobs, &{&1.args, &1.meta, &1.errors, &1.tags})) =~ hex
      refute whole(row) =~ hex
    end

    # A whole term, however long: `inspect/1` stops early, and what it leaves
    # out would pass.
    defp whole(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

    # Another attempt while the directory is another node's.
    defp claim_elsewhere(hold, dir, elsewhere) do
      File.write!(DirId.path(dir), Ash.UUID.generate() <> "\n")
      result = Before.claim(hold, timeout: 50)
      File.write!(DirId.path(dir), elsewhere <> "\n")
      result
    end

    # Once: the first read of a hold by this process breaks the setting the
    # code after it needs, and the next job's start mends it.
    defp crash_after_row_read! do
      test = self()
      env = Application.get_env(:kiln_cms, KilnCMS.Backups)
      handler = "hold-row-read-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        [[:kiln_cms, :repo, :query], [:oban, :job, :exception]],
        fn
          [:kiln_cms, :repo, :query], _measurements, %{query: query}, _config ->
            if self() == test and query =~ ~s(FROM "backup_operation_holds"),
              do:
                Application.put_env(
                  :kiln_cms,
                  KilnCMS.Backups,
                  Keyword.put(env, :dir, :not_a_path)
                )

          _exception, _measurements, _meta, _config ->
            Application.put_env(:kiln_cms, KilnCMS.Backups, env)
            :telemetry.detach(handler)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp telemetry_events do
      receive do
        {:telemetry, event} -> [event | telemetry_events()]
      after
        0 -> []
      end
    end

    # What Ash does with the flag: it isn't in an inspected row (nor is any
    # non-public field). An inspected change set redacts sensitive arguments
    # only, not attributes, so nothing here may log one.
    test "is marked sensitive, and isn't public" do
      assert %{sensitive?: true, public?: false} =
               Ash.Resource.Info.attribute(OperationHold, :keep_token)
    end

    test "isn't in the result of release", %{admin: admin} do
      failed = hold!(:operation_failed)
      %{keep_token: token} = stored(failed)

      {:ok, released} = Backups.release_backup_operation_hold(failed, actor: admin)
      assert %Ash.ForbiddenField{original_value: nil} = released.keep_token

      refute inspect(Map.from_struct(released),
               limit: :infinity,
               printable_limit: :infinity,
               structs: false
             ) =~ token

      # The row keeps it: the removal still needs it.
      assert %{keep_token: ^token} = stored(failed)
    end
  end

  # The random part of a token, which any form of it has.
  defp hex(token), do: token |> String.split(":") |> List.last()

  defp released_events(admin) do
    KilnCMS.Security.list_instance_events!(actor: admin, page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_hold_released))
  end
end
