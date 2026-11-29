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

  alias KilnCMS.Backups.{Artifact, Before, Manifest}
  alias KilnCMS.Backups.Before.Migrate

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
  defp migrate(opts \\ []) do
    test = self()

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
