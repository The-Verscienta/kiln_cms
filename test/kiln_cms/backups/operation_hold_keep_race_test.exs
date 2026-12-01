defmodule KilnCMS.Backups.OperationHoldKeepRaceTest do
  @moduledoc """
  Two sessions on one hold, or on one stamp, at once (#2228): the row lock
  and the stamp's unique index decide, and each test makes them meet. One
  session stays in a transaction that has written but not committed, and the
  other is let go only after Postgres says it waits for it.

  The sandbox runs on one connection, where no lock ever waits, so these run
  **outside** it on real connections whose writes commit. What they commit
  is deleted on exit. The last test is the exception: it makes nothing meet,
  and says so. `async: false`: committed rows and the VM-wide backup
  directory.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, DirId, OperationHoldKeepWorker, OperationHoldSweepWorker}
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Repo
  alias KilnCMS.Test.{OperationHoldFiles, OperationHolds}

  @moduletag :capture_log

  @stamp "20261101-031700"
  @workers [
    "KilnCMS.Backups.MarkerSyncWorker",
    "KilnCMS.Backups.OperationHoldKeepWorker",
    # Queued by a run that finishes.
    "KilnCMS.Backups.ReportWorker"
  ]

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_hrace_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    {:ok, dir_id} = DirId.local(dir)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    original_before = Application.get_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.merge(original, dir: dir))

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(h in "backup_operation_holds"))
        Repo.delete_all(from(j in "oban_jobs", where: j.worker in ^@workers))
        Repo.delete_all(from(r in "backup_runs", where: r.stamp == @stamp))
      end)

      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      Application.put_env(:kiln_cms, Before, original_before)
      File.rm_rf!(dir)
    end)

    %{keep: Keep.path(dir, @stamp), dir: dir, dir_id: dir_id}
  end

  defp sys, do: [actor: Backups.system()]
  defp stored(hold), do: unboxed(fn -> OperationHolds.stored(hold) end)
  defp ready!(dir_id), do: unboxed(fn -> OperationHolds.ready!(dir_id, @stamp) end)

  # `fun` in a transaction that stays open, its writes uncommitted, until
  # `commit!/1`.
  defp hold_open!(fun) do
    test = self()

    body = fn ->
      result = fun.()
      send(test, {:written, backend()})

      receive do
        :commit -> result
      after
        20_000 -> Repo.rollback(:never_committed)
      end
    end

    task = Task.async(fn -> unboxed(fn -> Repo.transaction(body) end) end)
    assert_receive {:written, backend}, 10_000
    {task, backend}
  end

  defp commit!({task, _backend}) do
    send(task.pid, :commit)
    assert {:ok, result} = Task.await(task, 20_000)
    result
  end

  defp backend do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  # `fun` in another session, returned once that session waits for `backend`.
  defp blocked_by!({_task, backend}, fun) do
    task = Task.async(fn -> unboxed(fun) end)
    await_blocked(backend, task, 200)
    task
  end

  defp await_blocked(_backend, _task, 0), do: flunk("no session came to wait for the other")

  defp await_blocked(backend, task, tries) do
    query =
      "SELECT count(*) FROM pg_stat_activity " <>
        "WHERE datname = current_database() AND $1 = ANY (pg_blocking_pids(pid))"

    case unboxed(fn -> Repo.query!(query, [backend]) end) do
      %{rows: [[0]]} ->
        assert Process.alive?(task.pid), "it finished without waiting"
        Process.sleep(25)
        await_blocked(backend, task, tries - 1)

      %{rows: [[_some]]} ->
        :ok
    end
  end

  defp abandon(hold), do: Backups.abandon_backup_operation_hold(hold, %{}, sys())

  test "two holds resolving one stamp at once: one gets it, and nothing asks for a backup",
       %{dir_id: dir_id} do
    {one, two} =
      unboxed(fn ->
        run =
          Backups.start_run!(
            %{
              stamp: @stamp,
              trigger: "pre-empty-trash",
              chain_id: Ash.UUID.generate(),
              components: [:db],
              dir_id: dir_id
            },
            sys()
          )

        artifact = %{kind: :db, name: "kiln-db-#{@stamp}.dump", bytes: 10, verified: true}
        Backups.finish_run!(run, %{artifacts: [artifact]}, sys())

        for(
          _ <- 1..2,
          do:
            Backups.adopt_backup_operation_hold_chain!(
              OperationHolds.hold!(:waiting),
              %{chain_id: run.chain_id, run_id: run.id},
              sys()
            )
        )
        |> List.to_tuple()
      end)

    lock_before = unboxed(fn -> Backups.backup_lock!(sys()) end)
    steps_before = step_jobs()

    open = hold_open!(fn -> {:ok, _} = Before.resolve(one) end)

    # What the sweeper calls for each waiting hold, too.
    loser = blocked_by!(open, fn -> Before.resolve(two) end)
    assert {:ok, %{status: :ready, stamp: @stamp}} = commit!(open)

    assert {:ok, %{status: :backup_failed, error: "set_taken", stamp: nil}} =
             Task.await(loser, 20_000)

    unboxed(fn -> OperationHoldSweepWorker.sweep(DateTime.utc_now()) end)

    assert unboxed(fn -> Backups.backup_lock!(sys()) end) == lock_before
    assert step_jobs() == steps_before
  end

  defp step_jobs do
    unboxed(fn ->
      Repo.all(from(j in Oban.Job, where: like(j.worker, "%StepWorker"), select: j.id))
    end)
  end

  test "two claims of one hold at once get the first one's token", %{dir_id: dir_id, keep: keep} do
    hold = ready!(dir_id)
    first = Keep.token(:hold)

    open =
      hold_open!(fn ->
        Backups.record_backup_operation_hold_keep!(hold, %{keep_token: first}, sys())
      end)

    claim = blocked_by!(open, fn -> Before.claim(hold) end)
    refute File.exists?(keep)
    commit!(open)

    assert {:ok, %{status: :running, keep_token: ^first}} = Task.await(claim, 20_000)
    assert File.read!(keep) == first
  end

  test "a token saved while the sweeper abandons the hold: the abandon is refused",
       %{dir_id: dir_id} do
    hold = ready!(dir_id)
    open = hold_open!(fn -> OperationHolds.token!(hold) end)
    abandon = blocked_by!(open, fn -> abandon(hold) end)
    commit!(open)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             Task.await(abandon, 20_000)

    assert %{status: :ready, keep_token: token} = stored(hold)
    assert is_binary(token)
  end

  test "a hold abandoned while its claim saves the token: no token, no file, no start",
       %{dir_id: dir_id, keep: keep} do
    hold = ready!(dir_id)
    open = hold_open!(fn -> {:ok, _} = abandon(hold) end)
    claim = blocked_by!(open, fn -> Before.claim(hold) end)
    commit!(open)

    assert {:error, :not_ready} = Task.await(claim, 20_000)
    assert %{status: :abandoned, keep_token: nil} = stored(hold)
    refute File.exists?(keep)
  end

  test "a slow claim swept as it starts: the operation doesn't start, and the file stays",
       %{dir_id: dir_id, keep: keep} do
    hold = ready!(dir_id)
    OperationHoldFiles.pause_links!()
    claim = Task.async(fn -> unboxed(fn -> Before.claim(hold) end) end)
    assert_receive {:linking, pid, ^keep}, 10_000
    send(pid, :go)
    assert_receive {:linked, ^pid, ^keep}, 10_000

    # Not yet an hour since it began.
    sweep = fn after_s ->
      unboxed(fn ->
        began = OperationHolds.stored(hold).claim_started_at
        OperationHoldSweepWorker.sweep(DateTime.add(began, after_s, :second))
      end)
    end

    assert :ok = sweep.(3599)
    assert %{status: :ready} = stored(hold)

    # The sweep writes first, and the claim's start waits behind it.
    open =
      hold_open!(fn ->
        began = OperationHolds.stored(hold).claim_started_at
        :ok = OperationHoldSweepWorker.sweep(DateTime.add(began, 3600, :second))
      end)

    starting = blocked_by!(open, fn -> Backups.start_backup_operation_hold(hold, sys()) end)
    send(pid, :go)
    commit!(open)

    assert {:error, %Ash.Error.Invalid{}} = Task.await(starting, 20_000)
    assert {:error, :not_ready} = Task.await(claim, 20_000)
    assert %{status: :operation_failed, error: "swept:claim", keep_token: token} = stored(hold)
    assert File.read!(keep) == token
  end

  test "a claim that starts as the sweeper reaches it keeps its hold", %{
    dir_id: dir_id,
    keep: keep
  } do
    hold = unboxed(fn -> dir_id |> OperationHolds.ready!(@stamp) |> OperationHolds.token!() end)
    {:ok, :created} = Keep.publish(keep, hold.keep_token)

    open = hold_open!(fn -> Backups.start_backup_operation_hold!(hold, sys()) end)

    sweep =
      blocked_by!(open, fn ->
        OperationHoldSweepWorker.sweep(DateTime.add(DateTime.utc_now(), 3700, :second))
      end)

    commit!(open)
    assert :ok = Task.await(sweep, 20_000)
    assert %{status: :running, error: nil} = stored(hold)
  end

  test "ended and its file released while a pin waits at the link: the file it makes goes",
       %{dir_id: dir_id, keep: keep} do
    hold = unboxed(fn -> dir_id |> OperationHolds.ready!(@stamp) |> OperationHolds.token!() end)
    OperationHoldFiles.pause_links!()
    pin = Task.async(fn -> unboxed(fn -> Before.Holds.pin_here(hold.id) end) end)
    assert_receive {:linking, pid, ^keep}, 10_000

    unboxed(fn ->
      running = Backups.start_backup_operation_hold!(hold, sys())
      assert {:ok, %{status: :succeeded}} = Before.succeed(running)

      # The removal is committed with the end, and finds nothing to remove.
      assert [args] =
               Repo.all(
                 from(j in Oban.Job,
                   where: j.worker == "KilnCMS.Backups.OperationHoldKeepWorker",
                   select: j.args
                 )
               )

      assert :ok = OperationHoldKeepWorker.perform(%Oban.Job{args: args, meta: %{}})
    end)

    send(pid, :go)
    assert_receive {:linked, ^pid, ^keep}, 10_000
    assert File.exists?(keep)
    send(pid, :go)

    assert Task.await(pin, 20_000) == {:error, :not_ready}
    refute File.exists?(keep)
  end

  # Nothing here makes the two meet, so a pass proves nothing: this can only
  # ever find a failure. The tests above force each order.
  test "unforced, supporting evidence only: a claim and an abandon started together",
       %{dir_id: dir_id, keep: keep} do
    for _round <- 1..10 do
      hold = ready!(dir_id)

      [claimed, abandoned] =
        [fn -> Before.claim(hold) end, fn -> abandon(hold) end]
        |> Enum.map(&Task.async(fn -> unboxed(&1) end))
        |> Task.await_many(20_000)

      case stored(hold) do
        %{status: :running, keep_token: token} ->
          assert {:ok, _} = claimed
          assert {:error, _} = abandoned
          assert File.read!(keep) == token

        %{status: :abandoned} ->
          assert {:error, :not_ready} = claimed
          refute File.exists?(keep)
      end

      File.rm(keep)
      unboxed(fn -> Repo.delete_all(from(h in "backup_operation_holds")) end)
    end
  end
end
