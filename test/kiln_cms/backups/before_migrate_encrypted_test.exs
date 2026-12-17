defmodule KilnCMS.Backups.Before.MigrateEncryptedTest do
  @moduledoc """
  The pre-migrate backup with backup encryption configured (#3824): the
  dump is sealed after `pg_restore --list` and kept only as `.dump.age`,
  a configuration that can't be applied blocks the boot rather than writing
  plaintext, and a recent set is reused only when it is encrypted the same
  way.

  As in `KilnCMS.Backups.Before.MigrateTest`, `pg_dump` and `pg_restore` are
  fake executables on `PATH` and the advisory lock is real. The cipher is
  `KilnCMS.Test.Sealer` (a reversible fake, and the real one where
  `:crypto` has ML-KEM-768). `async: false`: it changes `PATH`, the
  VM-wide backup env and the test cipher.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.{Artifact, Before, Checksum, Crypt, Manifest}
  alias KilnCMS.Backups.Before.Migrate
  alias KilnCMS.Test.{BackupKeys, FakeAge, Sealer}

  @moduletag :capture_log

  @pending [{:up, 1, "one"}, {:down, 2, "two"}, {:down, 3, "three"}]

  @without_ml_kem if(Crypt.available?(),
                    do: false,
                    else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                  )

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_premig_enc_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    File.mkdir_p!(base)

    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    before = Application.get_env(:kiln_cms, Before, [])
    crypt = Application.get_env(:kiln_cms, Crypt)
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

    key = BackupKeys.new_key()
    offline = BackupKeys.recipient_of(BackupKeys.new_key())

    on_exit(fn ->
      Sealer.use(:real)
      BackupKeys.restore(crypt)
      System.put_env("PATH", path)
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
      Application.put_env(:kiln_cms, Before, before)
      File.rm_rf!(base)
    end)

    log = Path.join(base, "pg_dump.log")
    fake_bin(base, log)
    ids = encrypt!(key, offline)
    %{base: base, dir: dir, log: log, key: key, offline: offline, ids: ids}
  end

  ## helpers

  defp encrypt!(key, offline, mode \\ :fake) do
    Sealer.use(mode)

    BackupKeys.configure(%{
      "BACKUP_ENCRYPTION_KEY" => key,
      "BACKUP_ENCRYPTION_RECIPIENT" => offline
    })

    Enum.sort([BackupKeys.key_id_of(key), BackupKeys.key_id_of(offline)])
  end

  # A `pg_dump` that logs its argv and the mode of the file it was given,
  # then writes "dump" into it; a `pg_restore` that accepts it.
  defp fake_bin(base, log) do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)

    script(bin, "pg_dump", """
    for a in "$@"; do case "$a" in --file=*) f="${a#--file=}";; esac; done
    echo "$(stat -f %Lp "$f" 2>/dev/null || stat -c %a "$f") $f" >> '#{log}'
    printf 'dump' > "$f"
    """)

    script(bin, "pg_restore", "exit 0\n")
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
  end

  defp script(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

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

  defp output do
    Stream.repeatedly(fn ->
      receive do
        {:line, line} -> line
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.join("\n")
  end

  defp dump_lines(log) do
    if File.exists?(log), do: String.split(File.read!(log), "\n", trim: true), else: []
  end

  defp db_files(dir) do
    case File.ls(Path.join(dir, "db")) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end

  defp stamp_of(dir) do
    [name] = Enum.filter(db_files(dir), &String.ends_with?(&1, ".dump.age"))
    {:ok, %{stamp: stamp}} = Artifact.parse_file(name)
    stamp
  end

  defp fake_open(path, key) do
    {:ok, identity} = Crypt.parse_identity(key)
    path |> File.stream!(65_536) |> FakeAge.decryptor().(identity) |> Enum.join()
  end

  # A manifest naming a verified `name` of `stamp` on disk, finished `ago` seconds back.
  defp plant_backup(dir, stamp, name, ago, extra \\ %{}) do
    db = Path.join(dir, "db")
    File.mkdir_p!(db)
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
        ok: true,
        components: ["db"],
        artifacts: [
          Map.merge(%{kind: "db", path: "db/" <> name, bytes: 4, verified: true}, extra)
        ]
      })
  end

  defp stamp_ago(seconds), do: Artifact.stamp(DateTime.add(DateTime.utc_now(), -seconds, :second))

  defp assert_blocked(result, dir) do
    assert result == {:exit, {:shutdown, 1}}
    refute_received :migrated
    refute Enum.any?(db_files(dir), &String.contains?(&1, ".dump"))
    refute Enum.any?(db_files(dir), &String.ends_with?(&1, ".keep"))
  end

  ## the dump

  test "sealed after its listing: only the .age file, hashed over its ciphertext", %{
    dir: dir,
    log: log,
    key: key,
    ids: ids
  } do
    assert {:ok, :ran} = migrate()
    assert_received :migrated
    stamp = stamp_of(dir)
    name = "kiln-db-#{stamp}.dump.age"

    # pg_dump wrote the plaintext partial, already 0600 when it started.
    assert [line] = dump_lines(log)
    assert line == "600 " <> Path.join([dir, "db", "kiln-db-#{stamp}.dump.partial"])

    assert db_files(dir) == [name, "kiln-db-#{stamp}.sha256"]
    path = Path.join([dir, "db", name])
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert fake_open(path, key) == "dump"

    {:ok, [{hex, ^name}]} =
      Checksum.parse_sidecar(Path.join([dir, "db", "kiln-db-#{stamp}.sha256"]))

    assert {:ok, ^hex, bytes} = Checksum.file(path)

    manifest = Manifest.read(dir)
    assert manifest.trigger == "pre-migrate"

    assert [%{path: "db/" <> ^name, sha256: ^hex, bytes: ^bytes, encrypted: true, key_ids: ^ids}] =
             manifest.artifacts

    assert output() =~ "Pre-migrate backup: took #{stamp}"
  end

  test "a failed migration names the .age file to restore", %{dir: dir} do
    boom = fn _repo -> raise "migration 3 failed" end
    assert {:raise, %RuntimeError{}} = migrate(runner: boom)
    stamp = stamp_of(dir)
    assert output() =~ "BACKUP_DIR/db/kiln-db-#{stamp}.dump.age, "
  end

  test "configured but unusable here (no ML-KEM-768) blocks the boot before any dump", %{
    dir: dir,
    log: log,
    key: key
  } do
    Sealer.use(:unavailable)
    assert_blocked(migrate(), dir)
    assert dump_lines(log) == []

    out = output()
    assert out =~ "Pre-migrate backup FAILED"
    assert out =~ "BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_RECIPIENT are set"
    assert out =~ "no ML-KEM-768"
    refute out =~ key
  end

  test "a cipher that fails blocks the boot, leaving no plaintext and no partial", %{
    dir: dir,
    log: log
  } do
    Sealer.use(:fail)
    assert_blocked(migrate(), dir)
    assert [_one] = dump_lines(log)
    assert output() =~ ~r/Could not encrypt kiln-db-\d{8}-\d{6}\.dump/
    assert db_files(dir) == []
  end

  test "a stale claim's .age partial is swept with its plaintext one", %{dir: dir} do
    claims = Path.join(dir, ".claims")
    db = Path.join(dir, "db")
    File.mkdir_p!(db)
    stale = "20260101-000000"
    File.mkdir_p!(Path.join(claims, stale))
    File.write!(Path.join([claims, stale, "pre-migrate"]), "")
    File.touch!(Path.join([claims, stale, "pre-migrate"]), System.os_time(:second) - 4 * 3600)
    File.write!(Path.join(db, "kiln-db-#{stale}.dump.partial"), "x")
    File.write!(Path.join(db, "kiln-db-#{stale}.dump.age.partial"), "x")

    assert {:ok, :ran} = migrate()
    refute File.exists?(Path.join(db, "kiln-db-#{stale}.dump.partial"))
    refute File.exists?(Path.join(db, "kiln-db-#{stale}.dump.age.partial"))
  end

  ## reuse

  test "(a) the next boot of the deploy reuses the earlier boot's .age dump", %{
    dir: dir,
    log: log
  } do
    boom = fn _repo -> raise "migration 3 failed" end
    assert {:raise, _} = migrate(runner: boom)
    stamp = stamp_of(dir)
    _ = output()

    assert {:ok, :ran} =
             migrate(
               migrations: fn _ -> [{:up, 1, "one"}, {:up, 2, "two"}, {:down, 3, "three"}] end
             )

    assert length(dump_lines(log)) == 1
    assert output() =~ "reusing (from an earlier boot of this deploy) #{stamp}"
  end

  describe "(b) a recent verified backup" do
    test "encrypted to the same keys is reused", %{dir: dir, log: log, ids: ids} do
      stamp = stamp_ago(60)

      plant_backup(dir, stamp, "kiln-db-#{stamp}.dump.age", 30, %{
        encrypted: true,
        key_ids: Enum.reverse(ids)
      })

      assert {:ok, :ran} = migrate()
      assert dump_lines(log) == []
      assert output() =~ "reusing (finished within BACKUP_BEFORE_MIGRATE_REUSE_MINUTES) #{stamp}"
    end

    test "in plaintext is not reused once encryption is on", %{dir: dir, log: log} do
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, "kiln-db-#{stamp}.dump", 30)

      assert {:ok, :ran} = migrate()
      assert [_fresh] = dump_lines(log)
      refute output() =~ "reusing"
    end

    test "encrypted to other keys is not reused", %{dir: dir, log: log, offline: offline} do
      stamp = stamp_ago(60)

      plant_backup(dir, stamp, "kiln-db-#{stamp}.dump.age", 30, %{
        encrypted: true,
        key_ids: [BackupKeys.key_id_of(offline)]
      })

      assert {:ok, :ran} = migrate()
      assert [_fresh] = dump_lines(log)
    end

    test "encrypted is not reused once encryption is off", %{dir: dir, log: log, ids: ids} do
      Application.delete_env(:kiln_cms, Crypt)
      stamp = stamp_ago(60)
      plant_backup(dir, stamp, "kiln-db-#{stamp}.dump.age", 30, %{encrypted: true, key_ids: ids})

      assert {:ok, :ran} = migrate()
      assert [_fresh] = dump_lines(log)
      assert Enum.any?(db_files(dir), &(&1 =~ ~r/\Akiln-db-\d{8}-\d{6}\.dump\z/))
    end
  end

  describe "with the real cipher" do
    @describetag skip: @without_ml_kem

    test "the dump decrypts, with either key, back to what pg_dump wrote", %{
      dir: dir,
      key: key
    } do
      offline_key = BackupKeys.new_key()
      encrypt!(key, BackupKeys.recipient_of(offline_key), :real)

      assert {:ok, :ran} = migrate()
      path = Path.join([dir, "db", "kiln-db-#{stamp_of(dir)}.dump.age"])

      for k <- [key, offline_key] do
        {:ok, identity} = Crypt.parse_identity(k)
        assert path |> File.stream!(65_536) |> Crypt.decrypt(identity) |> Enum.join() == "dump"
      end
    end
  end
end
