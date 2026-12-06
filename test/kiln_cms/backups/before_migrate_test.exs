defmodule KilnCMS.Backups.Before.MigrateTest do
  @moduledoc """
  The pre-migrate backup (#2228): what `bin/migrate` does before the
  migrator, with the migrator and the migration list as seams and `pg_dump`
  / `pg_restore` as fake executables on `PATH` (the real ones in the last
  test). The advisory lock is real, on the test database.

  `async: false`: it changes `PATH` and the VM-wide `KilnCMS.Backups` and
  `KilnCMS.Backups.Before` env.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.OperationHoldFiles

  alias KilnCMS.Backups.{Artifact, Before, Manifest}
  alias KilnCMS.Backups.Before.{Keep, Migrate}

  @moduletag :capture_log

  @pending [{:up, 1, "one"}, {:down, 2, "two"}, {:down, 3, "three"}]

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_premig_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    File.mkdir_p!(base)

    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    before = Application.get_env(:kiln_cms, Before, [])
    path = System.get_env("PATH")

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(backups,
        enabled: true,
        dir: dir,
        free_space_check: true,
        free_space: fn _path -> {:ok, 1_000_000_000_000} end
      )
    )

    Application.put_env(:kiln_cms, Before, migrate_lock_poll_ms: 20)

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
      Application.put_env(:kiln_cms, Before, before)
      File.chmod(base, 0o700)
      File.rm_rf!(base)
    end)

    log = Path.join(base, "pg_dump.log")
    %{base: base, dir: dir, log: log, bin: fake_bin(base, log, :ok, :ok)}
  end

  ## helpers

  # Fake `pg_dump` (logs its argv, writes `--file=`) and `pg_restore`, ahead
  # of the real ones on PATH. `dump`: :ok, :fail or {:sleep, seconds};
  # `restore`: :ok or :fail. `only?` makes them the whole PATH.
  defp fake_bin(base, log, dump, restore, opts \\ []) do
    bin = Path.join(base, "bin_#{System.unique_integer([:positive])}")
    File.mkdir_p!(bin)

    dump_body =
      case dump do
        :ok ->
          ~s(printf 'dump' > "$f"\n)

        :fail ->
          ~s(printf 'partial' > "$f"\necho "pg_dump: error: connection refused" >&2\nexit 1\n)

        {:sleep, s} ->
          ~s(printf 'partial' > "$f"\nsleep #{s}\n)
      end

    script(bin, "pg_dump", """
    echo "$@" >> '#{log}'
    for a in "$@"; do case "$a" in --file=*) f="${a#--file=}";; esac; done
    #{dump_body}
    """)

    script(
      bin,
      "pg_restore",
      if(restore == :ok, do: "exit 0\n", else: "echo 'not an archive' >&2\nexit 1\n")
    )

    for name <- Keyword.get(opts, :without, []), do: File.rm!(Path.join(bin, name))

    original = System.get_env("PATH")

    System.put_env(
      "PATH",
      if(opts[:only?], do: bin, else: bin <> ":" <> original)
    )

    bin
  end

  defp script(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp before(extra),
    do: Application.put_env(:kiln_cms, Before, Keyword.merge([migrate_lock_poll_ms: 20], extra))

  defp backups(extra) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups), extra)
    )
  end

  # `{:ok, result} | {:exit, reason} | {:raise, exception}`; every line it
  # printed is a `{:line, text}` message.
  # The lines and messages go to the test, also from inside `within/2`.
  defp migrate(opts \\ []) do
    test = List.first(Process.get(:"$callers", []), self())

    opts =
      Keyword.merge(
        [
          migrations: fn _repo -> @pending end,
          runner: fn _repo ->
            send(test, :migrated)
            :ran
          end,
          shell: fn line -> send(test, {:line, line}) end,
          root: "/nonexistent-root-for-tests"
        ],
        opts
      )

    try do
      {:ok, Migrate.run(KilnCMS.Repo, opts)}
    catch
      :exit, reason -> {:exit, reason}
      :error, exception -> {:raise, exception}
    end
  end

  defp lines do
    receive do
      {:line, line} -> [line | lines()]
    after
      0 -> []
    end
  end

  defp output, do: Enum.join(lines(), "\n")

  defp dumps(log),
    do:
      if(File.exists?(log),
        do: length(File.read!(log) |> String.split("\n", trim: true)),
        else: 0
      )

  defp db_files(dir), do: ls(Path.join(dir, "db"))

  defp ls(path) do
    case File.ls(path) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end

  defp status(dir), do: dir |> Migrate.status_path() |> File.read!() |> Jason.decode!()

  defp stamp_of(dir) do
    [name] = Enum.filter(db_files(dir), &String.ends_with?(&1, ".dump"))
    {:ok, %{stamp: stamp}} = Artifact.parse_file(name)
    stamp
  end

  defp assert_blocked(result, dir) do
    assert result == {:exit, {:shutdown, 1}}
    refute_received :migrated
    refute Enum.any?(db_files(dir), &String.ends_with?(&1, ".partial"))
    refute Enum.any?(db_files(dir), &String.ends_with?(&1, ".keep"))
    assert ls(Path.join(dir, ".claims")) == []
  end

  # A manifest naming a verified dump of `stamp` on disk, finished `ago` seconds back.
  defp plant_backup(dir, stamp, ago, opts \\ []) do
    db = Path.join(dir, "db")
    File.mkdir_p!(db)
    name = "kiln-db-#{stamp}.dump"
    File.write!(Path.join(db, name), "dump")

    File.write!(
      Path.join(db, "kiln-db-#{stamp}.sha256"),
      String.duplicate("a", 64) <> "  #{name}\n"
    )

    :ok =
      Manifest.write(dir, %Manifest{
        stamp: stamp,
        started_at: DateTime.add(DateTime.utc_now(), -ago - 5, :second),
        finished_at: DateTime.add(DateTime.utc_now(), -ago, :second),
        trigger: "manual",
        ok: Keyword.get(opts, :ok, true),
        components: ["db"],
        artifacts: [
          %{kind: "db", path: "db/" <> name, bytes: Keyword.get(opts, :bytes, 4), verified: true}
        ]
      })
  end

  defp stamp_ago(seconds), do: Artifact.stamp(DateTime.add(DateTime.utc_now(), -seconds, :second))

  ## nothing to back up

  test "with no pending migration it takes no backup and runs the migrator", %{dir: dir, log: log} do
    assert {:ok, :ran} = migrate(migrations: fn _ -> [{:up, 1, "one"}] end)
    assert_received :migrated
    assert output() =~ "no pending migrations, none taken"
    assert dumps(log) == 0
    assert db_files(dir) == []
  end

  test "a new database (nothing applied yet) is migrated without a backup", %{log: log} do
    assert {:ok, :ran} = migrate(migrations: fn _ -> [{:down, 1, "one"}] end)
    assert_received :migrated
    assert output() =~ "a new database"
    assert dumps(log) == 0
  end

  ## the backup

  test "pending migrations: a verified, pinned dump first, released after success", %{
    dir: dir,
    log: log
  } do
    test = self()

    runner = fn _repo ->
      keeps = Enum.filter(File.ls!(Path.join(dir, "db")), &String.ends_with?(&1, ".keep"))
      send(test, {:keeps_while_migrating, keeps})
      send(test, {:status_while_migrating, status(dir)["outcome"]})
      :ran
    end

    assert {:ok, :ran} = migrate(runner: runner)
    assert dumps(log) == 1
    stamp = stamp_of(dir)

    assert_received {:keeps_while_migrating, [keep]}
    assert keep == "kiln-#{stamp}.keep"
    assert_received {:status_while_migrating, "running"}

    assert Enum.sort(db_files(dir)) == ["kiln-db-#{stamp}.dump", "kiln-db-#{stamp}.sha256"]
    assert ls(Path.join(dir, ".claims")) == []

    manifest = Manifest.read(dir)
    assert manifest.trigger == "pre-migrate"
    assert manifest.stamp == stamp
    assert manifest.components == ["db"]
    assert [%{kind: "db", verified: true, bytes: 4, sha256: sha}] = manifest.artifacts

    assert {:ok, [{^sha, _}]} =
             KilnCMS.Backups.Checksum.parse_sidecar(
               Path.join([dir, "db", "kiln-db-#{stamp}.sha256"])
             )

    assert %{
             "outcome" => "succeeded",
             "stamp" => ^stamp,
             "pending" => [2, 3],
             "pinned_by_us" => true
           } =
             status(dir)

    out = output()
    assert out =~ "took #{stamp}"
    assert out =~ "its .keep is released"
    assert {:ok, %{mode: mode}} = File.stat(Path.join([dir, "db", "kiln-db-#{stamp}.dump"]))
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "without BACKUP_DATABASE_URL the dump goes to the Repo's database", %{log: log} do
    assert {:ok, :ran} = migrate()
    database = to_string(KilnCMS.Repo.config()[:database])
    assert File.read!(log) =~ "/" <> database
  end

  describe "BACKUP_DATABASE_URL" do
    # Checked with the real psql against the test database's server.
    @describetag :pg_tools

    test "reaching the Repo's database: the dump goes through it", %{log: log} do
      url = KilnCMS.Backups.repo_database_url() <> "?application_name=kiln_backup_test"
      backups(database_url: url)
      assert {:ok, :ran} = migrate()
      assert_received :migrated
      assert File.read!(log) =~ "application_name=kiln_backup_test"
    end

    test "reaching another database: blocked, naming the variable, never its value",
         %{dir: dir, log: log} do
      other =
        String.replace(
          KilnCMS.Backups.repo_database_url(),
          ~r{/[^/?]+$},
          "/postgres"
        )

      backups(database_url: other)
      assert_blocked(migrate(), dir)
      assert dumps(log) == 0
      out = output()
      assert out =~ "BACKUP_DATABASE_URL reaches a different database"
      refute out =~ "/postgres"
      refute out =~ "postgres://"
    end

    # A fake `psql` ahead of the real one: `identity` is what it prints for
    # the name-and-start-time query, `sid` for `pg_control_system()` (nil:
    # refused, as for a role without pg_monitor).
    defp fake_psql(base, identity, sid) do
      bin = Path.join(base, "psql_#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)

      sid_branch =
        if sid,
          do: "echo '#{sid}'\nexit 0\n",
          else: "echo 'ERROR:  permission denied for function pg_control_system' >&2\nexit 1\n"

      script(bin, "psql", """
      case "$*" in
        *pg_control_system*) #{sid_branch};;
        *) echo '#{identity}';;
      esac
      """)

      System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    end

    defp real_identity do
      config = KilnCMS.Repo.config() |> Keyword.drop([:pool, :pool_size, :name])
      {:ok, conn} = Postgrex.start_link(config)

      %{rows: [[name, start, sid]]} =
        Postgrex.query!(
          conn,
          "SELECT current_database(), extract(epoch FROM pg_postmaster_start_time())::text, " <>
            "system_identifier::text FROM pg_control_system()",
          []
        )

      GenServer.stop(conn)
      {name, start, sid}
    end

    test "a replica (same system_identifier and name, another start time) is accepted",
         %{base: base, log: log} do
      {name, _start, sid} = real_identity()
      fake_psql(base, "#{name}|1.5", sid)
      backups(database_url: KilnCMS.Backups.repo_database_url())

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
    end

    test "the same name in another cluster (system_identifier differs) is blocked",
         %{base: base, dir: dir} do
      {name, start, _sid} = real_identity()
      fake_psql(base, "#{name}|#{start}", "1")
      backups(database_url: KilnCMS.Backups.repo_database_url())

      assert_blocked(migrate(), dir)
      assert output() =~ "BACKUP_DATABASE_URL reaches a different database"
    end

    test "system_identifier unreadable and another start time: blocked, naming the fix",
         %{base: base, dir: dir} do
      {name, _start, _sid} = real_identity()
      fake_psql(base, "#{name}|1.5", nil)
      backups(database_url: KilnCMS.Backups.repo_database_url())

      assert_blocked(migrate(), dir)
      out = output()
      assert out =~ "a replica, most likely"
      assert out =~ "GRANT pg_monitor"
      assert out =~ "BACKUP_BEFORE_ALLOW_FAILURE=migrate"
    end

    test "system_identifier unreadable and the same start time: accepted",
         %{base: base, log: log} do
      {name, start, _sid} = real_identity()
      fake_psql(base, "#{name}|#{start}", nil)
      backups(database_url: KilnCMS.Backups.repo_database_url())

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
    end

    test "that can't be reached: blocked, and the password is never printed", %{dir: dir} do
      backups(database_url: "postgres://someone:s3cretpw@127.0.0.1:1/some_other_db")
      assert_blocked(migrate(), dir)
      out = output()
      assert out =~ "psql could not check which database BACKUP_DATABASE_URL reaches"
      refute out =~ "s3cretpw"
    end
  end

  test "a BACKUP_DIR on the same file system as / is backed up with a loud warning", %{dir: dir} do
    File.mkdir_p!(dir)
    assert {:ok, :ran} = migrate(root: dir)
    out = output()
    assert out =~ "WARNING: BACKUP_DIR is on the same file system as /"
    assert out =~ "BACKUP_BEFORE_MIGRATE=false"
    assert stamp_of(dir)
  end

  ## refusals

  describe "a failed backup blocks the boot, before any migration" do
    test "pg_dump exits non-zero", %{base: base, dir: dir, log: log} do
      fake_bin(base, log, :fail, :ok)
      result = migrate()
      assert_blocked(result, dir)
      out = output()
      assert out =~ "Pre-migrate backup FAILED: pg_dump failed (exit status 1)."
      assert out =~ "BACKUP_BEFORE_ALLOW_FAILURE=migrate"
      assert out =~ "pg_dump said: pg_dump: error: connection refused"
    end

    test "pg_restore --list can't read the dump", %{base: base, dir: dir, log: log} do
      fake_bin(base, log, :ok, :fail)
      assert_blocked(migrate(), dir)
      assert output() =~ "pg_restore --list could not read the new dump"
    end

    test "too little free space", %{dir: dir, log: log} do
      backups(free_space: fn _ -> {:ok, 1024} end)
      assert_blocked(migrate(), dir)
      assert output() =~ "Not enough free space in BACKUP_DIR"
      assert dumps(log) == 0
    end

    test "an unwritable BACKUP_DIR", %{base: base} do
      ro = Path.join(base, "ro")
      File.mkdir_p!(ro)
      File.chmod!(ro, 0o500)
      on_exit(fn -> File.chmod(ro, 0o700) end)
      backups(dir: Path.join(ro, "backups"))

      assert migrate() == {:exit, {:shutdown, 1}}
      refute_received :migrated
      assert output() =~ "Could not write BACKUP_DIR (permission denied)."
    end

    test "no pg_dump", %{base: base, dir: dir, log: log} do
      fake_bin(base, log, :ok, :ok, without: ["pg_dump"], only?: true)
      assert_blocked(migrate(), dir)
      assert output() =~ "pg_dump is not installed here"
    end

    test "no database URL", %{dir: dir} do
      assert_blocked(migrate(database_url: nil), dir)
      assert output() =~ "There is no database URL to back up"
    end

    test "pg_dump running past the timeout is stopped", %{base: base, dir: dir, log: log} do
      fake_bin(base, log, {:sleep, 10}, :ok)
      before(migrate_timeout_ms: 300)
      {micros, result} = :timer.tc(fn -> migrate() end)
      assert micros < 5_000_000
      assert_blocked(result, dir)
      assert output() =~ "pg_dump did not finish within BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES"
    end

    test "the status file can't be written", %{dir: dir} do
      File.mkdir_p!(Migrate.status_path(dir))
      assert migrate() == {:exit, {:shutdown, 1}}
      refute_received :migrated
      assert output() =~ "Could not write the pre-migrate status file"
      # The backup it took is left to age like any other, not pinned.
      refute Enum.any?(db_files(dir), &String.ends_with?(&1, ".keep"))
    end
  end

  describe "BACKUP_BEFORE_ALLOW_FAILURE" do
    test "naming migrate lets each failure through, with a warning", %{base: base, log: log} do
      before(allow_failure: [:migrate])

      for setup <- [
            fn -> fake_bin(base, log, :fail, :ok) end,
            fn -> fake_bin(base, log, :ok, :fail) end,
            fn -> backups(free_space: fn _ -> {:ok, 1024} end) end,
            fn -> fake_bin(base, log, :ok, :ok, without: ["pg_dump"], only?: true) end
          ] do
        setup.()
        assert {:ok, :ran} = migrate()
        assert_received :migrated
        out = output()
        assert out =~ "WARNING: BACKUP_BEFORE_ALLOW_FAILURE is set (migrate)"
        assert out =~ "WARNING: Pre-migrate backup FAILED"
        assert out =~ "the migrations run with no backup"
      end
    end

    test "the override still tries the backup", %{dir: dir, log: log} do
      before(allow_failure: [:migrate])
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
      assert stamp_of(dir)
    end

    test "naming another operation does not cover migrate", %{base: base, dir: dir, log: log} do
      before(allow_failure: [:empty_trash])
      fake_bin(base, log, :fail, :ok)
      assert_blocked(migrate(), dir)
    end

    test "all covers migrate", %{base: base, log: log} do
      before(allow_failure: Before.parse_allow_failure(["all"]))
      fake_bin(base, log, :fail, :ok)
      assert {:ok, :ran} = migrate()
    end

    test "a missing or overridden status file still lets the migration through", %{dir: dir} do
      before(allow_failure: [:migrate])
      File.mkdir_p!(Migrate.status_path(dir))
      assert {:ok, :ran} = migrate()
      assert_received :migrated
    end
  end

  describe "not configured" do
    test "BACKUP_ENABLED=false skips it", %{log: log} do
      backups(enabled: false)
      assert {:ok, :ran} = migrate()
      assert output() =~ "skipped. In-app backups are turned off (BACKUP_ENABLED=false)"
      assert dumps(log) == 0
    end

    test "BACKUP_BEFORE_MIGRATE=false skips it", %{log: log} do
      before(migrate: false)
      assert {:ok, :ran} = migrate()
      assert output() =~ "skipped. BACKUP_BEFORE_MIGRATE=false"
      assert dumps(log) == 0
    end

    test "backup: false (a test seam) runs the migrator alone", %{log: log} do
      assert {:ok, :ran} = migrate(backup: false)
      assert dumps(log) == 0
      assert lines() == []
    end
  end

  ## a migration that fails, and the boot after it

  test "a raising migration keeps the .keep, records failed, re-raises; the next boot reuses it",
       %{dir: dir, log: log} do
    boom = fn _repo -> raise "migration 3 failed" end
    assert {:raise, %RuntimeError{message: "migration 3 failed"}} = migrate(runner: boom)

    stamp = stamp_of(dir)
    assert "kiln-#{stamp}.keep" in db_files(dir)
    assert %{"outcome" => "failed", "stamp" => ^stamp, "pending" => [2, 3]} = status(dir)
    out = output()
    assert out =~ "Migrations FAILED"
    assert out =~ "BACKUP_DIR/db/kiln-db-#{stamp}.dump"

    # Migration 2 landed before 3 raised: the set now pending is a subset.
    assert {:ok, :ran} =
             migrate(
               migrations: fn _ -> [{:up, 1, "one"}, {:up, 2, "two"}, {:down, 3, "three"}] end
             )

    assert dumps(log) == 1

    assert %{
             "outcome" => "succeeded",
             "stamp" => ^stamp,
             "pending" => [2, 3],
             "pinned_by_us" => true
           } =
             status(dir)

    # The .keep this mechanism made on the failed boot is released once a
    # later boot's migrations succeed.
    refute "kiln-#{stamp}.keep" in db_files(dir)
    assert output() =~ "reusing (from an earlier boot of this deploy) #{stamp}"
  end

  test "an operator's .keep, or one replaced since, stays after a reused set succeeds",
       %{dir: dir} do
    for prepare <- [:operator_before, :replaced_after] do
      File.rm_rf!(dir)
      now = DateTime.utc_now()
      stamp = Artifact.stamp(now)
      keep = Path.join([dir, "db", "kiln-#{stamp}.keep"])

      if prepare == :operator_before do
        File.mkdir_p!(Path.dirname(keep))
        File.write!(keep, "")
      end

      assert {:raise, _} = migrate(now: now, runner: fn _ -> raise "boom" end)
      assert stamp_of(dir) == stamp

      if prepare == :replaced_after do
        File.rm!(keep)
        File.write!(keep, "operator")
      end

      assert {:ok, :ran} = migrate()
      assert File.exists?(keep), "#{prepare}: the .keep was deleted"
      assert %{"pinned_by_us" => false} = status(dir)
    end
  end

  test "a status file older than the timeout is ignored: a fresh dump", %{dir: dir, log: log} do
    before(migrate_reuse_minutes: 0)
    assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)

    # The release was rolled back for a week, then deployed again.
    week_ago = DateTime.utc_now() |> DateTime.add(-7, :day) |> DateTime.to_iso8601()
    File.write!(Migrate.status_path(dir), Jason.encode!(%{status(dir) | "at" => week_ago}))

    assert {:ok, :ran} = migrate()
    assert dumps(log) == 2
  end

  test "a version applied since the status file was written: a fresh dump", %{log: log} do
    before(migrate_reuse_minutes: 0)
    assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)

    # Something else migrated version 5 meanwhile; 2 and 3 are still pending.
    migrations = fn _ ->
      [{:up, 1, "one"}, {:down, 2, "two"}, {:down, 3, "three"}, {:up, 5, "five"}]
    end

    assert {:ok, :ran} = migrate(migrations: migrations)
    assert dumps(log) == 2
  end

  test "a status file for another set of migrations is not reused", %{log: log} do
    # Reuse (b) would take the first boot's fresh dump; this is about (a).
    before(migrate_reuse_minutes: 0)
    assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
    assert {:ok, :ran} = migrate(migrations: fn _ -> [{:up, 1, "one"}, {:down, 4, "four"}] end)
    assert dumps(log) == 2
  end

  ## reuse of a recent backup

  describe "a recent verified backup" do
    test "is reused instead of a new dump", %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0
      assert %{"stamp" => ^stamp, "outcome" => "succeeded"} = status(dir)
      refute "kiln-#{stamp}.keep" in db_files(dir)
    end

    test "counts from when it finished, not its stamp", %{dir: dir, log: log} do
      stamp = stamp_ago(30 * 60)
      plant_backup(dir, stamp, 120)
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0
      assert %{"stamp" => ^stamp} = status(dir)
    end

    test "older than the reuse window, missing, the wrong size or not ok: a new dump",
         %{dir: dir, log: log} do
      cases = [
        fn -> plant_backup(dir, stamp_ago(3600), 3600) end,
        fn ->
          stamp = stamp_ago(60)
          plant_backup(dir, stamp, 60)
          File.rm!(Path.join([dir, "db", "kiln-db-#{stamp}.dump"]))
        end,
        fn -> plant_backup(dir, stamp_ago(60), 60, bytes: 99) end,
        fn -> plant_backup(dir, stamp_ago(60), 60, ok: false) end
      ]

      for {plant, n} <- Enum.with_index(cases, 1) do
        File.rm_rf!(dir)
        plant.()
        assert {:ok, :ran} = migrate()
        assert dumps(log) == n
      end
    end

    test "with BACKUP_BEFORE_MIGRATE_REUSE_MINUTES=0 is never reused", %{dir: dir, log: log} do
      before(migrate_reuse_minutes: 0)
      plant_backup(dir, stamp_ago(60), 60)
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
    end

    test "an operator's .keep on it stays after the migration", %{dir: dir} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      keep = Path.join([dir, "db", "kiln-#{stamp}.keep"])
      File.write!(keep, "")
      assert {:ok, :ran} = migrate()
      assert File.exists?(keep)
      assert %{"pinned_by_us" => false} = status(dir)
      assert output() =~ "was not made by this mechanism, or was replaced, and stays"
    end
  end

  describe "a recent verified backup, checked for what it is" do
    defp current_identity do
      config = KilnCMS.Repo.config() |> Keyword.drop([:pool, :pool_size, :name])
      {:ok, conn} = Postgrex.start_link(config)

      %{rows: [[name, start]]} =
        Postgrex.query!(
          conn,
          "SELECT current_database(), extract(epoch FROM pg_postmaster_start_time())::text",
          []
        )

      GenServer.stop(conn)
      %{"name" => name, "postmaster_start" => start, "system_identifier" => nil}
    end

    defp name_and_sid do
      config = KilnCMS.Repo.config() |> Keyword.drop([:pool, :pool_size, :name])
      {:ok, conn} = Postgrex.start_link(config)

      %{rows: [[name, sid]]} =
        Postgrex.query!(
          conn,
          "SELECT current_database(), system_identifier::text FROM pg_control_system()",
          []
        )

      GenServer.stop(conn)
      {name, sid}
    end

    defp with_manifest(dir, fun) do
      manifest = Manifest.read(dir)
      :ok = Manifest.write(dir, fun.(manifest))
    end

    test "of the same database is reused; of another is not", %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      with_manifest(dir, &%{&1 | database: current_identity()})
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0

      File.rm_rf!(dir)
      plant_backup(dir, stamp_ago(60), 60)
      with_manifest(dir, &%{&1 | database: %{current_identity() | "name" => "another_db"}})
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
    end

    test "a manifest from a replica (same system_identifier, another start time) is reused",
         %{dir: dir, log: log} do
      plant_backup(dir, stamp_ago(60), 60)
      {name, sid} = name_and_sid()

      with_manifest(
        dir,
        &%{
          &1
          | database: %{"name" => name, "postmaster_start" => "1.5", "system_identifier" => sid}
        }
      )

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0

      # Without an identifier to compare, another start time is another database.
      File.rm_rf!(dir)
      plant_backup(dir, stamp_ago(60), 60)

      with_manifest(
        dir,
        &%{
          &1
          | database: %{"name" => name, "postmaster_start" => "1.5", "system_identifier" => nil}
        }
      )

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
    end

    test "our own dumps record their database, and the next boot can reuse them",
         %{dir: dir} do
      assert {:ok, :ran} = migrate()
      assert %{"name" => name} = Manifest.read(dir).database
      assert name == to_string(KilnCMS.Repo.config()[:database])
      assert %{"database" => %{"name" => ^name}, "applied" => [1]} = status(dir)
    end

    test "a pre-migrate set is reused only for the same pending migrations",
         %{log: log} do
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1

      # The same set again (a redeploy of the same release): reused.
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1

      # Another set: a fresh dump.
      assert {:ok, :ran} =
               migrate(migrations: fn _ -> [{:up, 1, "one"}, {:down, 2, "two"}] end)

      assert dumps(log) == 2
    end
  end

  test "with no earlier dump, the free-space estimate is the tables' heap and TOAST, not the whole database",
       _context do
    config = KilnCMS.Repo.config() |> Keyword.drop([:pool, :pool_size, :name])
    {:ok, conn} = Postgrex.start_link(config)

    %{rows: [[tables, database]]} =
      Postgrex.query!(
        conn,
        "SELECT (SELECT coalesce(sum(pg_table_size(c.oid)), 0)::bigint FROM pg_class c " <>
          "WHERE relkind IN ('r', 'm')), pg_database_size(current_database())",
        []
      )

    GenServer.stop(conn)

    # The refusal says what was needed: the tables' figure, not the database's.
    backups(free_space_margin_bytes: 0, free_space: fn _ -> {:ok, 0} end)
    assert migrate() == {:exit, {:shutdown, 1}}
    out = output()
    by_tables = KilnCMS.Backups.Preflight.human(div(tables * 11, 10), :up)
    by_database = KilnCMS.Backups.Preflight.human(div(database * 11, 10), :up)
    assert out =~ "about #{by_tables} needed"
    if by_tables != by_database, do: refute(out =~ "about #{by_database} needed")
  end

  ## whose the .keep is (ADR 0099)

  describe "its own .keep" do
    test "names its owner, has the fixed mtime, and is recorded with both", %{dir: dir} do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      keep = Keep.path(dir, stamp_of(dir))
      token = File.read!(keep)
      assert token =~ ~r/\Akiln-keep:v1:pre-migrate:[0-9a-f]{32}\z/
      assert Keep.owner(keep) == {:kiln, :pre_migrate}

      mtime = Keep.mtime()
      assert %{"keep" => [_, _, _, ^token], "keep_mtime" => ^mtime} = status(dir)
    end

    test "is published whole: paused around the link, it is never empty", %{dir: dir} do
      pause_links!()
      test = self()

      boot =
        Task.async(fn ->
          Migrate.run(KilnCMS.Repo,
            migrations: fn _ -> @pending end,
            runner: fn _ -> :ran end,
            shell: fn line -> send(test, {:line, line}) end,
            root: "/nonexistent-root-for-tests"
          )
        end)

      assert_receive {:linking, pid, keep}, 10_000
      assert Keep.owner(keep) == :none
      refute File.exists?(keep)
      send(pid, :go)
      assert_receive {:linked, ^pid, ^keep}, 10_000
      assert Keep.owner(keep) == {:kiln, :pre_migrate}
      assert keep == Keep.path(dir, stamp_of(dir))
      send(pid, :go)
      assert Task.await(boot, 10_000) == :ran
      refute Enum.any?(db_files(dir), &String.starts_with?(&1, ".kiln-keep"))
    end

    test "touched while migrating, it is the operator's: it stays, now and later",
         %{dir: dir} do
      touch = fn _repo ->
        [keep] = Path.wildcard(Path.join([dir, "db", "*.keep"]))
        {_, 0} = System.cmd("touch", [keep])
        raise "boom"
      end

      assert {:raise, _} = migrate(runner: touch)
      stamp = stamp_of(dir)
      keep = Keep.path(dir, stamp)
      lines()

      assert {:ok, :ran} = migrate()
      assert File.exists?(keep)
      assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)
      assert output() =~ "which is not this mechanism's and stays"

      # And when nothing fails.
      File.rm_rf!(dir)

      assert {:ok, :ran} =
               migrate(
                 runner: fn _ ->
                   [keep] = Path.wildcard(Path.join([dir, "db", "*.keep"]))
                   {_, 0} = System.cmd("touch", [keep])
                   :ran
                 end
               )

      assert File.exists?(Keep.path(dir, stamp_of(dir)))
      assert output() =~ "or was replaced, and stays"
    end

    test "after a remount (another device and inode) it is still found, and released",
         %{dir: dir} do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      stamp = stamp_of(dir)
      %{"keep" => [inode, major, minor, token]} = recorded = status(dir)

      File.write!(
        Migrate.status_path(dir),
        Jason.encode!(%{recorded | "keep" => [inode + 1, major + 1, minor + 1, token]})
      )

      assert {:ok, :ran} = migrate()
      assert %{"stamp" => ^stamp, "pinned_by_us" => true} = status(dir)
      refute File.exists?(Keep.path(dir, stamp))
    end

    test "a status from before (a bare token, no mtime): released by the old rule only",
         %{dir: dir, log: log} do
      for {name, change, released?} <- [
            {"the same file", & &1, true},
            {"another inode", fn [i, a, b, t] -> [i + 1, a, b, t] end, false},
            {"another device", fn [i, a, b, t] -> [i, a + 1, b, t] end, false},
            {"another token", fn [i, a, b, _t] -> [i, a, b, String.duplicate("b", 32)] end, false}
          ] do
        File.rm_rf!(dir)
        File.rm(log)
        assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
        stamp = stamp_of(dir)
        keep = Keep.path(dir, stamp)

        token = String.duplicate("0a", 16)
        File.write!(keep, token)
        stat = File.lstat!(keep)
        identity = [stat.inode, stat.major_device, stat.minor_device, token]

        old =
          status(dir) |> Map.delete("keep_mtime") |> Map.put("keep", change.(identity))

        File.write!(Migrate.status_path(dir), Jason.encode!(old))
        assert {:ok, :ran} = migrate()
        assert dumps(log) == 1, name
        assert File.exists?(keep) == not released?, name
        assert %{"stamp" => ^stamp, "pinned_by_us" => ^released?} = status(dir)
      end
    end

    test "a hold's file the status claims as ours is never deleted", %{dir: dir} do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      stamp = stamp_of(dir)
      keep = Keep.path(dir, stamp)
      File.rm!(keep)
      token = Keep.token(:hold)
      plant!(keep, token)
      stat = File.lstat!(keep)

      claimed = %{
        status(dir)
        | "keep" => [stat.inode, stat.major_device, stat.minor_device, token]
      }

      File.write!(Migrate.status_path(dir), Jason.encode!(claimed))
      assert {:ok, :ran} = migrate()
      assert File.read!(keep) == token
      assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)
    end
  end

  describe "the advice for a set with no .keep of ours" do
    # The command as printed, run as an operator would.
    defp follow_advice!(out, dir) do
      [_, command] = Regex.run(~r/[Rr]un `([^`]+)`/, out)
      at = String.replace(command, "BACKUP_DIR", "'#{dir}'")
      {_, 0} = System.cmd("sh", ["-c", at])
      command
    end

    test "makes what is there the operator's, so no later boot warns or deletes it",
         %{dir: dir} do
      for {name, put!, {:kiln, kind}} <- markers() do
        File.rm_rf!(dir)
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        keep = Keep.path(dir, stamp)
        put!.(keep)
        was = File.read!(keep)
        lines()

        assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end), name
        out = output()
        command = follow_advice!(out, dir)
        assert Keep.owner(keep) == :operator, name

        # A claim of a hold that hasn't started still finds its own token.
        if kind == :hold do
          assert command =~ ~r/\Atouch /
          assert {:ours, _} = Keep.match(keep, was)
        else
          assert command =~ ~r/\Aecho keep > /
        end

        refute out =~ if(kind == :hold, do: "`echo", else: "`touch"), name
        assert out =~ "once neither a restore nor a backup hold needs it", name
        # restore.sh db refuses without one of these.
        assert out =~ "RESTORE_KEEP_ADMIN=<an admin's email> scripts/restore.sh db", name
        assert out =~ "RESTORE_KEEP_ACCOUNTS=1 for a routine rollback", name

        adopted = File.read!(keep)

        for _boot <- 1..2 do
          assert {:ok, :ran} = migrate(), name
          refute output() =~ "WARNING: ", name
          assert File.read!(keep) == adopted, name
        end
      end
    end
  end

  describe "reuse (b), with a .keep already on the set" do
    test "a hold's, another Kiln owner's or an unreadable one: used all the same, never replaced",
         %{dir: dir, log: log} do
      for {name, put!, owner} <- markers(), not (owner == :operator) do
        File.rm_rf!(dir)
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        keep = Keep.path(dir, stamp)
        put!.(keep)
        before = snapshot!(keep)
        lines()

        assert {:ok, :ran} = within(&migrate/0, 20_000), name
        assert dumps(log) == 0, name
        assert snapshot!(keep) == before, name
        assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)
        assert stamp_of(dir) == stamp, name

        out = output()
        assert out =~ "WARNING: Pre-migrate backup #{stamp} can't be pinned", name
        assert out =~ "nothing this mechanism owns keeps backup #{stamp}", name
        assert out =~ ~r/run `(touch|echo keep >) BACKUP_DIR\/db\/kiln-#{stamp}.keep`/, name
        refute out =~ "Taking a new backup", name
        refute out =~ "have already run", name
      end
    end

    test "says that it is a hold's", %{dir: dir} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      plant!(Keep.path(dir, stamp), Keep.token(:hold))
      assert {:ok, :ran} = migrate()

      assert output() =~
               "#{stamp} can't be pinned: a backup hold for an editor operation owns its .keep"
    end

    test "any operator's: reused, as before, and it stays", %{dir: dir, log: log} do
      for {name, put!, :operator} <- markers() do
        File.rm_rf!(dir)
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        keep = Keep.path(dir, stamp)
        put!.(keep)
        before = snapshot!(keep)

        assert {:ok, :ran} = within(&migrate/0, 20_000), name
        assert dumps(log) == 0, name
        assert snapshot!(keep) == before, name
        assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)
      end
    end

    test "with no way to take another dump it makes no difference: no block, no override needed",
         %{base: base, dir: dir, log: log} do
      for {name, break!} <- [
            {"too little space", fn -> backups(free_space: fn _ -> {:ok, 1} end) end},
            {"pg_dump fails", fn -> fake_bin(base, log, :fail, :ok) end},
            {"no pg_dump",
             fn -> fake_bin(base, log, :ok, :ok, without: ["pg_dump"], only?: true) end}
          ],
          token <- [Keep.token(:hold), "kiln-keep:v2:hold:x", Keep.token(:pre_migrate)] do
        path = System.get_env("PATH")
        File.rm_rf!(dir)
        backups(free_space: fn _ -> {:ok, 1_000_000_000_000} end)
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        plant!(Keep.path(dir, stamp), token)
        lines()
        break!.()

        result = migrate()
        System.put_env("PATH", path)
        assert result == {:ok, :ran}, name
        assert_received :migrated
        out = output()
        refute out =~ "FAILED", name
        refute out =~ "BACKUP_BEFORE_ALLOW_FAILURE", name
        assert dumps(log) == 0, name
        assert File.read!(Keep.path(dir, stamp)) == token, name
        assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)
      end
    end

    test "a hold's linked after the check: the set is used, and the file is never ours",
         %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      theirs = Keep.path(dir, stamp)
      token = Keep.token(:hold)

      put_link!(fn tmp, keep ->
        if keep == theirs, do: plant!(theirs, token)
        File.ln(tmp, keep)
      end)

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0
      assert File.read!(theirs) == token
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
      assert output() =~ "#{stamp} can't be pinned: a backup hold"
    end

    test "one that keeps appearing and going: bounded, then the set as it is", %{
      dir: dir,
      log: log
    } do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      test = self()

      put_link!(fn _tmp, _keep ->
        send(test, :tried)
        {:error, :eexist}
      end)

      assert {:ok, :ran} = within(&migrate/0, 20_000)
      assert dumps(log) == 0
      assert_received :tried
      assert_received :tried
      refute_received :tried
      assert output() =~ "its .keep keeps changing"
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
    end

    test "with no set to reuse, a fresh dump whose own .keep is a hold's: one dump, not ours",
         %{dir: dir, log: log} do
      token = Keep.token(:hold)

      put_link!(fn tmp, keep ->
        plant!(keep, token)
        File.ln(tmp, keep)
      end)

      assert {:ok, :ran} = within(&migrate/0, 20_000)
      assert dumps(log) == 1
      assert %{"stamp" => fresh, "pinned_by_us" => false, "keep" => nil} = status(dir)
      assert File.read!(Keep.path(dir, fresh)) == token
      assert output() =~ "nothing this mechanism owns keeps backup #{fresh}"
    end
  end

  # (a) turns a failed (or interrupted) boot's set down, and (b) takes it. A
  # dump now would be of a database the failed migration may have changed.
  describe "a failed boot's set that (a) turns down and (b) takes" do
    defp edit_status!(dir, change),
      do: File.write!(Migrate.status_path(dir), Jason.encode!(change.(status(dir))))

    # Each also says what the second boot finds applied and pending.
    defp turned_down do
      [
        {"too old",
         fn status ->
           at = DateTime.utc_now() |> DateTime.add(-2, :hour) |> DateTime.to_iso8601()
           %{status | "at" => at}
         end, @pending},
        {"a restarted server, with no system identifier",
         fn status ->
           %{
             status
             | "database" => %{
                 status["database"]
                 | "postmaster_start" => "1.5",
                   "system_identifier" => nil
               }
           }
         end, @pending},
        {"a version it didn't expect", & &1, @pending ++ [{:up, 5, "five"}]}
      ]
    end

    # The failed boot's own manifest, or an in-app backup's, which records
    # no database and is reused whatever is pending.
    defp manifests do
      [
        {"pre-migrate", fn _dir -> :ok end},
        {"manual",
         fn dir ->
           manifest = Manifest.read(dir)
           :ok = Manifest.write(dir, %{manifest | trigger: "manual", database: nil})
         end}
      ]
    end

    # What is on the set: `put!` replaces the failed boot's own `.keep`.
    defp on_the_set do
      gone = fn put! ->
        fn keep ->
          File.rm!(keep)
          put!.(keep)
        end
      end

      others =
        for {name, put!, _owner} <- markers(),
            name in [
              "a hold's",
              "an unknown Kiln type",
              "an unreadable one",
              "an operator's empty one",
              "an operator's text"
            ],
            do: {name, gone.(put!), true}

      [{"the failed boot's own", fn _keep -> :ok end, true} | others] ++
        [
          {"an empty one, without hard links", gone.(&File.touch!/1), false},
          {"none, without hard links", &File.rm!/1, false}
        ]
    end

    test "is used, never replaced, and stays the one to restore, whatever .keep is on it",
         %{base: base, dir: dir, log: log} do
      database = Path.join(base, "database")
      dump_of!(base, log, database)

      for outcome <- ["running", "failed"],
          {manifest, manifest!} <- manifests(),
          {why, change, now} <- turned_down(),
          {marker, put!, links?} <- on_the_set() do
        name = Enum.join([outcome, manifest, why, marker], "; ")
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        File.write!(database, "whole")

        half_done = fn _repo ->
          File.write!(database, "half changed")
          raise "boom"
        end

        assert {:raise, _} = migrate(runner: half_done)
        stamp = stamp_of(dir)
        keep = Keep.path(dir, stamp)
        manifest!.(dir)
        edit_status!(dir, &change.(%{&1 | "outcome" => outcome}))
        put!.(keep)
        unless links?, do: put_link!(fn _tmp, _keep -> {:error, :enotsup} end)
        marker_before = if File.lstat(keep) != {:error, :enoent}, do: snapshot!(keep)
        lines()

        # It fails again, and the boot after that finds it again.
        test = self()

        boom = fn _repo ->
          send(test, {:while_migrating, status(dir)})
          raise "boom"
        end

        assert {:raise, _} =
                 within(fn -> migrate(migrations: fn _ -> now end, runner: boom) end, 20_000),
               name

        assert_received {:while_migrating, %{"stamp" => ^stamp, "outcome" => "running"}}
        out = output()
        # (b) took it: (a) did turn it down.
        assert out =~ "reusing (finished within", name
        refute out =~ "Taking a new backup", name
        refute out =~ "have already run", name
        assert dumps(log) == 1, name
        assert %{"stamp" => ^stamp, "outcome" => "failed"} = status(dir)

        assert {:ok, :ran} = within(fn -> migrate(migrations: fn _ -> now end) end, 20_000), name
        assert dumps(log) == 1, name
        assert %{"stamp" => ^stamp, "outcome" => "succeeded"} = status(dir)
        assert stamp_of(dir) == stamp, name
        assert dump!(dir, stamp) == "whole", name

        if marker_before,
          do: assert(snapshot!(keep) == marker_before, name),
          else: refute(File.exists?(keep), name)
      end
    end

    # An in-app backup's set: the status has no part in (b) taking it.
    test "with no status, or one that can't be read: the same", %{
      base: base,
      dir: dir,
      log: log
    } do
      database = Path.join(base, "database")
      dump_of!(base, log, database)

      for {state, put_status!} <- [
            {"none", fn _path -> :ok end},
            {"corrupt", &File.write!(&1, "{")},
            {"of another version", &File.write!(&1, ~s({"version":2}))},
            {"unreadable",
             fn path ->
               File.write!(path, "{}")
               File.chmod!(path, 0o000)
             end}
          ],
          {marker, put!} <- refused_markers() do
        name = "#{state}; #{marker}"
        File.rm_rf!(dir)
        File.rm(log)
        File.write!(database, "half changed")
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        keep = Keep.path(dir, stamp)
        put!.(keep)
        before = snapshot!(keep)
        put_status!.(Migrate.status_path(dir))

        assert {:ok, %{"stamp" => ^stamp, "outcome" => "running"}} =
                 within(fn -> migrate(runner: fn _ -> status(dir) end) end, 20_000),
               name

        assert dumps(log) == 0, name
        assert dump!(dir, stamp) == "dump", name
        assert snapshot!(keep) == before, name
      end
    end

    # Nothing is recorded, so nothing but the set itself is left to go by.
    test "a status that can't be written, overridden, and the boot after it: still that set",
         %{base: base, dir: dir, log: log} do
      database = Path.join(base, "database")
      dump_of!(base, log, database)

      for held_when <- [:before, :after], {marker, put!} <- refused_markers() do
        name = "#{marker}, #{held_when} the first boot"
        File.rm_rf!(dir)
        File.rm(log)
        File.write!(database, "whole")
        stamp = stamp_ago(60)
        plant_backup(dir, stamp, 60)
        keep = Keep.path(dir, stamp)
        if held_when == :before, do: put!.(keep)
        block_status!(dir)
        before(allow_failure: [:migrate])

        half_done = fn _repo ->
          File.write!(database, "half changed")
          raise "boom"
        end

        assert {:raise, %RuntimeError{}} = within(fn -> migrate(runner: half_done) end, 20_000)
        out = output()
        assert out =~ "Could not write the pre-migrate status file", name
        assert dumps(log) == 0, name

        before([])
        File.rmdir!(Migrate.status_path(dir))
        if held_when == :after, do: put!.(keep)
        marker_before = snapshot!(keep)
        assert {:ok, :ran} = within(&migrate/0, 20_000), name
        assert dumps(log) == 0, name
        assert %{"stamp" => ^stamp, "outcome" => "succeeded"} = status(dir)
        assert dump!(dir, stamp) == "dump", name
        assert snapshot!(keep) == marker_before, name
      end
    end

    test "with nothing to reuse: exactly one dump, as ever, after a week-old status too",
         %{dir: dir, log: log} do
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1

      for {name, put!} <- refused_markers() do
        File.rm_rf!(dir)
        File.rm(log)
        assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
        old = stamp_of(dir)
        File.rm!(Keep.path(dir, old))
        put!.(Keep.path(dir, old))

        # Reuse (b) is on, and its set is as old.
        week_ago = DateTime.add(DateTime.utc_now(), -7, :day)
        edit_status!(dir, &%{&1 | "at" => DateTime.to_iso8601(week_ago)})
        :ok = Manifest.write(dir, %{Manifest.read(dir) | finished_at: week_ago})

        assert {:ok, :ran} = migrate()
        assert dumps(log) == 2, name
        assert %{"stamp" => fresh, "pinned_by_us" => true} = status(dir)
        refute fresh == old, name
      end
    end
  end

  describe "reuse (a), with a hold's .keep on the recorded set" do
    # A boot that failed, whose marker then became a hold's.
    defp failed_boot!(dir, put!) do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      stamp = stamp_of(dir)
      keep = Keep.path(dir, stamp)
      File.rm!(keep)
      put!.(keep)
      lines()
      {stamp, keep, snapshot!(keep)}
    end

    defp partly, do: [{:up, 1, "one"}, {:up, 2, "two"}, {:down, 3, "three"}]

    # Whose `.keep` can go while the migrations run.
    defp refused_markers do
      for {name, put!, owner} <- markers(),
          match?({:unreadable, _}, owner) or owner in [{:kiln, :hold}, {:kiln, :unknown}],
          do: {name, put!}
    end

    # Equal versions (first) say no more than different ones: a version is
    # recorded only once its migration has finished, so one may have changed
    # the database and not be listed.
    defp states do
      [
        {"the same versions", @pending},
        {"part of them applied", partly()},
        {"the same pending, another applied",
         [{:up, 1, "one"}, {:up, 2, "two"}, {:down, 2, "two"}, {:down, 3, "three"}]},
        {"the same applied, fewer pending", [{:up, 1, "one"}, {:down, 2, "two"}]}
      ]
    end

    test "whoever owns it and whatever is applied by now: the set stays, and no dump is tried",
         %{dir: dir, log: log} do
      # Reuse (b) could take the recorded set too: (a) alone is tested.
      before(migrate_reuse_minutes: 0)

      for {owner, put!} <- refused_markers(), {state, now} <- states() do
        name = "#{owner}, #{state}"
        File.rm_rf!(dir)
        File.rm(log)
        {stamp, keep, before} = failed_boot!(dir, put!)

        # It fails again, and then succeeds: never a second dump, never ours.
        assert {:raise, _} =
                 within(
                   fn ->
                     migrate(migrations: fn _ -> now end, runner: fn _ -> raise "boom" end)
                   end,
                   20_000
                 ),
               name

        assert %{"stamp" => ^stamp, "outcome" => "failed", "pinned_by_us" => false, "keep" => nil} =
                 status(dir)

        out = output()
        assert out =~ "WARNING: Pre-migrate backup #{stamp} can't be pinned", name
        assert out =~ "it stays the one to restore", name
        assert out =~ ~r/Run `(touch|echo keep >) BACKUP_DIR\/db\/kiln-#{stamp}.keep` now/, name
        refute out =~ "kept by BACKUP_DIR", name
        refute out =~ "Taking a new backup", name
        # Nothing here knows whether they have.
        refute out =~ "have already run", name

        assert {:ok, :ran} = within(fn -> migrate(migrations: fn _ -> now end) end, 20_000), name
        assert dumps(log) == 1, name
        assert %{"stamp" => ^stamp, "outcome" => "succeeded"} = status(dir)
        out = output()
        assert out =~ "it had no .keep of this mechanism's", name
        refute out =~ "Taking a new backup", name
        assert snapshot!(keep) == before, name
      end
    end

    # A `pg_dump` that copies `database`, so a dump shows when it was taken.
    defp dump_of!(base, log, database) do
      bin = fake_bin(base, log, :ok, :ok)

      script(bin, "pg_dump", """
      echo "$@" >> '#{log}'
      for a in "$@"; do case "$a" in --file=*) f="${a#--file=}";; esac; done
      cp '#{database}' "$f"
      """)
    end

    defp dump!(dir, stamp), do: File.read!(Path.join([dir, "db", "kiln-db-#{stamp}.dump"]))

    test "a non-transactional migration failed part-way, its version not recorded: the set stays",
         %{base: base, dir: dir, log: log} do
      before(migrate_reuse_minutes: 0)
      database = Path.join(base, "database")
      dump_of!(base, log, database)

      for {name, put!} <- refused_markers() do
        File.rm_rf!(dir)
        File.rm(log)
        File.write!(database, "whole")

        half_done = fn _repo ->
          File.write!(database, "half changed")
          raise "boom"
        end

        assert {:raise, _} = migrate(runner: half_done)
        stamp = stamp_of(dir)
        File.rm!(Keep.path(dir, stamp))
        put!.(Keep.path(dir, stamp))

        # The second boot sees exactly the versions the first one recorded.
        assert {:raise, _} =
                 within(fn -> migrate(runner: fn _ -> raise "boom" end) end, 20_000),
               name

        assert dumps(log) == 1, name
        assert %{"stamp" => ^stamp, "outcome" => "failed"} = status(dir)
        assert stamp_of(dir) == stamp, name
        assert dump!(dir, stamp) == "whole", name
      end
    end

    test "a server arriving while another migrates: its set stays the one to restore",
         %{base: base, dir: dir, log: log} do
      before(migrate_reuse_minutes: 0)
      database = Path.join(base, "database")
      dump_of!(base, log, database)

      for {name, put!} <- refused_markers() do
        File.rm_rf!(dir)
        File.rm(log)
        File.write!(database, "whole")
        test = self()

        # A has let go of the lock, and is part-way through a migration no
        # version is recorded for yet.
        a =
          Task.async(fn ->
            migrate(
              runner: fn _repo ->
                File.write!(database, "half changed")
                send(test, {:a_migrating, self()})

                receive do
                  :go -> :ran
                after
                  20_000 -> :ran
                end
              end
            )
          end)

        assert_receive {:a_migrating, a_pid}, 10_000
        stamp = stamp_of(dir)
        keep = Keep.path(dir, stamp)
        File.rm!(keep)
        put!.(keep)
        before = snapshot!(keep)

        # B arrives. While it migrates too, the status still names A's set.
        assert {:ok, %{"stamp" => ^stamp, "outcome" => "running", "pinned_by_us" => false}} =
                 within(fn -> migrate(runner: fn _ -> status(dir) end) end, 20_000),
               name

        assert dumps(log) == 1, name
        assert stamp_of(dir) == stamp, name
        assert dump!(dir, stamp) == "whole", name

        send(a_pid, :go)
        assert {:ok, :ran} = Task.await(a, 20_000)
        assert %{"stamp" => ^stamp, "outcome" => "succeeded"} = status(dir)
        assert snapshot!(keep) == before, name
      end
    end

    test "one that keeps appearing and going: bounded, the set stays, and no dump is tried",
         %{dir: dir, log: log} do
      before(migrate_reuse_minutes: 0)
      {stamp, keep, _before} = failed_boot!(dir, &plant!(&1, Keep.token(:hold)))
      File.rm!(keep)
      test = self()

      put_link!(fn tmp, at ->
        if at == keep do
          send(test, :tried)
          {:error, :eexist}
        else
          File.ln(tmp, at)
        end
      end)

      assert {:ok, :ran} = within(&migrate/0, 20_000)
      for _ <- 1..2, do: assert_received(:tried)
      refute_received :tried
      assert dumps(log) == 1
      assert output() =~ "its .keep keeps changing"
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
    end

    test "with no way to take another dump it makes no difference: none is tried, nothing blocks",
         %{base: base, dir: dir, log: log} do
      for break! <- [
            fn -> backups(free_space: fn _ -> {:ok, 1} end) end,
            fn -> fake_bin(base, log, :fail, :ok) end
          ] do
        File.rm_rf!(dir)
        File.rm(log)
        backups(free_space: fn _ -> {:ok, 1_000_000_000_000} end)
        fake_bin(base, log, :ok, :ok)
        {stamp, _keep, _before} = failed_boot!(dir, &plant!(&1, Keep.token(:hold)))
        break!.()

        assert {:ok, :ran} = migrate()
        assert dumps(log) == 1
        out = output()
        refute out =~ "Taking a new backup"
        refute out =~ "after all"
        assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
      end
    end

    test "following the warning's advice (touch) makes it an operator's: reused, no warning",
         %{dir: dir, log: log} do
      {stamp, keep, _before} = failed_boot!(dir, &plant!(&1, Keep.token(:hold)))
      {_, 0} = System.cmd("touch", [keep])
      assert {:ok, :ran} = migrate(migrations: fn _ -> partly() end)
      assert dumps(log) == 1
      refute output() =~ "WARNING"
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
      assert File.exists?(keep)
    end
  end

  describe "without hard links" do
    setup do
      put_link!(fn _tmp, _keep -> {:error, :enotsup} end)
    end

    test "a fresh dump's .keep is created exclusively, and released", %{dir: dir, log: log} do
      test = self()

      runner = fn _ ->
        [keep] = Path.wildcard(Path.join([dir, "db", "*.keep"]))
        send(test, {:owner, Keep.owner(keep)})
        :ran
      end

      assert {:ok, :ran} = migrate(runner: runner)
      assert_received {:owner, {:kiln, :pre_migrate}}
      assert dumps(log) == 1
      assert %{"pinned_by_us" => true} = status(dir)
      stamp = stamp_of(dir)
      assert db_files(dir) == ["kiln-db-#{stamp}.dump", "kiln-db-#{stamp}.sha256"]
    end

    test "a restart finds its own .keep, makes no new one, and releases it", %{
      dir: dir,
      log: log
    } do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
      assert %{"pinned_by_us" => true} = status(dir)
      refute File.exists?(Keep.path(dir, stamp_of(dir)))
    end

    test "an empty .keep on a set to reuse isn't read as an operator's, and the set is used",
         %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      keep = Keep.path(dir, stamp)
      File.write!(keep, "")

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
      assert File.read!(keep) == ""
      assert output() =~ "it may be one a stopped boot didn't finish writing"
    end

    test "one with an operator's text still is", %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      File.write!(Keep.path(dir, stamp), "mine")
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 0
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
    end

    # A failed boot's set, its `.keep` gone.
    defp failed_boot_unpinned!(dir) do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      stamp = stamp_of(dir)
      File.rm!(Keep.path(dir, stamp))
      lines()
      stamp
    end

    # Nothing ran, no dump took the set's place, and the status (a failed
    # boot's names the set, a recent set has none) is as it was.
    defp assert_blocked_over_the_keep(dir, log, stamp, dumped, recorded) do
      assert migrate() == {:exit, {:shutdown, 1}}
      refute_received :migrated
      assert output() =~ "Could not write the .keep marker in BACKUP_DIR"
      assert dumps(log) == dumped
      refute File.exists?(Keep.path(dir, stamp))
      assert File.exists?(Path.join([dir, "db", "kiln-db-#{stamp}.dump"]))
      assert File.read(Migrate.status_path(dir)) == recorded
    end

    # What is on the set while the migrations run, and what the status says.
    defp while_migrating(dir, result) do
      fn _repo ->
        %{"stamp" => stamp} = recorded = status(dir)
        result.({Keep.owner(Keep.path(dir, stamp)), recorded})
      end
    end

    test "a restart's set whose .keep is gone gets one by exclusive create, as main gave it",
         %{dir: dir, log: log} do
      # Not `before/1`, which would put the hard link back.
      put_before!(:migrate_reuse_minutes, 0)
      stamp = failed_boot_unpinned!(dir)
      keep = Keep.path(dir, stamp)

      # It fails again: pinned, and ours.
      boom = while_migrating(dir, fn seen -> raise ArgumentError, inspect(seen) end)
      assert {:raise, %ArgumentError{message: seen}} = migrate(runner: boom)
      assert seen =~ "{:kiln, :pre_migrate}"
      token = File.read!(keep)

      assert %{"stamp" => ^stamp, "pinned_by_us" => true, "keep" => [_, _, _, ^token]} =
               status(dir)

      refute output() =~ "WARNING"

      # And released by the boot that succeeds.
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
      refute File.exists?(keep)
      assert output() =~ "its .keep is released"
    end

    test "a recent set gets one by exclusive create too, with no dump, and it is released",
         %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)

      assert {:ok, {{:kiln, :pre_migrate}, %{"stamp" => ^stamp, "pinned_by_us" => true}}} =
               migrate(runner: while_migrating(dir, & &1))

      out = output()
      assert out =~ "pinned by db/kiln-#{stamp}.keep"
      refute out =~ "WARNING"
      assert dumps(log) == 0
      refute File.exists?(Keep.path(dir, stamp))
    end

    # At the link, as another process got there first.
    test "something there by then is judged as ever, never overwritten and never ours",
         %{dir: dir, log: log} do
      for reuse <- [:restart, :recent], {name, put!, owner} <- markers() do
        name = "#{reuse}: #{name}"
        File.rm_rf!(dir)
        File.rm(log)
        backups(free_space: fn _ -> {:ok, 1_000_000_000_000} end)
        put_link!(fn _tmp, _keep -> {:error, :enotsup} end)

        stamp =
          if reuse == :restart do
            failed_boot_unpinned!(dir)
          else
            stamp = stamp_ago(60)
            plant_backup(dir, stamp, 60)
            stamp
          end

        dumped = dumps(log)
        keep = Keep.path(dir, stamp)
        test = self()

        # Made beside it and moved in: a FIFO can only be made by the test.
        put!.(keep <> ".planted")
        on_exit(fn -> unblock(keep) end)

        put_link!(fn _tmp, at ->
          if at == keep do
            File.rename!(keep <> ".planted", keep)
            send(test, {:planted, snapshot!(keep)})
          end

          {:error, :enotsup}
        end)

        assert {:ok, :ran} = within(&migrate/0, 20_000), name
        assert_received {:planted, before}
        assert snapshot!(keep) == before, name
        assert dumps(log) == dumped, name

        assert %{"stamp" => ^stamp, "pinned_by_us" => false, "keep" => nil} = status(dir)

        relied_on? =
          (owner == :operator and before.size > 0) or
            (owner == {:kiln, :pre_migrate} and reuse == :restart)

        # An empty one may be a stopped boot's, and a directory's or a
        # link's size says nothing.
        if before.type == :regular,
          do: assert(output() =~ "nothing this mechanism owns" == not relied_on?, name),
          else: lines()
      end
    end

    test "a .keep that can't be created blocks, as on main, and the set stays the one to restore",
         %{dir: dir, log: log} do
      on_exit(fn -> File.chmod(Path.join(dir, "db"), 0o700) end)

      for reuse <- [:restart, :recent] do
        File.chmod(Path.join(dir, "db"), 0o700)
        File.rm_rf!(dir)
        File.rm(log)
        backups(free_space: fn _ -> {:ok, 1_000_000_000_000} end)
        put_link!(fn _tmp, _keep -> {:error, :enotsup} end)

        stamp =
          if reuse == :restart do
            failed_boot_unpinned!(dir)
          else
            stamp = stamp_ago(60)
            plant_backup(dir, stamp, 60)
            stamp
          end

        dumped = dumps(log)
        recorded = File.read(Migrate.status_path(dir))

        put_link!(fn _tmp, _keep ->
          File.chmod!(Path.join(dir, "db"), 0o500)
          {:error, :enotsup}
        end)

        assert_blocked_over_the_keep(dir, log, stamp, dumped, recorded)
      end
    end

    test "one a crash left empty on a restart's set: the set stays, and so does the file",
         %{dir: dir, log: log} do
      # Not `before/1`, which would put the hard link back.
      put_before!(:migrate_reuse_minutes, 0)
      stamp = failed_boot_unpinned!(dir)
      File.write!(Keep.path(dir, stamp), "")

      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
      assert File.read!(Keep.path(dir, stamp)) == ""
      assert output() =~ "it may be one a stopped boot didn't finish writing"
      assert %{"stamp" => ^stamp, "pinned_by_us" => false} = status(dir)
    end

    test "one this boot created goes again when the status can't be written", %{dir: dir} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      File.mkdir_p!(Migrate.status_path(dir))

      assert migrate() == {:exit, {:shutdown, 1}}
      refute_received :migrated
      assert output() =~ "Could not write the pre-migrate status file"
      refute File.exists?(Keep.path(dir, stamp))
    end
  end

  # A network filesystem can make the link, answer with an error, and only
  # show the file a moment later.
  describe "a link that was made, with an error for an answer" do
    # The next look at `keep` after each link is `first`, and every look
    # after that is the real one, but for `rest`, which is given first.
    defp put_looks!(keep, first, rest \\ []) do
      {:ok, looks} = Agent.start_link(fn -> :not_linked end)

      put_link!(fn tmp, at ->
        :ok = File.ln(tmp, at)
        if at == keep.(), do: Agent.update(looks, fn _ -> [first | rest] end)
        {:error, :eio}
      end)

      put_before!(:keep_look, fn at, token ->
        planned = if at == keep.(), do: Agent.get_and_update(looks, &next_look/1), else: :real
        if planned == :real, do: real_look(at, token), else: planned
      end)
    end

    # As `put_looks!/3`, for whichever set is linked to, with `answer` from
    # the link.
    defp put_looks_after!(answer, looks) do
      {:ok, agent} = Agent.start_link(fn -> :not_linked end)

      put_link!(fn tmp, at ->
        :ok = File.ln(tmp, at)
        Agent.update(agent, fn _ -> looks end)
        {:error, answer}
      end)

      put_before!(:keep_look, fn at, token ->
        planned =
          if String.ends_with?(at, ".keep"),
            do: Agent.get_and_update(agent, &next_look/1),
            else: :real

        if planned == :real, do: real_look(at, token), else: planned
      end)
    end

    test "answered as taken, or missed twice: still ours, and released", %{dir: dir, log: log} do
      for reuse <- [:restart, :recent, :fresh],
          {answer, looks} <- [
            {:eexist, [:missing]},
            {:eexist, [{:error, :eio}]},
            {:eio, [:missing, :missing]}
          ] do
        name = "#{reuse}, #{answer}, #{inspect(looks)}"
        put_before!(:keep_look, &real_look/2)
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        backups(free_space: fn _ -> {:ok, 1_000_000_000_000} end)
        if reuse != :fresh, do: reused_set!(dir, reuse)
        dumped = dumps(log)
        put_looks_after!(answer, looks)

        assert {:ok, {{:kiln, :pre_migrate}, %{"pinned_by_us" => true, "stamp" => stamp}}} =
                 migrate(runner: while_migrating(dir, & &1)),
               name

        assert dumps(log) - dumped == if(reuse == :fresh, do: 1, else: 0), name
        refute output() =~ "WARNING", name
        refute File.exists?(Keep.path(dir, stamp)), name
      end
    end

    test "a temporary file that can't be read back: the .keep is created directly, on any set",
         %{dir: dir, log: log} do
      for reuse <- [:restart, :recent, :fresh] do
        put_before!(:keep_look, &real_look/2)
        File.rm_rf!(dir)
        File.rm(log)
        if reuse != :fresh, do: reused_set!(dir, reuse)
        dumped = dumps(log)

        put_before!(:keep_look, fn at, token ->
          if String.ends_with?(at, ".tmp"), do: {:error, :eio}, else: real_look(at, token)
        end)

        assert {:ok, {{:kiln, :pre_migrate}, %{"pinned_by_us" => true, "stamp" => stamp}}} =
                 migrate(runner: while_migrating(dir, & &1)),
               "#{reuse}"

        assert dumps(log) - dumped == if(reuse == :fresh, do: 1, else: 0)
        refute File.exists?(Keep.path(dir, stamp))
      end
    end

    # `show` puts the failed boot's own `.keep` back, and answers as a
    # filesystem that can't link, or a temporary file that can't be read.
    defp hidden_until!(:link, show),
      do: put_link!(fn _tmp, _at -> show.() && {:error, :enotsup} end)

    defp hidden_until!(:temporary_file, show) do
      put_before!(:keep_look, fn at, token ->
        if String.ends_with?(at, ".tmp"),
          do: show.() && {:error, :eio},
          else: real_look(at, token)
      end)
    end

    test "a failed boot's own .keep, only seen once the create finds it: still ours, and released",
         %{dir: dir, log: log} do
      put_before!(:migrate_reuse_minutes, 0)

      for step <- [:link, :temporary_file] do
        put_before!(:keep_look, &real_look/2)
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
        keep = Keep.path(dir, stamp_of(dir))
        token = File.read!(keep)
        File.rename!(keep, keep <> ".hidden")
        hidden_until!(step, fn -> File.rename(keep <> ".hidden", keep) end)

        assert {:ok, {{:kiln, :pre_migrate}, %{"pinned_by_us" => true, "keep" => recorded}}} =
                 migrate(runner: while_migrating(dir, & &1)),
               "#{step}"

        assert List.last(recorded) == token
        assert dumps(log) == 1
        refute File.exists?(keep), "#{step}"
      end
    end

    test "then a create that fails otherwise: our file goes, and the boot is blocked",
         %{dir: dir, log: log} do
      on_exit(fn -> File.chmod(Path.join(dir, "db"), 0o700) end)

      for reuse <- [:restart, :recent] do
        put_before!(:keep_look, &real_look/2)
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        stamp = reused_set!(dir, reuse)
        dumped = dumps(log)
        recorded = File.read(Migrate.status_path(dir))
        keep = Keep.path(dir, stamp)

        # `db/` can't be used from the link on: not by its look, nor by the
        # create. It can again at the look that comes before our file goes.
        db = Path.join(dir, "db")
        {:ok, looks} = Agent.start_link(fn -> nil end)

        put_link!(fn tmp, at ->
          :ok = File.ln(tmp, at)
          File.chmod!(db, 0o000)
          Agent.update(looks, fn _ -> 1 end)
          {:error, :eio}
        end)

        put_before!(:keep_look, fn at, token ->
          look = if at == keep, do: Agent.get_and_update(looks, &{&1, &1 && &1 + 1})
          if look == 2, do: File.chmod!(db, 0o700)
          real_look(at, token)
        end)

        assert_blocked_over_the_keep(dir, log, stamp, dumped, recorded)
      end
    end

    defp next_look([look | later]), do: {look, later}
    defp next_look(none_planned), do: {:real, none_planned}

    defp real_look(at, token) do
      case Keep.read(at, 256) do
        {:ok, ^token, stat} -> {:ours, stat}
        {:ok, _other, _stat} -> :other
        :not_regular -> :other
        missing_or_error -> missing_or_error
      end
    end

    defp reused_set!(dir, :restart), do: failed_boot_unpinned!(dir)

    defp reused_set!(dir, :recent) do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      stamp
    end

    test "and not seen at first: found by the fallback as ours, and released", %{
      dir: dir,
      log: log
    } do
      for reuse <- [:restart, :recent], first <- [:missing, {:error, :eio}] do
        name = "#{reuse}, #{inspect(first)}"
        put_before!(:keep_look, &real_look/2)
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        stamp = reused_set!(dir, reuse)
        dumped = dumps(log)
        keep = Keep.path(dir, stamp)
        put_looks!(fn -> keep end, first)

        assert {:ok, {{:kiln, :pre_migrate}, seen}} =
                 migrate(runner: while_migrating(dir, & &1)),
               name

        assert %{"stamp" => ^stamp, "pinned_by_us" => true, "keep" => [_, _, _, _]} = seen
        assert dumps(log) == dumped, name
        out = output()
        refute out =~ "WARNING", name
        assert out =~ "its .keep is released", name
        refute File.exists?(keep), name
      end
    end

    # Its own file again, by the token, when it is removed.
    test "then one that can't be identified: it goes again, and the boot is blocked", %{
      dir: dir,
      log: log
    } do
      for reuse <- [:restart, :recent] do
        put_before!(:keep_look, &real_look/2)
        put_link!(&File.ln/2)
        File.rm_rf!(dir)
        File.rm(log)
        stamp = reused_set!(dir, reuse)
        dumped = dumps(log)
        recorded = File.read(Migrate.status_path(dir))
        keep = Keep.path(dir, stamp)

        # The publish's look; the fallback's; then `identify/2`'s.
        put_looks!(fn -> keep end, :missing, [:real, {:error, :eio}])

        assert_blocked_over_the_keep(dir, log, stamp, dumped, recorded)
      end
    end
  end

  describe "a status file that can't be written" do
    # Only a write of the status file fails: its name is taken by a
    # directory, which the rename can't replace. Reuse (b) doesn't read it
    # for a set that isn't a pre-migrate one.
    defp block_status!(dir) do
      File.rm(Migrate.status_path(dir))
      File.mkdir_p!(Migrate.status_path(dir))
    end

    test "a new pin this call created goes: a fresh dump's, and a reused set's",
         %{dir: dir, log: log} do
      block_status!(dir)
      assert migrate() == {:exit, {:shutdown, 1}}
      refute_received :migrated
      assert dumps(log) == 1
      refute Enum.any?(db_files(dir), &String.ends_with?(&1, ".keep"))

      File.rm_rf!(dir)
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      block_status!(dir)
      assert migrate() == {:exit, {:shutdown, 1}}
      assert dumps(log) == 1
      refute File.exists?(Keep.path(dir, stamp))
    end

    test "a reused pin an earlier boot created stays: it is that boot's recovery point",
         %{dir: dir, log: log} do
      assert {:raise, _} = migrate(runner: fn _ -> raise "boom" end)
      stamp = stamp_of(dir)
      keep = Keep.path(dir, stamp)
      token = File.read!(keep)
      recorded = status(dir)

      # The status reads as before, and can't be written: its temporary file
      # can't be created in BACKUP_DIR. `db/` still can be written.
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod(dir, 0o700) end)
      assert migrate() == {:exit, {:shutdown, 1}}
      File.chmod!(dir, 0o700)
      refute_received :migrated
      assert output() =~ "Could not write the pre-migrate status file"
      assert File.read!(keep) == token
      assert status(dir) == recorded

      # The next boot still finds it, and releases it.
      assert {:ok, :ran} = migrate()
      assert dumps(log) == 1
      refute File.exists?(keep)
    end

    test "an operator's on a reused set stays", %{dir: dir} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, 60)
      File.write!(Keep.path(dir, stamp), "")
      block_status!(dir)
      assert migrate() == {:exit, {:shutdown, 1}}
      assert File.exists?(Keep.path(dir, stamp))
    end
  end

  ## edges

  test "a stamp claimed in .claims steps forward", %{dir: dir} do
    now = ~U[2026-11-28 12:00:00Z]
    File.mkdir_p!(Path.join([dir, ".claims", "20261128-120000"]))
    assert {:ok, :ran} = migrate(now: now)
    assert stamp_of(dir) == "20261128-120001"
    # Someone else's claim is left alone.
    assert ls(Path.join(dir, ".claims")) == ["20261128-120000"]
  end

  test "a .keep replaced while migrating (a directory, another file) is not deleted",
       %{dir: dir} do
    for replace <- [
          fn keep ->
            File.rm!(keep)
            File.mkdir!(keep)
          end,
          fn keep ->
            File.rm!(keep)
            File.write!(keep, "operator")
          end,
          # Rewritten in place: the same inode, as Linux often hands a
          # deleted-then-recreated file. Only the token tells it apart.
          fn keep -> File.write!(keep, "operator") end
        ] do
      File.rm_rf!(dir)

      runner = fn _repo ->
        [keep] = Path.wildcard(Path.join([dir, "db", "*.keep"]))
        replace.(keep)
        :ran
      end

      assert {:ok, :ran} = migrate(runner: runner)
      assert [_kept] = Path.wildcard(Path.join([dir, "db", "*.keep"]))
    end
  end

  test "a stale pre-migrate claim and its partial are swept; others are left", %{dir: dir} do
    claims = Path.join(dir, ".claims")
    db = Path.join(dir, "db")
    File.mkdir_p!(db)
    old = System.os_time(:second) - 4 * 3600

    stale = "20260101-000000"
    File.mkdir_p!(Path.join(claims, stale))
    File.write!(Path.join([claims, stale, "pre-migrate"]), "")
    File.touch!(Path.join([claims, stale, "pre-migrate"]), old)
    File.write!(Path.join(db, "kiln-db-#{stale}.dump.partial"), "x")

    unmarked = "20260101-000001"
    File.mkdir_p!(Path.join(claims, unmarked))
    File.touch!(Path.join(claims, unmarked), old)
    File.write!(Path.join(db, "kiln-db-#{unmarked}.dump.partial"), "x")

    fresh = "20260101-000002"
    File.mkdir_p!(Path.join(claims, fresh))
    File.write!(Path.join([claims, fresh, "pre-migrate"]), "")

    assert {:ok, :ran} = migrate()

    assert ls(claims) == [unmarked, fresh]
    refute File.exists?(Path.join(db, "kiln-db-#{stale}.dump.partial"))
    assert File.exists?(Path.join(db, "kiln-db-#{unmarked}.dump.partial"))
  end

  ## the advisory lock

  describe "the advisory lock" do
    setup do
      config =
        KilnCMS.Repo.config()
        |> Keyword.drop([:pool, :pool_size, :name])
        |> Keyword.put(:pool_size, 1)

      {:ok, holder} = Postgrex.start_link(config)
      Process.unlink(holder)
      on_exit(fn -> GenServer.stop(holder) end)
      %{holder: holder}
    end

    test "a boot waits for another server's, then goes on", %{holder: holder, log: log} do
      {:ok, %{rows: [[true]]}} =
        Postgrex.query(holder, "SELECT pg_try_advisory_lock($1)", [Migrate.lock_key()])

      test = self()

      task =
        Task.async(fn ->
          Migrate.run(KilnCMS.Repo,
            migrations: fn _ -> @pending end,
            runner: fn _ -> :ran end,
            shell: fn line -> send(test, {:line, line}) end,
            root: "/nonexistent-root-for-tests"
          )
        end)

      Process.sleep(400)
      assert Task.yield(task, 0) == nil
      assert dumps(log) == 0
      {:ok, _} = Postgrex.query(holder, "SELECT pg_advisory_unlock($1)", [Migrate.lock_key()])

      assert Task.await(task, 10_000) == :ran
      assert dumps(log) == 1
      assert output() =~ "waiting for another server's to finish"
    end

    test "waiting past the timeout is a failure", %{holder: holder, dir: dir} do
      {:ok, %{rows: [[true]]}} =
        Postgrex.query(holder, "SELECT pg_try_advisory_lock($1)", [Migrate.lock_key()])

      before(migrate_timeout_ms: 200)
      assert_blocked(migrate(), dir)
      assert output() =~ "Another server's pre-migrate backup held the lock"
    end

    test "the lock is released before the migrations run, and a waiter reuses the backup",
         %{holder: holder, dir: dir, log: log} do
      test = self()

      runner = fn name ->
        fn _repo ->
          send(test, {:migrating, name, self()})

          receive do
            :go -> :ran
          end
        end
      end

      boot = fn name ->
        Task.async(fn ->
          Migrate.run(KilnCMS.Repo,
            migrations: fn _ -> @pending end,
            runner: runner.(name),
            shell: fn _ -> :ok end,
            root: "/nonexistent-root-for-tests"
          )
        end)
      end

      a = boot.(:a)
      assert_receive {:migrating, :a, a_pid}, 10_000

      # A is migrating, and the lock is free.
      assert %{rows: [[true]]} =
               Postgrex.query!(holder, "SELECT pg_try_advisory_lock($1)", [Migrate.lock_key()])

      Postgrex.query!(holder, "SELECT pg_advisory_unlock($1)", [Migrate.lock_key()])

      # B gets the lock while A migrates, reuses A's backup, and goes on.
      b = boot.(:b)
      assert_receive {:migrating, :b, b_pid}, 10_000
      assert dumps(log) == 1
      assert %{"outcome" => "running"} = status(dir)

      send(a_pid, :go)
      send(b_pid, :go)
      assert [:ran, :ran] = Task.await_many([a, b], 10_000)

      assert %{"outcome" => "succeeded"} = status(dir)
      assert Path.wildcard(Path.join([dir, "db", "*.keep"])) == []
    end

    test "two boots together take one backup", %{base: base, log: log} do
      fake_bin(base, log, {:sleep, 1}, :ok)
      {:ok, pending} = Agent.start_link(fn -> @pending end)

      boot = fn ->
        Migrate.run(KilnCMS.Repo,
          migrations: fn _ -> Agent.get(pending, & &1) end,
          runner: fn _ ->
            Agent.update(pending, fn list -> Enum.map(list, &put_elem(&1, 0, :up)) end)
            :ran
          end,
          shell: fn _ -> :ok end,
          root: "/nonexistent-root-for-tests"
        )
      end

      [a, b] = [Task.async(boot), Task.async(boot)]
      assert [:ran, :ran] = Task.await_many([a, b], 20_000)
      assert dumps(log) == 1
    end
  end

  ## the real tools

  @tag :pg_tools
  test "Release.migrate with the real pg_dump and migration list", %{dir: dir, base: base} do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(KilnCMS.Repo)
    # The real executables, not the fakes.
    System.put_env(
      "PATH",
      System.get_env("PATH")
      |> String.split(":")
      |> Enum.reject(&String.starts_with?(&1, base))
      |> Enum.join(":")
    )

    test = self()

    assert [:ran] =
             KilnCMS.Release.migrate(
               with_repo: fn repo, fun -> {:ok, fun.(repo), []} end,
               migrations: fn repo ->
                 Ecto.Migrator.migrations(repo) ++ [{:down, 99_991_231_000_000, "pending"}]
               end,
               runner: fn _ ->
                 send(test, :migrated)
                 :ran
               end,
               shell: fn _ -> :ok end,
               root: "/nonexistent-root-for-tests"
             )

    assert_received :migrated
    stamp = stamp_of(dir)
    [%{sha256: sha256}] = Manifest.read(dir).artifacts
    dump = Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
    assert :ok = KilnCMS.Backups.Checksum.recheck(dump, sha256, nil)
    # A real custom-format dump, which pg_restore reads.
    assert {_, 0} = System.cmd("pg_restore", ["--list", dump])
  end
end
