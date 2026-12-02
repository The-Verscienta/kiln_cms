defmodule KilnCMS.Backups.CancelTest.GatedImporter do
  @moduledoc false
  # The `:importer` seam, one-shot: the first call touches `<gate>.started`
  # and waits for `<gate>` (or for `base` to be gone), then imports as usual;
  # later calls just import. How a test holds a prune step inside
  # `Retention.run/2`, which imports first.
  @key {__MODULE__, :gate}

  def arm(gate, base), do: :persistent_term.put(@key, {gate, base})
  def disarm, do: :persistent_term.erase(@key)

  def run(dir) do
    case :persistent_term.get(@key, nil) do
      nil ->
        :ok

      {gate, base} ->
        disarm()
        File.write!(gate <> ".started", "")
        wait(gate, base)
    end

    KilnCMS.Backups.Importer.run(dir)
  end

  defp wait(gate, base) do
    if File.exists?(gate) or not File.dir?(base) do
      :ok
    else
      Process.sleep(50)
      wait(gate, base)
    end
  end
end

defmodule KilnCMS.Backups.CancelTest do
  @moduledoc """
  Canceling a running backup (#2218, D4/D5): the run's step jobs are canceled,
  the lock released (the queued request starts), the run marked `canceled` and
  audited, and nothing on disk is touched, so Resume carries on from the files
  already written.

  Runs real `pg_dump` and `tar` (`:pg_tools`), stepping the chain one job at a
  time to cancel between steps. `async: false`: it changes the VM-wide
  `Application` env and PATH.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query

  alias KilnCMS.Accounts.User
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Chain, Checksum, Heartbeat, Manifest, StepWorker, WorkState}
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Test.BackupChain

  @moduletag :capture_log
  @moduletag :pg_tools

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_bkx_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    media = Path.join(base, "media")
    File.mkdir_p!(media)

    # Six 300-byte files with a 700-byte cap: three parts of two files each.
    for n <- 1..6, do: File.write!(Path.join(media, "f#{n}.bin"), :crypto.strong_rand_bytes(300))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original,
        enabled: true,
        dir: dir,
        media_dir: media,
        keep_days: 14,
        media_part_bytes: 700
      )
    )

    path = System.get_env("PATH")

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    # A good backup from before: a cancel must leave its manifest alone.
    :ok =
      Manifest.write(dir, %Manifest{
        finished_at: DateTime.utc_now(),
        trigger: "cron",
        ok: true,
        artifacts: [%{kind: "db", path: "db/x.dump", bytes: 1, verified: true}]
      })

    %{base: base, dir: dir, media: media, admin: user(:admin)}
  end

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "cancel-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp request(opts \\ []), do: Backups.request(opts, Backups.system())

  defp lock, do: Backups.backup_lock!(actor: Backups.system())

  defp run_of(stamp), do: Backups.get_run_by_stamp!(stamp, actor: Backups.system())

  # In whichever queue (#2845).
  defp step_jobs(chain), do: BackupChain.step_jobs(chain: chain)

  defp current_job, do: Repo.get!(Oban.Job, lock().step_job_id)

  # Run the chain's jobs one at a time until the lock points at `step` (`part`).
  defp step_until(step, part \\ nil) do
    row = lock()

    if to_string(row.step) == step and row.part == part do
      current_job()
    else
      %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
      step_until(step, part)
    end
  end

  defp canceled_events do
    Security.list_instance_events!(actor: user(:admin), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_canceled))
  end

  # The default site's own log, as one of its site admins would read it.
  defp default_site_events do
    Security.list_events!(
      actor: user(:admin),
      tenant: KilnCMS.Accounts.default_org_id(),
      page: [limit: 100]
    )
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
  end

  defp aged(path) do
    File.touch!(path, System.os_time(:second) - 7200)
    File.stat!(path, time: :posix).mtime
  end

  defp mtime(path), do: File.stat!(path, time: :posix).mtime

  # The Cancel as if it had settled: `finished_at` moved back past
  # `Heartbeat.settled_after_ms/0` (#2538).
  defp backdate_finished!(stamp) do
    at = DateTime.add(DateTime.utc_now(), -(Heartbeat.settled_after_ms() + 1_000), :millisecond)

    {1, _} =
      Repo.update_all(from(r in "backup_runs", where: r.stamp == ^stamp),
        set: [finished_at: at]
      )
  end

  # A `name` on PATH that runs `body`, then the real `name`.
  defp fake_tool!(base, name, body) do
    real = System.find_executable(name)
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, name), "#!/bin/sh\n" <> body <> ~s|exec "#{real}" "$@"\n|)
    File.chmod!(Path.join(bin, name), 0o755)
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
  end

  defp fake_rclone!(base, body \\ "exit 0\n") do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "rclone"), "#!/bin/sh\n" <> body)
    File.chmod!(Path.join(bin, "rclone"), 0o755)
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote, "r2:kiln")
    )
  end

  describe "cancel during archive" do
    test "the run is canceled, its jobs canceled, the lock freed; Resume reuses the parts and " <>
           "succeeds",
         %{dir: dir, admin: admin} do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("archive", 2)
      %{stamp: stamp} = lock()
      manifest = File.read!(Manifest.path(dir))

      dump = Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
      p1 = Path.join([dir, "media", Artifact.part_name(stamp, 1)])
      old = Map.new([dump, p1], &{&1, aged(&1)})

      run = run_of(stamp)
      assert run.status == :running

      BackupChain.listen(fn ->
        {result, log} =
          ExUnit.CaptureLog.with_log(fn -> Backups.cancel_run(run, actor: admin) end)

        assert {:ok, %{status: :canceled} = canceled} = result
        assert canceled.error == "Canceled by a platform admin"

        # Who canceled is in the audit event only, never the run log, which
        # erasure doesn't rewrite, or the server log (#3029).
        assert List.last(canceled.log).message == "Canceled by a platform admin"
        refute Enum.any?(canceled.log, &(&1.message =~ to_string(admin.email)))
        assert log =~ "Backup #{stamp} canceled by a platform admin during archive part"
        refute log =~ to_string(admin.email)

        assert {:error, :canceled} = BackupChain.settled(chain)
      end)

      assert Enum.all?(step_jobs(chain), &(&1.state in ["completed", "cancelled"]))
      assert Enum.any?(step_jobs(chain), &(&1.state == "cancelled"))
      assert Backups.in_flight() == nil
      assert %{status: :canceled} = run_of(stamp)

      # D4: the manifest, the work dir and the finished files stay.
      assert File.read!(Manifest.path(dir)) == manifest
      assert Backups.work_state?(stamp)
      assert %{success: 0} = BackupChain.drain()

      # #2538: not right after the Cancel; once it has settled.
      assert {:error, {:canceled_recently, _}} = BackupChain.resume(stamp)
      backdate_finished!(stamp)
      assert :ok = BackupChain.resume(stamp)

      for {path, at} <- old, do: assert(mtime(path) == at, "#{path} was rebuilt")
      assert %{status: :succeeded} = run = run_of(stamp)
      assert Enum.any?(run.log, &(&1.message =~ "Resuming a canceled backup"))
      assert Manifest.read(dir).ok
    end
  end

  describe "D4: cancel never writes the manifest" do
    # The env remote is the backup's one destination: its `offsite` is part 1
    # (#2220).
    for {step, part} <- [{"dump", nil}, {"offsite", 1}] do
      test "canceled at #{step}", %{base: base, dir: dir, admin: admin} do
        fake_rclone!(base)
        {:ok, %{status: :started}} = request()
        step_until(unquote(step), unquote(part))
        %{stamp: stamp} = lock()
        manifest = File.read!(Manifest.path(dir))

        assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)

        BackupChain.drain()
        assert File.read!(Manifest.path(dir)) == manifest
        assert %{status: :canceled} = run_of(stamp)
      end
    end
  end

  # The console-origin refusal (ADR 0093) withholds every other platform-admin
  # write; a Cancel only takes something away, and stays.
  describe "while the console shares an origin" do
    test "a platform admin still cancels", %{admin: admin} do
      {:ok, %{status: :started}} = request()
      step_until("dump")
      %{stamp: stamp} = lock()

      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Second",
        slug: "cancel-#{System.unique_integer([:positive])}",
        status: :active
      })

      assert KilnCMS.Accounts.ConsoleOrigin.withholds?(admin)
      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      BackupChain.drain()
    end
  end

  describe "refusals" do
    test "a backup that is finishing can't be canceled; nothing changes and no event is written",
         %{admin: admin} do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("finish")
      %{stamp: stamp} = row = lock()
      Backups.mark_backup_lock_finishing!(row, %{}, actor: Backups.system())

      assert {:error, %Ash.Error.Invalid{} = error} =
               Backups.cancel_run(run_of(stamp), actor: admin)

      assert Exception.message(error) =~ "too late to cancel"
      assert %{status: :running} = run_of(stamp)
      assert %{chain: ^chain, phase: :finishing} = Backups.in_flight()
      assert Enum.any?(step_jobs(chain), &(&1.state == "available"))
      assert canceled_events() == []
    end

    test "a run that finished meanwhile is stale: already finished, no event", %{admin: admin} do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("dump")
      %{stamp: stamp} = lock()
      run = run_of(stamp)

      BackupChain.listen(fn ->
        BackupChain.drain()
        assert :ok = BackupChain.settled(chain)
      end)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Backups.cancel_run(run, actor: admin)

      assert %{status: :succeeded} = run_of(stamp)
      assert canceled_events() == []
    end

    test "a person other than a platform admin is refused, and no event is written" do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("dump")
      %{stamp: stamp} = lock()

      for actor <- [user(:editor), user(:viewer), nil, Backups.system()] do
        assert {:error, %Ash.Error.Forbidden{}} = Backups.cancel_run(run_of(stamp), actor: actor)
      end

      assert %{status: :running} = run_of(stamp)
      assert %{chain: ^chain} = Backups.in_flight()
      assert canceled_events() == []
    end

    test "an imported run can't be canceled", %{admin: admin} do
      run =
        Backups.import_run!(
          %{stamp: "20200101-000000", trigger: "cron", status: :running},
          actor: Backups.system()
        )

      assert {:error, %Ash.Error.Invalid{}} = Backups.cancel_run(run, actor: admin)
    end
  end

  describe "the lock and the queue" do
    test "cancel starts the queued request", %{admin: admin} do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("dump")
      %{stamp: stamp} = lock()
      {:ok, %{status: :queued}} = request(trigger: "schedule")

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)

      assert %{chain: promoted, trigger: "schedule", step: :start, waiting: nil} =
               Backups.in_flight()

      assert promoted != chain
    end

    test "a running row the lock doesn't hold is just marked canceled, and is resumable", %{
      admin: admin
    } do
      run =
        Backups.start_run!(%{stamp: "20200102-000000", trigger: "manual"},
          actor: Backups.system()
        )

      assert {:ok, %{status: :canceled} = canceled} = Backups.cancel_run(run, actor: admin)
      assert Backups.in_flight() == nil
      assert Backups.run_resumable?(canceled)
      assert [%{metadata: metadata}] = canceled_events()
      assert metadata == %{"stamp" => run.stamp}
    end

    test "the killed step's late writes don't overwrite :canceled, nor the resume after it",
         %{admin: admin} do
      {:ok, %{status: :started}} = request()
      job = step_until("archive", 1)
      %{stamp: stamp} = lock()

      # The step had begun when the cancel landed, holding its chain's run.
      {:ok, zombie} = Chain.begin_step(job)
      zombie_run = run_of(stamp)
      assert {:ok, _} = Backups.cancel_run(run_of(stamp), actor: admin)

      assert {:error, :superseded} = Chain.advance(zombie, "archive", 2)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Backups.record_run_progress(run_of(stamp), %{}, actor: Backups.system())

      assert {:error, _} =
               Backups.fail_run(run_of(stamp), %{error: "late"}, actor: Backups.system())

      assert %{status: :canceled} = run_of(stamp)

      # #2538: a resume flips the run back to `running` under its own chain;
      # the old step's writes are still refused.
      backdate_finished!(stamp)
      {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
      %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
      assert %{status: :running, chain_id: ^resumed} = run_of(stamp)

      for call <- [
            &Backups.fail_run(&1, %{error: "late"}, actor: Backups.system()),
            &Backups.record_run_progress(&1, %{}, actor: Backups.system()),
            &Backups.finish_run(&1, %{}, actor: Backups.system())
          ] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 call.(zombie_run)
      end

      assert %{status: :running, chain_id: ^resumed} = run_of(stamp)
    end
  end

  describe "#2538: Resume right after a Cancel" do
    test "is refused with how long to wait; nothing starts and the run stays canceled", %{
      admin: admin
    } do
      {:ok, %{status: :started, chain: chain}} = request()
      step_until("dump")
      %{stamp: stamp} = lock()
      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      jobs = step_jobs(chain)

      assert {:error, {:canceled_recently, seconds}} = request(resume: stamp)
      assert seconds > 0 and seconds <= div(Heartbeat.settled_after_ms(), 1000)

      assert Backups.in_flight() == nil
      assert step_jobs(chain) == jobs

      assert BackupChain.step_jobs(state: "available") == []

      assert %{status: :canceled} = run_of(stamp)
    end
  end

  describe "#2538: a step that outlives its Cancel" do
    # The node running it missed the Cancel (under `testing: :manual` nothing
    # kills the step), and a resume of the same stamp started meanwhile.
    test "can't overwrite the resume's state.json or its run, and the resume succeeds", %{
      base: base,
      dir: dir,
      admin: admin
    } do
      gate = Path.join(base, "rclone.gate")

      fake_rclone!(base, """
      touch "#{gate}.started"
      while [ ! -f "#{gate}" ]; do sleep 0.05; done
      exit 0
      """)

      {:ok, %{status: :started, chain: old_chain}} = request()
      job = step_until("offsite", 1)
      %{stamp: stamp} = lock()

      # The zombie claims the lease and blocks in its first `rclone copy`.
      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")
      assert %{status: :running, chain_id: ^old_chain} = run_of(stamp)

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      assert Process.alive?(zombie.pid)

      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
        %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)

        # The zombie's copy finishes; it reaches its state write.
        File.write!(gate, "")
        assert {:cancel, :superseded} = Task.await(zombie, 15_000)

        {:ok, state} = WorkState.read(WorkState.path(dir, stamp))
        assert WorkState.chain(state) == resumed

        run = run_of(stamp)
        assert %{status: :running, chain_id: ^resumed} = run
        refute Enum.any?(run.log, &(&1.message =~ "off-site"))

        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded} = run_of(stamp)
    end
  end

  # #2819: a step's output files are its own until their rename, which is
  # fenced. The zombie is the job the chain held before the Cancel, run by
  # hand in a Task as its first attempt; its tool blocks on a gate file only
  # when it writes the zombie's temporary name, so the resumed chain's run of
  # the same tool goes through. The gate opens on exit, and the wait ends if
  # the test's directory is gone, so no stand-in outlives its test.
  describe "#2819: a step that outlives its Cancel writes only its own files" do
    test "a zombie dump released after a resume leaves the resumed chain's dump intact", %{
      base: base,
      dir: dir,
      admin: admin
    } do
      {:ok, %{status: :started}} = request()
      job = %{step_until("dump") | attempt: 1}
      %{stamp: stamp} = lock()
      gate = Path.join(base, "pg_dump.gate")
      # A failing assertion must not leave the stand-in sleeping: open the gate.
      on_exit(fn -> File.write(gate, "") end)
      tmp = "kiln-db-#{stamp}.dump.#{job.id}-1.partial"

      fake_tool!(base, "pg_dump", """
      case "$*" in
        *".#{job.id}-1.partial"*)
          echo "$*" > "#{gate}.started"
          while [ ! -f "#{gate}" ] && [ -d "#{base}" ]; do sleep 0.05; done ;;
      esac
      """)

      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")
      assert File.read!(gate <> ".started") =~ "--file=#{Path.join([dir, "db", tmp])}"

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
        # The resume's start and dump.
        %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
        %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)

        final = Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
        {:ok, state} = WorkState.read(WorkState.path(dir, stamp))
        recorded = WorkState.dump(state)["sha256"]
        assert {:ok, ^recorded, _} = Checksum.file(final)
        inode = File.stat!(final).inode

        # The zombie's dump finishes and verifies; its rename is refused.
        File.write!(gate, "")
        assert {:cancel, :superseded} = Task.await(zombie, 30_000)

        assert {:ok, ^recorded, _} = Checksum.file(final)
        assert File.stat!(final).inode == inode
        assert Path.wildcard(Path.join([dir, "db", "*.partial"])) == []

        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded} = run_of(stamp)
    end

    test "a zombie media part released after a resume leaves the resumed chain's part intact",
         %{base: base, dir: dir, admin: admin} do
      {:ok, %{status: :started}} = request()
      job = %{step_until("archive", 2) | attempt: 1}
      %{stamp: stamp} = lock()
      gate = Path.join(base, "tar.gate")
      # A failing assertion must not leave the stand-in sleeping: open the gate.
      on_exit(fn -> File.write(gate, "") end)
      tag = "#{job.id}-1"

      fake_tool!(base, "tar", """
      case "$*" in
        *-czf*".#{tag}.partial"*)
          touch "#{gate}.started"
          while [ ! -f "#{gate}" ] && [ -d "#{base}" ]; do sleep 0.05; done ;;
      esac
      """)

      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)

        # start, dump (reused), plan (frozen), archive 1 (reused), archive 2
        # (rebuilt under the resumed chain's own tag).
        for _ <- 1..5,
            do: %{success: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)

        assert %{step: :archive, part: 3} = lock()
        part2 = Path.join([dir, "media", Artifact.part_name(stamp, 2)])
        {:ok, state} = WorkState.read(WorkState.path(dir, stamp))
        recorded = WorkState.part(state, 2)["sha256"]
        assert {:ok, ^recorded, _} = Checksum.file(part2)
        inode = File.stat!(part2).inode

        File.write!(gate, "")
        assert {:cancel, :superseded} = Task.await(zombie, 30_000)

        assert {:ok, ^recorded, _} = Checksum.file(part2)
        assert File.stat!(part2).inode == inode
        assert Path.wildcard(Path.join([dir, "media", "*.#{tag}.partial"])) == []

        assert Path.wildcard(Path.join([dir, ".work", stamp, "*.#{tag}.run.list"])) == []

        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded} = run_of(stamp)
    end
  end

  # #3041: the prune step and the off-site uploads are fenced too. As above,
  # the zombie is the job the chain held before the Cancel, run by hand in a
  # Task as its first attempt, and held at a gate until the resumed chain has
  # done what the zombie could otherwise undo.
  describe "#3041: a prune or an upload that outlives its Cancel" do
    test "a zombie prune released after a resume deletes nothing and writes no marker", %{
      base: base,
      dir: dir,
      admin: admin
    } do
      {:ok, %{status: :started}} = request()
      job = %{step_until("prune") | attempt: 1}
      %{stamp: stamp} = lock()

      # Two old backups made by cron: any prune deletes the older one.
      [older, old] =
        for old_stamp <- ["20190101-000000", "20200101-000000"] do
          path = Path.join([dir, "db", "kiln-db-#{old_stamp}.dump"])
          File.write!(path, "x")
          aged_days(path, 30)
          path
        end

      gate = Path.join(base, "prune.gate")
      on_exit(fn -> File.write(gate, "") end)
      KilnCMS.Backups.CancelTest.GatedImporter.arm(gate, base)
      on_exit(&KilnCMS.Backups.CancelTest.GatedImporter.disarm/0)
      put_backups_env(:importer, KilnCMS.Backups.CancelTest.GatedImporter)

      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
        step_until("prune")

        dump = Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
        inode = File.stat!(dump).inode
        listed = backup_files(dir)

        # The zombie plans, then finds its lease gone before its first write.
        File.write!(gate, "")
        assert {:cancel, :superseded} = Task.await(zombie, 30_000)

        assert backup_files(dir) == listed
        assert File.exists?(older) and File.exists?(old)
        assert File.stat!(dump).inode == inode
        refute Enum.any?(listed, &String.ends_with?(&1, [".good", ".hold"]))
        assert trash_entries(dir) == []
        refute Enum.any?(run_of(stamp).log, &(&1.message =~ "Retention"))

        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded} = run_of(stamp)
      # The resumed chain's own prune did what the zombie was kept from.
      refute File.exists?(older)
      assert File.exists?(old)
    end

    # `:tmp_dir`: a Local destination's path may hold no symbolic link, and
    # the system temp directory sits behind one on macOS.
    @tag :tmp_dir
    test "a zombie upload released after a resume sends nothing more", %{
      base: base,
      admin: admin,
      tmp_dir: tmp_dir
    } do
      log = Path.join(base, "rclone.log")
      gate = Path.join(base, "rclone.gate")
      on_exit(fn -> File.write(gate, "") end)

      # Every call is logged; only the first once armed waits at the gate.
      fake_rclone!(base, """
      echo "$*" >> "#{log}"
      if [ -f "#{gate}.armed" ] && [ ! -f "#{gate}.started" ]; then
        touch "#{gate}.started"
        while [ ! -f "#{gate}" ] && [ -d "#{base}" ]; do sleep 0.05; done
      fi
      exit 0
      """)

      put_backups_env(:local_destination_roots, [tmp_dir])
      path = Path.join(tmp_dir, "site")
      File.mkdir_p!(path)

      Backups.create_backup_destination!(
        %{name: "Disk", kind: "local", position: 1, settings: %{"path" => path}},
        actor: admin
      )

      {:ok, %{status: :started}} = request()
      job = %{step_until("offsite", 1) | attempt: 1}
      %{stamp: stamp} = lock()

      # The zombie claims the lease and blocks in its first `rclone copy`.
      File.write!(gate <> ".armed", "")
      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded, offsite_status: :complete} = run_of(stamp)
      landed = local_files(path)
      assert landed != []
      sends = log |> File.read!() |> String.split("\n", trim: true) |> length()

      # The zombie's copy finishes; the lease is gone before its next one.
      File.write!(gate, "")
      assert {:cancel, :superseded} = Task.await(zombie, 15_000)

      assert log |> File.read!() |> String.split("\n", trim: true) |> length() == sends
      assert local_files(path) == landed
      assert %{status: :succeeded, offsite_status: :complete} = run_of(stamp)
    end
  end

  # #3041: the zombie is held inside `Destination.Local.put/3`, its copy
  # made and verified under its own tagged name, before its rename. The
  # resumed chain lands every file meanwhile; the zombie's rename, fenced,
  # is refused.
  describe "#3041: a Local upload that outlives its Cancel" do
    @tag :tmp_dir
    test "is refused at its rename, leaving the resumed chain's file in place", %{
      base: base,
      admin: admin,
      tmp_dir: tmp_dir
    } do
      put_backups_env(:local_destination_roots, [tmp_dir])
      path = Path.join(tmp_dir, "site")
      File.mkdir_p!(path)

      Backups.create_backup_destination!(
        %{name: "Disk", kind: "local", position: 1, settings: %{"path" => path}},
        actor: admin
      )

      {:ok, %{status: :started}} = request()
      job = %{step_until("offsite", 1) | attempt: 1}
      %{stamp: stamp} = lock()
      gate = Path.join(base, "local.gate")
      on_exit(fn -> File.write(gate, "") end)
      tag = "#{job.id}-1"

      original = Application.get_env(:kiln_cms, KilnCMS.Backups.Destination.Local, [])

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Backups.Destination.Local, original)
      end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups.Destination.Local,
        Keyword.put(original, :before_rename, fn partial ->
          if String.ends_with?(partial, ".#{tag}.partial") do
            File.write!(gate <> ".started", partial)
            wait_open(gate, base)
          end
        end)
      )

      zombie = Task.async(fn -> StepWorker.perform(job) end)
      wait_for!(gate <> ".started")
      # The step's own tag reached the adapter (`Steps.core_opts/3`).
      held = File.read!(gate <> ".started")
      assert String.starts_with?(held, path)
      assert File.exists?(held)

      assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
      backdate_finished!(stamp)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: resumed}} = request(resume: stamp)
        BackupChain.drain()
        assert :ok = BackupChain.settled(resumed)
      end)

      assert %{status: :succeeded, offsite_status: :complete} = run_of(stamp)
      final = String.replace_suffix(held, ".#{tag}.partial", "")
      assert File.regular?(final)
      landed = local_files(path) |> Enum.reject(&String.ends_with?(elem(&1, 0), ".partial"))

      File.write!(gate, "")
      assert {:cancel, :superseded} = Task.await(zombie, 15_000)

      # Every file as the resumed chain left it, and the zombie's copy gone.
      assert local_files(path) == landed
      refute File.exists?(held)
    end
  end

  describe "cancel during the second destination (#2220)" do
    test "the destination's call dies with its step; a Resume sends to both", %{
      base: base,
      admin: admin
    } do
      fake_rclone!(base)
      pid_file = Path.join(base, "fake.pid")

      b =
        KilnCMS.Test.BackupDestinations.destination!(%{
          name: "Slow",
          settings: %{
            "mode" => "ok",
            "put_mode" => "sleep",
            "sleep_ms" => 60_000,
            "pid_file" => pid_file
          }
        })

      {:ok, %{status: :started, chain: chain}} = request()
      job = step_until("offsite", 2)
      %{stamp: stamp} = lock()

      # The step runs as Oban would run it, in a process of its own; the
      # adapter's call blocks in its first `put/3`.
      step = Task.async(fn -> StepWorker.perform(job) end)
      Process.unlink(step.pid)
      wait_for!(pid_file)
      call = pid_file |> File.read!() |> String.to_charlist() |> :erlang.list_to_pid()
      assert Process.alive?(call)
      watch = Process.monitor(call)

      BackupChain.listen(fn ->
        assert {:ok, %{status: :canceled}} = Backups.cancel_run(run_of(stamp), actor: admin)
        assert {:error, :canceled} = BackupChain.settled(chain)
      end)

      assert Backups.in_flight() == nil

      # Oban kills a canceled job's process; the adapter's call goes with it.
      Process.exit(step.pid, :kill)
      assert_receive {:DOWN, ^watch, :process, ^call, _reason}, 5_000

      assert %{status: :canceled} = run = run_of(stamp)
      assert Enum.find(run.destinations, &(&1.key == "dest:" <> b.id)).status == :pending

      # Fixed, and resumed: both destinations are reached.
      Backups.update_backup_destination!(
        Backups.get_backup_destination!(b.id, actor: admin),
        %{settings: %{"mode" => "ok"}},
        actor: admin
      )

      backdate_finished!(stamp)
      assert :ok = BackupChain.resume(stamp)

      assert %{status: :succeeded, offsite_status: :complete} = run = run_of(stamp)
      assert Enum.map(run.destinations, & &1.status) == [:ok, :ok]
    end
  end

  defp aged_days(path, days),
    do: File.touch!(path, System.os_time(:second) - days * 24 * 3600)

  defp put_backups_env(key, value) do
    env = Application.get_env(:kiln_cms, KilnCMS.Backups)
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(env, key, value))
  end

  # Every entry of `db/` and `media/`, sorted.
  defp backup_files(dir) do
    Enum.sort(
      for sub <- ["db", "media"], name <- File.ls!(Path.join(dir, sub)), do: "#{sub}/#{name}"
    )
  end

  defp trash_entries(dir) do
    for sub <- ["db", "media"],
        name <- Path.wildcard(Path.join([dir, sub, ".kiln-trash", "*"]), match_dot: true),
        do: name
  end

  # Each file under a Local destination's directory with its inode and
  # mtime, so a file replaced in place shows.
  defp local_files(path) do
    for file <- Path.wildcard(Path.join(path, "**"), match_dot: true),
        File.regular?(file),
        stat = File.stat!(file, time: :posix),
        do: {Path.relative_to(file, path), stat.inode, stat.mtime, stat.size}
  end

  # Until `gate` exists, or the test's `base` is gone.
  defp wait_open(gate, base) do
    if File.exists?(gate) or not File.dir?(base) do
      :ok
    else
      Process.sleep(50)
      wait_open(gate, base)
    end
  end

  defp wait_for!(path, tries \\ 200) do
    cond do
      File.exists?(path) ->
        :ok

      tries == 0 ->
        flunk("#{path} never appeared")

      true ->
        Process.sleep(25)
        wait_for!(path, tries - 1)
    end
  end

  describe "audit (D5)" do
    test "records backup_canceled in the instance log, with the stamp and step (#2541)", %{
      admin: admin
    } do
      {:ok, %{status: :started}} = request()
      step_until("archive", 2)
      %{stamp: stamp} = lock()
      run = run_of(stamp)

      assert {:ok, _} = Backups.cancel_run(run, actor: admin)

      assert [event] = canceled_events()
      assert event.actor_id == admin.id
      assert event.target_type == "backup_run"
      assert event.target_id == run.id
      assert event.metadata == %{"stamp" => stamp, "step" => "archive part 2"}

      # Never in a site's log, where that site's admins could read it.
      refute Enum.any?(default_site_events(), &(&1.target_id == run.id))
    end
  end
end
