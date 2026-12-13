defmodule KilnCMS.Backups.OperationHoldTest do
  @moduledoc """
  The backup before an editor operation and its hold (#2228, ADR 0099):
  `Before.start/2` asking for it, and `Before.resolve/1` finding the run that
  is the backup (against run rows made through the Run's own actions here;
  the end-to-end chain is in `OperationHoldChainTest`). What the hold does
  with its `.keep` is in `OperationHoldKeepTest`, and what needs real
  connections in `OperationHoldKeepRaceTest`.

  `async: false`: points the VM-wide backup directory at a temporary one and
  sets `BACKUP_BEFORE_ALLOW_FAILURE` (`Application.put_env`).
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.Test.OperationHolds

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, Chain, DirId, MarkerSyncWorker, OperationHoldKeepWorker}
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Test.OperationHoldFiles

  @moduletag :capture_log

  @stamp "20261101-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_hold_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))
    {:ok, dir_id} = DirId.local(dir)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    original_before = Application.get_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.merge(original, dir: dir))

    on_exit(fn ->
      File.chmod(Path.join(dir, "db"), 0o700)
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      Application.put_env(:kiln_cms, Before, original_before)
    end)

    %{dir: dir, dir_id: dir_id}
  end

  defp sys, do: [actor: Backups.system()]

  defp allow_failure!(ops), do: Application.put_env(:kiln_cms, Before, allow_failure: ops)

  defp keep_path(dir, stamp), do: Keep.path(dir, stamp)

  # A run as the chain writes one, `started_at` `offset` seconds from now.
  defp run!(attrs, offset \\ 0) do
    stamp = Map.get(attrs, :stamp, @stamp)

    Backups.start_run!(
      Map.merge(
        %{
          stamp: stamp,
          trigger: "pre-empty-trash",
          chain_id: Ash.UUID.generate(),
          components: [:db],
          dir_id: Ash.UUID.generate(),
          started_at: DateTime.add(DateTime.utc_now(), offset, :second)
        },
        Map.delete(attrs, :stamp)
      ),
      sys()
    )
  end

  defp succeeded!(run, verified \\ true) do
    Backups.finish_run!(
      run,
      %{
        artifacts: [
          %{kind: :db, name: "kiln-db-#{run.stamp}.dump", bytes: 10, verified: verified}
        ]
      },
      sys()
    )
  end

  defp failed!(run), do: Backups.fail_run!(run, %{error: "pg_dump failed"}, sys())

  defp held_lock!(chain) do
    {:ok, _row} =
      Chain.with_lock(fn row ->
        {row, _notifications} =
          Backups.hold_backup_lock!(
            row,
            %{chain_id: chain, trigger: "pre-empty-trash", step: :start},
            actor: Backups.system(),
            return_notifications?: true
          )

        {:ok, row}
      end)
  end

  defp waiting_on(chain) do
    hold = hold!(:waiting)
    Backups.adopt_backup_operation_hold_chain!(hold, %{chain_id: chain}, sys())
  end

  describe "start/2" do
    test "backups turned off: no hold, and the operation goes ahead" do
      original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
      Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(original, :enabled, false))

      assert {:ok, {:skipped, :disabled}} = Before.start(:empty_trash)
      assert all(KilnCMS.Test.BackupSchedules.platform_admin()) == []
    end

    test "a refused request fails the hold's backup and blocks the operation", %{dir: dir} do
      original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
      Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(original, :enabled, true))

      # No pg_dump on PATH: the request is refused before anything starts.
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", Path.join(dir, "no-tools"))

      assert {:error, :no_pg_dump = reason} = Before.start(:delete_form, detail: 4)
      assert [hold] = all(KilnCMS.Test.BackupSchedules.platform_admin())
      assert hold.status == :backup_failed
      assert hold.operation == :delete_form
      assert hold.detail == 4
      assert hold.error == Before.Holds.kind(reason)

      allow_failure!([:delete_form])
      assert {:ok, {:overridden, ^reason}} = Before.start(:delete_form)
    end

    test "the trigger names the operation" do
      assert Before.label(:empty_trash) == "pre-empty-trash"
      assert Before.label(:delete_form) == "pre-delete-form"
    end

    test "reuse: a qualifying run finished within the window is held at once" do
      run = run!(%{dir_id: Ash.UUID.generate()}) |> succeeded!()

      assert {:ok, hold} = Before.start(:empty_trash, reuse_minutes: 10)
      assert hold.status == :ready
      assert hold.reused
      assert hold.stamp == run.stamp
      assert hold.run_id == run.id

      assert_no_request()
    end

    test "reuse skips every backup another hold ever had, whatever became of it" do
      for {status, n} <- Enum.with_index([:ready, :operation_failed, :succeeded, :released]) do
        stamp = "20261101-03160#{n}"
        run!(%{stamp: stamp}) |> succeeded!()
        hold!(status, stamp)
      end

      free = run!(%{stamp: "20261101-031609"}) |> succeeded!()
      finished_earlier!(free)

      assert {:ok, %{status: :ready, reused: true, stamp: "20261101-031609"}} =
               Before.start(:empty_trash, reuse_minutes: 10)

      assert_no_request()
    end

    test "reuse skips a set here that isn't whole, whatever is missing", %{
      dir: dir,
      dir_id: dir_id
    } do
      whole = [components: [:db, :media], parts: 2]
      media = Path.join(dir, "media")
      free = "20261101-031609"

      paths = [
        Path.join([dir, "db", "kiln-db-#{@stamp}.dump"]),
        Path.join([dir, "db", "kiln-db-#{@stamp}.sha256"]),
        Path.join(media, "kiln-media-#{@stamp}.part02.tar.gz"),
        Path.join(media, "kiln-media-#{@stamp}.sha256")
      ]

      start = fn ->
        OperationHoldFiles.within(fn ->
          Before.start(:empty_trash, reuse_minutes: 10, components: [:db, :media])
        end)
      end

      for path <- paths, {how, break!} <- OperationHoldFiles.breaks() do
        KilnCMS.Repo.delete_all("backup_operation_holds")
        for sub <- ["db", "media"], do: File.rm_rf!(Path.join(dir, sub))
        finished_earlier!(backup_set!(dir_id, free, whole))
        backup_set!(dir_id, @stamp, whole)
        break!.(path)

        assert {:ok, %{status: :ready, reused: true, stamp: ^free}} = start.(),
               "#{Path.basename(path)}, #{how}"
      end

      # Unreadable, too.
      KilnCMS.Repo.delete_all("backup_operation_holds")
      backup_set!(dir_id, @stamp, whole)
      on_exit(fn -> File.chmod(media, 0o700) end)
      File.chmod!(media, 0o000)
      enable_backups!()
      env = Application.get_env(:kiln_cms, KilnCMS.Backups)
      Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(env, :media_dir, dir))
      assert {:ok, %{status: :waiting, reused: false}} = start.()
    end

    test "only the components asked for are looked at, and another node's set isn't", %{
      dir: dir,
      dir_id: dir_id
    } do
      backup_set!(dir_id, @stamp, components: [:db, :media])
      File.rm_rf!(Path.join(dir, "media"))

      assert {:ok, %{status: :ready, stamp: @stamp}} =
               Before.start(:empty_trash, reuse_minutes: 10)

      KilnCMS.Repo.delete_all("backup_operation_holds")
      backup_set!(Ash.UUID.generate(), @stamp)
      File.rm_rf!(Path.join(dir, "db"))

      assert {:ok, %{status: :ready, stamp: @stamp}} =
               Before.start(:empty_trash, reuse_minutes: 10)
    end

    test "reuse skips a set here with any .keep on it", %{dir: dir, dir_id: dir_id} do
      backup_set!(dir_id, @stamp)
      finished_earlier!(backup_set!(dir_id, "20261101-031609"))

      for {name, put!, _owner} <- OperationHoldFiles.markers() do
        KilnCMS.Repo.delete_all("backup_operation_holds")
        File.rm_rf!(keep_path(dir, @stamp))
        File.rm(keep_path(dir, @stamp) <> ".target")
        put!.(keep_path(dir, @stamp))

        assert {:ok, %{status: :ready, stamp: stamp}} =
                 OperationHoldFiles.within(fn ->
                   Before.start(:empty_trash, reuse_minutes: 10)
                 end)

        assert stamp == "20261101-031609", name
      end

      assert_no_request()
    end

    test "reuse skips a set the pre-migrate status isn't done with", %{dir: dir, dir_id: dir_id} do
      backup_set!(dir_id, @stamp)
      finished_earlier!(backup_set!(dir_id, "20261101-031609"))

      File.write!(
        Before.Migrate.status_path(dir),
        Jason.encode!(%{"version" => 1, "stamp" => @stamp, "outcome" => "running"})
      )

      assert {:ok, %{status: :ready, stamp: "20261101-031609"}} =
               Before.start(:empty_trash, reuse_minutes: 10)
    end

    test "with every candidate taken, exactly one backup is asked for" do
      enable_backups!()
      run!(%{stamp: @stamp}) |> succeeded!()
      hold!(:succeeded, @stamp)

      assert {:ok, %{status: :waiting, reused: false, stamp: nil, chain_id: chain}} =
               Before.start(:empty_trash, reuse_minutes: 10)

      assert is_binary(chain)
      assert %{chain_id: ^chain, waiting_requested_at: nil} = Backups.backup_lock!(sys())
      assert length(step_jobs()) == 1
    end

    test "a run whose directory isn't known is never reused", %{dir: dir} do
      enable_backups!()
      run!(%{dir_id: nil}) |> succeeded!()
      refute File.exists?(keep_path(dir, @stamp))

      assert {:ok, %{status: :waiting, reused: false}} =
               Before.start(:empty_trash, reuse_minutes: 10)
    end
  end

  defp enable_backups! do
    env = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(env, :enabled, true))
  end

  defp step_jobs, do: Enum.filter(all_enqueued(), &(&1.worker =~ "StepWorker"))

  # Nothing asked for a backup: none runs, none waits, and no step is queued.
  defp assert_no_request do
    assert step_jobs() == []

    case Backups.backup_lock!(sys()) do
      nil -> :ok
      lock -> assert %{chain_id: nil, waiting_requested_at: nil} = lock
    end
  end

  # The newest candidate is looked at first, so this one comes last.
  defp finished_earlier!(run) do
    at = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      KilnCMS.Repo.update_all(
        Ecto.Query.from(r in "backup_runs", where: r.id == type(^run.id, :binary_id)),
        set: [finished_at: at]
      )
  end

  describe "resolve/1" do
    test "the chain's run succeeded and verified: ready, with its stamp and directory" do
      run = run!(%{dir_id: Ash.UUID.generate()})
      hold = waiting_on(run.chain_id)
      run = succeeded!(run)

      assert {:ok, ready} = Before.resolve(hold)
      assert ready.status == :ready
      assert ready.stamp == run.stamp
      assert ready.run_id == run.id
      assert ready.dir_id == run.dir_id
      assert %DateTime{} = ready.resolved_at
      refute ready.reused
    end

    test "the chain's run still running: still waiting" do
      run = run!(%{})
      assert {:ok, %{status: :waiting}} = Before.resolve(waiting_on(run.chain_id))
    end

    test "no run yet while the lock names the chain: still waiting" do
      chain = Ash.UUID.generate()
      held_lock!(chain)
      assert {:ok, %{status: :waiting}} = Before.resolve(waiting_on(chain))
    end

    test "a chain that settled without a backup fails the hold's backup, saying why" do
      failed = run!(%{stamp: "20261101-031701"}) |> failed!()
      unverified = run!(%{stamp: "20261101-031702"}) |> succeeded!(false)

      for {chain, kind} <- [
            {failed.chain_id, "run:failed"},
            {unverified.chain_id, "unverified"},
            {Ash.UUID.generate(), "no_run"}
          ] do
        assert {:ok, hold} = Before.resolve(waiting_on(chain))
        assert hold.status == :backup_failed, kind
        assert hold.error == kind
      end
    end

    test "a run whose directory isn't known is not a hold's backup" do
      run = run!(%{dir_id: nil}) |> succeeded!()

      assert {:ok, %{status: :backup_failed, error: "no_directory"}} =
               Before.resolve(waiting_on(run.chain_id))
    end

    test "a backup another hold has, or ever had, fails this one's, and asks for nothing" do
      for status <- [:ready, :running, :operation_failed, :succeeded, :released] do
        KilnCMS.Repo.delete_all("backup_operation_holds")
        run = run!(%{stamp: stamp = stamp!()}) |> succeeded!()
        first = hold!(status, stamp)

        assert {:ok, %{status: :backup_failed, error: "set_taken", stamp: nil}} =
                 Before.resolve(waiting_on(run.chain_id))

        assert %{status: ^status, stamp: ^stamp} = stored(first)
      end

      assert_no_request()
    end

    test "the sweeper resolves the same way, and asks for nothing either" do
      run = run!(%{}) |> succeeded!()
      hold!(:ready, @stamp)
      second = waiting_on(run.chain_id)

      assert :ok = KilnCMS.Backups.OperationHoldSweepWorker.sweep(DateTime.utc_now())
      assert %{status: :backup_failed, error: "set_taken"} = stored(second)
      assert_no_request()
    end

    test "every component the hold asked for must be verified" do
      run = run!(%{})
      hold = hold!(:waiting, nil, %{components: [:db, :media]})
      hold = Backups.adopt_backup_operation_hold_chain!(hold, %{chain_id: run.chain_id}, sys())
      succeeded!(run)

      assert {:ok, %{status: :backup_failed, error: "unverified"}} = Before.resolve(hold)
    end

    test "a queued request: the first in-app run started after the hold is adopted" do
      _earlier = run!(%{stamp: "20261101-031500"}, -60) |> succeeded!()
      hold = hold!(:waiting)
      assert {:ok, %{status: :waiting, chain_id: nil}} = Before.resolve(hold)

      ours = run!(%{stamp: "20261101-031800"}, 1)
      assert {:ok, %{status: :waiting, chain_id: chain}} = Before.resolve(hold)
      assert chain == ours.chain_id

      succeeded!(ours)
      assert {:ok, %{status: :ready, stamp: "20261101-031800"}} = Before.resolve(hold)
    end

    test "never the chain it queued behind, whose run may open after the hold" do
      behind = Ash.UUID.generate()
      hold = hold!(:waiting)
      hold = Backups.adopt_backup_operation_hold_chain!(hold, %{behind_chain_id: behind}, sys())

      # The running chain's start step opens its run only now.
      _theirs = run!(%{stamp: "20261101-031600", chain_id: behind}, 1) |> succeeded!()
      assert {:ok, %{status: :waiting, chain_id: nil}} = Before.resolve(hold)

      ours = run!(%{stamp: "20261101-031800"}, 2) |> succeeded!()
      assert {:ok, %{status: :ready, stamp: "20261101-031800"} = ready} = Before.resolve(hold)
      assert ready.chain_id == ours.chain_id
      assert ready.behind_chain_id == behind
    end

    test "any other status comes back as it is" do
      for status <- [:ready, :running, :operation_failed, :succeeded] do
        hold = hold!(status)
        assert {:ok, %{status: ^status}} = Before.resolve(hold)
      end
    end
  end

  test "the default claim wait outlasts every fallback snooze together" do
    original = Application.get_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, Before, Keyword.delete(original, :claim_timeout_ms))

    assert OperationHoldKeepWorker.affinity_ms() == 20 * 30_000
    assert Before.Holds.claim_timeout_ms() > OperationHoldKeepWorker.affinity_ms()
  end

  describe "a run a resume or a re-send moved" do
    test "a hold that has seen its run follows it to its new chain" do
      run = run!(%{})
      hold = waiting_on(run.chain_id)
      assert {:ok, %{status: :waiting, run_id: run_id} = hold} = Before.resolve(hold)
      assert run_id == run.id

      # A resume re-opens the run under a chain of its own.
      moved = Ash.UUID.generate()
      move_run!(run, moved)
      assert {:ok, %{status: :waiting}} = Before.resolve(hold)

      run = Backups.get_run_by_stamp!(run.stamp, sys()) |> succeeded!()
      assert run.chain_id == moved
      assert {:ok, %{status: :ready, stamp: @stamp}} = Before.resolve(hold)
    end

    test "one moved before it was ever seen is found by its start" do
      original = Ash.UUID.generate()
      hold = waiting_on(original)
      run = run!(%{chain_id: Ash.UUID.generate()}, 1)

      # No run under the hold's chain, and the lock names the resume's.
      held_lock!(run.chain_id)
      assert {:ok, %{status: :waiting}} = Before.resolve(hold)

      succeeded!(run)
      assert {:ok, %{status: :ready, run_id: run_id}} = Before.resolve(hold)
      assert run_id == run.id
    end
  end

  describe "a known chain with no run yet" do
    # Finding 8: the hold's own chain is still starting (or another node's
    # clock is ahead), and another chain's run has a later start.
    test "while the lock names it, another run is never taken for its backup" do
      chain = Ash.UUID.generate()
      held_lock!(chain)
      hold = waiting_on(chain)
      _theirs = run!(%{stamp: "20261101-031600"}, 1) |> succeeded!()

      assert {:ok, %{status: :waiting, run_id: nil, stamp: nil}} = Before.resolve(hold)
      assert Before.Holds.in_progress?(hold)
      assert %{status: :waiting, run_id: nil} = stored(hold)

      ours = run!(%{stamp: @stamp, chain_id: chain}) |> succeeded!()
      assert {:ok, %{status: :ready, stamp: @stamp, run_id: id}} = Before.resolve(hold)
      assert id == ours.id
    end

    test "a run the chain opened as it let go of the lock is found by the second look" do
      chain = Ash.UUID.generate()
      hold = waiting_on(chain)
      # The first to start after the hold, so what the rule for a moved run
      # would take.
      _theirs = run!(%{stamp: "20261101-031600"}, 1) |> succeeded!()

      # Opened and finished between the first look and the read of the lock.
      on_first_lock_read(fn -> run!(%{stamp: @stamp, chain_id: chain}, 2) |> succeeded!() end)

      assert {:ok, %{status: :ready, stamp: @stamp, chain_id: ^chain}} = Before.resolve(hold)
      assert_received :lock_read
    end
  end

  # `fun`, once, right after this process first reads the backup lock.
  defp on_first_lock_read(fun) do
    test = self()
    handler = "hold-lock-read-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test and query =~ ~s(FROM "backup_locks") and
             Process.put({__MODULE__, handler}, true) == nil do
          send(test, :lock_read)
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  describe "resolve/1 racing another resolve" do
    test "a stale struct comes back as the row is now" do
      run = run!(%{dir_id: Ash.UUID.generate()})
      stale = waiting_on(run.chain_id)
      succeeded!(run)

      assert {:ok, %{status: :ready}} = Before.resolve(stale)
      # `stale` still says :waiting; the row says :ready.
      assert {:ok, %{status: :ready, stamp: @stamp}} = Before.resolve(stale)
    end

    test "a stale struct of a hold the sweeper failed comes back failed" do
      hold = waiting_on(Ash.UUID.generate())
      {:ok, _} = Backups.fail_backup_operation_hold_backup(hold, %{error: "timeout"}, sys())

      run = run!(%{chain_id: hold.chain_id})
      succeeded!(run)
      assert {:ok, %{status: :backup_failed}} = Before.resolve(hold)
    end
  end

  describe "the marker sync" do
    setup do
      original = Application.fetch_env(:kiln_cms, :backup_marker_sync_cron)
      Application.put_env(:kiln_cms, :backup_marker_sync_cron, "*/15 * * * *")

      on_exit(fn ->
        case original do
          {:ok, value} -> Application.put_env(:kiln_cms, :backup_marker_sync_cron, value)
          :error -> Application.delete_env(:kiln_cms, :backup_marker_sync_cron)
        end
      end)
    end

    # How many syncs the step queued; the queue is emptied after each, since
    # a waiting sync makes the next insert a no-op.
    defp syncs_after(fun) do
      result = fun.()
      count = length(all_enqueued(worker: MarkerSyncWorker))
      KilnCMS.Repo.delete_all(Oban.Job)
      {result, count}
    end

    test "a move into or out of a holding status queues one sync; the others none" do
      admin = KilnCMS.Test.BackupSchedules.platform_admin()

      {hold, 0} = syncs_after(fn -> hold!(:waiting) end)

      {{:ok, ready}, 1} =
        syncs_after(fn ->
          Backups.resolve_backup_operation_hold(hold, %{stamp: @stamp}, sys())
        end)

      # :ready -> :running -> :operation_failed all hold.
      ready = token!(ready)

      {{:ok, running}, 0} =
        syncs_after(fn -> Backups.start_backup_operation_hold(ready, sys()) end)

      {{:ok, failed}, 0} =
        syncs_after(fn -> Backups.fail_backup_operation_hold(running, %{error: "x"}, sys()) end)

      {{:ok, _}, 1} =
        syncs_after(fn -> Backups.release_backup_operation_hold(failed, actor: admin) end)

      {running, _} = syncs_after(fn -> hold!(:running, "20261101-031800") end)
      {{:ok, _}, 1} = syncs_after(fn -> Before.succeed(running) end)

      {ready, _} = syncs_after(fn -> hold!(:ready, "20261101-031900") end)

      {{:ok, _}, 1} =
        syncs_after(fn -> Backups.abandon_backup_operation_hold(ready, %{}, sys()) end)

      {waiting, _} = syncs_after(fn -> hold!(:waiting) end)

      {{:ok, _}, 0} =
        syncs_after(fn ->
          Backups.fail_backup_operation_hold_backup(waiting, %{error: "x"}, sys())
        end)
    end
  end

  defp move_run!(run, chain) do
    {1, _} =
      KilnCMS.Repo.update_all(
        Ecto.Query.from(r in "backup_runs", where: r.id == type(^run.id, :binary_id)),
        set: [chain_id: Ecto.UUID.dump!(chain)]
      )

    :ok
  end

  describe "kind/1" do
    # Finding 9: a string is message text. The sweeper's codes too, when
    # anything else gives one.
    test "keeps kinds; any string is just \"error\"" do
      for text <- [
            "couldn't email jane@example.com",
            "eacces",
            "swept:claimed",
            "swept:stuck",
            "swept:claim"
          ],
          do: assert(Before.Holds.kind(text) == "error")

      assert Before.Holds.kind(:eacces) == "eacces"
      assert Before.Holds.kind(RuntimeError) == "RuntimeError"
      assert Before.Holds.kind(%RuntimeError{message: "jane@example.com"}) == "RuntimeError"
      assert Before.Holds.kind({:raised, RuntimeError}) == "raised:RuntimeError"
      assert Before.Holds.kind({:raised, "jane@example.com"}) == "raised"
    end

    # In any shape, since `succeed/1` and `:fail_operation` act on them.
    test "never gives one of the sweeper's codes, whatever it is given" do
      for reason <- swept_reasons() do
        kind = Before.Holds.kind(reason)
        refute String.starts_with?(kind, "swept:"), inspect(reason)
      end

      for reason <- [
            "swept:stuck",
            :"swept:stuck",
            :"swept:claim",
            :"swept:later",
            :"Elixir.swept:stuck",
            {:swept, :stuck},
            {:swept, :claim},
            {:swept, :stuck, "more"},
            {:"swept:stuck"},
            {:"swept:stuck", "more"},
            {:"swept:stuck", :more}
          ],
          do: assert(Before.Holds.kind(reason) == "error", inspect(reason))

      # Only those.
      assert Before.Holds.kind(:swept) == "swept"
      assert Before.Holds.kind({:swept, "stuck"}) == "swept"
      assert Before.Holds.kind({:kept, :"swept:stuck"}) == "kept:swept:stuck"
    end

    defp swept_reasons do
      for code <- [:"swept:stuck", :"swept:claim"],
          reason <- [
            code,
            Atom.to_string(code),
            {code},
            {code, code},
            {:swept, code},
            [code],
            %{code => code},
            %{__struct__: code},
            %{__struct__: code, __exception__: true},
            %RuntimeError{message: Atom.to_string(code)}
          ],
          do: reason
    end

    test "no reason given to fail/2 lets succeed/1 end the hold, or fails a claim" do
      for reason <- [{:swept, :stuck}, {:swept, :claim} | swept_reasons()] do
        assert {:ok, %{status: :operation_failed} = failed} = Before.fail(hold!(:running), reason)
        refute failed.error in ["swept:stuck", "swept:claim"], inspect(reason)
        assert {:error, %Ash.Error.Invalid{}} = Before.succeed(failed), inspect(reason)
        assert %{status: :operation_failed} = stored(failed)

        claimed = token!(hold!(:ready))
        assert {:error, %Ash.Error.Invalid{}} = Before.fail(claimed, reason), inspect(reason)
        assert %{status: :ready, error: nil} = stored(claimed)
      end
    end

    test "fail/2 stores it, never the text" do
      assert {:ok, %{status: :operation_failed, error: "error"}} =
               Before.fail(hold!(:running), "form \"Payroll\" has 3 submissions")
    end

    # `succeed/1` takes a hold marked `swept:stuck`, and `:fail_operation`
    # an interrupted claim for `swept:claim`: only the sweeper may say so.
    test "fail/2 never records one of the sweeper's codes, or does what it means" do
      failed = hold!(:running)
      assert {:ok, %{error: "error"} = failed} = Before.fail(failed, "swept:stuck")
      assert {:error, %Ash.Error.Invalid{}} = Before.succeed(failed)
      assert %{status: :operation_failed} = stored(failed)

      claimed = token!(hold!(:ready))
      assert {:error, %Ash.Error.Invalid{}} = Before.fail(claimed, "swept:claim")
      assert %{status: :ready, error: nil} = stored(claimed)
    end
  end

  describe "refuse/2 (a claim that won't happen)" do
    test "a ready hold ends abandoned, keeping why, and its .keep's removal is queued" do
      ready = token!(hold!(:ready))

      assert {:ok, %{status: :abandoned, error: "refused:keep:set_taken"} = refused} =
               Before.refuse(ready, {:keep, :set_taken})

      assert %DateTime{} = refused.finished_at
      assert %{status: :abandoned} = stored(ready)

      assert Enum.any?(
               all_enqueued(worker: OperationHoldKeepWorker),
               &(&1.args["op"] == "release" and &1.args["hold"] == ready.id)
             )
    end

    test "only from ready: a hold waiting, claimed or ended stays as it is" do
      for status <- [:waiting, :running, :succeeded, :backup_failed] do
        hold = hold!(status)
        assert {:error, _} = Before.refuse(hold, :not_an_admin), inspect(status)
        assert stored(hold).status == status
      end
    end

    test "never a person's action, a platform admin's included" do
      ready = hold!(:ready)
      admin = KilnCMS.Test.BackupSchedules.platform_admin()

      assert {:error, %Ash.Error.Forbidden{}} =
               Backups.refuse_backup_operation_hold(ready, %{error: "refused:x"}, actor: admin)

      assert %{status: :ready} = stored(ready)
    end

    test "the error saved is a kind, never text, and fits the column" do
      assert {:ok, %{error: "refused:error"}} =
               Before.refuse(hold!(:ready), "form \"Payroll\" has 3 submissions")

      assert {:ok, %{error: error}} =
               Before.refuse(hold!(:ready), String.to_atom(String.duplicate("x", 200)))

      assert String.length(error) <= 120
    end
  end
end
