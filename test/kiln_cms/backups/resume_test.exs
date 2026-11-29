defmodule KilnCMS.Backups.ResumeTest do
  @moduledoc """
  Resuming a failed backup (#2218): the durable state, the guards in front of it
  and the reuse rule behind it.

  The worker really runs `pg_dump` and `tar` (a stubbed dump proves nothing about
  a file `pg_restore` must read). Two stand-in executables sit ahead of the real
  ones on PATH: a `pg_dump` that counts its invocations and a `tar` that fails on
  a chosen part while a gate file exists. `async: false`: it changes the
  VM-wide PATH and `Application` env.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum, DirId, Manifest, Retention, Worker, WorkState}
  alias KilnCMS.Test.{BackupChain, BackupCluster}

  @moduletag :capture_log

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_bkr_#{System.unique_integer([:positive])}")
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

    %{base: base, dir: dir, media: media}
  end

  # -- helpers ---------------------------------------------------------------

  defp runs, do: Backups.list_runs!(actor: Backups.system())

  defp backdate!(run, at) do
    {1, _} =
      KilnCMS.Repo.update_all(
        from(r in "backup_runs", where: r.id == type(^run.id, :binary_id)),
        set: [updated_at: at]
      )

    run
  end

  # A counting `pg_dump` and a `tar` that fails on part 3 while the gate exists.
  defp stub_tools(base) do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    counter = Path.join(base, "pg_dump.count")
    gate = Path.join(base, "tar.gate")

    real_dump = System.find_executable("pg_dump")
    real_tar = System.find_executable("tar")

    dump_gate = Path.join(base, "pg_dump.gate")

    write_exe(
      bin,
      "pg_dump",
      ~s|[ -f "#{dump_gate}" ] \&\& { echo "pg_dump: stubbed failure" >\&2; exit 1; }\n| <>
        ~s|echo x >> "#{counter}"\nexec "#{real_dump}" "$@"\n|
    )

    write_exe(bin, "tar", """
    for a in "$@"; do
      case "$a" in
        *part03.tar.gz.*partial*)
          if [ -f "#{gate}" ]; then echo "tar: stubbed failure" >&2; exit 2; fi ;;
      esac
    done
    exec "#{real_tar}" "$@"
    """)

    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    %{counter: counter, gate: gate, dump_gate: dump_gate}
  end

  defp write_exe(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp dump_count(%{counter: counter}) do
    case File.read(counter) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      _ -> 0
    end
  end

  # Same size, one byte different: a size check alone would call it intact.
  defp flip_byte!(path) do
    data = File.read!(path)
    mid = div(byte_size(data), 2)
    <<head::binary-size(^mid), byte, tail::binary>> = data
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 0xFF), tail::binary>>)
    data
  end

  defp aged(path) do
    File.touch!(path, System.os_time(:second) - 7200)
    mtime(path)
  end

  defp mtime(path), do: File.stat!(path, time: :posix).mtime

  # The files `path` was kept as after a refusal (#2484).
  defp refused_files(path), do: Path.wildcard(path <> ".refused-*")

  # The temporary name the lock's current step writes `state.json` under on
  # its `attempt`-th attempt (#2818).
  defp state_temp(work, attempt) do
    job_id = Backups.backup_lock!(actor: Backups.system()).step_job_id
    Artifact.partial_name(WorkState.file(work), Artifact.tag(job_id, attempt))
  end

  # Runs a backup that fails at part 3; returns what a resume builds on.
  defp fail_at_part_3(dir, tools) do
    File.write!(tools.gate, "")
    assert {:error, _} = BackupChain.run()
    File.rm!(tools.gate)

    assert [run] = runs()
    assert run.status == :failed
    stamp = run.stamp
    work = WorkState.path(dir, stamp)
    assert WorkState.exists?(work)

    media_dir = Path.join(dir, "media")
    parts = Enum.map(1..3, &Path.join(media_dir, Artifact.part_name(stamp, &1)))

    %{
      run: run,
      stamp: stamp,
      work: work,
      dump: Path.join([dir, "db", "kiln-db-#{stamp}.dump"]),
      parts: parts
    }
  end

  # -- resume ----------------------------------------------------------------

  describe "resuming a run that failed at part 3" do
    @describetag :pg_tools

    test "reuses the dump and parts 1-2, builds part 3, and flips the manifest to ok", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)

      %{run: failed, stamp: stamp, work: work, dump: dump, parts: [p1, p2, p3]} =
        fail_at_part_3(dir, tools)

      # What the first attempt left: dump + parts 1-2 recorded, a failed manifest.
      assert dump_count(tools) == 1
      assert File.exists?(dump) and File.exists?(p1) and File.exists?(p2)
      refute File.exists?(p3)
      refute Manifest.read(dir).ok
      assert {:ok, state} = WorkState.read(work)
      assert %{"sha256" => _} = WorkState.dump(state)
      assert %{"sha256" => _} = WorkState.part(state, 1)
      assert %{"sha256" => _} = WorkState.part(state, 2)
      assert WorkState.part(state, 3) == nil

      old = Map.new([dump, p1, p2], &{&1, aged(&1)})

      assert :ok = BackupChain.resume(stamp)

      # The dump was not re-run and nothing earlier was rewritten.
      assert dump_count(tools) == 1
      for {path, mtime} <- old, do: assert(mtime(path) == mtime, "#{path} was rewritten")
      assert File.exists?(p3)

      # Same Run, same stamp, original start; closed as succeeded.
      assert [run] = runs()
      assert run.id == failed.id
      assert run.status == :succeeded
      assert run.stamp == stamp
      assert run.started_at == failed.started_at
      assert run.finished_at && run.error == nil
      assert Enum.any?(run.log, &(&1.step == "resume" and &1.message =~ "Reused 2 of 3"))
      assert Enum.any?(run.log, &(&1.step == "dump" and &1.message =~ "reused"))
      assert [%{kind: :db}, %{name: name, parts: parts, verified: true}] = run.artifacts
      assert name == "kiln-media-" <> stamp
      assert length(parts) == 3

      # The manifest flips to ok:true, with the original start and trigger.
      manifest = Manifest.read(dir)
      assert manifest.ok
      assert manifest.error == nil
      assert manifest.trigger == "manual"

      assert DateTime.truncate(manifest.started_at, :second) ==
               DateTime.truncate(failed.started_at, :second)

      assert Manifest.verified?(manifest)

      # The finished set verifies against its own sidecar, and the work dir is gone.
      sidecar = Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)])
      assert {:ok, entries} = Checksum.parse_sidecar(sidecar)
      assert length(entries) == 3

      for {hex, file} <- entries,
          do: assert(:ok = Checksum.verify(Path.join([dir, "media", file]), hex))

      refute File.exists?(work)
    end

    # With its plan gone, a resume re-plans, and the earlier set's files under
    # the stamp are moved aside into `media/.kiln-trash` under the lease, on
    # media/'s own file system, and deleted after (#2818).
    test "a resume whose plan is gone discards the earlier set through media/.kiln-trash", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work, parts: [p1, _p2, p3]} = fail_at_part_3(dir, tools)

      File.rm!(Path.join(work, "plan.json"))
      leftover = Path.join([dir, "media", Artifact.part_name(stamp, 9)])
      File.write!(leftover, "an earlier partition's part")
      aged_p1 = aged(p1)

      assert :ok = BackupChain.resume(stamp)

      refute File.exists?(leftover)
      assert File.exists?(p3)
      assert mtime(p1) != aged_p1
      assert File.ls!(Path.join([dir, "media", ".kiln-trash"])) == []
      assert %{status: :succeeded} = hd(runs())
    end

    test "a part whose bytes no longer match its recorded hash is rebuilt", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, parts: [p1, p2, _p3]} = fail_at_part_3(dir, tools)

      aged_p1 = aged(p1)
      flip_byte!(p2)

      assert :ok = BackupChain.resume(stamp)

      assert mtime(p1) == aged_p1
      assert {_, 0} = System.cmd("tar", ["-tzf", p2], stderr_to_stdout: true)

      # Rebuilt, and the finished set's sidecar vouches for it.
      {:ok, entries} =
        Checksum.parse_sidecar(Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)]))

      {hex, _} = Enum.find(entries, fn {_, file} -> file == Path.basename(p2) end)
      assert :ok = Checksum.verify(p2, hex)
      assert %{status: :succeeded} = hd(runs())
    end

    test "a final-named part with garbage content and NO recorded hash is rebuilt", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, parts: [_p1, _p2, p3]} = fail_at_part_3(dir, tools)

      # Exists under its final name, but the state never recorded it.
      File.write!(p3, "not a tarball, and nobody vouched for it")

      assert :ok = BackupChain.resume(stamp)

      assert {_, 0} = System.cmd("tar", ["-tzf", p3], stderr_to_stdout: true)
    end

    test "a dump with no recorded hash is rebuilt, not trusted for existing", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work, dump: dump} = fail_at_part_3(dir, tools)

      {:ok, state} = WorkState.read(work)
      :ok = WorkState.write(work, Map.put(state, "dump", nil))
      File.write!(dump, "garbage")

      assert :ok = BackupChain.resume(stamp)

      assert dump_count(tools) == 2
      assert {_, 0} = System.cmd("pg_restore", ["--list", dump], stderr_to_stdout: true)
      assert %{status: :succeeded} = hd(runs())
    end

    test "a dump whose bytes changed since it was recorded is rebuilt", %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{stamp: stamp, dump: dump} = fail_at_part_3(dir, tools)

      flip_byte!(dump)
      changed = File.read!(dump)

      assert :ok = BackupChain.resume(stamp)
      assert dump_count(tools) == 2
      assert {_, 0} = System.cmd("pg_restore", ["--list", dump], stderr_to_stdout: true)

      # The changed dump was set aside first, not replaced (#2484).
      assert [kept] = refused_files(dump)
      assert File.read!(kept) == changed
      assert [run] = runs()

      assert Enum.any?(
               run.log,
               &(&1.step == "dump" and
                   &1.message ==
                     "#{Path.basename(dump)} no longer matched the sha256 this backup " <>
                       "recorded for it: kept as #{kept}, and rebuilt; retention removes it " <>
                       "once it is older than 14 days")
             )
    end

    # The window between a rebuild's rename and the step's state write: the
    # kept file's record is forgotten in `state.json` before the rebuild, so
    # a fresh file the retry finds there is unrecorded, rebuilt, and not kept
    # as if it had changed.
    test "a rebuild cut off before its state landed is not kept as changed on the retry", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work, dump: dump} = fail_at_part_3(dir, tools)

      flip_byte!(dump)
      File.write!(tools.dump_gate, "")
      assert {:error, _} = BackupChain.resume(stamp)
      File.rm!(tools.dump_gate)

      # Kept once, and its digest no longer on record.
      assert [kept] = refused_files(dump)
      assert {:ok, state} = WorkState.read(work)
      assert WorkState.dump(state) == nil

      # What a rebuild that landed and was then cut off leaves: a fresh dump
      # under the name, which no record vouches for.
      File.write!(dump, "a fresh dump this chain renamed into place")

      assert :ok = BackupChain.resume(stamp)
      assert refused_files(dump) == [kept]
      assert {_, 0} = System.cmd("pg_restore", ["--list", dump], stderr_to_stdout: true)
      assert [%{status: :succeeded} = run] = runs()
      assert Enum.count(run.log, &(&1.message =~ "kept as")) == 1
    end

    test "a changed file that can't be kept aside is not rebuilt over: the resume fails", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, dump: dump} = fail_at_part_3(dir, tools)

      flip_byte!(dump)
      changed = File.read!(dump)
      db_dir = Path.dirname(dump)
      File.chmod!(db_dir, 0o555)
      on_exit(fn -> File.chmod(db_dir, 0o755) end)

      assert {:error, {:keep_failed, ^dump, :eacces}} = BackupChain.resume(stamp)
      File.chmod!(db_dir, 0o755)

      assert File.read!(dump) == changed
      assert refused_files(dump) == []
      assert dump_count(tools) == 1
      assert [%{status: :failed} = run] = runs()

      assert run.error ==
               "Couldn't keep the changed #{Path.basename(dump)} aside (permission denied), so " <>
                 "it was not rebuilt: it is still at #{dump}. Move it out of BACKUP_DIR, then Resume."

      assert {:ok, _} = Backups.resumable_run(stamp)

      # Once it can be kept, the next resume keeps it and rebuilds.
      assert :ok = BackupChain.resume(stamp)
      assert [kept] = refused_files(dump)
      assert File.read!(kept) == changed
      assert [%{status: :succeeded}] = runs()
    end

    test "a db sidecar that no longer says what the reused dump's record says is kept, then rewritten",
         %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{stamp: stamp, dump: dump} = fail_at_part_3(dir, tools)

      sidecar = Path.join(Path.dirname(dump), Artifact.sidecar_name(:db, stamp))
      File.write!(sidecar, File.read!(sidecar) <> "#{String.duplicate("0", 64)}  extra.dump\n")
      changed = File.read!(sidecar)
      dump_mtime = aged(dump)

      assert :ok = BackupChain.resume(stamp)

      # The dump is reused; the sidecar kept, then rewritten from the record.
      assert dump_count(tools) == 1
      assert mtime(dump) == dump_mtime
      assert [kept] = refused_files(sidecar)
      assert File.read!(kept) == changed
      {:ok, hex, _} = Checksum.file(dump)
      assert File.read!(sidecar) == "#{hex}  #{Path.basename(dump)}\n"
      assert [%{status: :succeeded} = run] = runs()
      assert Enum.any?(run.log, &(&1.step == "dump" and &1.message =~ "kept as #{kept}"))
    end

    # A part changed between its archive and the checksum step fails the
    # backup (D7); the resume keeps it before rebuilding it (#2484).
    test "a part whose recorded hash no longer matches is kept aside before it is rebuilt", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, parts: [p1, _p2, _p3]} = fail_at_part_3(dir, tools)

      flip_byte!(p1)
      changed = File.read!(p1)
      mtime = aged(p1)

      assert :ok = BackupChain.resume(stamp)

      assert [kept] = refused_files(p1)
      assert File.read!(kept) == changed
      # The rename keeps the mtime: when it last changed.
      assert mtime(kept) == mtime
      assert {_, 0} = System.cmd("tar", ["-tzf", p1], stderr_to_stdout: true)
      assert [%{status: :succeeded} = run] = runs()
      assert Enum.any?(run.log, &(&1.step == "media" and &1.message =~ "kept as #{kept}"))
    end

    test "a resumed run that fails again stays resumable, and the next resume converges", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)

      File.write!(tools.gate, "")
      assert {:error, _} = BackupChain.resume(stamp)
      assert [%{status: :failed, stamp: ^stamp}] = runs()
      assert WorkState.exists?(WorkState.path(dir, stamp))

      File.rm!(tools.gate)
      assert :ok = BackupChain.resume(stamp)
      assert [%{status: :succeeded}] = runs()
      assert dump_count(tools) == 1
    end

    test "a resume whose start failed after re-opening the run carries on when retried", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work} = fail_at_part_3(dir, tools)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        # The start step's state write fails once, after `Recorder.reopen/2`:
        # its first attempt's temporary name is taken (#2818).
        blocker = state_temp(work, 1)
        File.mkdir!(blocker)

        assert %{failure: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
        assert [%{status: :running, chain_id: ^chain}] = runs()

        File.rmdir!(blocker)
        BackupChain.drain()
        assert :ok = BackupChain.settled(chain)
      end)

      assert [%{status: :succeeded, stamp: ^stamp}] = runs()
      assert dump_count(tools) == 1
    end

    test "a stale-running run (its job is gone) can be resumed", %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp} = fail_at_part_3(dir, tools)

      # What a killed node leaves: `running`, silent for hours.
      quiet = DateTime.add(DateTime.utc_now(), -5 * 3600, :second)

      {1, _} =
        KilnCMS.Repo.update_all(
          from(r in "backup_runs", where: r.id == type(^failed.id, :binary_id)),
          set: [status: "running", finished_at: nil, started_at: quiet, updated_at: quiet]
        )

      assert :ok = BackupChain.resume(stamp)
      assert [%{status: :succeeded}] = runs()
    end

    test "Backups.enqueue(resume: stamp) starts a resume chain with the stamp in its args", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)

      assert {:ok, %{status: :started, chain: chain}} = Backups.enqueue(resume: stamp)

      assert [%Oban.Job{args: args, queue: "backup_steps"}] =
               KilnCMS.Repo.all(
                 from(j in Oban.Job, where: j.queue == "backup_steps" and j.state == "available")
               )

      assert %{"chain" => ^chain, "step" => "start", "resume" => ^stamp} = args

      # A second resume of the same stamp is the one in flight.
      assert {:error, :in_flight} = Backups.enqueue(resume: stamp)
      # A plain backup queues behind it.
      assert {:ok, %{status: :queued, chain: ^chain}} = Backups.enqueue()
    end

    test "a legacy Worker job goes through the lock and resumes from its args", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)

      assert :ok =
               Worker.perform(%Oban.Job{id: 7, args: %{"trigger" => "manual", "resume" => stamp}})

      assert %{stamp: ^stamp, step: :start} = Backups.in_flight()
      BackupChain.drain()
      assert [%{status: :succeeded}] = runs()
    end
  end

  # -- resuming a run that failed off-site -----------------------------------

  describe "resuming a run that failed off-site (#2218)" do
    @describetag :pg_tools

    # An rclone that logs each call, fails every call while `fail` exists,
    # appends to part 2 while it uploads part 1 when `tamper` exists, and
    # rewrites the media sidecar while it uploads part 3 when `sidecar` exists,
    # and swaps part 2 for a symlink to its own bytes when `symlink` exists.
    defp stub_rclone(base, dir) do
      bin = Path.join(base, "bin")
      File.mkdir_p!(bin)

      gates =
        Map.new(
          [:fail, :tamper, :sidecar, :symlink, :readonly],
          &{&1, Path.join(base, "rclone.#{&1}")}
        )

      log = Path.join(base, "rclone.log")

      write_exe(bin, "rclone", """
      echo "$*" >> "#{log}"
      [ -f "#{gates.fail}" ] && { echo "upload refused" >&2; exit 1; }
      case "$2" in
        *part01.tar.gz)
          p2="$(printf '%s' "$2" | sed 's/part01/part02/')"
          if [ -f "#{gates.tamper}" ]; then printf tampered >> "$p2"; fi
          if [ -f "#{gates.readonly}" ]; then chmod 555 "$(dirname "$2")"; fi
          if [ -f "#{gates.symlink}" ]; then
            mv "$p2" "$p2.moved" && ln -s "$p2.moved" "$p2"
          fi ;;
        *part03.tar.gz)
          if [ -f "#{gates.sidecar}" ]; then
            for f in "#{dir}"/media/kiln-media-*.sha256; do
              echo "#{String.duplicate("0", 64)}  kiln-media-x.part04.tar.gz" >> "$f"
            done
          fi ;;
      esac
      exit 0
      """)

      path = System.get_env("PATH")
      unless String.starts_with?(path, bin <> ":"), do: System.put_env("PATH", bin <> ":" <> path)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote, "r2:kiln")
      )

      Map.put(gates, :log, log)
    end

    defp gate!(path), do: File.write!(path, "")

    defp rclone_calls(%{log: log}) do
      case File.read(log) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _ -> []
      end
    end

    # A whole local backup that then failed off-site; returns what a resume uses.
    defp fail_offsite(base, dir, gate) do
      tools = stub_tools(base)
      rclone = stub_rclone(base, dir)
      gate!(Map.fetch!(rclone, gate))

      assert {:error, {:offsite, _}} = BackupChain.run()
      File.rm!(Map.fetch!(rclone, gate))

      assert [%{status: :failed} = run] = runs()
      assert Backups.work_state?(run.stamp)
      assert {:ok, _} = Backups.resumable_run(run.stamp)

      parts = Enum.map(1..3, &Path.join([dir, "media", Artifact.part_name(run.stamp, &1)]))

      %{
        tools: tools,
        rclone: rclone,
        run: run,
        dump: Path.join([dir, "db", "kiln-db-#{run.stamp}.dump"]),
        parts: parts
      }
    end

    test "after a failed upload, Resume copies off-site again and rebuilds nothing", %{
      base: base,
      dir: dir
    } do
      %{tools: tools, rclone: rclone, run: failed, dump: dump, parts: parts} =
        fail_offsite(base, dir, :fail)

      assert failed.error =~ "Off-site copy FAILED"
      first_round = length(rclone_calls(rclone))
      old = Map.new([dump | parts], &{&1, aged(&1)})

      assert :ok = BackupChain.resume(failed.stamp)

      assert dump_count(tools) == 1
      for {path, mtime} <- old, do: assert(mtime(path) == mtime, "#{path} was rewritten")

      # Every file went again: dump, 3 parts, 2 sidecars.
      assert length(rclone_calls(rclone)) == first_round + 6

      assert [run] = runs()
      assert run.id == failed.id
      assert run.status == :succeeded
      assert Enum.any?(run.log, &(&1.step == "resume" and &1.message =~ "Reused 3 of 3"))
      assert Manifest.read(dir).ok
      assert Manifest.read(dir).offsite == "r2:kiln"
      refute Backups.work_state?(failed.stamp)
    end

    test "after a refusal, Resume rebuilds only the file that changed", %{base: base, dir: dir} do
      %{tools: tools, rclone: rclone, run: failed, dump: dump, parts: [p1, p2, p3]} =
        fail_offsite(base, dir, :tamper)

      assert failed.error =~ "Off-site copy REFUSED for 1 file: #{Path.basename(p2)}"
      refute Enum.any?(rclone_calls(rclone), &(&1 =~ Path.basename(p2)))

      # Set aside the moment it was refused (#2484): the error and the run's
      # log say where, and the bytes are what was refused.
      refute File.exists?(p2)
      assert [kept] = refused_files(p2)
      assert File.read!(kept) =~ ~r/tampered\z/
      assert failed.error =~ "(changed on disk after this backup verified it ("
      assert failed.error =~ "…); kept as #{kept})."

      assert Enum.any?(
               failed.log,
               &(&1.step == "offsite" and
                   &1.message ==
                     "Kept the refused #{Path.basename(p2)} as #{kept}; retention removes it " <>
                       "once it is older than 14 days")
             )

      evidence = File.read!(kept)
      kept_mtime = aged(kept)
      old = Map.new([dump, p1, p3], &{&1, aged(&1)})

      assert :ok = BackupChain.resume(failed.stamp)

      # It survives the Resume, untouched, beside the rebuilt part.
      assert refused_files(p2) == [kept]
      assert File.read!(kept) == evidence
      assert mtime(kept) == kept_mtime

      assert dump_count(tools) == 1
      for {path, mtime} <- old, do: assert(mtime(path) == mtime, "#{path} was rewritten")
      assert {_, 0} = System.cmd("tar", ["-tzf", p2], stderr_to_stdout: true)

      assert [run] = runs()
      assert run.status == :succeeded
      assert Enum.any?(run.log, &(&1.step == "resume" and &1.message =~ "Reused 2 of 3"))
      assert Enum.any?(rclone_calls(rclone), &(&1 =~ Path.basename(p2)))

      # The rebuilt part is the one the sidecar vouches for.
      {:ok, entries} =
        Checksum.parse_sidecar(
          Path.join([dir, "media", Artifact.sidecar_name(:media, run.stamp)])
        )

      {hex, _} = Enum.find(entries, fn {_, file} -> file == Path.basename(p2) end)
      assert :ok = Checksum.verify(p2, hex)
    end

    test "a part swapped for a symlink to the same bytes is refused, and Resume rebuilds it", %{
      base: base,
      dir: dir
    } do
      %{tools: tools, run: failed, parts: [p1, p2, p3]} = fail_offsite(base, dir, :symlink)

      assert failed.error =~
               "Off-site copy REFUSED for 1 file: #{Path.basename(p2)} (it is no longer a regular file)"

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(p2)
      old = Map.new([p1, p3], &{&1, aged(&1)})

      # Reuse applies the off-site gate's own check, so the symlink is not reused
      # (which would be refused again on every Resume) but rebuilt in its place.
      assert :ok = BackupChain.resume(failed.stamp)

      assert {:ok, %File.Stat{type: :regular}} = File.lstat(p2)
      for {path, mtime} <- old, do: assert(mtime(path) == mtime, "#{path} was rewritten")
      assert dump_count(tools) == 1
      assert [run] = runs()
      assert run.status == :succeeded
      assert Enum.any?(run.log, &(&1.step == "resume" and &1.message =~ "Reused 2 of 3"))
    end

    test "a refusal during a resume fails again, stays resumable, and the next converges", %{
      base: base,
      dir: dir
    } do
      %{rclone: rclone, run: failed} = fail_offsite(base, dir, :tamper)

      gate!(rclone.tamper)

      assert {:error, {:offsite, %{refused: [_]}}} =
               BackupChain.resume(failed.stamp)

      assert [%{status: :failed, error: "Off-site copy REFUSED" <> _}] = runs()
      assert {:ok, _} = Backups.resumable_run(failed.stamp)

      File.rm!(rclone.tamper)
      assert :ok = BackupChain.resume(failed.stamp)
      assert [%{status: :succeeded}] = runs()
    end

    test "a sidecar changed during the upload is rewritten on Resume, nothing rebuilt", %{
      base: base,
      dir: dir
    } do
      %{tools: tools, run: failed, dump: dump, parts: parts} = fail_offsite(base, dir, :sidecar)

      assert failed.error =~ "Off-site copy REFUSED for 1 file: kiln-media-#{failed.stamp}.sha256"
      sidecar = Path.join([dir, "media", Artifact.sidecar_name(:media, failed.stamp)])

      # A sidecar is kept like any refused file (#2484).
      assert [kept] = refused_files(sidecar)
      assert File.read!(kept) =~ "kiln-media-x.part04.tar.gz"
      assert failed.error =~ "kept as #{kept}"
      old = Map.new([dump | parts], &{&1, aged(&1)})

      assert :ok = BackupChain.resume(failed.stamp)

      assert dump_count(tools) == 1
      for {path, mtime} <- old, do: assert(mtime(path) == mtime, "#{path} was rewritten")
      assert [%{status: :succeeded}] = runs()

      assert {:ok, entries} = Checksum.parse_sidecar(sidecar)
      assert Enum.map(entries, &elem(&1, 1)) == Enum.map(parts, &Path.basename/1)
      assert refused_files(sidecar) == [kept]
    end

    # Nothing reads a kept file as a backup file, and retention ages it from
    # its refusal, not from its mtime alone (#2484).
    test "a kept file is no backup artifact, and retention ages it out after keep_days", %{
      base: base,
      dir: dir
    } do
      %{run: failed, parts: [_p1, p2, _p3]} = fail_offsite(base, dir, :tamper)
      assert [kept] = refused_files(p2)
      name = Path.basename(kept)
      assert :ok = BackupChain.resume(failed.stamp)

      assert [run] = runs()
      refute Enum.any?(run.artifacts, &(&1.name == name))
      refute Enum.any?(Enum.flat_map(run.artifacts, & &1.parts), &(&1["name"] == name))
      assert Artifact.parse_file(name) == :error
      assert Artifact.parse_sidecar_name(name) == :error
      refute KilnCMS.Backups.Destination.backup_file?(name)
      assert {:ok, _} = KilnCMS.Backups.Importer.run(dir)
      assert [_one_run] = runs()

      # Long changed (an old mtime), refused just now: kept for keep_days (14)
      # from the refusal. A stray to the plan, never a unit's member.
      File.touch!(kept, System.os_time(:second) - 40 * 86_400)
      {:ok, inventory} = Retention.scan(dir)
      assert [%{name: ^name}] = inventory.strays

      refute Enum.any?(Map.values(inventory.units), fn unit ->
               Enum.any?(unit.files, &(&1.name == name))
             end)

      now = System.os_time(:second)
      runs = Map.new(runs(), &{&1.stamp, &1})

      for {days, outcome} <- [{0, :keep}, {14, :keep}, {16, :delete}] do
        plan = Retention.plan(inventory, runs, Retention.Policy.legacy(14), now + days * 86_400)
        entries = Map.fetch!(plan, outcome)

        assert Enum.any?(entries, &(&1.kind == :stray and &1.files == [name])),
               "#{days} days on, the kept file should #{outcome}"
      end

      # The boundary, from the refusal stamp itself: `find -mtime +14` is at
      # least 15 whole days, so at exactly 15 days it stays and a second later
      # it goes.
      {:ok, %{refused_at: refused_at}} = Artifact.parse_refused_name(name)
      {:ok, at} = Artifact.parse_stamp(refused_at)
      day15 = DateTime.to_unix(at) + 15 * 86_400

      for {at_s, outcome} <- [{day15, :keep}, {day15 + 1, :delete}] do
        plan = Retention.plan(inventory, runs, Retention.Policy.legacy(14), at_s)
        assert Enum.any?(Map.fetch!(plan, outcome), &(&1.files == [name])), "#{at_s}: #{outcome}"
      end

      # And a real pass at that age removes it, and nothing of the backup.
      backup_files = File.ls!(Path.join(dir, "media")) -- [name]
      {:ok, inventory} = Retention.scan(dir)
      plan = Retention.plan(inventory, runs, Retention.Policy.legacy(14), now + 16 * 86_400)

      {deleted, _units, nil} =
        Retention.apply_plan(dir, %{plan | delete: Enum.filter(plan.delete, &(&1.kind == :stray))})

      assert deleted == [name]
      refute File.exists?(kept)
      assert File.ls!(Path.join(dir, "media")) |> Enum.sort() == Enum.sort(backup_files)
    end

    test "a refused file that can't be kept aside says so on the run, and Resume keeps it", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      rclone = stub_rclone(base, dir)
      media_dir = Path.join(dir, "media")
      on_exit(fn -> File.chmod(media_dir, 0o755) end)
      gate!(rclone.tamper)
      gate!(rclone.readonly)

      assert {:error, {:offsite, %{refused: [_]}}} = BackupChain.run()
      File.rm!(rclone.tamper)
      File.rm!(rclone.readonly)
      File.chmod!(media_dir, 0o755)

      assert [%{status: :failed} = failed] = runs()
      p2 = Path.join(media_dir, Artifact.part_name(failed.stamp, 2))
      assert File.read!(p2) =~ ~r/tampered\z/
      assert refused_files(p2) == []

      assert Enum.any?(
               failed.log,
               &(&1.step == "offsite" and
                   &1.message ==
                     "Couldn't keep the refused #{Path.basename(p2)} aside (permission denied); " <>
                       "it is still at #{p2}. Move it out of BACKUP_DIR before you Resume")
             )

      # The Resume keeps it before it rebuilds it.
      assert :ok = BackupChain.resume(failed.stamp)
      assert [kept] = refused_files(p2)
      assert File.read!(kept) =~ ~r/tampered\z/
      assert dump_count(tools) == 1
      assert [%{status: :succeeded}] = runs()
    end

    # Since #2218 every backup has a work directory, so a database-only one
    # resumes like any other.
    test "a database-only run that failed off-site resumes, reusing its dump", %{
      base: base,
      dir: dir
    } do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :media_dir, nil)
      )

      tools = stub_tools(base)
      rclone = stub_rclone(base, dir)
      gate!(rclone.fail)

      assert {:error, {:offsite, _}} = BackupChain.run()
      assert [%{status: :failed} = run] = runs()
      assert run.error =~ "Resume retries the off-site copy"
      assert {:ok, _} = Backups.resumable_run(run.stamp)

      File.rm!(rclone.fail)
      assert :ok = BackupChain.resume(run.stamp)
      assert dump_count(tools) == 1
      assert [%{status: :succeeded}] = runs()
      assert Manifest.read(dir).offsite == "r2:kiln"
    end
  end

  # -- refusals --------------------------------------------------------------

  describe "keeping a file aside under a lease that no longer holds (#2484)" do
    test "moves nothing and says :superseded", %{dir: dir} do
      path = Path.join([dir, "db", "kiln-db-20260101-000000.dump"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "evidence")
      stale = %{chain: Ecto.UUID.generate(), epoch: 0, job_id: -1}

      assert {:error, :superseded} = KilnCMS.Backups.Steps.set_aside(stale, path)
      assert File.read!(path) == "evidence"
      assert refused_files(path) == []
    end
  end

  describe "refusals" do
    @forged [
      "../../x",
      "../../20260101-000000",
      "20260101-000000/../../x",
      "20260101-000000\n",
      "2026010100000",
      "20261340-996199",
      "+0260101-000000",
      "",
      "/etc/passwd"
    ]

    test "a malformed or forged stamp is refused before any path is built or row read", %{
      dir: dir
    } do
      for bad <- @forged ++ [nil, 20_260_101, %{}, :stamp] do
        assert {:error, :invalid_stamp} = Backups.resumable_run(bad)
        assert {:error, :invalid_stamp} = Backups.enqueue(resume: bad)
        assert {:error, :invalid_stamp} = BackupChain.resume(bad)

        assert {:cancel, :invalid_stamp} =
                 Worker.perform(%Oban.Job{id: 1, args: %{"resume" => bad}})
      end

      # No fall-back to a fresh run, no Run, no manifest, no directories made.
      assert runs() == []
      refute File.exists?(Manifest.path(dir))
      refute File.exists?(dir)

      refute Enum.any?(
               KilnCMS.Repo.all(Oban.Job),
               &String.starts_with?(&1.worker, "KilnCMS.Backups.")
             )
    end

    test "WorkState.path/2 raises rather than build a path from a bad stamp" do
      for bad <- @forged do
        assert_raise ArgumentError, fn -> WorkState.path("/tmp/b", bad) end
      end
    end

    test "a stamp with no Run is refused", %{dir: dir} do
      File.mkdir_p!(WorkState.path(dir, "20260101-000000"))
      assert {:error, :no_such_run} = BackupChain.resume("20260101-000000")
      assert runs() == []
    end

    test "a succeeded run is refused and left alone", %{dir: dir} do
      run = open_run!(dir, "20260101-000000")
      Backups.finish_run!(run, %{}, actor: Backups.system())

      assert {:error, {:not_resumable, :succeeded}} =
               BackupChain.resume(run.stamp)

      assert {:error, {:not_resumable, :succeeded}} = Backups.enqueue(resume: run.stamp)
      assert %{status: :succeeded} = Backups.get_run!(run.id, actor: Backups.system())
    end

    test "a running run that is not stale is refused and left alone", %{dir: dir} do
      run = open_run!(dir, "20260101-000000")

      assert {:error, {:not_resumable, :running}} = BackupChain.resume(run.stamp)
      assert {:error, {:not_resumable, :running}} = Backups.enqueue(resume: run.stamp)

      untouched = Backups.get_run!(run.id, actor: Backups.system())
      assert untouched.status == :running
      assert untouched.log == run.log
    end

    test "a run that only LOOKS old (started long ago, written to just now) is not stale", %{
      dir: dir
    } do
      long_ago = DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)
      run = open_run!(dir, "20260101-000000", started_at: long_ago)

      assert {:error, {:not_resumable, :running}} = Backups.resumable_run(run.stamp)
    end

    test "a failed run whose state file is gone is refused and NOT re-opened", %{dir: dir} do
      run = open_run!(dir, "20260101-000000")
      File.rm!(WorkState.file(WorkState.path(dir, run.stamp)))
      Backups.fail_run!(run, %{error: "boom"}, actor: Backups.system())

      assert {:error, :no_state} = BackupChain.resume(run.stamp)
      assert {:error, :no_state} = Backups.enqueue(resume: run.stamp)
      assert %{status: :failed} = Backups.get_run!(run.id, actor: Backups.system())
    end

    test "an imported (cron-made) run is never resumed", %{dir: dir} do
      stamp = "20260101-000000"
      File.mkdir_p!(WorkState.path(dir, stamp))
      :ok = WorkState.write(WorkState.path(dir, stamp), WorkState.new(stamp))

      Backups.import_run!(%{stamp: stamp, trigger: "cron", status: :failed, error: "x"},
        actor: Backups.system()
      )

      assert {:error, {:not_resumable, :failed}} = Backups.resumable_run(stamp)
    end

    test "a revoked grant refuses the resume" do
      assert {:error, _} =
               Backups.with_actor(nil, fn -> Backups.resumable_run("20260101-000000") end)
    end

    # A failed run with a state file, ready to be resumed.
    defp open_run!(dir, stamp, opts \\ []) do
      run =
        Backups.start_run!(
          %{
            stamp: stamp,
            trigger: "manual",
            started_at: Keyword.get(opts, :started_at, DateTime.utc_now())
          },
          actor: Backups.system()
        )

      work = WorkState.path(dir, stamp)
      File.mkdir_p!(work)
      :ok = WorkState.write(work, WorkState.new(stamp))
      run
    end
  end

  # -- resumability, as the UI asks ------------------------------------------

  describe "run_resumable?/2 and work_state?/1" do
    test "failed in-app runs, and stale running ones, are resumable; the rest are not", %{
      dir: dir
    } do
      failed = dir |> open_run!("20260101-000001") |> fail!()
      running = open_run!(dir, "20260101-000002")
      done = dir |> open_run!("20260101-000003") |> finish!()

      quiet_at = DateTime.add(DateTime.utc_now(), -5 * 3600, :second)
      stale = dir |> open_run!("20260101-000004", started_at: quiet_at) |> backdate!(quiet_at)

      assert Backups.run_resumable?(failed)
      refute Backups.run_resumable?(running)
      refute Backups.run_resumable?(done)
      assert Backups.run_resumable?(Backups.get_run!(stale.id, actor: Backups.system()))

      assert Backups.work_state?("20260101-000001")
      refute Backups.work_state?("20260101-009999")
      refute Backups.work_state?("../../x")
    end

    defp fail!(run), do: Backups.fail_run!(run, %{error: "boom"}, actor: Backups.system())
    defp finish!(run), do: Backups.finish_run!(run, %{}, actor: Backups.system())
  end

  # -- the work-directory sweep ----------------------------------------------

  # -- #2538: the wait after a Cancel ----------------------------------------

  describe "resumable_run/3 right after a Cancel (#2538)" do
    setup %{dir: dir} do
      now = DateTime.utc_now()
      window = Backups.Heartbeat.settled_after_ms()

      at = fn offset_ms -> DateTime.add(now, -window + offset_ms, :millisecond) end

      seed = fn stamp, status, finished_at ->
        run =
          Ash.Seed.seed!(Backups.Run, %{stamp: stamp, status: status, finished_at: finished_at})

        work = WorkState.path(dir, stamp)
        File.mkdir_p!(work)
        :ok = WorkState.write(work, WorkState.new(stamp))
        run
      end

      %{now: now, at: at, seed: seed}
    end

    test "is refused until the window has passed, with the seconds left", %{
      now: now,
      at: at,
      seed: seed
    } do
      seed.("20260101-000001", :canceled, at.(1_000))
      seed.("20260101-000002", :canceled, at.(-1_000))
      seed.("20260101-000003", :canceled, at.(window_ms() - 1))

      assert {:error, {:canceled_recently, 1}} = Backups.resumable_run("20260101-000001", now)
      assert {:ok, _} = Backups.resumable_run("20260101-000002", now)

      assert {:error, {:canceled_recently, seconds}} =
               Backups.resumable_run("20260101-000003", now)

      assert seconds == div(window_ms(), 1000)
    end

    test "a run that just failed, or a canceled one with no finished_at, is not held back", %{
      now: now,
      seed: seed
    } do
      seed.("20260101-000004", :failed, now)
      seed.("20260101-000005", :canceled, nil)

      assert {:ok, _} = Backups.resumable_run("20260101-000004", now)
      assert {:ok, _} = Backups.resumable_run("20260101-000005", now)
    end

    defp window_ms, do: Backups.Heartbeat.settled_after_ms()
  end

  describe "a resume start inside the window (#2538)" do
    @describetag :pg_tools

    # A promoted or retried start (no request-path check) waits out what is
    # left of the window in the step, then resumes.
    test "waits, logs the wait on the run, and succeeds", %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp} = fail_at_part_3(dir, tools)
      window = Backups.Heartbeat.settled_after_ms()

      canceled_at = fn offset_ms ->
        at = DateTime.add(DateTime.utc_now(), -window + offset_ms, :millisecond)

        {1, _} =
          KilnCMS.Repo.update_all(
            from(r in "backup_runs", where: r.id == type(^failed.id, :binary_id)),
            set: [status: "canceled", finished_at: at]
          )
      end

      # Settled when requested; one second inside the window when it starts.
      canceled_at.(-1_000)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        canceled_at.(1_000)
        started = System.monotonic_time(:millisecond)
        BackupChain.drain()
        assert System.monotonic_time(:millisecond) - started >= 1_000
        assert :ok = BackupChain.settled(chain)
      end)

      assert [%{status: :succeeded} = run] = runs()
      assert Enum.any?(run.log, &(&1.message =~ ~r/\AWaited \d+ s after the Cancel/))
      assert dump_count(tools) == 1
    end
  end

  # -- #2539: where a resume runs, and a resume that can't --------------------

  describe "the run's backup directory (#2539)" do
    @describetag :pg_tools

    test "a fresh run records the directory its files are in", %{dir: dir} do
      assert :ok = BackupChain.run()
      assert {:ok, id} = DirId.current(dir)
      assert [%{status: :succeeded, dir_id: ^id}] = runs()
    end

    test "a start retried on another node records the retry's directory", %{dir: dir} do
      # The first attempt can't make the work directory, after opening the run.
      {:ok, first} = DirId.local(dir)
      blocker = Path.join(dir, ".work")
      File.write!(blocker, "")

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} = Backups.request([], Backups.system())
        assert %{failure: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
        assert [%{status: :running, dir_id: ^first}] = runs()

        # The retry: a directory with another id.
        File.rm!(blocker)
        second = Ash.UUID.generate()
        File.write!(DirId.path(dir), second <> "\n")

        BackupChain.drain()
        assert :ok = BackupChain.settled(chain)
        assert [%{status: :succeeded, dir_id: ^second}] = runs()
      end)
    end

    # B3: local files win over the recorded id when no live node reports it
    # (#2817: no heartbeat runs here), and the resume rebinds it.
    test "a directory with a new id that still has the files resumes there when no live node reports the old id",
         %{
           base: base,
           dir: dir
         } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp} = fail_at_part_3(dir, tools)
      assert {:ok, old} = DirId.current(dir)
      assert failed.dir_id == old

      new = Ash.UUID.generate()
      File.write!(DirId.path(dir), new <> "\n")

      assert :ok = BackupChain.resume(stamp)
      assert [%{status: :succeeded, dir_id: ^new}] = runs()
      assert dump_count(tools) == 1
    end

    test "a run with no directory id (from before #2539) resumes and gains one", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp} = fail_at_part_3(dir, tools)

      {1, _} =
        KilnCMS.Repo.update_all(
          from(r in "backup_runs", where: r.id == type(^failed.id, :binary_id)),
          set: [dir_id: nil]
        )

      assert :ok = BackupChain.resume(stamp)
      assert {:ok, id} = DirId.current(dir)
      assert [%{status: :succeeded, dir_id: ^id}] = runs()
    end

    test "on a node without the files the start waits, then runs where they are", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work} = fail_at_part_3(dir, tools)
      {:ok, id} = DirId.current(dir)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        # The start lands on a node with another backup directory.
        aside = Path.join(base, "work-aside")
        File.rename!(work, aside)
        File.write!(DirId.path(dir), Ash.UUID.generate() <> "\n")

        assert %{snoozed: 1} = BackupChain.drain(with_scheduled: false)
        assert [%{status: :failed}] = runs()
        assert %{step: :start} = Backups.in_flight()

        # The node with the files picks it up.
        File.rename!(aside, work)
        File.write!(DirId.path(dir), id <> "\n")

        BackupChain.drain()
        assert :ok = BackupChain.settled(chain)
      end)

      assert [%{status: :succeeded, dir_id: ^id}] = runs()
      assert dump_count(tools) == 1
    end

    # Critic amendment 1 and 2: requested while the files were there, then no
    # node with them ever picks it up. Every attempt spends its snooze budget;
    # the last one gives up.
    test "a resume no node with its files picks up is given up, visibly, and the waiter runs",
         %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp, work: work} = fail_at_part_3(dir, tools)
      {:ok, id} = DirId.current(dir)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        {:ok, %{status: :queued}} = Backups.request([trigger: "schedule"], Backups.system())

        File.rename!(work, Path.join(base, "work-aside"))
        File.write!(DirId.path(dir), Ash.UUID.generate() <> "\n")

        BackupChain.drain(with_scheduled: true)
        assert {:error, {:backup_dir_elsewhere, ^id}} = BackupChain.settled(chain)
      end)

      assert Backups.in_flight() == nil
      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert run.status == :failed
      assert run.error =~ ~r/\AResume refused: no server with its backup directory \(id #{id}\)/
      assert run.error =~ failed.error
      assert Backups.run_resumable?(run)

      # The queued request was promoted and ran.
      assert [%{trigger: "schedule", status: :succeeded}] =
               Enum.reject(runs(), &(&1.id == failed.id))
    end
  end

  # -- #2817: a copy of the files on another node ------------------------------

  describe "a resume with a copy of its files on another node (#2817)" do
    @describetag :pg_tools

    # Node B: a copy of A's backup directory with a `.kiln-dir-id` of its own
    # (`rsync --exclude .kiln-dir-id`). Both nodes beat.
    defp copy_to_b!(base, dir) do
      b = Path.join(base, "backups-b")
      File.cp_r!(dir, b)
      File.rm!(DirId.path(b))
      {:ok, b_id} = DirId.local(b)

      BackupCluster.tick_as(dir, "a@host")
      BackupCluster.tick_as(b, "b@host")
      {b, b_id}
    end

    defp start_job!(chain) do
      KilnCMS.Repo.one!(
        from(j in Oban.Job,
          where: fragment("?->>'chain' = ?", j.args, ^chain) and j.args["step"] == "start"
        )
      )
    end

    test "while the source host beats, the copy's node waits and the source resumes it", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)
      {:ok, a_id} = DirId.current(dir)
      {b, _b_id} = copy_to_b!(base, dir)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        # B fetches the start first: it snoozes, spending no attempt.
        assert %{snoozed: 1} =
                 BackupCluster.as_node(b, fn -> BackupChain.drain(with_scheduled: false) end)

        assert %{state: "scheduled", attempt: 0, meta: %{"snoozed" => 1}} = start_job!(chain)

        # A, whose directory the run records, resumes it.
        BackupChain.drain()
        assert :ok = BackupChain.settled(chain)
      end)

      assert [%{status: :succeeded, dir_id: ^a_id}] = runs()
      assert dump_count(tools) == 1
    end

    # #2845 (M1, resume): with the source's queue advertised, the copy's node
    # fetching first moves the start there, the same job, rather than
    # snoozing, and only the source runs it.
    test "while the source host runs its directory's queue, the copy's node moves the start " <>
           "there and the source resumes it",
         %{base: base, dir: dir} do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)
      {:ok, a_id} = DirId.current(dir)
      {b, _b_id} = copy_to_b!(base, dir)
      qa = BackupCluster.dir_queue(dir)
      a = BackupCluster.tick_as(dir, "a@host")
      BackupCluster.tick_as(dir, a)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        start = start_job!(chain)
        assert start.queue == "backup_steps"

        # B fetches it first: moved in place, no attempt spent.
        assert [%{snoozed: 1}] = BackupCluster.drain_as(b, ["backup_steps"])
        assert %{queue: ^qa, attempt: 0, meta: %{"snoozed" => 1}} = start_job!(chain)

        assert Backups.backup_lock!(actor: Backups.system()).step_job_id == start.id
        assert %{waiting_for: :files_server} = Backups.in_flight(details: true)

        # From here B never sees a step: they all go to A's queue.
        Enum.reduce_while(1..40, nil, fn _, _ ->
          assert [%{success: 0, snoozed: 0}] = BackupCluster.drain_as(b, ["backup_steps"])
          BackupCluster.drain_as(dir, ["backup_steps", qa])

          case BackupChain.settled(chain) do
            {:error, :unsettled} -> {:cont, nil}
            outcome -> {:halt, assert(outcome == :ok)}
          end
        end)

        for job <- BackupChain.step_jobs(chain: chain) do
          assert job.attempt == 1
          assert (job.meta["snoozed"] || 0) <= 1
        end
      end)

      assert [%{status: :succeeded, dir_id: ^a_id}] = runs()
      assert dump_count(tools) == 1
    end

    test "once the source host's beat is 181 s old, the copy resumes and the run is rebound", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp} = fail_at_part_3(dir, tools)
      {b, b_id} = copy_to_b!(base, dir)
      BackupCluster.backdate_beat!("a@host", 181)

      BackupCluster.as_node(b, fn ->
        BackupChain.listen(fn ->
          {:ok, %{status: :started, chain: chain}} =
            Backups.request([resume: stamp], Backups.system())

          BackupChain.drain()
          assert :ok = BackupChain.settled(chain)
        end)
      end)

      assert [%{status: :succeeded, dir_id: ^b_id}] = runs()
      assert dump_count(tools) == 1
    end

    # The source host is alive but its `.work` is gone: it takes the start
    # and refuses visibly, rather than the copy resuming.
    test "a live source host without the files refuses the resume, visibly", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp, work: work} = fail_at_part_3(dir, tools)
      {b, _b_id} = copy_to_b!(base, dir)
      File.rm_rf!(work)

      outcome =
        BackupChain.listen(fn ->
          {:ok, %{status: :started, chain: chain}} =
            BackupCluster.as_node(b, fn -> Backups.request([resume: stamp], Backups.system()) end)

          assert %{snoozed: 1} =
                   BackupCluster.as_node(b, fn -> BackupChain.drain(with_scheduled: false) end)

          BackupChain.drain()
          BackupChain.settled(chain)
        end)

      assert {:error, :no_state} = outcome

      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert run.status == :failed

      assert run.error ==
               "Resume refused: its work files (.work/#{stamp}/state.json) are not on the " <>
                 "server that picked it up\n" <> failed.error

      assert Backups.in_flight() == nil
      assert Backups.run_resumable?(run)
    end
  end

  describe "a resume refused after it was requested (#2539)" do
    @describetag :pg_tools

    # Requested while `state.json` is there (the request checks), then gone
    # before the start step reads it. The file is put back afterwards.
    defp refused_resume!(stamp, work) do
      state = File.read!(WorkState.file(work))

      outcome =
        BackupChain.listen(fn ->
          {:ok, %{status: :started, chain: chain}} =
            Backups.request([resume: stamp], Backups.system())

          File.rm!(WorkState.file(work))
          BackupChain.drain()
          BackupChain.settled(chain)
        end)

      File.write!(WorkState.file(work), state)
      outcome
    end

    test "missing work files: the run stays failed and says why, the lock is free", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp, work: work} = fail_at_part_3(dir, tools)

      assert {:error, :no_state} = refused_resume!(stamp, work)

      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert run.status == :failed

      assert run.error ==
               "Resume refused: its work files (.work/#{stamp}/state.json) are not on the " <>
                 "server that picked it up\n" <> failed.error

      assert %{level: :error, step: "resume"} = List.last(run.log)
      assert Backups.in_flight() == nil
      assert Backups.run_resumable?(run)
    end

    test "two refusals in a row: one refusal line, the original failure kept", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp, work: work} = fail_at_part_3(dir, tools)

      assert {:error, :no_state} = refused_resume!(stamp, work)
      assert {:error, :no_state} = refused_resume!(stamp, work)

      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert length(String.split(run.error, "Resume refused:")) == 2
      assert String.ends_with?(run.error, "\n" <> failed.error)

      # And the files still resume it.
      assert :ok = BackupChain.resume(stamp)
    end

    test "files gone after this chain re-opened the run: failed with the reason", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{stamp: stamp, work: work} = fail_at_part_3(dir, tools)

      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([resume: stamp], Backups.system())

        # The first attempt re-opens the run, then can't write its state.
        File.mkdir!(state_temp(work, 1))

        assert %{failure: 1} = BackupChain.drain(with_recursion: false, with_scheduled: false)
        assert [%{status: :running, chain_id: ^chain}] = runs()

        File.rm_rf!(work)
        BackupChain.drain()
        assert {:error, :no_state} = BackupChain.settled(chain)
      end)

      assert [run] = runs()
      assert run.status == :failed
      assert run.error =~ ~r/\AResume refused: its work files \(\.work\/#{stamp}\/state\.json\)/
      assert Backups.in_flight() == nil
    end

    # B5: the stale-running run is closed as failed, visibly, and stays resumable.
    test "a stale running run whose files are gone is failed with the refusal", %{
      base: base,
      dir: dir
    } do
      tools = stub_tools(base)
      %{run: failed, stamp: stamp, work: work} = fail_at_part_3(dir, tools)
      quiet = DateTime.add(DateTime.utc_now(), -5 * 3600, :second)

      {1, _} =
        KilnCMS.Repo.update_all(
          from(r in "backup_runs", where: r.id == type(^failed.id, :binary_id)),
          set: [
            status: "running",
            finished_at: nil,
            error: nil,
            started_at: quiet,
            updated_at: quiet
          ]
        )

      assert {:error, :no_state} = refused_resume!(stamp, work)

      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert run.status == :failed

      assert run.error ==
               "Resume refused: its work files (.work/#{stamp}/state.json) are not on the " <>
                 "server that picked it up\nInterrupted: the job was killed or the node stopped"

      assert Backups.run_resumable?(run)
    end

    test "a media-only run on a node with no media directory keeps its status, and says why",
         %{base: base} do
      tools = stub_tools(base)
      File.write!(tools.gate, "")
      assert {:error, _} = BackupChain.run("manual", components: [:media])
      File.rm!(tools.gate)
      assert [%{status: :failed, stamp: stamp, components: [:media]} = failed] = runs()

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :media_dir, nil)
      )

      assert {:error, :no_media_dir} = BackupChain.resume(stamp)

      run = Backups.get_run!(failed.id, actor: Backups.system())
      assert run.status == :failed

      assert run.error =~
               ~r/\AResume refused: it backs up only media, and the server that picked it up has no media directory\n/

      assert Backups.in_flight() == nil
    end
  end

  describe "Worker.sweep_work_dirs/2" do
    test "removes stamp-named work dirs older than three days, and only those", %{dir: dir} do
      old = work_dir!(dir, "20200101-000000", 4)
      recent = work_dir!(dir, "20200102-000000", 2)
      running_run = work_dir!(dir, "20200103-000000", 5)
      not_a_stamp = work_dir!(dir, "notes", 9)

      Backups.start_run!(%{stamp: "20200103-000000", trigger: "manual"}, actor: Backups.system())

      assert Worker.sweep_work_dirs(dir) == ["20200101-000000"]

      refute File.exists?(old)
      assert File.exists?(recent)
      assert File.exists?(running_run), "a running run's work dir is never swept"
      assert File.exists?(not_a_stamp), "only directories named like a stamp are touched"
    end

    test "an old work dir whose Run FAILED is swept (nothing is resuming it)", %{dir: dir} do
      path = work_dir!(dir, "20200104-000000", 4)

      run =
        Backups.start_run!(%{stamp: "20200104-000000", trigger: "manual"},
          actor: Backups.system()
        )

      Backups.fail_run!(run, %{error: "x"}, actor: Backups.system())

      assert Worker.sweep_work_dirs(dir) == ["20200104-000000"]
      refute File.exists?(path)
    end

    test "a lock row that can't be read keeps everything (when unsure, keep)", %{dir: dir} do
      stamp = "20200106-000000"
      path = work_dir!(dir, stamp, 9)

      # The lock holds this stamp, but the row doesn't load: `phase` is a
      # plain `:atom`, so a name with no atom fails the read. (Not `step`: a
      # `KnownAtom` since #2225, it loads an unknown name; see below.)
      KilnCMS.Repo.query!(
        "INSERT INTO backup_locks (name, chain_id, stamp, step, phase) " <>
          "VALUES ('backups', $1, $2, 'dump', $3)",
        [Ecto.UUID.dump!(Ash.UUID.generate()), stamp, "not_a_phase_#{System.unique_integer()}"]
      )

      assert {:error, _} = KilnCMS.Backups.Chain.fetch_held_stamp()
      assert Worker.sweep_work_dirs(dir) == []
      assert File.exists?(path)
    end

    test "a lock row whose step this release doesn't know still reads: its stamp is kept (#2225)",
         %{dir: dir} do
      stamp = "20200106-000000"
      path = work_dir!(dir, stamp, 9)

      KilnCMS.Repo.query!(
        "INSERT INTO backup_locks (name, chain_id, stamp, step) VALUES ('backups', $1, $2, $3)",
        [Ecto.UUID.dump!(Ash.UUID.generate()), stamp, "not_a_step_#{System.unique_integer()}"]
      )

      assert {:ok, ^stamp} = KilnCMS.Backups.Chain.fetch_held_stamp()
      assert Worker.sweep_work_dirs(dir) == []
      assert File.exists?(path)
    end

    test "a revoked grant keeps everything (when unsure, keep)", %{dir: dir} do
      path = work_dir!(dir, "20200105-000000", 9)

      assert Backups.with_actor(nil, fn -> Worker.sweep_work_dirs(dir) end) == []
      assert File.exists?(path)
    end

    # Files first, then the directory's own mtime last: creating state.json
    # bumps it.
    defp work_dir!(dir, name, days_old) do
      path = Path.join([dir, ".work", name])
      File.mkdir_p!(path)
      state = Path.join(path, "state.json")
      File.write!(state, "{}")
      old = System.os_time(:second) - days_old * 86_400
      File.touch!(state, old)
      File.touch!(path, old)
      path
    end
  end
end
