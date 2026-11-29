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
       is re-hashed.
    6. Otherwise dump, under a claimed stamp (`.claims/<stamp>`, holding a
       `pre-migrate` marker file), after the free-space check.
    7. Pin it: create `db/kiln-<stamp>.keep` exclusively. One that was
       already there is the operator's, and is never deleted, unless the
       status file reused in (a) records that this mechanism created it and
       it is still that file (inode, device and the random token
       written into it). Record the outcome `running`.
    8. Release the lock and migrate. On success the outcome is `succeeded`
       and a `.keep` this mechanism created is deleted, if it is still the
       same regular file. On a raise it is `failed`, the `.keep` stays (a
       recovery point until a later boot's migrations succeed, or an
       operator deletes it), and the error is re-raised.

  A failure blocks: one line naming the reason and the override, then
  `exit({:shutdown, 1})`, before any migration has run.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Before, Checksum, Command, Manifest, Preflight}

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
        shell.("Pre-migrate backup: skipped. " <> Before.describe(reason))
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
          identity: nil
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
    ctx.shell.("Pre-migrate backup: skipped. " <> Before.describe(reason))
    fn -> runner.(repo) end
  end

  defp settled({:ok, {:overridden, reason}}, repo, runner, ctx) do
    ctx.shell.(
      "WARNING: Pre-migrate backup FAILED: " <>
        Before.describe(reason) <>
        " BACKUP_BEFORE_ALLOW_FAILURE covers migrate, so the migrations run with no backup."
    )

    tool_output(ctx.shell, reason)
    fn -> runner.(repo) end
  end

  defp settled({:error, reason}, _repo, _runner, ctx) do
    ctx.shell.(
      "Pre-migrate backup FAILED: " <>
        Before.describe(reason) <>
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
        ctx.shell.(
          "Pre-migrate backup #{taken.stamp}: migrations applied; its .keep was not made by " <>
            "this mechanism, or was replaced, and stays (delete " <>
            "BACKUP_DIR/db/kiln-#{taken.stamp}.keep to release it)."
        )
    end

    result
  end

  defp run_migrations(repo, runner, taken, ctx) do
    runner.(repo)
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      finish(ctx, taken, "failed")

      ctx.shell.(
        "Migrations FAILED. The database as it was before them is backup #{taken.stamp}: " <>
          "BACKUP_DIR/db/kiln-db-#{taken.stamp}.dump, kept by BACKUP_DIR/db/kiln-#{taken.stamp}.keep. " <>
          "Restore it with scripts/restore.sh db (docs/backups.md, \"Restore runbook\"); " <>
          "delete the .keep to release it once it is no longer needed."
      )

      :erlang.raise(kind, reason, stacktrace)
  end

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
  # file: one an operator swapped in (a directory, another file) stays.
  # sobelow_skip ["Traversal.FileModule"]
  defp release_keep(%{pinned_by_us: true, keep: keep, identity: identity}) do
    case File.lstat(keep) do
      {:error, :enoent} ->
        :gone

      _present ->
        if ours?(keep, identity) and File.rm(keep) == :ok, do: :released, else: :kept
    end
  end

  defp release_keep(_taken), do: :kept

  # "Still that file" is the same regular file (inode and device) AND the
  # random token written into it at creation. The inode alone is not enough:
  # Linux hands a freed inode number straight to the next file created, so a
  # `.keep` deleted and written again by an operator often has the old inode,
  # and `File.lstat/1` times have one-second resolution. Every other reader of
  # a `.keep` (retention, `backup.sh prune`) only tests that it exists, so its
  # content is ours to use.
  # sobelow_skip ["Traversal.FileModule"]
  defp ours?(keep, [inode, major, minor, token]) when is_binary(token) do
    case File.lstat(keep) do
      {:ok, %File.Stat{type: :regular} = stat} ->
        file_identity(stat) == [inode, major, minor] and File.read(keep) == {:ok, token}

      _other ->
        false
    end
  end

  defp ours?(_keep, _identity), do: false

  defp file_identity(%File.Stat{inode: inode, major_device: major, minor_device: minor}),
    do: [inode, major, minor]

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
    with :ok <- ensure_dirs(ctx.dir),
         :ok <- warn_ephemeral(ctx),
         :ok <- sweep_stale_claims(ctx.dir),
         {:ok, identity} <- repo_identity(ctx.conn),
         ctx = %{ctx | identity: identity},
         :ok <- check_override(ctx),
         {:ok, set} <- reuse_or_dump(ctx),
         {:ok, pin} <- pin(ctx.dir, set) do
      set
      |> Map.merge(pin)
      |> Map.merge(%{outcome: "running", identity_db: identity})
      |> record_running(ctx)
    end
  end

  defp record_running(taken, ctx) do
    case write_status(ctx, taken) do
      :ok ->
        announce(ctx, taken)
        {:ok, taken}

      {:error, posix} ->
        release_keep(taken)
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
      if taken.pinned_by_us,
        do: "pinned by db/kiln-#{taken.stamp}.keep",
        else:
          "already pinned by db/kiln-#{taken.stamp}.keep, which is not this mechanism's and stays"

    ctx.shell.("Pre-migrate backup: #{how} #{taken.stamp} in BACKUP_DIR, #{keep}.")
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
      nil -> dump(ctx)
      set -> {:ok, set}
    end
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
         true <- regular?(dump_path(ctx.dir, stamp)),
         true <- regular?(sidecar_path(ctx.dir, stamp)) do
      %{
        stamp: stamp,
        pending: recorded,
        applied: status["applied"],
        reused: :restart,
        recorded_keep: recorded_keep(status)
      }
    else
      _other -> nil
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

  defp recorded_keep(%{"pinned_by_us" => true, "keep" => [_, _, _, token] = identity})
       when is_binary(token),
       do: identity

  defp recorded_keep(_status), do: nil

  # (b) A verified dump finished within the reuse window (`bin/backup run
  # --wait` right before the deploy). Measured from its finish, not its
  # stamp: a large dump finishes long after the second it is named for.
  # sobelow_skip ["Traversal.FileModule"]
  defp reuse_recent(ctx) do
    minutes = Before.migrate_reuse_minutes()

    with true <- minutes > 0,
         %Manifest{ok: true} = manifest <- Manifest.read(ctx.dir),
         [%{path: "db/" <> name, bytes: bytes, verified: true}] <-
           Enum.filter(manifest.artifacts, &(&1.kind == "db")),
         {:ok, %{kind: :db, stamp: stamp, partial?: false}} <- Artifact.parse_file(name),
         {:ok, %File.Stat{type: :regular, size: ^bytes, mtime: mtime}} <-
           File.lstat(dump_path(ctx.dir, stamp), time: :posix),
         true <- regular?(sidecar_path(ctx.dir, stamp)),
         finished = manifest.finished_at || DateTime.from_unix!(mtime),
         age = DateTime.diff(ctx.now, finished, :second),
         true <- age >= 0 and age <= minutes * 60,
         true <- manifest_database?(manifest, ctx),
         true <- same_pending?(manifest, stamp, ctx) do
      %{stamp: stamp, pending: ctx.pending, applied: ctx.applied, reused: :recent}
    else
      _other -> nil
    end
  end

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
    name = "kiln-db-#{stamp}.dump"
    target = dump_path(ctx.dir, stamp)
    tmp = Artifact.partial_name(target, nil)
    deadline = System.monotonic_time(:millisecond) + Before.migrate_timeout_ms()
    started = DateTime.utc_now()
    toucher = start_toucher([tmp, Path.join(claim, @marker)])

    try do
      with :ok <- preflight(ctx, stamp),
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
           {:ok, sha256, bytes} <- file(Checksum.file(tmp), "the dump in BACKUP_DIR"),
           :ok <- file(File.rename(tmp, target), "the dump in BACKUP_DIR"),
           :ok <- sidecar(ctx.dir, stamp, name, sha256, target) do
        write_manifest(ctx, stamp, name, sha256, bytes, started)
        {:ok, %{stamp: stamp, pending: ctx.pending, applied: ctx.applied, reused: nil}}
      else
        error ->
          File.rm(tmp)
          error
      end
    after
      stop_toucher(toucher)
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
        %{kind: "db", path: "db/" <> name, bytes: bytes, verified: true, sha256: sha256}
      ],
      keep_days: Backups.keep_days(),
      database: ctx.identity
    }

    with {:error, posix} <- Manifest.write(ctx.dir, manifest) do
      ctx.shell.("WARNING: could not write manifest.json in BACKUP_DIR (#{format(posix)}).")
    end
  end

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
        File.rm(Artifact.partial_name(dump_path(dir, stamp), nil))
        release_claim(claim)
      end
    end

    :ok
  end

  ## The pin and the status file

  # Exclusive create: a `.keep` already there is the operator's, unless the
  # status file reused in (a) records this mechanism made it and it is still
  # that file (`ours?/2`).
  # sobelow_skip ["Traversal.FileModule"]
  defp pin(dir, set) do
    keep = Path.join([dir, "db", Artifact.keep_name(set.stamp)])

    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    case File.open(keep, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        written = IO.binwrite(io, token)
        File.close(io)

        with :ok <- written,
             :ok <- File.chmod(keep, 0o600),
             {:ok, stat} <- File.lstat(keep) do
          {:ok, %{keep: keep, pinned_by_us: true, identity: file_identity(stat) ++ [token]}}
        else
          {:error, posix} ->
            File.rm(keep)
            {:error, {:file, "the .keep marker in BACKUP_DIR", posix}}
        end

      {:error, :eexist} ->
        {:ok, existing_keep(keep, Map.get(set, :recorded_keep))}

      {:error, posix} ->
        {:error, {:file, "the .keep marker in BACKUP_DIR", posix}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp existing_keep(keep, recorded) when is_list(recorded) do
    if ours?(keep, recorded),
      do: %{keep: keep, pinned_by_us: true, identity: recorded},
      else: %{keep: keep, pinned_by_us: false, identity: nil}
  end

  defp existing_keep(keep, _recorded), do: %{keep: keep, pinned_by_us: false, identity: nil}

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

  defp dump_path(dir, stamp), do: Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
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
