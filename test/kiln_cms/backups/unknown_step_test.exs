defmodule KilnCMS.Backups.UnknownStepTest do
  @moduledoc """
  A lock and a step job whose step this release doesn't know (#2225): a
  later release's (`delete`, say), met after a rollback or on an older node
  mid-deploy. `Lock.step` is a `KnownAtom`, so the row loads with the step
  as an `UnknownAtom`; every path that handles a step must then leave the
  run, its files and the lock's claim alone, and never hold the lock for
  good.

  The chain is a real one stepped to `dump`, then rewritten by raw SQL as
  the newer node would have left it. `async: false`: it points the VM-wide
  backup directory at a temporary one (an `Application.put_env`).
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query
  import ExUnit.CaptureLog

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Chain, DirId, DirQueues, Manifest, Progress, StepWorker, WorkState}
  alias KilnCMS.Repo
  alias KilnCMS.Test.{BackupChain, BackupCluster}
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log
  @moduletag :pg_tools

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_bku_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    media = Path.join(base, "media")
    File.mkdir_p!(media)
    for n <- 1..2, do: File.write!(Path.join(media, "f#{n}.bin"), :crypto.strong_rand_bytes(300))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: media, keep_days: 14)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{dir: dir}
  end

  defp lock, do: Backups.backup_lock!(actor: Backups.system())

  defp job(id), do: Repo.get!(Oban.Job, id)

  defp run(stamp), do: Backups.get_run_by_stamp!(stamp, actor: Backups.system())

  defp stored_step do
    %{rows: [[step]]} = Repo.query!("SELECT step FROM backup_locks")
    step
  end

  # A chain stepped to `dump` (its start ran: a Run, `.work/<stamp>/state.json`
  # naming the chain), then the lock and its job rewritten to a step this
  # release doesn't know.
  defp held_at_unknown_step! do
    {:ok, %{status: :started, chain: chain}} = Backups.request([], Backups.system())
    %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
    %{step: :dump, stamp: stamp, step_job_id: job_id} = lock()

    Repo.query!("UPDATE backup_locks SET step = 'delete'")

    Repo.query!(
      ~s|UPDATE oban_jobs SET args = jsonb_set(args, '{step}', '"delete"') WHERE id = $1|,
      [job_id]
    )

    assert %{step: %UnknownAtom{value: "delete"}} = lock()
    %{chain: chain, stamp: stamp, job_id: job_id}
  end

  # What a step must not have touched: the lock's claim and the Run.
  defp untouched(stamp) do
    row = lock()
    run = run(stamp)

    %{
      epoch: row.epoch,
      executing: {row.executing_boot_id, row.executing_job_id, row.executing_attempt},
      run: {run.status, run.error, run.updated_at}
    }
  end

  # Due now, with `meta`, as if `attempt` attempts had already been made: the
  # next fetch is attempt `attempt + 1`.
  defp make_available!(id, meta, attempt \\ 0) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id),
      set: [state: "available", scheduled_at: DateTime.utc_now(), meta: meta, attempt: attempt]
    )
  end

  defp drain_steps,
    do: Oban.drain_queue(queue: :backup_steps, with_recursion: false, with_scheduled: false)

  # The lock's job as if node `node` had claimed it `ago` seconds back.
  defp executing!(id, node, ago, attempt) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id),
      set: [
        state: "executing",
        attempt: attempt,
        attempted_at: DateTime.add(DateTime.utc_now(), -ago, :second),
        attempted_by: [node, Ash.UUID.generate()]
      ]
    )
  end

  defp failure_manifest?(dir, stamp), do: match?(%Manifest{stamp: ^stamp}, Manifest.read(dir))

  describe "a step job naming it" do
    test "snoozes without spending an attempt, then on its last attempt cancels itself; " <>
           "nothing else moves" do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      before = untouched(stamp)

      assert %{snoozed: 1} =
               Oban.drain_queue(
                 queue: :backup_steps,
                 with_recursion: false,
                 with_scheduled: false
               )

      assert %{state: "scheduled", attempt: 0, meta: %{"snoozed" => 1}} = job(id)
      assert untouched(stamp) == before

      # The last attempt's twentieth snooze spent: no server that knows the
      # step took it on any attempt.
      make_available!(id, %{"snoozed" => 20}, 3)

      log =
        capture_log(fn ->
          assert %{cancelled: 1} =
                   Oban.drain_queue(
                     queue: :backup_steps,
                     with_recursion: false,
                     with_scheduled: false
                   )
        end)

      assert log =~ "names a step this release doesn't know (\"delete\")"
      assert %{state: "cancelled"} = job(id)
      assert untouched(stamp) == before
      assert stored_step() == "delete"
      assert Registry.lookup(KilnCMS.Backups.StepRegistry, lock().chain_id) == []
    end

    test "with no \"dir\" in its args, it snoozes and cancels rather than raising" do
      args = %{"chain" => Ash.UUID.generate(), "step" => "delete", "part" => nil}

      assert {:snooze, 30} = perform_job(StepWorker, args)

      assert {:error, :unknown_step} =
               perform_job(StepWorker, args, meta: %{"snoozed" => 20})

      assert {:cancel, :unknown_step} =
               perform_job(StepWorker, args, meta: %{"snoozed" => 20}, attempt: 4)
    end

    # Rolling deploy: a newer node waited on the step's directory (affinity
    # snoozes), and an older node fetches it with the budget nearly spent.
    # The budget is per attempt and shared, so the older node fails the
    # attempt rather than canceling a step that node was waiting on.
    test "a budget spent on a knowing node's affinity waits fails the attempt, never cancels" do
      %{job_id: id} = held_at_unknown_step!()
      make_available!(id, %{"snoozed" => 19})

      assert %{snoozed: 1} = drain_steps()
      assert %{state: "scheduled", attempt: 0, meta: %{"snoozed" => 20}} = job(id)

      make_available!(id, %{"snoozed" => 20})
      assert %{failure: 1} = drain_steps()

      assert %{state: "retryable", attempt: 1, meta: %{"affinity_base" => 20}} = job(id)
      assert [%{"error" => error}] = job(id).errors
      assert error =~ "unknown_step"

      # The next attempt starts a budget of its own: it snoozes again.
      Repo.update_all(from(j in Oban.Job, where: j.id == ^id),
        set: [state: "available", scheduled_at: DateTime.utc_now()]
      )

      assert %{snoozed: 1} = drain_steps()
      assert %{state: "scheduled", attempt: 1, meta: %{"snoozed" => 21}} = job(id)

      # Only the last attempt, its budget spent, cancels.
      make_available!(id, %{"snoozed" => 60, "affinity_base" => 40}, 3)
      assert %{cancelled: 1} = drain_steps()
      assert %{state: "cancelled"} = job(id)
    end

    test "a step that isn't a string is unknown too" do
      args = %{"chain" => Ash.UUID.generate(), "step" => 7, "part" => nil}
      assert {:snooze, 30} = perform_job(StepWorker, args)
    end

    test "once it canceled itself, the reaper frees the lock and leaves the run and files", %{
      dir: dir
    } do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      %{run: {status, error, updated_at}} = untouched(stamp)

      make_available!(id, %{"snoozed" => 20}, 3)
      assert %{cancelled: 1} = drain_steps()

      assert {:ok, {:orphaned, %{step: %UnknownAtom{value: "delete"}}}} = Chain.reap()
      assert %{chain_id: nil} = lock()
      assert %{status: ^status, error: ^error, updated_at: ^updated_at} = run(stamp)
      refute failure_manifest?(dir, stamp)
    end
  end

  describe "a reclaim (D9)" do
    test "requeues it without writing the step back" do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      %{epoch: epoch} = lock()
      executing!(id, "newer@node", 600, 1)

      log =
        capture_log(fn ->
          assert {:ok, {:requeued, %{job_id: new_id}}} = Chain.reclaim_stale()
          send(self(), {:new_id, new_id})
        end)

      assert_received {:new_id, new_id}
      refute log =~ "reclaim failed"
      assert %{state: "cancelled"} = job(id)
      assert %{args: %{"step" => "delete"}, max_attempts: 3} = job(new_id)

      row = lock()
      assert %{step: %UnknownAtom{value: "delete"}, step_job_id: ^new_id} = row
      assert row.epoch > epoch
      assert stored_step() == "delete"
      assert %{status: :running} = run(stamp)

      # And a second beat finds nothing to do: the replacement isn't executing.
      assert {:ok, :none} = Chain.reclaim_stale()
    end

    test "with no attempts left releases the lock and leaves the run and files", %{dir: dir} do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      %{run: {status, error, updated_at}} = untouched(stamp)
      executing!(id, "newer@node", 600, 4)

      log =
        capture_log(fn ->
          assert {:ok, {:interrupted, _info}} = Chain.reclaim_stale()
        end)

      assert %{chain_id: nil} = lock()
      refute failure_manifest?(dir, stamp)
      assert %{status: ^status, error: ^error, updated_at: ^updated_at} = run(stamp)
      assert log =~ "Backup step delete of #{stamp} is not one this release knows"
      refute log =~ "the backup failed"
    end
  end

  describe "a reap (B3)" do
    test "releases the lock, writes no failure manifest over the good set, and leaves the run",
         %{dir: dir} do
      assert :ok = BackupChain.run()
      %Manifest{stamp: good, ok: true} = Manifest.read(dir)

      %{chain: chain, stamp: stamp, job_id: id} = held_at_unknown_step!()
      assert {:ok, %{"chain" => ^chain}} = WorkState.read(Backups.work_dir(stamp))
      %{run: {status, error, updated_at}} = untouched(stamp)

      Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [state: "discarded"])

      log =
        capture_log(fn ->
          assert {:ok, {:orphaned, %{chain: ^chain}}} = Chain.reap()
        end)

      assert %{chain_id: nil} = lock()
      assert %Manifest{stamp: ^good, ok: true} = Manifest.read(dir)
      assert {:ok, %{"chain" => ^chain}} = WorkState.read(Backups.work_dir(stamp))
      assert %{status: ^status, error: ^error, updated_at: ^updated_at} = run(stamp)
      assert log =~ "is not one this release knows"
    end
  end

  describe "the stranded-step sweep (#2845)" do
    setup %{dir: dir} do
      {:ok, dir_id} = DirId.local(dir)
      %{queue: DirQueues.name(dir_id)}
    end

    defp park!(id, queue, waited_s) do
      Repo.query!(
        "UPDATE oban_jobs SET queue = $2, state = 'available', " <>
          "scheduled_at = now() - make_interval(secs => $3) WHERE id = $1",
        [id, queue, waited_s]
      )
    end

    test "no node reports the directory: the job is canceled, the lock released, the run left",
         %{dir: dir, queue: queue} do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      %{run: {status, error, updated_at}} = untouched(stamp)
      park!(id, queue, 1_801)

      assert {:ok, {:interrupted, _info}} = Chain.sweep_stranded()
      assert %{state: "cancelled"} = job(id)
      assert %{chain_id: nil} = lock()
      assert %{status: ^status, error: ^error, updated_at: ^updated_at} = run(stamp)
      refute failure_manifest?(dir, stamp)
    end

    test "a node reports it but runs no queue: the job goes back, the step stays as stored", %{
      dir: dir,
      queue: queue
    } do
      %{stamp: stamp, job_id: id} = held_at_unknown_step!()
      before = untouched(stamp)
      BackupCluster.tick_as(dir, "a@host")
      park!(id, queue, 301)

      assert {:ok, {:moved_back, _info}} = Chain.sweep_stranded()
      assert %{queue: "backup_steps", state: "available"} = job(id)
      assert %{step_job_id: ^id, step: %UnknownAtom{value: "delete"}} = lock()
      assert stored_step() == "delete"
      assert %{run: run} = untouched(stamp)
      assert run == before.run
    end
  end

  describe "the readers" do
    test "in_flight, status and progress read it" do
      %{chain: chain} = held_at_unknown_step!()

      assert %{chain: ^chain, step: %UnknownAtom{value: "delete"}} =
               Backups.in_flight(details: true)

      assert %{step: %UnknownAtom{}} = Backups.in_flight()
      assert %{} = Backups.status()

      assert Progress.percent(%UnknownAtom{value: "delete"}, nil, nil) == nil
      assert Progress.percent(%UnknownAtom{value: "delete"}, 1, 2) == nil
      assert %{chain: ^chain, step: nil, percent: nil} = Progress.lock(lock())
    end
  end
end
