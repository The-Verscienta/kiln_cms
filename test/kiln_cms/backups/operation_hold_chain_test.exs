defmodule KilnCMS.Backups.OperationHoldChainTest do
  @moduledoc """
  The backup before an editor operation end to end, against a real chain
  (#2228): `Before.start/2` opens the hold and asks for the backup as the
  system actor, the chain runs (real `pg_dump`, `:pg_tools`),
  `Before.resolve/1` finds its run and makes the hold `:ready`,
  `Before.claim/2` pins the set and claims it, and `Before.succeed/1` lets
  it go. A request that queues behind a running backup adopts the chain
  that starts after it, never the one it queued behind. Two holds whose
  requests fold onto one backup don't share it: the second's fails.

  `async: false`: changes the VM-wide `Application` env.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.Test.OperationHolds, only: [all: 1]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, OperationHoldKeepWorker, Retention}
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Test.BackupChain

  @moduletag :capture_log
  @moduletag :pg_tools

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_hchain_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    File.mkdir_p!(dir)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: nil, keep_days: 14)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{dir: dir}
  end

  defp run_of_chain(chain) do
    [run] = Backups.list_runs!(query: [filter: [chain_id: chain]], actor: Backups.system())
    run
  end

  test "start, the chain, resolve, claim, succeed", %{dir: dir} do
    org_id = KilnCMS.Accounts.default_org_id()
    assert {:ok, hold} = Before.start(:empty_trash, org_id: org_id, detail: 7)
    assert hold.status == :waiting
    assert is_binary(hold.chain_id)
    assert hold.components == [:db]

    BackupChain.drain()
    run = run_of_chain(hold.chain_id)
    assert run.status == :succeeded
    assert run.trigger == "pre-empty-trash"

    assert {:ok, ready} = Before.resolve(hold)
    assert ready.status == :ready
    assert ready.stamp == run.stamp
    assert ready.dir_id == run.dir_id

    # Held by the row alone: there is no `.keep` yet, so nothing else says
    # `:pre_operation`. Retention names it for `backup.sh prune`, and the
    # last look before a delete says the same.
    keep = Keep.path(dir, run.stamp)
    assert File.lstat(keep) == {:error, :enoent}
    assert {:ok, %{plan: plan}} = Retention.run(dir, dry_run: true)

    assert [:pre_operation] ==
             for(unit <- plan.keep, unit.stamp == run.stamp, uniq: true, do: unit.reason)

    assert run.stamp in plan.holds.db
    assert Retention.recheck(dir, run.stamp) == {:skip, :pre_operation}
    assert File.lstat(keep) == {:error, :enoent}

    # The same set and no hold: nothing else keeps it as one.
    assert {:ok, %{plan: plan}} =
             Retention.run(dir, dry_run: true, policy: Retention.Policy.legacy(14))

    refute Enum.any?(plan.keep, &(&1.reason in [:pre_operation, :recovery_point]))

    # The claim finds the chain's own files whole, and pins them.
    assert {:ok, running} = Before.claim(ready)
    assert File.read!(keep) == running.keep_token

    # Its removal is queued with the success, and done when that job runs.
    assert {:ok, %{status: :succeeded}} = Before.succeed(running)
    assert [%{args: args}] = all_enqueued(worker: OperationHoldKeepWorker)
    assert :ok = perform_job(OperationHoldKeepWorker, args)
    refute File.exists?(keep)
  end

  test "a request queued behind a running backup adopts the chain after it" do
    assert {:ok, %{status: :started, chain: first}} =
             Backups.request([trigger: "manual"], Backups.system())

    assert {:ok, hold} = Before.start(:delete_form)
    assert hold.status == :waiting
    assert is_nil(hold.chain_id)

    BackupChain.drain()

    assert {:ok, ready} = Before.resolve(hold)
    assert ready.status == :ready
    refute ready.chain_id == first
    assert ready.stamp == run_of_chain(ready.chain_id).stamp
    refute ready.stamp == run_of_chain(first).stamp

    admin = KilnCMS.Test.BackupSchedules.platform_admin()
    assert [%{status: :ready}] = all(admin)
  end

  test "two holds folded onto one backup: one is ready, the other fails, and nothing is asked for" do
    assert {:ok, %{status: :started}} = Backups.request([trigger: "manual"], Backups.system())
    assert {:ok, one} = Before.start(:delete_form)
    assert {:ok, two} = Before.start(:delete_form)

    BackupChain.drain()
    runs = length(Backups.list_runs!(actor: Backups.system()))

    assert {:ok, %{status: :ready, stamp: stamp}} = Before.resolve(one)
    assert is_binary(stamp)

    assert {:ok, %{status: :backup_failed, error: "set_taken", stamp: nil}} =
             Before.resolve(two)

    BackupChain.drain()
    assert length(Backups.list_runs!(actor: Backups.system())) == runs
    refute Enum.any?(all_enqueued(), &(&1.worker =~ "StepWorker"))
    lock = Backups.backup_lock!(actor: Backups.system())
    assert is_nil(lock) or is_nil(lock.chain_id)
  end
end
