defmodule KilnCMS.Backups.OperationHoldRetentionTest do
  @moduledoc """
  Retention against real pre-operation holds (#2228): the policy reads them
  (`Policy.current/0`), fails closed when it can't, writes a `.hold` for a
  held stamp, and the last look before a delete, here and on a destination,
  reads them again. A hold that ends lets its set age from its own stamp; a
  status this release doesn't know holds. And with the rows gone (a restore
  of the held dump), the hold's own `.keep` still pins the set. The rules
  themselves are pure in `RetentionPreOperationTest`.

  `async: false`: points the VM-wide backup directory at a temporary one.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.BackupDestinations, only: [fake_config: 1]
  import KilnCMS.Test.OperationHolds

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Before, DirId, Retention}
  alias KilnCMS.Backups.Retention.Policy
  alias KilnCMS.Repo

  @moduletag :capture_log

  @day 86_400
  @held "20200101-000000"
  @old "20200201-000000"
  @new "20260801-000000"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_hret_#{System.unique_integer([:positive])}")
    for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(dir, sub))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, dir: dir, keep_days: 14)
    )

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
    end)

    # Two old cron-made sets (`@held` and `@old`) and a newest one, so the
    # old ones go unless something holds them.
    for stamp <- [@held, @old], do: set!(dir, stamp, 400)
    set!(dir, @new, 1)

    test_pid = self()
    handler = "hold-retention-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :backups, :retention, :skipped],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:skipped, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{dir: dir}
  end

  defp put(dir, sub, name, days, content \\ "x") do
    path = Path.join([dir, sub, name])
    File.write!(path, content)
    File.touch!(path, System.os_time(:second) - round(days * @day))
  end

  defp set!(dir, stamp, days) do
    put(dir, "db", "kiln-db-#{stamp}.dump", days)
    line = "#{String.duplicate("a", 64)}  kiln-db-#{stamp}.dump\n"
    put(dir, "db", Artifact.sidecar_name(:db, stamp), days, line)
    put(dir, "media", "kiln-media-#{stamp}.tar.gz", days)
  end

  defp present?(dir, stamp),
    do: File.exists?(Path.join([dir, "db", "kiln-db-#{stamp}.dump"]))

  defp holds(dir) do
    for sub <- ["db", "media"],
        name <- Enum.sort(File.ls!(Path.join(dir, sub))),
        String.ends_with?(name, ".hold"),
        do: "#{sub}/#{name}"
  end

  defp sys, do: [actor: Backups.system()]

  # The policy with the holds unreadable and the schedules readable: a
  # platform admin reads the schedules, but `:held_stamps` is the system
  # actor's alone.
  defp holds_unreadable do
    admin = KilnCMS.Test.BackupSchedules.platform_admin()
    fn -> Backups.with_actor(admin, fn -> Policy.current() end) end
  end

  describe "the policy" do
    test "a held stamp's sets are kept as :pre_operation and get a .hold", %{dir: dir} do
      hold = hold!(:operation_failed, @held)

      assert {:ok, %Policy{held: %{@held => [id]}}} = Policy.current()
      assert id == hold.id

      assert {:ok, %{plan: plan}} = Retention.run(dir)

      assert present?(dir, @held)
      refute present?(dir, @old)
      assert %{reason: :pre_operation} = Enum.find(plan.keep, &(&1.stamp == @held))
      assert holds(dir) == ["db/kiln-#{@held}.hold", "media/kiln-#{@held}.hold"]
    end

    test "every holding status holds; every other status lets the set age", %{dir: dir} do
      for status <- [:ready, :running, :operation_failed] do
        hold = hold!(status, @held)
        assert {:ok, %{held: %{@held => [_]}}} = Policy.current(), "#{status} must hold"

        Repo.delete_all(
          from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id))
        )
      end

      # One hold has a stamp, ever, so each in turn. `:waiting` and
      # `:backup_failed` never have one through the transitions: it is put
      # on the row.
      for status <- [:waiting, :succeeded, :backup_failed, :abandoned, :released] do
        hold = hold!(status, @held)
        query = from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id))
        Repo.update_all(query, set: [stamp: @held])

        assert {:ok, %{held: held}} = Policy.current()
        assert held == %{}, "#{status} must not hold"
        Repo.delete_all(query)
      end

      # The last look reads the same.
      ended = hold!(:succeeded, @held)
      assert Retention.recheck(dir, @held) == :ok
      assert ended.stamp == @held

      assert {:ok, _} = Retention.run(dir)
      refute present?(dir, @held)
      assert holds(dir) == []
    end

    test "a status this release doesn't know holds", %{dir: dir} do
      hold = hold!(:succeeded, @held)
      force_status!(hold, "paused_by_newer_release")

      assert {:ok, %{held: %{@held => [_]}}} = Policy.current()
      assert {:ok, _} = Retention.run(dir)
      assert present?(dir, @held)
    end

    test "and a platform admin can't release it: its backup stays, with and without a .keep",
         %{dir: dir} do
      admin = KilnCMS.Test.BackupSchedules.platform_admin()
      {:ok, dir_id} = DirId.local(dir)
      {:ok, claimed} = dir_id |> ready!(@held) |> Before.claim()
      {:ok, hold} = Before.fail(claimed, :raised)
      force_status!(hold, "paused_by_newer_release")
      keep = Before.Keep.path(dir, @held)

      assert {:error, _refused} = Backups.release_backup_operation_hold(hold, actor: admin)
      jobs = Repo.all(from(j in Oban.Job, where: fragment("?->>'op' = 'release'", j.args)))
      assert jobs == []
      assert File.read!(keep) == claimed.keep_token
      assert Retention.recheck(dir, @held) == {:skip, :recovery_point}

      # The row alone, on files old enough to go.
      File.rm!(keep)
      set!(dir, @held, 400)
      assert {:ok, %{held: %{@held => [_]}}} = Policy.current()
      assert Retention.recheck(dir, @held) == {:skip, :pre_operation}
      assert {:ok, %{plan: plan}} = Retention.run(dir)
      assert present?(dir, @held)
      refute present?(dir, @old)
      assert %{reason: :pre_operation} = Enum.find(plan.keep, &(&1.stamp == @held))
    end

    test "released, the set ages from its own stamp at the next pass", %{dir: dir} do
      hold = hold!(:operation_failed, @held)
      assert {:ok, _} = Retention.run(dir)
      assert present?(dir, @held)

      admin = KilnCMS.Test.BackupSchedules.platform_admin()
      Backups.release_backup_operation_hold!(hold, actor: admin)

      assert {:ok, _} = Retention.run(dir)
      refute present?(dir, @held)
      assert holds(dir) == []
    end
  end

  describe "a hold read that fails" do
    setup %{dir: dir} do
      hold!(:operation_failed, @held)
      # A `.hold` an earlier pass wrote.
      File.write!(Path.join([dir, "db", Artifact.hold_name(@held)]), "")
      :ok
    end

    test "Policy.current/0 is an error, never \"no holds\"" do
      assert {:error, {:read_holds, Ash.Error.Forbidden}} = holds_unreadable().()
    end

    test "run/2 skips retention, says why, and leaves every .hold", %{dir: dir} do
      log =
        capture_log([level: :error], fn ->
          assert {:error, {:policy, {:read_holds, Ash.Error.Forbidden}}} =
                   Retention.run(dir, policy: holds_unreadable())
        end)

      assert log =~ "couldn't read the backups held before an editor operation"
      assert_received {:skipped, %{scope: :local, reason: {:policy, {:read_holds, _}}}}
      assert present?(dir, @held) and present?(dir, @old)
      assert holds(dir) == ["db/kiln-#{@held}.hold"]
    end

    test "a dry run is skipped the same way", %{dir: dir} do
      assert {:error, {:policy, {:read_holds, _}}} =
               Retention.run(dir, policy: holds_unreadable(), dry_run: true)

      assert holds(dir) == ["db/kiln-#{@held}.hold"]
    end

    test "sync_last_good/2 moves the .good markers and leaves every .hold", %{dir: dir} do
      assert {:ok, _last_good} = Retention.sync_last_good(dir, policy: holds_unreadable())
      assert holds(dir) == ["db/kiln-#{@held}.hold"]
      assert File.exists?(Path.join([dir, "db", Artifact.good_name(@new)]))
    end
  end

  describe "the last look before a delete" do
    test "a stamp held since the plan is skipped", %{dir: dir} do
      {:ok, %{plan: plan}} = Retention.run(dir, dry_run: true)
      assert Enum.any?(plan.delete, &(&1.stamp == @held))

      hold!(:ready, @held)
      assert Retention.recheck(dir, @held) == {:skip, :pre_operation}

      {_deleted, _units, nil} = Retention.apply_plan(dir, plan)
      assert present?(dir, @held)
      refute present?(dir, @old)
    end

    test "holds that can't be read keep the unit", %{dir: dir} do
      admin = KilnCMS.Test.BackupSchedules.platform_admin()

      assert Backups.with_actor(admin, fn -> Retention.recheck(dir, @held) end) ==
               {:skip, :unreadable_hold}
    end

    test "on a destination, a hold the plan didn't know of keeps the remote unit", %{dir: dir} do
      {:ok, dir_id} = DirId.local(dir)
      key = "dest:" <> Ecto.UUID.generate()

      # `@new` is the destination's newest verified unit, which stays anyway.
      for stamp <- [@held, @old, @new] do
        {:ok, artifact} =
          Artifact.from_manifest(%{kind: "db", path: "db/kiln-db-#{stamp}.dump", verified: true})

        artifact = Map.update!(artifact, :destinations, &Map.put(&1, key, %{"status" => "ok"}))

        Backups.start_run!(
          %{
            stamp: stamp,
            trigger: "manual",
            dir_id: dir_id,
            started_at: ~U[2020-01-01 00:00:00Z]
          },
          sys()
        )
        |> Backups.finish_run!(%{artifacts: [artifact]}, sys())
      end

      listed =
        for stamp <- [@held, @old, @new],
            name <- ["kiln-db-#{stamp}.dump", Artifact.sidecar_name(:db, stamp)],
            do: %{subdir: "db", name: name, bytes: 10, mtime: ~U[2020-01-01 00:00:00Z]}

      config = %{fake_config(%{"entries" => listed}) | key: key}

      # Planned without the hold (a policy read before it existed), deleted
      # after: the recheck reads it.
      hold!(:running, @held)

      assert {:ok, %{deleted: deleted}} =
               Retention.run_on_destination(dir, config, policy: Policy.legacy(14))

      assert Enum.sort(deleted) ==
               Enum.sort(["kiln-db-#{@old}.dump", Artifact.sidecar_name(:db, @old)])
    end
  end

  describe "with the rows gone (the held dump restored)" do
    test "the hold's own .keep still pins the set", %{dir: dir} do
      {:ok, dir_id} = DirId.local(dir)
      {:ok, running} = dir_id |> ready!(@held) |> Before.claim()
      {:ok, _failed} = Before.fail(running, :raised)

      assert File.read!(Before.Keep.path(dir, @held)) == running.keep_token

      Repo.delete_all("backup_operation_holds")
      assert {:ok, %{held: held}} = Policy.current()
      assert held == %{}

      assert {:ok, %{plan: plan}} = Retention.run(dir)
      assert present?(dir, @held)
      assert %{reason: :recovery_point} = Enum.find(plan.keep, &(&1.stamp == @held))
    end
  end
end
