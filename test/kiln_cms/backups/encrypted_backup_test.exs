defmodule KilnCMS.Backups.EncryptedBackupTest do
  @moduledoc """
  In-app backups encrypted at creation (#3824, ADR 0112): the step chain with
  backup encryption configured writes every artifact as an age file to every
  recipient, decides that once per run, and never falls back to plaintext.

  The chain really runs `pg_dump` and `tar`. The cipher is
  `KilnCMS.Test.Sealer`: a reversible fake on any node (CI has no ML-KEM-768,
  #3851), and the real one in the round trips, which skip with the reason on
  a node without it. `async: false`: it changes the VM-wide PATH, the
  `Application` env and the test cipher.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum, Crypt, Manifest, WorkState}
  alias KilnCMS.Test.{BackupChain, BackupKeys, FakeAge, Sealer}

  @moduletag :capture_log
  @moduletag :pg_tools

  @without_ml_kem if(Crypt.available?(),
                    do: false,
                    else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                  )

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_bkenc_#{System.unique_integer([:positive])}")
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
    key = BackupKeys.new_key()
    offline = BackupKeys.recipient_of(BackupKeys.new_key())
    crypt = Application.get_env(:kiln_cms, KilnCMS.Backups.Crypt)

    on_exit(fn ->
      Sealer.use(:real)
      BackupKeys.restore(crypt)
      System.put_env("PATH", path)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{base: base, dir: dir, media: media, key: key, offline: offline}
  end

  # -- helpers ---------------------------------------------------------------

  defp encrypt!(key, offline, mode \\ :fake) do
    Sealer.use(mode)

    BackupKeys.configure(%{
      "BACKUP_ENCRYPTION_KEY" => key,
      "BACKUP_ENCRYPTION_RECIPIENT" => offline
    })

    Enum.sort([BackupKeys.key_id_of(key), BackupKeys.key_id_of(offline)])
  end

  defp plaintext! do
    Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
  end

  defp runs, do: Backups.list_runs!(actor: Backups.system())

  # The data files, sidecars and partials of `sub` (not the `.good` marker).
  defp files(dir, sub) do
    case File.ls(Path.join(dir, sub)) do
      {:ok, names} ->
        names |> Enum.reject(&(Artifact.parse_good_name(&1) != :error)) |> Enum.sort()

      {:error, :enoent} ->
        []
    end
  end

  # Every file under the stamp, with its size and mtime.
  defp snapshot(dir) do
    for sub <- ["db", "media", ".work"],
        path <- Path.wildcard(Path.join([dir, sub, "**"]), match_dot: true),
        File.regular?(path),
        into: %{} do
      stat = File.stat!(path, time: :posix)
      {path, {stat.size, stat.mtime, :crypto.hash(:sha256, File.read!(path))}}
    end
  end

  # A `tar` that fails on part 3 while the gate file exists.
  defp gate_tar(base) do
    bin = Path.join(base, "bin")
    File.mkdir_p!(bin)
    gate = Path.join(base, "tar.gate")
    real_tar = System.find_executable("tar")

    path = Path.join(bin, "tar")

    File.write!(path, """
    #!/bin/sh
    for a in "$@"; do
      case "$a" in
        *part03.tar.gz.*partial*)
          if [ -f "#{gate}" ]; then echo "tar: stubbed failure" >&2; exit 2; fi ;;
      esac
    done
    exec "#{real_tar}" "$@"
    """)

    File.chmod!(path, 0o755)
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    gate
  end

  defp fake_open(path, key) do
    {:ok, identity} = Crypt.parse_identity(key)
    path |> File.stream!(65_536) |> FakeAge.decryptor().(identity) |> Enum.join()
  end

  defp real_open(path, key) do
    {:ok, identity} = Crypt.parse_identity(key)
    path |> File.stream!(65_536) |> Crypt.decrypt(identity) |> Enum.join()
  end

  defp pg_restore_lists!(bytes, base) do
    file = Path.join(base, "decrypted.dump")
    File.write!(file, bytes)
    assert {_out, 0} = System.cmd("pg_restore", ["--list", file], stderr_to_stdout: true)
    File.rm!(file)
  end

  defp tar_lists!(bytes, base) do
    file = Path.join(base, "decrypted.tar.gz")
    File.write!(file, bytes)
    assert {out, 0} = System.cmd("tar", ["-tzf", file], stderr_to_stdout: true)
    File.rm!(file)
    out |> String.split("\n", trim: true) |> Enum.map(&Path.basename/1)
  end

  # -- not configured --------------------------------------------------------

  test "not configured: the same plaintext names and manifest as before", %{dir: dir} do
    plaintext!()
    assert :ok = BackupChain.run()
    [run] = runs()
    stamp = run.stamp

    assert files(dir, "db") == ["kiln-db-#{stamp}.dump", "kiln-db-#{stamp}.sha256"]

    assert files(dir, "media") -- [Artifact.sidecar_name(:media, stamp)] ==
             Artifact.set_names(stamp, 3)

    manifest = Manifest.read(dir)
    assert manifest.ok

    for artifact <- manifest.artifacts do
      refute Map.has_key?(artifact, :encrypted)
      refute Map.has_key?(artifact, :key_ids)
    end

    assert Enum.all?(run.artifacts, &(&1.encrypted? == false))
    refute Enum.any?(run.log, &(&1.message =~ "Encrypting"))
  end

  # -- configured (fake cipher) ----------------------------------------------

  test "configured: every artifact is an age file to every recipient, hashed over the ciphertext",
       %{base: base, dir: dir, key: key, offline: offline} do
    ids = encrypt!(key, offline)
    assert :ok = BackupChain.run()
    [run] = runs()
    stamp = run.stamp
    dump = "kiln-db-#{stamp}.dump.age"
    parts = Artifact.set_names(stamp, 3, true)

    # Only .age data files and the sidecars: no plaintext copy, no partial.
    assert files(dir, "db") == [dump, "kiln-db-#{stamp}.sha256"]
    assert files(dir, "media") == Enum.sort([Artifact.sidecar_name(:media, stamp) | parts])

    for name <- [dump | parts], sub = if(name == dump, do: "db", else: "media") do
      path = Path.join([dir, sub, name])
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      # Sealed to every recipient, not just the first: the offline key opens it too.
      assert path |> File.read!() |> FakeAge.key_ids() |> Enum.sort() == ids
    end

    # The sidecars list the .age names with the ciphertext's digest.
    {:ok, [{db_hex, ^dump}]} =
      Checksum.parse_sidecar(Path.join([dir, "db", "kiln-db-#{stamp}.sha256"]))

    assert {:ok, ^db_hex, _bytes} = Checksum.file(Path.join([dir, "db", dump]))

    {:ok, media_entries} =
      Checksum.parse_sidecar(Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)]))

    assert Enum.map(media_entries, &elem(&1, 1)) == parts

    for {hex, name} <- media_entries,
        do: assert({:ok, ^hex, _} = Checksum.file(Path.join([dir, "media", name])))

    # The manifest says encrypted, with the sorted key ids, on every entry.
    manifest = Manifest.read(dir)
    assert manifest.ok
    assert length(manifest.artifacts) == 4

    for artifact <- manifest.artifacts do
      assert artifact.encrypted == true
      assert artifact.key_ids == ids
      assert String.ends_with?(artifact.path, ".age")
    end

    assert Enum.find(manifest.artifacts, &(&1.kind == "db")).sha256 == db_hex

    # So does the Run.
    assert [db, media] = run.artifacts
    assert db.name == dump and db.encrypted? and db.key_ids == ids
    assert media.encrypted? and media.key_ids == ids
    assert Enum.map(media.parts, & &1["name"]) == parts
    assert Enum.any?(run.log, &(&1.step == "start" and &1.message =~ "to 2 key(s)"))

    # And the ciphertext opens to a dump pg_restore reads and archives tar lists.
    dir |> Path.join("db/" <> dump) |> fake_open(key) |> pg_restore_lists!(base)

    listed =
      Enum.flat_map(parts, fn name ->
        dir |> Path.join("media/" <> name) |> fake_open(key) |> tar_lists!(base)
      end)

    assert Enum.sort(listed) == Enum.map(1..6, &"f#{&1}.bin")
  end

  test "configured but unusable here (no ML-KEM-768): the run fails at its start, nothing written",
       %{dir: dir, key: key, offline: offline} do
    encrypt!(key, offline, :unavailable)
    assert {:error, {:encryption, message}} = BackupChain.run()

    assert message =~ "no ML-KEM-768"
    refute message =~ key

    assert [run] = runs()
    assert run.status == :failed
    assert run.error =~ "BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_RECIPIENT are set"

    assert files(dir, "db") == []
    assert files(dir, "media") == []
    refute File.exists?(Path.join(dir, "manifest.json"))
  end

  test "a cipher that fails mid-dump fails the run at once: no plaintext dump, no partial", %{
    dir: dir,
    key: key,
    offline: offline
  } do
    encrypt!(key, offline, :fail)
    assert {:error, {:seal, name, :invalid_recipient}} = BackupChain.run()

    assert [run] = runs()
    stamp = run.stamp
    assert name == "kiln-db-#{stamp}.dump"
    assert run.status == :failed
    assert run.error =~ "Could not encrypt kiln-db-#{stamp}.dump"

    # Not retried: the dump ran once and left nothing but its failure.
    assert files(dir, "db") == []
    assert files(dir, "media") == []
  end

  # The plaintext dump and its age file are on disk together for a moment: the
  # free-space check asks for twice the last dump's size.
  test "the free-space check counts the dump twice when encrypting", %{
    dir: dir,
    key: key,
    offline: offline
  } do
    db = Path.join(dir, "db")
    File.mkdir_p!(db)
    File.write!(Path.join(db, "kiln-db-20200101-000000.dump"), :binary.copy("x", 1_000_000))

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups),
        free_space_check: true,
        free_space_margin_bytes: 0,
        free_space: fn _path -> {:ok, 1_500_000} end
      )
    )

    encrypt!(key, offline)

    assert {:error, {:insufficient_space, %{component: :db, needed: 2_200_000}}} =
             BackupChain.run()

    plaintext!()
    assert :ok = BackupChain.run()
  end

  # -- one decision per run --------------------------------------------------

  describe "a resume" do
    test "with the same configuration reuses what was sealed", %{
      base: base,
      dir: dir,
      key: key,
      offline: offline
    } do
      ids = encrypt!(key, offline)
      gate = gate_tar(base)
      File.write!(gate, "")
      assert {:error, _} = BackupChain.run()
      File.rm!(gate)

      [failed] = runs()
      stamp = failed.stamp
      dump = Path.join([dir, "db", "kiln-db-#{stamp}.dump.age"])
      assert {:ok, state} = WorkState.read(WorkState.path(dir, stamp))
      assert %{"key_ids" => ^ids, "recipients" => [_, _]} = WorkState.encryption(state)
      refute inspect(state) =~ key
      before = File.stat!(dump, time: :posix).mtime

      assert :ok = BackupChain.resume(stamp)
      assert File.stat!(dump, time: :posix).mtime == before
      assert [run] = runs()
      assert run.status == :succeeded
      assert Enum.all?(Manifest.read(dir).artifacts, &(&1.encrypted and &1.key_ids == ids))
    end

    test "after the configuration changed is refused, leaving the stamp untouched", %{
      base: base,
      dir: dir,
      key: key,
      offline: offline
    } do
      encrypt!(key, offline)
      gate = gate_tar(base)
      File.write!(gate, "")
      assert {:error, _} = BackupChain.run()
      File.rm!(gate)
      [failed] = runs()
      stamp = failed.stamp
      files_before = snapshot(dir)
      manifest_before = File.read!(Path.join(dir, "manifest.json"))

      changes = [
        fn -> plaintext!() end,
        fn ->
          BackupKeys.configure(%{"BACKUP_ENCRYPTION_KEY" => key})
        end,
        fn ->
          BackupKeys.configure(%{
            "BACKUP_ENCRYPTION_RECIPIENT" => BackupKeys.recipient_of(BackupKeys.new_key())
          })
        end
      ]

      for change <- changes do
        change.()
        assert {:error, :encryption_changed} = BackupChain.resume(stamp)

        assert snapshot(dir) == files_before
        assert File.read!(Path.join(dir, "manifest.json")) == manifest_before
        assert [run] = runs()
        assert run.status == :failed
        assert run.error =~ "backup encryption"
        assert run.error =~ "Start a fresh backup instead"
      end

      # Back as it was, the same run resumes.
      encrypt!(key, offline)
      assert :ok = BackupChain.resume(stamp)
      assert [%{status: :succeeded}] = runs()
    end

    test "of a plaintext run once encryption is on is refused", %{
      base: base,
      dir: dir,
      key: key,
      offline: offline
    } do
      plaintext!()
      gate = gate_tar(base)
      File.write!(gate, "")
      assert {:error, _} = BackupChain.run()
      File.rm!(gate)
      [failed] = runs()
      files_before = snapshot(dir)

      encrypt!(key, offline)
      assert {:error, :encryption_changed} = BackupChain.resume(failed.stamp)
      assert snapshot(dir) == files_before
      refute Enum.any?(Map.keys(files_before), &String.ends_with?(&1, ".age"))
    end
  end

  # -- real cipher -----------------------------------------------------------

  describe "with the real cipher" do
    @describetag skip: @without_ml_kem

    test "the dump and every part decrypt, with either key, to what pg_restore and tar read", %{
      base: base,
      dir: dir,
      media: media,
      key: key
    } do
      offline_key = BackupKeys.new_key()
      encrypt!(key, BackupKeys.recipient_of(offline_key), :real)

      assert :ok = BackupChain.run()
      [run] = runs()
      stamp = run.stamp

      dump = Path.join([dir, "db", "kiln-db-#{stamp}.dump.age"])
      plaintext = real_open(dump, key)
      assert real_open(dump, offline_key) == plaintext
      pg_restore_lists!(plaintext, base)

      extracted = Path.join(base, "extracted")
      File.mkdir_p!(extracted)

      for name <- Artifact.set_names(stamp, 3, true) do
        archive = Path.join(base, "part.tar.gz")
        File.write!(archive, real_open(Path.join([dir, "media", name]), key))
        assert {_, 0} = System.cmd("tar", ["-xzf", archive, "-C", extracted])
      end

      for n <- 1..6 do
        assert File.read!(Path.join(extracted, "f#{n}.bin")) ==
                 File.read!(Path.join(media, "f#{n}.bin"))
      end
    end
  end
end
