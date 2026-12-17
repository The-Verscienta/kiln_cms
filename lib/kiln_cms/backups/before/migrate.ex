defmodule KilnCMS.Backups.Before.Migrate do
  @moduledoc """
  The database backup `bin/migrate` takes before release migrations (#2228,
  ADR 0098), pinned by a `.keep` marker while they run.

  ## Why it is disk-only

  It runs under `bin/kiln_cms eval`, where only the Repo is started: no
  Oban, no backup heartbeat, no serving node. And the code is the new
  release's while the schema is still the old one, so reading any Ash resource
  (`backup_runs`, the lock) can fail on a column a pending migration adds.
  So nothing here touches Ash, a `KilnCMS.Backups` resource or Oban
  (`test/kiln_cms/backups/before_migrate_boundary_test.exs` walks the call
  graph to hold that). It writes what `scripts/backup.sh db` would: a
  `pg_dump` custom-format dump checked with `pg_restore --list`, its
  `.sha256` sidecar, and `manifest.json` (trigger `pre-migrate`). The
  Importer brings the set into History the next time an in-app backup runs.

  ## The boot sequence

    1. Not configured (`BACKUP_ENABLED=false`, `BACKUP_BEFORE_MIGRATE=false`):
       say so and migrate.
    2. Take a Postgres advisory lock (key `7739836656150734706`,
       the bytes of `kilnmigr`) on a connection of its own, polled with
       `pg_try_advisory_lock` until `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`,
       so servers booting together take one backup. It is held only while
       the backup is taken and pinned (and released in `after` on every
       exit); the migrations themselves are serialized by Ecto's own
       migration lock, so a server waiting here never waits out a long
       migration. It then finds the status file this one wrote and reuses
       its backup, or finds nothing pending.
    3. Nothing pending: migrate (nothing to back up). A database with no
       migration applied yet (a fresh install): migrate without one.
    4. With `BACKUP_DATABASE_URL` set, check it reaches the Repo's database
       (`current_database()`, `pg_postmaster_start_time()` and, when the
       role may read it, `pg_control_system()`'s `system_identifier`, read
       on the lock connection and through `psql` with that URL). With the
       identifier on both sides, it and the name decide (a streaming replica
       matches its primary); otherwise the name and start time do. A
       mismatch is a failure. Unset, the Repo's own URL is dumped.
    5. Reuse, in order: (a) the stamp `BACKUP_DIR/.kiln-pre-migrate.json`
       names, when its outcome is `running` or `failed`, it was written
       within the timeout, of the same database, the pending set now is a
       non-empty subset of the one it recorded, no version was applied that
       it didn't record, and the dump and sidecar are on disk (a restart
       loop, or a migration that failed part way, makes one backup); (b) the
       dump `manifest.json` names, when it is ok, verified, on disk at its
       recorded size, finished within `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES`,
       of the same database (when it records one), and, for an earlier
       pre-migrate set, taken for exactly these pending migrations. Neither
       is re-hashed. A `.keep` on the set that a backup hold (or anything
       else of Kiln's) owns, or that can't be read, can go while the
       migrations run. The set is used all the same, with a warning
       ("Whose `.keep`"), and no dump ever replaces it.
    6. Otherwise dump, under a claimed stamp (`.claims/<stamp>`, holding a
       `pre-migrate` marker file), after the free-space check.
    7. Pin it: create `db/kiln-<stamp>.keep` (`KilnCMS.Backups.Before.Keep`),
       only if none is there. One that was already there is never deleted,
       unless the status file reused in (a) records that this mechanism
       created it and it is still that file, untouched. Record the outcome
       `running`; when that fails, only a `.keep` this boot created goes.
    8. Release the lock and migrate. On success the outcome is `succeeded`
       and a `.keep` this mechanism created is deleted, if it is still that
       file, untouched. On a raise it is `failed`, the `.keep` stays (a
       recovery point until a later boot's migrations succeed, or an
       operator deletes it), and the error is re-raised.

  A failure blocks: one line naming the reason and the override, then
  `exit({:shutdown, 1})`, before any migration has run.

  ## Encrypted (#3824)

  With backup encryption configured (`KilnCMS.Backups.Crypt.Config`), the
  dump is sealed to every configured recipient after `pg_restore --list`
  and kept only as `kiln-db-<stamp>.dump.age` (`KilnCMS.Backups.Seal`): its
  plaintext partial is created 0600 before `pg_dump` starts and removed once
  sealed, the sidecar and manifest name the `.age` file and hash its
  ciphertext, and sealing counts against the same timeout as the dump.
  Configured but not usable here (no ML-KEM-768) is a failure, never a
  plaintext dump. Reuse (b) takes a recent set only when it matches: a
  plaintext dump once encryption is on is not reused, nor an encrypted one
  once it is off or to other keys. Reuse (a) takes the dump an earlier boot
  of this deploy made, whichever it is: it is the recovery point.

  ## A reused set is never replaced

  Once (a) or (b) picks a set, the boot uses that set, or fails as it would
  over a fresh dump's `.keep`. It never dumps the database instead, whatever
  versions are applied now. A version is recorded only once its migration
  has finished, and the advisory lock is released before the migrations run.
  So nothing here shows that the database is as it was when the set was
  made: a migration that isn't transactional can have failed part-way, or
  another server can be migrating right now. A dump taken then is no
  recovery point, so it must never take the place of one.

  (b) is no different. It can take a set that (a) turned down: a failed
  boot's, when its status is too old, names a database that can't be
  matched any more, or expected other versions, or an in-app backup's that
  a boot used and couldn't record. With no set picked, the boot takes one
  fresh dump.

  ## Whose `.keep`

  A Kiln-made `.keep` has one owner, and only an operator's (or our own) is
  relied on when a set is reused. An operator's keeps what it always meant:
  the set is reused, and the file stays. The set can lose its pin while the
  migrations run when the `.keep` on it is:

    * a hold's, an unknown one of Kiln's, or one that can't be read;
    * under (b), a pre-migrate one, since nothing there says which boot made
      it. It is never ours to delete. The one that made it may still do so.

  The set is used all the same, with no `.keep` of ours recorded
  (`pinned_by_us: false`) and a warning that says how to pin it. A hold's
  own `.keep` stays while the status file names the set and isn't done with
  it, or can't be read (`KilnCMS.Backups.Before.Holds`, "The end"). So it can
  go between this boot's look at it and its write of the status, and once a
  later boot has recorded another set, reused or new.

  ## Without hard links

  On a filesystem without them, a `.keep` can only be made by an exclusive
  create (`Keep.create/2`), which a crash can leave empty. So there an empty
  file on a reused set may be one, not an operator's, and is handled as
  above. With hard links it is taken for an operator's `touch`. A fresh dump and a reused set both fall back to that create when
  the link fails, or the temporary file it needs can't be made, with the
  same token. One made so is ours like any other, and so is one whose link
  was made although it was reported failed, or taken, if it can be seen
  before the boot goes on. When something else is there by then, it is never
  overwritten, and on a reused set it is judged as above.
  A `.keep` that can't be made, or can't be identified once made, blocks
  the boot, as it does with hard links.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Before, Checksum, Command, Manifest, Preflight, Seal}
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig

  @lock_key 7_739_836_656_150_734_706
  @status ".kiln-pre-migrate.json"
  @marker "pre-migrate"
  @touch_ms 5 * 60_000
  @poll_ms 1_000

  @typedoc "Seams for tests; `bin/migrate` passes none."
  @type opts :: [
          migrations: (module() -> [{:up | :down, integer(), String.t()}]),
          runner: (module() -> term()),
          now: DateTime.t(),
          shell: (String.t() -> term()),
          backup: boolean(),
          database_url: String.t() | nil,
          root: Path.t()
        ]

  @doc """
  Run the pending migrations of `repo` (the boot sequence in the moduledoc).
  Returns what the runner returned; exits `{:shutdown, 1}` when the backup
  failed and nothing overrides it.
  """
  @spec run(module(), opts()) :: term()
  def run(repo, opts \\ []) do
    runner = Keyword.get(opts, :runner, &Ecto.Migrator.run(&1, :up, all: true))
    shell = Keyword.get(opts, :shell, &IO.puts/1)

    if Keyword.get(opts, :backup, true) == false do
      runner.(repo)
    else
      warn_override(shell)
      unless_skipped(repo, runner, shell, opts)
    end
  end

  defp unless_skipped(repo, runner, shell, opts) do
    case Before.skip_reason(:migrate) do
      nil ->
        then = locked(repo, shell, &backup_and_migrate(repo, &1, runner, shell, opts))
        then.()

      reason ->
        shell.("Pre-migrate backup: skipped. " <> Before.describe_for_operator(reason))
        runner.(repo)
    end
  end

  defp warn_override(shell) do
    case Before.allow_failure() do
      [] ->
        :ok

      ops ->
        shell.(
          "WARNING: BACKUP_BEFORE_ALLOW_FAILURE is set (#{Enum.map_join(ops, ", ", &to_string/1)}): " <>
            "a failed backup before these operations does not stop them."
        )
    end
  end

  # Under the lock: decides, and takes and pins the backup. Returns what to
  # run once the lock is released (the migrations, or nothing more).
  defp backup_and_migrate(repo, lock, runner, shell, opts) do
    migrations = Keyword.get(opts, :migrations, &Ecto.Migrator.migrations/1).(repo)
    pending = for {:down, version, _name} <- migrations, do: version
    applied = for {:up, version, _name} <- migrations, do: version

    cond do
      pending == [] ->
        shell.("Pre-migrate backup: no pending migrations, none taken.")
        fn -> runner.(repo) end

      applied == [] ->
        shell.("Pre-migrate backup: a new database (no migration applied yet), none taken.")
        fn -> runner.(repo) end

      true ->
        override = Backups.backup_database_url()

        ctx = %{
          dir: Backups.dir(),
          pending: pending,
          applied: applied,
          now: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0),
          shell: shell,
          root: Keyword.get(opts, :root, "/"),
          override?: override != nil,
          url: override || Keyword.get_lazy(opts, :database_url, &Backups.repo_database_url/0),
          conn: lock.conn,
          identity: nil,
          encryption: nil
        }

        :migrate
        |> Before.before(fn -> take_locked(lock.result, ctx) end)
        |> settled(repo, runner, ctx)
    end
  end

  defp take_locked(:ok, ctx), do: take(ctx)
  defp take_locked({:error, _} = error, _ctx), do: error

  defp settled({:ok, %{stamp: _} = taken}, repo, runner, ctx),
    do: fn -> migrate_pinned(repo, runner, taken, ctx) end

  defp settled({:ok, {:skipped, reason}}, repo, runner, ctx) do
    ctx.shell.("Pre-migrate backup: skipped. " <> Before.describe_for_operator(reason))
    fn -> runner.(repo) end
  end

  defp settled({:ok, {:overridden, reason}}, repo, runner, ctx) do
    ctx.shell.(
      "WARNING: Pre-migrate backup FAILED: " <>
        Before.describe_for_operator(reason) <>
        " BACKUP_BEFORE_ALLOW_FAILURE covers migrate, so the migrations run with no backup."
    )

    tool_output(ctx.shell, reason)
    fn -> runner.(repo) end
  end

  defp settled({:error, reason}, _repo, _runner, ctx) do
    ctx.shell.(
      "Pre-migrate backup FAILED: " <>
        Before.describe_for_operator(reason) <>
        " No migration has run. Fix the cause and deploy again; to migrate without a " <>
        "backup, set BACKUP_BEFORE_ALLOW_FAILURE=migrate (or BACKUP_BEFORE_MIGRATE=false)."
    )

    tool_output(ctx.shell, reason)
    exit({:shutdown, 1})
  end

  # What the tool said (already redacted by `Command`), on a line of its own:
  # `Before.describe/1` keeps paths out of its sentence, and this is for the
  # operator reading the deploy log.
  defp tool_output(shell, {:exit_status, tool, _status, output}) when is_binary(output) do
    case String.trim(output) do
      "" -> :ok
      said -> shell.("  #{tool} said: #{said}")
    end
  end

  defp tool_output(_shell, _reason), do: :ok

  ## Migrating with the backup pinned

  defp migrate_pinned(repo, runner, taken, ctx) do
    result = run_migrations(repo, runner, taken, ctx)
    finish(ctx, taken, "succeeded")

    case release_keep(taken) do
      :released ->
        ctx.shell.(
          "Pre-migrate backup #{taken.stamp}: migrations applied; its .keep is released."
        )

      :gone ->
        ctx.shell.(
          "Pre-migrate backup #{taken.stamp}: migrations applied; its .keep is already released."
        )

      :kept ->
        ctx.shell.("Pre-migrate backup #{taken.stamp}: migrations applied; " <> kept(taken))
    end

    result
  end

  defp kept(%{unpinned: nil, stamp: stamp}) do
    "its .keep was not made by this mechanism, or was replaced, and stays (delete " <>
      "BACKUP_DIR/db/kiln-#{stamp}.keep to release it, once no backup hold needs it)."
  end

  defp kept(_unpinned), do: "it had no .keep of this mechanism's, so there is none to release."

  defp run_migrations(repo, runner, taken, ctx) do
    runner.(repo)
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      finish(ctx, taken, "failed")

      ctx.shell.(
        "Migrations FAILED. The database as it was before them is backup #{taken.stamp}: " <>
          "BACKUP_DIR/db/#{taken.name}, " <>
          pinned_note(taken) <>
          "delete the .keep to release it once neither a restore nor a backup hold needs " <>
          "it (the Backups page shows the holds)."
      )

      :erlang.raise(kind, reason, stacktrace)
  end

  defp pinned_note(%{unpinned: nil, stamp: stamp}),
    do: "kept by BACKUP_DIR/db/kiln-#{stamp}.keep. " <> restore_note()

  defp pinned_note(%{stamp: stamp, unpinned: why}) do
    "but this mechanism has no .keep on it. Run " <>
      pin_note(stamp, why) <> " now, or it can be pruned. " <> restore_note()
  end

  defp restore_note,
    do:
      "Restore it with RESTORE_KEEP_ADMIN=<an admin's email> scripts/restore.sh db, or " <>
        "RESTORE_KEEP_ACCOUNTS=1 for a routine rollback (docs/backups.md, \"Restore runbook\"); "

  # Either makes an operator's `.keep`, or makes the one there the
  # operator's (if the app can read it): Kiln then never deletes it. A
  # hold's keeps its token, which a claim that hasn't finished still looks
  # for. `touch` says nothing on one with a bare or unknown token, or on an
  # empty one without hard links, so those get text of their own.
  defp pin_note(stamp, {:kiln, :hold}), do: "`touch BACKUP_DIR/db/kiln-#{stamp}.keep`"
  defp pin_note(stamp, _why), do: "`echo keep > BACKUP_DIR/db/kiln-#{stamp}.keep`"

  defp finish(ctx, taken, outcome) do
    case write_status(ctx, %{taken | outcome: outcome}) do
      :ok ->
        :ok

      {:error, posix} ->
        ctx.shell.(
          "WARNING: could not record the pre-migrate outcome in BACKUP_DIR " <>
            "(#{format(posix)})."
        )
    end
  end

  # Only a `.keep` this mechanism created, and only while it is still that
  # file: one an operator swapped in (a directory, another file) stays
  # (`Keep.release/1`).
  defp release_keep(taken), do: Keep.release(taken)

  ## The advisory lock

  # A connection of its own, not a checkout from the Repo's pool: the
  # migrator takes its own lock on that pool, and a checkout held across it
  # could leave it waiting on us.
  defp locked(repo, shell, fun) do
    config =
      repo.config()
      |> Keyword.drop([:pool, :pool_size, :name, :telemetry_prefix])
      |> Keyword.merge(pool_size: 1, queue_target: 5_000, queue_interval: 5_000)

    {:ok, conn} = Postgrex.start_link(config)

    try do
      fun.(%{conn: conn, result: acquire(conn, shell)})
    after
      # Before the migrations run: they are serialized by Ecto's own lock.
      _ = Postgrex.query(conn, "SELECT pg_advisory_unlock($1)", [@lock_key])
      GenServer.stop(conn)
    end
  end

  defp acquire(conn, shell) do
    timeout = Before.migrate_timeout_ms()
    poll(conn, shell, System.monotonic_time(:millisecond) + timeout, timeout, false)
  end

  defp poll(conn, shell, deadline, timeout, said?) do
    case Postgrex.query(conn, "SELECT pg_try_advisory_lock($1)", [@lock_key]) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      {:ok, %{rows: [[false]]}} ->
        unless said?,
          do: shell.("Pre-migrate backup: waiting for another server's to finish.")

        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:lock_wait, timeout}}
        else
          Process.sleep(config(:migrate_lock_poll_ms, @poll_ms))
          poll(conn, shell, deadline, timeout, true)
        end

      {:error, error} ->
        raise error
    end
  end

  ## Taking (or reusing) the backup

  defp take(ctx) do
    with {:ok, encryption} <- encryption(),
         ctx = %{ctx | encryption: encryption},
         :ok <- ensure_dirs(ctx.dir),
         :ok <- warn_ephemeral(ctx),
         :ok <- sweep_stale_claims(ctx.dir),
         {:ok, identity} <- repo_identity(ctx.conn),
         ctx = %{ctx | identity: identity},
         :ok <- check_override(ctx),
         {:ok, pinned} <- reuse_or_dump(ctx) do
      pinned
      |> Map.merge(%{outcome: "running", identity_db: identity})
      |> record_running(ctx)
    end
  end

  # Read once, before anything is written: configured but not usable here
  # fails the backup (and so the boot), it never falls back to plaintext.
  defp encryption do
    case CryptConfig.decision() do
      :off -> {:ok, nil}
      {:ok, decision} -> {:ok, decision}
      {:error, _reason} = error -> error
    end
  end

  defp record_running(taken, ctx) do
    case write_status(ctx, taken) do
      :ok ->
        announce(ctx, taken)
        {:ok, taken}

      {:error, posix} ->
        # Only a marker this call created: a reused set's own may be a
        # failed migration's recovery point, which the status on disk still
        # names.
        if taken.created?, do: release_keep(taken)
        {:error, {:file, "the pre-migrate status file in BACKUP_DIR", posix}}
    end
  end

  defp announce(ctx, taken) do
    how =
      case taken.reused do
        nil -> "took"
        :restart -> "reusing (from an earlier boot of this deploy)"
        :recent -> "reusing (finished within BACKUP_BEFORE_MIGRATE_REUSE_MINUTES)"
      end

    keep =
      cond do
        taken.pinned_by_us ->
          "pinned by db/kiln-#{taken.stamp}.keep"

        taken.unpinned ->
          "with no .keep of this mechanism's"

        true ->
          "already pinned by db/kiln-#{taken.stamp}.keep, which is not this mechanism's and stays"
      end

    ctx.shell.("Pre-migrate backup: #{how} #{taken.stamp} in BACKUP_DIR, #{keep}.")

    if taken.unpinned do
      ctx.shell.(
        "WARNING: nothing this mechanism owns keeps backup #{taken.stamp} from being " <>
          "pruned: #{why(taken.unpinned)}. To pin it yourself, run #{pin_note(taken.stamp, taken.unpinned)}."
      )
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp ensure_dirs(dir) do
    db = Path.join(dir, "db")

    with :ok <- private_dir(dir, "BACKUP_DIR"),
         :ok <- private_dir(db, "db/ in BACKUP_DIR") do
      private_dir(Path.join(dir, ".claims"), ".claims/ in BACKUP_DIR")
    end
  end

  # Made 0700 when this creates it (a dump is the whole database); an
  # existing directory is left as the operator set it.
  # sobelow_skip ["Traversal.FileModule"]
  defp private_dir(path, what) do
    if File.dir?(path) do
      :ok
    else
      with :ok <- File.mkdir_p(path), :ok <- File.chmod(path, 0o700) do
        :ok
      else
        {:error, posix} -> {:error, {:file, what, posix}}
      end
    end
  end

  # A `BACKUP_DIR` on the same device as `/` is, in a container, the image's
  # own writable layer: a redeploy or restart discards it with the backup.
  defp warn_ephemeral(ctx) do
    with {:ok, %{major_device: major, minor_device: minor}} <- File.stat(ctx.dir),
         {:ok, %{major_device: ^major, minor_device: ^minor}} <- File.stat(ctx.root) do
      ctx.shell.(
        "WARNING: BACKUP_DIR is on the same file system as /. In a container (Fly, Render, " <>
          "a plain docker run) that is the image's own layer, and this backup is lost at the " <>
          "next restart or deploy. Mount a volume at BACKUP_DIR, or set " <>
          "BACKUP_BEFORE_MIGRATE=false."
      )
    end

    :ok
  end

  defp reuse_or_dump(ctx) do
    case reuse_restart(ctx) || reuse_recent(ctx) do
      nil -> dump_and_pin(ctx)
      set -> reuse(set, ctx)
    end
  end

  defp dump_and_pin(ctx) do
    with {:ok, set} <- dump(ctx), do: pin_dump(set, Keep.path(ctx.dir, set.stamp))
  end

  # A picked set is used, or the boot fails: no dump may take its place ("A
  # reused set is never replaced").
  defp reuse(set, ctx) do
    with {:refused, why} <- pin_reused(set, Keep.path(ctx.dir, set.stamp)) do
      ctx.shell.(
        "WARNING: Pre-migrate backup #{set.stamp} can't be pinned: #{why(why)}. A migration " <>
          "may have changed the database since, so no new backup replaces it, and it stays " <>
          "the one to restore."
      )

      {:ok, not_ours(set, why)}
    end
  end

  defp why({:kiln, :hold}),
    do: "a backup hold for an editor operation owns its .keep, and can remove it"

  defp why({:kiln, :pre_migrate}),
    do: "its .keep is a pre-migrate backup's, and the boot that made it can remove it"

  defp why({:kiln, :unknown}), do: "its .keep was made by a version of Kiln this one doesn't know"
  defp why({:unreadable, posix}), do: "its .keep can't be read (#{format(posix)})"
  defp why(:unstable), do: "its .keep keeps changing"

  defp why(:maybe_unfinished) do
    "its .keep is empty, and BACKUP_DIR has no hard links, so it may be one a stopped boot " <>
      "didn't finish writing"
  end

  # (a) An earlier boot of this deploy that got as far as pinning: written
  # within the timeout, of this database, with nothing applied since that it
  # didn't expect. A status older than that (a release rolled back for a
  # week, then deployed again) is ignored, and a fresh dump taken.
  defp reuse_restart(ctx) do
    with {:ok, %{"stamp" => stamp, "pending" => recorded, "outcome" => outcome} = status}
         when outcome in ["running", "failed"] and is_list(recorded) <- read_status(ctx.dir),
         true <- valid_stamp?(stamp),
         true <- recent_status?(status),
         true <- same_database?(status["database"], ctx.identity),
         true <- MapSet.subset?(MapSet.new(ctx.pending), MapSet.new(recorded)),
         true <- expected_applied?(status["applied"], recorded, ctx.applied),
         {:ok, name} <- restart_dump(ctx.dir, stamp),
         true <- regular?(sidecar_path(ctx.dir, stamp)) do
      %{
        stamp: stamp,
        name: name,
        pending: recorded,
        applied: status["applied"],
        reused: :restart,
        recorded_keep: recorded_keep(status)
      }
    else
      _other -> nil
    end
  end

  # The dump an earlier boot of this deploy made under `stamp`: plaintext or
  # encrypted (#3824), whichever it wrote, and only one of them.
  defp restart_dump(dir, stamp) do
    case Enum.filter([nil, :age], &regular?(dump_path(dir, stamp, &1))) do
      [variant] -> {:ok, Path.basename(dump_path(dir, stamp, variant))}
      _none_or_both -> :none
    end
  end

  defp recent_status?(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      # Wall clock, not `ctx.now` (a test seam for the stamp), as `at` is.
      # A minute of slack for clocks that differ between servers.
      {:ok, at, _offset} ->
        age = DateTime.diff(DateTime.utc_now(), at, :second)
        age >= -60 and age * 1000 <= Before.migrate_timeout_ms()

      _invalid ->
        false
    end
  end

  defp recent_status?(_status), do: false

  # Every version applied now was applied when the status was written, or
  # one of the pending it recorded (a migration that ran before one failed).
  defp expected_applied?(before, pending, applied) when is_list(before) do
    MapSet.subset?(MapSet.new(applied), MapSet.new(before ++ pending))
  end

  defp expected_applied?(_before, _pending, _applied), do: false

  # `keep_mtime` is missing from a status written before tokens named their
  # owner, or by an earlier release after a rollback (`Keep.ours?/3`).
  defp recorded_keep(%{"pinned_by_us" => true, "keep" => [_, _, _, token] = identity} = status)
       when is_binary(token) do
    mtime = status["keep_mtime"]
    %{identity: identity, mtime: if(is_integer(mtime), do: mtime)}
  end

  defp recorded_keep(_status), do: nil

  # (b) A verified dump finished within the reuse window (`bin/backup run
  # --wait` right before the deploy). Measured from its finish, not its
  # stamp: a large dump finishes long after the second it is named for.
  # sobelow_skip ["Traversal.FileModule"]
  defp reuse_recent(ctx) do
    minutes = Before.migrate_reuse_minutes()

    with true <- minutes > 0,
         %Manifest{ok: true} = manifest <- Manifest.read(ctx.dir),
         [%{path: "db/" <> name, bytes: bytes, verified: true} = entry] <-
           Enum.filter(manifest.artifacts, &(&1.kind == "db")),
         {:ok, %{kind: :db, stamp: stamp, partial?: false, encrypted?: encrypted?}} <-
           Artifact.parse_file(name),
         # Encrypted as this boot would encrypt it, to the same keys (#3824),
         # or plaintext with encryption off.
         true <- same_encryption?(encrypted?, entry, ctx.encryption),
         {:ok, %File.Stat{type: :regular, size: ^bytes, mtime: mtime}} <-
           File.lstat(Path.join([ctx.dir, "db", name]), time: :posix),
         true <- regular?(sidecar_path(ctx.dir, stamp)),
         finished = manifest.finished_at || DateTime.from_unix!(mtime),
         age = DateTime.diff(ctx.now, finished, :second),
         true <- age >= 0 and age <= minutes * 60,
         true <- manifest_database?(manifest, ctx),
         true <- same_pending?(manifest, stamp, ctx) do
      %{stamp: stamp, name: name, pending: ctx.pending, applied: ctx.applied, reused: :recent}
    else
      _other -> nil
    end
  end

  defp same_encryption?(false, _entry, nil), do: true

  defp same_encryption?(true, entry, %{key_ids: ids}),
    do: Enum.sort(Map.get(entry, :key_ids) || []) == Enum.sort(ids)

  defp same_encryption?(_encrypted?, _entry, _encryption), do: false

  # A manifest that records its database must name this one. One that
  # doesn't (an in-app `bin/backup run --wait`, a cron run) dumped
  # `BACKUP_DATABASE_URL` or the Repo's URL, and `check_override/1` has
  # already held the first to the Repo's database.
  defp manifest_database?(%Manifest{database: nil}, _ctx), do: true

  defp manifest_database?(%Manifest{database: database}, ctx),
    do: same_database?(database, ctx.identity)

  # An earlier pre-migrate set was taken for one set of migrations: reuse it
  # only for exactly that set.
  defp same_pending?(%Manifest{trigger: "pre-migrate"}, stamp, ctx) do
    case read_status(ctx.dir) do
      {:ok, %{"stamp" => ^stamp, "pending" => recorded}} when is_list(recorded) ->
        MapSet.equal?(MapSet.new(recorded), MapSet.new(ctx.pending))

      _other ->
        false
    end
  end

  defp same_pending?(_manifest, _stamp, _ctx), do: true

  ## Which database

  @identity_sql "SELECT current_database() || '|' || " <>
                  "extract(epoch FROM pg_postmaster_start_time())::text"
  @system_identifier_sql "SELECT system_identifier::text FROM pg_control_system()"

  # The database the Repo connects to, read on the lock connection.
  # `system_identifier` needs `pg_control_system()`, which a role may be
  # refused; then it is `nil` and only the other two are compared.
  defp repo_identity(conn) do
    case Postgrex.query(conn, @identity_sql, []) do
      {:ok, %{rows: [[line]]}} ->
        sid =
          case Postgrex.query(conn, @system_identifier_sql, []) do
            {:ok, %{rows: [[sid]]}} -> sid
            _refused -> nil
          end

        identity(line, sid)

      {:error, error} ->
        raise error
    end
  end

  # With `BACKUP_DATABASE_URL` set, the same three read through `psql` with
  # it, as `pg_dump` would connect (`Backups.pg_connection/1`: the password
  # in the environment, the TLS settings the app follows).
  defp check_override(%{override?: false}), do: :ok

  defp check_override(ctx) do
    with :ok <- psql_available(),
         {:ok, {url, env}} <- connection(ctx.url),
         {:ok, line} <- psql(@identity_sql, url, env),
         {:ok, theirs} <- identity(line, psql_system_identifier(url, env)) do
      cond do
        same_database?(theirs, ctx.identity) -> :ok
        unconfirmed?(theirs, ctx.identity) -> {:error, :database_unconfirmed}
        true -> {:error, :database_mismatch}
      end
    end
  end

  # The same name, but no identifier on one side to compare and the start
  # times differ: a replica, most likely, which can't be told from another
  # cluster without `pg_control_system()`.
  defp unconfirmed?(%{"name" => name} = theirs, %{"name" => name} = ours),
    do: not (is_binary(theirs["system_identifier"]) and is_binary(ours["system_identifier"]))

  defp unconfirmed?(_theirs, _ours), do: false

  # `nil` when the role may not call `pg_control_system()`.
  defp psql_system_identifier(url, env) do
    case psql(@system_identifier_sql, url, env) do
      {:ok, sid} -> sid
      {:error, _refused} -> nil
    end
  end

  defp psql_available do
    if System.find_executable("psql"), do: :ok, else: {:error, {:enoent_tool, "psql"}}
  end

  defp psql(sql, url, env) do
    args = ["--no-password", "-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1", "-c", sql, url]

    case Command.output("psql", args, env, timeout: 60_000) do
      {:ok, output} -> {:ok, String.trim(output)}
      {:error, {"psql", :enoent}} -> {:error, {:enoent_tool, "psql"}}
      {:error, _} = error -> error
    end
  end

  defp identity(line, sid) do
    case String.split(line, "|") do
      [name, start] when name != "" and start != "" ->
        {:ok,
         %{
           "name" => name,
           "postmaster_start" => start,
           "system_identifier" => if(is_binary(sid) and sid =~ ~r/\A\d+\z/, do: sid)
         }}

      _other ->
        {:error, {:identity, :unreadable}}
    end
  end

  # The same database: the same name in the same cluster. With
  # `system_identifier` readable on both sides, that and the name decide,
  # and the start time is ignored: a physical streaming replica shares its
  # primary's identifier but started at its own time, and a dump from it is
  # a backup of the same database. Only when either side can't read the
  # identifier does the start time stand in for it, and then a replica does
  # not match.
  defp same_database?(%{"name" => name} = recorded, %{"name" => name} = current) do
    case {recorded["system_identifier"], current["system_identifier"]} do
      {a, b} when is_binary(a) and is_binary(b) ->
        a == b

      _either_unknown ->
        is_binary(recorded["postmaster_start"]) and
          recorded["postmaster_start"] == current["postmaster_start"]
    end
  end

  defp same_database?(_recorded, _current), do: false

  ## The dump

  defp dump(ctx) do
    with :ok <- available(ctx.url),
         {:ok, {url, env}} <- connection(ctx.url),
         {:ok, stamp, claim} <- claim_stamp(ctx.dir, ctx.now) do
      try do
        dump_claimed(ctx, stamp, claim, url, env)
      after
        release_claim(claim)
      end
    end
  end

  defp available(url) do
    cond do
      is_nil(url) -> {:error, :no_database_url}
      is_nil(System.find_executable("pg_dump")) -> {:error, :no_pg_dump}
      is_nil(System.find_executable("pg_restore")) -> {:error, :no_pg_restore}
      true -> :ok
    end
  end

  defp connection(url) do
    case Backups.pg_connection(url) do
      {:ok, _} = ok -> ok
      {:error, refusal} -> {:error, {:refused, refusal}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp dump_claimed(ctx, stamp, claim, url, env) do
    target = dump_path(ctx.dir, stamp, nil)
    tmp = Artifact.partial_name(target, nil)
    sealed_tmp = Artifact.partial_name(dump_path(ctx.dir, stamp, :age), nil)
    deadline = System.monotonic_time(:millisecond) + Before.migrate_timeout_ms()
    started = DateTime.utc_now()
    toucher = start_toucher([tmp, sealed_tmp, Path.join(claim, @marker)])

    try do
      with :ok <- preflight(ctx, stamp),
           :ok <- file(Seal.create_private(tmp), "the dump in BACKUP_DIR"),
           :ok <-
             tool(
               Command.cmd(
                 "pg_dump",
                 [
                   "--no-password",
                   "--format=custom",
                   "--no-owner",
                   "--no-privileges",
                   "--lock-wait-timeout=#{Backups.lock_wait_ms()}",
                   "--file=#{tmp}",
                   url
                 ],
                 env,
                 timeout: remaining(deadline)
               )
             ),
           :ok <-
             tool(Command.cmd("pg_restore", ["--list", tmp], [], timeout: remaining(deadline))),
           :ok <- file(File.chmod(tmp, 0o600), "the dump in BACKUP_DIR"),
           {:ok, written} <- written(tmp, target, ctx.encryption, deadline),
           :ok <- file(File.rename(written.partial, written.final), "the dump in BACKUP_DIR"),
           name = Path.basename(written.final),
           :ok <- sidecar(ctx.dir, stamp, name, written.sha256, written.final) do
        write_manifest(ctx, stamp, name, written.sha256, written.bytes, started)

        {:ok,
         %{stamp: stamp, name: name, pending: ctx.pending, applied: ctx.applied, reused: nil}}
      else
        error ->
          File.rm(tmp)
          File.rm(sealed_tmp)
          error
      end
    after
      stop_toucher(toucher)
    end
  end

  # The file to rename into place: the listed dump, hashed, or (#3824) its
  # age file (`Seal.seal/4`, which removes the plaintext). Sealing runs within
  # what is left of the timeout; one that runs past it is stopped, and the
  # caller removes both partials.
  defp written(tmp, target, nil, _deadline) do
    with {:ok, sha256, bytes} <- file(Checksum.file(tmp), "the dump in BACKUP_DIR"),
         do: {:ok, %{partial: tmp, final: target, sha256: sha256, bytes: bytes}}
  end

  defp written(tmp, target, encryption, deadline) do
    # The task is linked: a raise in it would kill this process before the
    # caller's cleanup runs and leave the plaintext partial. So it always
    # returns a result instead.
    task =
      Task.async(fn ->
        try do
          Seal.seal(tmp, target, nil, encryption)
        rescue
          _error -> {:error, {:seal, Path.basename(target), :write_failed}}
        catch
          _kind, _reason -> {:error, {:seal, Path.basename(target), :write_failed}}
        end
      end)

    case Task.yield(task, remaining(deadline)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, _reason} -> {:error, {:seal, Path.basename(target), :write_failed}}
      nil -> {:error, :seal_timeout}
    end
  end

  # A dump with no sidecar is not one a restore can check: don't leave it.
  # sobelow_skip ["Traversal.FileModule"]
  defp sidecar(dir, stamp, name, sha256, target) do
    case Checksum.write_sidecar(sidecar_path(dir, stamp), [{name, sha256}]) do
      :ok ->
        :ok

      {:error, posix} ->
        File.rm(target)
        {:error, {:file, "the dump's checksum in BACKUP_DIR", posix}}
    end
  end

  defp tool(:ok), do: :ok
  defp tool({:error, {executable, :enoent}}), do: {:error, {:enoent_tool, executable}}
  defp tool({:error, _} = error), do: error

  defp file(:ok, _what), do: :ok
  defp file({:ok, _, _} = ok, _what), do: ok
  defp file({:error, posix}, what), do: {:error, {:file, what, posix}}

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  # The newest earlier dump's size (`Preflight.dump_estimate/2`), and only
  # with none the tables' heap and TOAST (`table_bytes/1`): no indexes, which
  # a dump leaves out, so it overstates a compressed dump far less than
  # `pg_database_size()` would.
  defp preflight(ctx, stamp) do
    db = Path.join(ctx.dir, "db")

    estimate =
      case Preflight.dump_estimate(db, stamp) do
        0 -> table_bytes(ctx.conn)
        bytes -> bytes
      end

    # Encrypting, the plaintext dump and its age file are both on disk until
    # the plaintext is removed (#3824).
    estimate = if ctx.encryption, do: 2 * estimate, else: estimate

    case Preflight.check(:db, db, estimate) do
      {:error, shortfall} -> {:error, shortfall}
      _ok_or_unknown -> :ok
    end
  end

  @table_bytes_sql "SELECT coalesce(sum(pg_table_size(c.oid)), 0)::bigint " <>
                     "FROM pg_class c WHERE relkind IN ('r', 'm')"

  defp table_bytes(conn) do
    case Postgrex.query(conn, @table_bytes_sql, []) do
      {:ok, %{rows: [[bytes]]}} when is_integer(bytes) -> bytes
      _other -> 0
    end
  end

  # Best effort, like every manifest write: the dump and sidecar are the
  # backup; the manifest is what the console and reuse (b) read.
  defp write_manifest(ctx, stamp, name, sha256, bytes, started) do
    manifest = %Manifest{
      stamp: stamp,
      started_at: started,
      finished_at: DateTime.utc_now(),
      trigger: Before.label(:migrate),
      ok: true,
      components: ["db"],
      artifacts: [
        encrypted(
          %{kind: "db", path: "db/" <> name, bytes: bytes, verified: true, sha256: sha256},
          ctx.encryption
        )
      ],
      keep_days: Backups.keep_days(),
      database: ctx.identity
    }

    with {:error, posix} <- Manifest.write(ctx.dir, manifest) do
      ctx.shell.("WARNING: could not write manifest.json in BACKUP_DIR (#{format(posix)}).")
    end
  end

  defp encrypted(entry, nil), do: entry
  defp encrypted(entry, %{key_ids: ids}), do: Map.merge(entry, %{encrypted: true, key_ids: ids})

  # Keeps the `.partial` (and the claim's marker) fresh while `pg_dump`
  # writes, so the Importer's interrupted-run rule and the stale-claim sweep
  # never take a live dump for an abandoned one. `:file.change_time/2`, not
  # `File.touch/1`: it never creates a file that is gone.
  defp start_toucher(paths) do
    every = config(:migrate_touch_ms, @touch_ms)
    spawn_link(fn -> touch_loop(paths, every) end)
  end

  defp touch_loop(paths, every) do
    Process.sleep(every)
    now = :calendar.universal_time()
    Enum.each(paths, &:file.change_time(String.to_charlist(&1), now))
    touch_loop(paths, every)
  end

  defp stop_toucher(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  ## Stamps and claims

  # The claim `scripts/backup.sh` makes (`mkdir .claims/<stamp>`, which only
  # one caller wins), stepping forward a second at a time past a stamp any
  # file, work directory or claim uses, at most 60 times. The `pre-migrate`
  # file inside marks it as this one's, for the stale-claim sweep.
  # sobelow_skip ["Traversal.FileModule"]
  defp claim_stamp(dir, at, tries \\ 60)
  defp claim_stamp(_dir, _at, 0), do: {:error, :no_stamp}

  defp claim_stamp(dir, at, tries) do
    stamp = Artifact.stamp(at)
    claim = Path.join([dir, ".claims", stamp])

    case if(used?(dir, stamp), do: :used, else: claim(dir, stamp, claim)) do
      :ok -> {:ok, stamp, claim}
      :used -> claim_stamp(dir, DateTime.add(at, 1, :second), tries - 1)
      {:error, posix} -> {:error, {:file, "a stamp claim in BACKUP_DIR", posix}}
    end
  end

  # `:ok` (claimed, marker written), `:used` (another writer has the stamp)
  # or `{:error, posix}`. The stamp is looked at once more after the `mkdir`,
  # as `backup.sh` does, for a writer that took it in between.
  # sobelow_skip ["Traversal.FileModule"]
  defp claim(dir, stamp, claim) do
    with :ok <- mkdir_claim(claim),
         :ok <- unused_after_claim(dir, stamp, claim) do
      with {:error, _} = error <- File.write(Path.join(claim, @marker), "") do
        File.rmdir(claim)
        error
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp mkdir_claim(claim) do
    case File.mkdir(claim) do
      {:error, :eexist} -> :used
      other -> other
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp unused_after_claim(dir, stamp, claim) do
    if used?(dir, stamp) do
      File.rmdir(claim)
      :used
    else
      :ok
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp used?(dir, stamp) do
    present?(Path.join([dir, ".work", stamp])) or
      Enum.any?(["db", "media"], fn sub ->
        case File.ls(Path.join(dir, sub)) do
          {:ok, names} -> Enum.any?(names, &(Artifact.name_stamp(&1) == {:ok, stamp}))
          {:error, _} -> false
        end
      end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp release_claim(claim) do
    File.rm(Path.join(claim, @marker))
    File.rmdir(claim)
  end

  # A pre-migrate claim (and its `.partial`) whose marker is older than the
  # timeout belongs to a boot that was killed mid-dump. A claim without the
  # marker may be a running `backup.sh`'s, and is never touched.
  # sobelow_skip ["Traversal.FileModule"]
  defp sweep_stale_claims(dir) do
    claims = Path.join(dir, ".claims")
    stale_after = max(div(Before.migrate_timeout_ms(), 1000), div(3 * @touch_ms, 1000))
    now = System.os_time(:second)

    with {:ok, names} <- File.ls(claims) do
      for stamp <- names,
          valid_stamp?(stamp),
          claim = Path.join(claims, stamp),
          marker = Path.join(claim, @marker),
          {:ok, %File.Stat{type: :regular, mtime: mtime}} <- [File.lstat(marker, time: :posix)],
          now - mtime > stale_after do
        File.rm(Artifact.partial_name(dump_path(dir, stamp, nil), nil))
        File.rm(Artifact.partial_name(dump_path(dir, stamp, :age), nil))
        release_claim(claim)
      end
    end

    :ok
  end

  ## The pin and the status file

  # What `take/1` carries about the `.keep`: whether it is this mechanism's
  # (with what the status file records of it), whether this boot created
  # it, and why the set has none it can rely on (`unpinned`, else nil).
  defp pinned(set, keep, recorded, created?) do
    Map.merge(set, %{
      keep: keep,
      pinned_by_us: true,
      identity: recorded.identity,
      mtime: recorded.mtime,
      created?: created?,
      unpinned: nil
    })
  end

  defp not_ours(set, unpinned) do
    Map.merge(set, %{
      pinned_by_us: false,
      identity: nil,
      mtime: nil,
      created?: false,
      unpinned: unpinned
    })
  end

  # A fresh dump's own `.keep`, by exclusive create where it can't be
  # linked. One that was there before the dump: an operator's counts, and
  # nothing else does.
  defp pin_dump(set, keep) do
    token = Keep.token(:pre_migrate)

    result =
      case Keep.publish(keep, token, lenient?: true) do
        {:error, reason} when reason != :taken -> Keep.create(keep, token)
        published -> published
      end

    case result do
      {:error, :taken} -> taken(set, keep, token)
      {:error, posix} -> not_made(keep, token, posix)
      _created -> created(set, keep, token)
    end
  end

  defp taken(set, keep, token) do
    owner = Keep.owner(keep)

    if mine?(keep, token),
      do: created(set, keep, token),
      else: {:ok, not_ours(set, unless_operator(owner))}
  end

  # Whether what is there is this boot's after all: a link can be made, be
  # answered as failed or taken, and only be seen later. Looked at last, so
  # one seen while its owner was read isn't taken for another boot's.
  defp mine?(keep, token), do: match?({:ours, _stat}, Keep.match(keep, token))

  defp unless_operator(:operator), do: nil
  defp unless_operator(:none), do: :unstable
  defp unless_operator(owner), do: owner

  defp created(set, keep, token) do
    case Keep.identify(keep, token) do
      {:ok, recorded} ->
        {:ok, pinned(set, keep, recorded, true)}

      {:error, posix} ->
        not_made(keep, token, posix)
    end
  end

  # Blocks. This boot's own file goes, if there is one by now: nothing
  # records it, so no later boot would know it.
  defp not_made(keep, token, posix) do
    _ = Keep.remove(keep, token)
    {:error, {:file, "the .keep marker in BACKUP_DIR", posix}}
  end

  # A reused set's `.keep`: ours from the boot that recorded it, a new one,
  # or an operator's. `{:refused, why}`: none the set can rely on. Looked at
  # again once when something else is linked in between. One token for it
  # all, so whichever call made the file, it is known as this boot's.
  defp pin_reused(set, keep), do: pin_reused(set, keep, Keep.token(:pre_migrate), 2)

  defp pin_reused(set, keep, token, tries) do
    standing = standing(set, keep)

    cond do
      mine?(keep, token) -> created(set, keep, token)
      match?({:ours, _recorded}, standing) -> relied_on(standing, set, keep)
      tries == 0 -> {:refused, :unstable}
      standing == :free -> publish_reused(set, keep, token, tries)
      true -> relied_on(standing, set, keep)
    end
  end

  defp relied_on({:ours, recorded}, set, keep), do: {:ok, pinned(set, keep, recorded, false)}
  defp relied_on(:theirs, set, _keep), do: {:ok, not_ours(set, nil)}
  defp relied_on({:refused, why}, _set, _keep), do: {:refused, why}
  defp relied_on(:free, _set, _keep), do: {:refused, :unstable}

  defp publish_reused(set, keep, token, tries) do
    case Keep.publish(keep, token, lenient?: true) do
      {:ok, _made} -> created(set, keep, token)
      {:error, :taken} -> pin_reused(set, keep, token, tries - 1)
      {:error, _link_or_temporary_file} -> create_reused(set, keep, token)
    end
  end

  # As `pin_dump/2` falls back. What took the name first is judged as on any
  # reused set: it can be the recorded one, not seen until now. One that
  # can't be made blocks: migrating with the set unpinned could lose it.
  defp create_reused(set, keep, token) do
    case Keep.create(keep, token) do
      :ok -> created(set, keep, token)
      {:error, :taken} -> found(set, keep, token)
      {:error, posix} -> not_made(keep, token, posix)
    end
  end

  defp found(set, keep, token) do
    standing = standing(set, keep)

    if mine?(keep, token),
      do: created(set, keep, token),
      else: relied_on(standing, set, keep)
  end

  # `:theirs` is an operator's, or, on the set an earlier boot recorded, a
  # pre-migrate marker that isn't (or is no longer) ours to delete: those
  # are what they always were.
  defp standing(set, keep) do
    recorded = Map.get(set, :recorded_keep)

    if recorded && Keep.ours?(keep, recorded.identity, recorded.mtime) do
      {:ours, recorded}
    else
      standing(set, keep, Keep.owner(keep))
    end
  end

  defp standing(_set, _keep, :none), do: :free

  defp standing(_set, keep, :operator),
    do: if(unfinished?(keep), do: {:refused, :maybe_unfinished}, else: :theirs)

  defp standing(%{reused: :restart}, _keep, {:kiln, :pre_migrate}), do: :theirs
  defp standing(_set, _keep, other), do: {:refused, other}

  # An empty file is an operator's `touch`, except without hard links, where
  # every marker is made by `Keep.create/2`, which a crash can leave empty.
  defp unfinished?(keep), do: Keep.empty?(keep) and Keep.links?(keep) == false

  @doc false
  @spec lock_key() :: integer()
  def lock_key, do: @lock_key

  @doc false
  @spec status_path(Path.t()) :: Path.t()
  def status_path(dir), do: Path.join(dir, @status)

  # sobelow_skip ["Traversal.FileModule"]
  defp read_status(dir) do
    with {:ok, contents} <- File.read(status_path(dir)),
         {:ok, %{"version" => 1} = status} <- Jason.decode(contents) do
      {:ok, status}
    else
      _other -> :none
    end
  end

  # Atomic and 0600, like the manifest.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_status(ctx, taken) do
    path = status_path(ctx.dir)
    tmp = Artifact.partial_name(path, :rand.uniform(Bitwise.bsl(1, 62)))

    json =
      Jason.encode!(%{
        "version" => 1,
        "stamp" => taken.stamp,
        "pending" => taken.pending,
        "outcome" => taken.outcome,
        "pinned_by_us" => taken.pinned_by_us,
        "keep" => if(taken.pinned_by_us, do: taken.identity),
        "keep_mtime" => if(taken.pinned_by_us, do: taken.mtime),
        "applied" => taken.applied,
        "database" => taken.identity_db,
        "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })

    with :ok <- File.write(tmp, json <> "\n"),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  ## Paths

  # The dump of `stamp`: plaintext (`nil`) or its age file (`:age`, #3824).
  defp dump_path(dir, stamp, nil), do: Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
  defp dump_path(dir, stamp, :age), do: Seal.encrypted_path(dump_path(dir, stamp, nil))
  defp sidecar_path(dir, stamp), do: Path.join([dir, "db", Artifact.sidecar_name(:db, stamp)])

  defp valid_stamp?(stamp),
    do:
      is_binary(stamp) and stamp =~ ~r/\A\d{8}-\d{6}\z/ and Artifact.parse_stamp(stamp) != :error

  # sobelow_skip ["Traversal.FileModule"]
  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  # sobelow_skip ["Traversal.FileModule"]
  defp present?(path), do: match?({:ok, _}, File.lstat(path))

  defp format(posix) when is_atom(posix), do: List.to_string(:file.format_error(posix))
  defp format(other), do: inspect(other)

  defp config(key, default),
    do: :kiln_cms |> Application.get_env(Before, []) |> Keyword.get(key, default)
end
