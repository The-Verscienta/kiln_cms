defmodule KilnCMS.Backups.OperationHoldSweepTest do
  @moduledoc """
  `OperationHoldSweepWorker` (#2228): a `:waiting` hold whose chain settled
  without a backup, or that waited 3 hours with nothing still making it,
  becomes `:backup_failed`; a `:ready` one never claimed for an hour,
  `:abandoned`; one whose claim began an hour ago, `:operation_failed`
  (`swept:claim`); a `:running` one for 24 hours, `:operation_failed`
  (`swept:stuck`). A waiting hold whose
  chain still runs, or that the lock still names, is left alone however old,
  and `:operation_failed` and unknown statuses are never swept.

  `async: false`: holds the cluster-wide backup lock row.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.Test.OperationHolds

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Chain, OperationHoldSweepWorker}

  @moduletag :capture_log

  @stamp "20261101-031700"
  @hour 3600

  defp sys, do: [actor: Backups.system()]

  defp admin, do: KilnCMS.Test.BackupSchedules.platform_admin()

  defp status_of(hold) do
    [row] = Enum.filter(all(admin()), &(&1.id == hold.id))
    row.status
  end

  defp sweep!, do: assert(:ok = perform_job(OperationHoldSweepWorker, %{}))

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
    Backups.adopt_backup_operation_hold_chain!(hold!(:waiting), %{chain_id: chain}, sys())
  end

  describe ":waiting" do
    test "a chain that settled without a run fails the hold's backup at once" do
      hold = waiting_on(Ash.UUID.generate())
      sweep!()
      assert status_of(hold) == :backup_failed
    end

    test "a young hold with no chain yet is left to wait" do
      hold = hold!(:waiting)
      sweep!()
      assert status_of(hold) == :waiting
    end

    test "3 hours with no chain and a free lock: the backup never came" do
      hold = hold!(:waiting)
      backdate!(hold, [:inserted_at], 3 * @hour + 1)
      sweep!()
      assert status_of(hold) == :backup_failed
    end

    test "never while the lock names its chain, however old" do
      chain = Ash.UUID.generate()
      held_lock!(chain)
      hold = waiting_on(chain)
      backdate!(hold, [:inserted_at], 10 * @hour)
      sweep!()
      assert status_of(hold) == :waiting
    end

    test "never while its chain's run is running, however old" do
      run =
        Backups.start_run!(
          %{stamp: @stamp, trigger: "pre-empty-trash", chain_id: Ash.UUID.generate()},
          sys()
        )

      hold = waiting_on(run.chain_id)
      backdate!(hold, [:inserted_at], 10 * @hour)
      sweep!()
      assert status_of(hold) == :waiting
    end

    test "with no chain yet, never while the lock is held: its request may be queued there" do
      held_lock!(Ash.UUID.generate())
      hold = hold!(:waiting)
      backdate!(hold, [:inserted_at], 10 * @hour)
      sweep!()
      assert status_of(hold) == :waiting
    end
  end

  describe ":ready" do
    test "an hour unclaimed: abandoned" do
      young = hold!(:ready)
      old = hold!(:ready)
      backdate!(old, [:resolved_at], @hour + 1)

      sweep!()

      assert status_of(young) == :ready
      assert status_of(old) == :abandoned
    end

    test "an abandoned hold can't be claimed by its operation any more" do
      old = hold!(:ready, @stamp)
      backdate!(old, [:resolved_at], @hour + 1)
      sweep!()

      assert {:error, :not_ready} = KilnCMS.Backups.Before.claim(old)
    end
  end

  describe ":ready, with its token saved (a claim that was interrupted)" do
    defp claimed(seconds_ago) do
      hold = token!(hold!(:ready))
      backdate!(hold, [:claim_started_at], seconds_ago)
      hold
    end

    test "an hour after the claim began: operation_failed, swept:claim, never abandoned" do
      slow = claimed(@hour - 30)
      interrupted = claimed(@hour + 1)

      sweep!()

      assert status_of(slow) == :ready
      assert %{status: :operation_failed, error: "swept:claim"} = stored(interrupted)
      assert all_enqueued(worker: KilnCMS.Backups.OperationHoldKeepWorker) == []
    end

    test "timed from the claim: neither an old resolve nor a newer error counts" do
      # Ready for days, claimed just now.
      fresh = claimed(0)
      backdate!(fresh, [:resolved_at, :updated_at, :inserted_at], 100 * @hour)

      # Claimed long ago, with an error recorded just now (`updated_at`).
      old = claimed(@hour + 1)

      Backups.record_backup_operation_hold_keep!(old, %{error: "keep:eacces"}, sys())

      sweep!()
      assert status_of(fresh) == :ready
      assert %{status: :operation_failed, error: "swept:claim"} = stored(old)
    end

    test "a retry is a new claim, timed from its own start" do
      hold = claimed(2 * @hour)
      %{keep_token: token} = stored(hold)
      assert %{keep_token: ^token} = token!(hold)

      sweep!()
      assert status_of(hold) == :ready
    end

    test "abandon is refused, whatever struct it is asked with" do
      unclaimed = hold!(:ready)
      hold = token!(unclaimed)

      for struct <- [unclaimed, hold] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
                 Backups.abandon_backup_operation_hold(struct, %{}, sys())
      end

      assert status_of(hold) == :ready
    end

    test "fail_operation takes it for the sweeper's reason alone, and never an unclaimed one" do
      claimed = token!(hold!(:ready))

      for error <- ["swept:stuck", "boom", nil] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Backups.fail_backup_operation_hold(claimed, %{error: error}, sys())
      end

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.fail_backup_operation_hold(
                 hold!(:ready),
                 %{error: "swept:claim"},
                 sys()
               )

      assert {:ok, %{status: :operation_failed}} =
               Backups.fail_backup_operation_hold(claimed, %{error: "swept:claim"}, sys())
    end

    test "never an operation that started since the sweeper read its claim" do
      claimed = token!(hold!(:ready))
      running = Backups.start_backup_operation_hold!(claimed, sys())

      # The sweeper's own struct still says `:ready`.
      for struct <- [claimed, running] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Backups.fail_backup_operation_hold(struct, %{error: "swept:claim"}, sys())
      end

      assert %{status: :running, error: nil} = stored(running)
      assert {:ok, %{status: :succeeded}} = KilnCMS.Backups.Before.succeed(running)
    end

    test "succeed never takes swept:claim: only a platform admin ends it" do
      hold = claimed(@hour + 1)
      sweep!()

      assert {:error, %Ash.Error.Invalid{}} = KilnCMS.Backups.Before.succeed(stored(hold))
      assert {:error, %Ash.Error.Invalid{}} = KilnCMS.Backups.Before.succeed(hold)

      assert {:ok, %{status: :released}} =
               Backups.release_backup_operation_hold(stored(hold), actor: admin())
    end
  end

  describe ":running" do
    test "24 hours: operation_failed, marked swept:stuck; never released by the sweep" do
      young = hold!(:running)
      stuck = hold!(:running)
      backdate!(young, [:operation_started_at], 23 * @hour)
      backdate!(stuck, [:operation_started_at], 24 * @hour + 1)

      sweep!()

      assert status_of(young) == :running
      assert status_of(stuck) == :operation_failed
      assert [%{error: "swept:stuck"}] = Enum.filter(all(admin()), &(&1.id == stuck.id))

      # Swept again: it stays failed, waiting for a platform admin.
      backdate!(stuck, [:finished_at, :updated_at], 100 * @hour)
      sweep!()
      assert status_of(stuck) == :operation_failed
    end

    test "an operation that was only slow still succeeds after the sweep" do
      running = hold!(:running, @stamp)
      backdate!(running, [:operation_started_at], 24 * @hour + 1)
      sweep!()

      # The operation's own struct, read before the sweep.
      assert {:ok, %{status: :succeeded}} = KilnCMS.Backups.Before.succeed(running)
    end
  end

  test "operation_failed and statuses this release doesn't know are never swept" do
    failed = hold!(:operation_failed)
    unknown = hold!(:running)
    force_status!(unknown, "paused_by_newer_release")

    backdate!(
      failed,
      [:inserted_at, :resolved_at, :operation_started_at, :updated_at],
      100 * @hour
    )

    backdate!(
      unknown,
      [:inserted_at, :resolved_at, :operation_started_at, :updated_at],
      100 * @hour
    )

    sweep!()

    assert status_of(failed) == :operation_failed
    assert %KilnCMS.Types.UnknownAtom{value: "paused_by_newer_release"} = status_of(unknown)
  end

  describe "a component this release doesn't know" do
    # No atom exists for it, so a plain `:atom` would fail every read that
    # meets it, the sweep's and retention's included.
    defp unknown_component!(hold) do
      name = "component_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      KilnCMS.Repo.query!(
        "UPDATE backup_operation_holds SET components = ARRAY['db', $2]::text[] WHERE id = $1",
        [Ecto.UUID.dump!(hold.id), name]
      )

      name
    end

    test "is read by every read, and the hold is swept, released and retained like any other" do
      ready = hold!(:ready, @stamp)
      name = unknown_component!(ready)
      failed = hold!(:operation_failed)
      unknown_component!(failed)
      waiting = waiting_on(Ash.UUID.generate())
      unknown_component!(waiting)

      unknown = %KilnCMS.Types.UnknownAtom{value: name}
      assert %{components: [:db, ^unknown]} = stored(ready)
      assert %{components: [:db, ^unknown]} = Enum.find(all(admin()), &(&1.id == ready.id))
      assert length(Backups.list_open_backup_operation_holds!(sys())) == 2
      assert length(Backups.list_held_backup_stamps!(sys())) == 2
      assert [_one] = Backups.list_backup_operation_holds_for_stamp!(@stamp, sys())

      backdate!(ready, [:resolved_at], @hour + 1)
      sweep!()
      assert status_of(ready) == :abandoned
      assert status_of(waiting) == :backup_failed

      assert {:ok, %{status: :released}} =
               Backups.release_backup_operation_hold(failed, actor: admin())
    end

    test "never counts as verified: a backup without it isn't the hold's" do
      run =
        Backups.start_run!(
          %{
            stamp: @stamp,
            trigger: "pre-empty-trash",
            chain_id: Ash.UUID.generate(),
            dir_id: Ash.UUID.generate()
          },
          sys()
        )

      artifacts =
        for {kind, name} <- [db: "kiln-db-#{@stamp}.dump", media: "kiln-media-#{@stamp}.tar.gz"],
            do: %{kind: kind, name: name, bytes: 10, verified: true}

      Backups.finish_run!(run, %{artifacts: artifacts}, sys())
      hold = waiting_on(run.chain_id)
      unknown_component!(hold)

      assert {:ok, %{status: :backup_failed, error: "unverified"}} =
               KilnCMS.Backups.Before.resolve(stored(hold))
    end

    test "is refused as input, as before" do
      for component <- ["nothing_known", :nothing_known, %KilnCMS.Types.UnknownAtom{value: "x"}] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Backups.open_backup_operation_hold(
                   %{operation: :empty_trash, components: [:db, component]},
                   sys()
                 )
      end

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.open_backup_operation_hold(
                 %{operation: :empty_trash, components: []},
                 sys()
               )

      assert %{components: [:db]} = stored(hold!(:waiting))
    end
  end

  # Raised where every `:abandon` queues its job.
  test "one hold that raises, exits or throws doesn't stop the others, whichever comes first" do
    original = Application.get_env(:kiln_cms, KilnCMS.Backups.OperationHold, [])

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups.OperationHold, original)
    end)

    secret = "not-for-the-log-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    for {fail, said} <- [
          # Ash raises its own, which wraps it.
          {fn -> raise ArgumentError, secret end, "(Ash.Error.Unknown)"},
          {fn -> exit({:noproc, secret}) end, "(exit)"},
          {fn -> throw(secret) end, "(throw)"}
        ],
        bad_at <- 0..2 do
      KilnCMS.Repo.delete_all("backup_operation_holds")
      holds = for _ <- 0..2, do: hold!(:ready)
      Enum.each(holds, &backdate!(&1, [:resolved_at], @hour + 1))
      # In the order the sweep reads them.
      holds = Backups.list_open_backup_operation_holds!(sys())
      {bad, others} = List.pop_at(holds, bad_at)

      Application.put_env(:kiln_cms, KilnCMS.Backups.OperationHold,
        insert_job: fn job ->
          if Ecto.Changeset.get_field(job, :args)["hold"] == bad.id,
            do: fail.(),
            else: Oban.insert(job)
        end
      )

      log = ExUnit.CaptureLog.capture_log(fn -> sweep!() end)

      for hold <- others, do: assert(status_of(hold) == :abandoned, "#{said}, #{bad_at}")
      assert status_of(bad) == :ready
      assert log =~ bad.id
      assert log =~ said
      refute log =~ secret
    end
  end

  test "a failed read of the holds sweeps nothing" do
    hold = hold!(:ready, @stamp)
    backdate!(hold, [:resolved_at], @hour + 1)

    assert {:error, {:read_holds, Ash.Error.Forbidden}} =
             Backups.with_actor(nil, fn -> OperationHoldSweepWorker.sweep(DateTime.utc_now()) end)

    assert status_of(hold) == :ready
  end
end
