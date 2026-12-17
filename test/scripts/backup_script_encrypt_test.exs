defmodule KilnCMS.Scripts.BackupScriptEncryptTest do
  @moduledoc """
  `scripts/backup.sh` encrypting what it writes (#3824): with
  `BACKUP_ENCRYPTION_RECIPIENT*` or `BACKUP_ENCRYPTION_KEY*` set, every dump
  and media part is an age file to every recipient, named `<name>.age`, its
  checksums over the ciphertext, its manifest entries carrying `encrypted`
  and the recipients' key ids (`KilnCMS.Backups.Crypt.key_id/1`). The
  variables are read with the app's rules (`KilnCMS.Backups.Crypt.Config`),
  and anything unusable fails before a byte is dumped.

  `age` is the stub in `KilnCMS.Test.AgeStub` (CI has no age 1.3); the last
  test runs the real one where it is installed. `pg_dump` / `pg_restore` are
  stubbed as in `KilnCMS.Scripts.BackupScriptTest`.

  `async: false`: it spawns processes and shares the tmp namespace with the
  other backup tests.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.{Checksum, Crypt}
  alias KilnCMS.Backups.Crypt.XWing
  alias KilnCMS.Test.AgeStub

  @moduletag :capture_log
  # CI's `backup_scripts_portability` job runs this file under bash 3.2 and
  # under bsdtar (`--only shell_portability`).
  @moduletag :shell_portability

  @mb 1_048_576
  @script Path.expand("../../scripts/backup.sh", __DIR__)
  @key_vars [
    "BACKUP_ENCRYPTION_RECIPIENT",
    "BACKUP_ENCRYPTION_RECIPIENT_FILE",
    "BACKUP_ENCRYPTION_KEY",
    "BACKUP_ENCRYPTION_KEY_FILE"
  ]

  tools = ["bash", "tar", "gzip", "find", "stat", "xargs", "mktemp", "head"]
  missing = Enum.reject(tools, &System.find_executable/1)
  sha_tool? = System.find_executable("sha256sum") || System.find_executable("shasum")

  cond do
    missing != [] -> @moduletag skip: "needs #{Enum.join(missing, ", ")} on PATH"
    !sha_tool? -> @moduletag skip: "needs sha256sum or shasum on PATH"
    true -> :ok
  end

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "kiln_backup_encrypt_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    media = Path.join(tmp, "uploads")
    backups = Path.join(tmp, "backups")
    bin = Path.join(tmp, "bin")
    scratch = Path.join(tmp, "scratch")
    for dir <- [media, bin, scratch, Path.join(backups, "db")], do: File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(tmp) end)

    for n <- 1..3, do: File.write!(Path.join(media, "f#{n}.bin"), :crypto.strong_rand_bytes(300))

    # Records each run and the mode of the file it writes, so a test can say
    # "pg_dump never ran" and "the plaintext was private from its first byte".
    pg_log = Path.join(tmp, "pg_dump.log")

    stub!(bin, "pg_dump", """
    #!/bin/sh
    for a in "$@"; do
      case "$a" in
        --file=*)
          printf 'PGDMP pretend dump' > "${a#--file=}"
          ls -l "${a#--file=}" | cut -c1-10 >> "#{pg_log}"
          ;;
      esac
    done
    """)

    stub!(bin, "pg_restore", "#!/bin/sh\nexit 0\n")
    stub_df!(bin, 1_099_511_627_776)

    age_log = Path.join(tmp, "age.log")
    AgeStub.install!(bin, log: age_log)

    %{
      tmp: tmp,
      media: media,
      backups: backups,
      bin: bin,
      scratch: scratch,
      pg_log: pg_log,
      age_log: age_log
    }
  end

  # Recipients the stub accepts: `age1pq1` and lowercase letters and digits.
  defp r(name), do: "age1pq1" <> name

  describe "recipient mode" do
    test "encrypts the dump and every media part to every recipient, sorted", ctx do
      text =
        "# backup keys\n#{r("zulu")}, #{String.upcase(r("alpha"))}\n\t#{r("mike")} #{r("zulu")}\n"

      assert {out, 0} =
               backup(ctx, "all", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", text},
                 {"BACKUP_MEDIA_PART_MB", "16"}
               ])

      assert out =~ "==> Encrypting this backup with age to 3 recipient(s)"
      recipients = [r("alpha"), r("mike"), r("zulu")]

      assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".age"))
      assert dump =~ ~r/^kiln-db-\d{8}-\d{6}\.dump\.age$/
      stamp = stamp_of(dump)
      assert files(ctx, "db") == ["kiln-db-#{stamp}.dump.age", "kiln-db-#{stamp}.sha256"]

      assert files(ctx, "media") == [
               "kiln-media-#{stamp}.sha256",
               "kiln-media-#{stamp}.tar.gz.age"
             ]

      dump_path = Path.join(ctx.backups, "db/" <> dump)
      assert {^recipients, "PGDMP pretend dump"} = AgeStub.open(File.read!(dump_path))

      archive = Path.join(ctx.backups, "media/kiln-media-#{stamp}.tar.gz.age")
      assert {^recipients, tarball} = AgeStub.open(File.read!(archive))
      assert tar_list(ctx, tarball) == ["./f1.bin", "./f2.bin", "./f3.bin"]

      # Checksums are over the ciphertext; the sidecars name the .age files.
      {:ok, dump_hex, _} = Checksum.file(dump_path)
      {:ok, archive_hex, _} = Checksum.file(archive)
      sidecar = Path.join(ctx.backups, "db/kiln-db-#{stamp}.sha256")
      assert File.read!(sidecar) == "#{dump_hex}  #{dump}\n"

      assert File.read!(Path.join(ctx.backups, "media/kiln-media-#{stamp}.sha256")) ==
               "#{archive_hex}  kiln-media-#{stamp}.tar.gz.age\n"

      ids = recipients |> Enum.map(&key_id/1) |> Enum.sort()
      manifest = manifest!(ctx)
      assert manifest["ok"]

      assert [%{"kind" => "db"} = d, %{"kind" => "media"} = m] = manifest["artifacts"]
      assert d["path"] == "db/#{dump}"
      assert d["sha256"] == dump_hex
      assert d["bytes"] == File.stat!(dump_path).size
      assert d["encrypted"] == true
      assert d["key_ids"] == ids
      assert m["path"] == "media/kiln-media-#{stamp}.tar.gz.age"
      assert m["sha256"] == archive_hex
      assert m["encrypted"] == true
      assert m["key_ids"] == ids

      # Private from the first byte, and nothing else left behind.
      assert private?(dump_path)
      assert private?(archive)
      assert File.read!(ctx.pg_log) == "-rw-------\n"
      assert File.ls!(ctx.scratch) == []

      # verify, with no key here, checks the ciphertext against the sidecars.
      assert {out, 0} = backup(ctx, "verify")
      assert out =~ "dump: encrypted (age), and this host has no key"
      assert out =~ "sha256: ok (kiln-db-#{stamp}.sha256)"
    end

    test "a set of several parts is encrypted part by part", ctx do
      File.rm_rf!(ctx.media)
      for n <- 1..3, do: sparse!(Path.join(ctx.media, "big#{n}.bin"), 9 * @mb)

      assert {_out, 0} =
               backup(ctx, "media", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")},
                 {"BACKUP_MEDIA_PART_MB", "16"}
               ])

      [sidecar] = ctx |> files("media") |> Enum.filter(&String.ends_with?(&1, ".sha256"))
      stamp = stamp_of(sidecar)
      names = for i <- 1..3, do: "kiln-media-#{stamp}.part0#{i}.tar.gz.age"
      assert files(ctx, "media") == Enum.sort([sidecar | names])

      lines =
        ctx.backups
        |> Path.join("media/" <> sidecar)
        |> File.read!()
        |> String.split("\n", trim: true)

      assert Enum.map(lines, &(&1 |> String.split("  ") |> List.last())) == names

      for {name, i} <- Enum.with_index(names, 1) do
        path = Path.join(ctx.backups, "media/" <> name)
        assert {[_], tarball} = AgeStub.open(File.read!(path))
        assert tar_list(ctx, tarball) == ["./big#{i}.bin"]
        assert private?(path)
      end
    end

    test "a recipients file, as the app reads it", ctx do
      file = Path.join(ctx.tmp, "recipients.txt")
      File.write!(file, "# one per line\r\n#{r("bravo")}\r\n\r\n#{r("alpha")}\r\n")

      assert {_out, 0} = backup(ctx, "db", [{"BACKUP_ENCRYPTION_RECIPIENT_FILE", file}])
      assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".age"))
      assert read_sealed(ctx, "db/" <> dump) == {[r("alpha"), r("bravo")], "PGDMP pretend dump"}
    end
  end

  describe "key mode" do
    test "the key's own recipient comes first; verify decrypts with the key", ctx do
      key = Path.join(ctx.tmp, "node.key")
      File.write!(key, "# created: today\n" <> AgeStub.identity() <> "\n")
      own = AgeStub.recipient()

      for {vars, expected} <- [
            {[{"BACKUP_ENCRYPTION_KEY_FILE", key}], [own]},
            {[{"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}], [own]},
            # The key's own recipient given again counts once.
            {[
               {"BACKUP_ENCRYPTION_KEY", AgeStub.identity()},
               {"BACKUP_ENCRYPTION_RECIPIENT", "#{r("zulu")},#{own},#{r("alpha")}"}
             ], [own, r("alpha"), r("zulu")]}
          ] do
        reset!(ctx)
        assert {out, 0} = backup(ctx, "all", vars), inspect(vars)
        refute out =~ "AGE-SECRET-KEY"

        assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".age"))
        stamp = stamp_of(dump)
        assert {^expected, "PGDMP pretend dump"} = read_sealed(ctx, "db/" <> dump)
        assert {^expected, _} = read_sealed(ctx, "media/kiln-media-#{stamp}.tar.gz.age")

        ids = expected |> Enum.map(&key_id/1) |> Enum.sort()
        assert Enum.all?(manifest_artifacts(ctx), &(&1["key_ids"] == ids and &1["encrypted"]))

        assert {out, 0} = backup(ctx, "verify", vars)
        assert out =~ "dump: ok (decrypted with the key from"
        assert out =~ "media: ok (decrypted with the key from"
      end

      # The key reached age-keygen on stdin only: never an argument of age or
      # age-keygen, never a file left behind.
      log = File.read!(ctx.age_log)
      assert log =~ "age-keygen|-y"
      refute log =~ "AGE-SECRET-KEY"
      refute log =~ "KILNTESTKEY"
      assert File.ls!(ctx.scratch) == []
    end

    test "a key file that holds no usable key is refused before the dump", ctx do
      key = Path.join(ctx.tmp, "node.key")

      for {body, why} <- [
            {"not a key\n", "age-keygen could not read a key in it"},
            {AgeStub.identity() <> "\n" <> AgeStub.other_identity() <> "\n",
             "it holds more than one key"}
          ] do
        File.write!(key, body)
        assert {out, 1} = backup(ctx, "db", [{"BACKUP_ENCRYPTION_KEY_FILE", key}])

        assert out =~
                 "BACKUP_ENCRYPTION_KEY_FILE is not an age post-quantum identity " <>
                   "(AGE-SECRET-KEY-PQ-1…): #{why}. Its value is not shown."

        refute File.exists?(ctx.pg_log)
      end
    end
  end

  describe "key ids" do
    # The manifest's key ids are KilnCMS.Backups.Crypt.key_id/1 of the
    # recipients Crypt.parse_recipients/1 reads from the same text: real
    # age1pq1 keys (pure Elixir, no ML-KEM needed), one in upper case, one
    # twice, with comments.
    test "match Crypt.key_id/1 of what Crypt.parse_recipients/1 reads", ctx do
      [a, b, c] =
        for _ <- 1..3 do
          key = XWing.derive(:crypto.strong_rand_bytes(32))
          to_string(%Crypt.Recipient{public_key: key.public_key})
        end

      text = "# keys\n#{a}, #{String.upcase(b)}\n#{c}\t#{a}\n"
      assert {:ok, parsed} = Crypt.parse_recipients(text)
      expected = parsed |> Enum.map(&Crypt.key_id/1) |> Enum.sort()
      assert length(expected) == 3

      assert {_out, 0} = backup(ctx, "all", [{"BACKUP_ENCRYPTION_RECIPIENT", text}])
      for artifact <- manifest_artifacts(ctx), do: assert(artifact["key_ids"] == expected)
    end
  end

  describe "refusals, before anything is dumped" do
    test "no age at all", ctx do
      path = path_without_age(ctx)
      env = [{"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")}, {"PATH", path}]

      assert {out, 1} = backup(ctx, "all", env)

      assert out =~
               "BACKUP_ENCRYPTION_RECIPIENT is set, so backups are encrypted, but age is not " <>
                 "installed: it needs age 1.3 or later and age-keygen on PATH"

      assert out =~ "Nothing was backed up, and backups are not written in plaintext instead"
      assert_nothing_dumped!(ctx)
      # `all` records the refusal for the console.
      manifest = manifest!(ctx)
      refute manifest["ok"]
      assert manifest["error"] =~ "age is not installed"
    end

    test "an age older than 1.3", ctx do
      AgeStub.install!(ctx.bin, old: true)

      for cmd <- ["db", "media", "all"] do
        assert {out, 1} = backup(ctx, cmd, [{"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}])

        assert out =~
                 "cannot read post-quantum keys: encrypting backups needs age 1.3 or later " <>
                   "(docs/backups.md, \"Encrypting backups\")",
               cmd

        assert_nothing_dumped!(ctx)
      end
    end

    test "a variable and its _FILE twin both set", ctx do
      file = Path.join(ctx.tmp, "r.txt")
      File.write!(file, r("alpha"))

      assert {out, 1} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")},
                 {"BACKUP_ENCRYPTION_RECIPIENT_FILE", file}
               ])

      assert out =~
               "Set BACKUP_ENCRYPTION_RECIPIENT or BACKUP_ENCRYPTION_RECIPIENT_FILE, not both"

      assert {out, 1} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_KEY", AgeStub.identity()},
                 {"BACKUP_ENCRYPTION_KEY_FILE", file}
               ])

      assert out =~ "both BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE are set"
      refute out =~ "AGE-SECRET-KEY"
      assert_nothing_dumped!(ctx)
    end

    test "recipients that are not age post-quantum recipients, never shown", ctx do
      prefix =
        "BACKUP_ENCRYPTION_RECIPIENT is not a list of age post-quantum recipients (age1pq1…): "

      for {value, why} <- [
            {"age1qyqszqgpqyqszqgpqyqszqgpqyqszqgp",
             "a key in it is a different kind of age key"},
            {AgeStub.identity(), "a key in it is a different kind of age key"},
            {"ssh-ed25519", "a key in it is not a valid Bech32 string (a typo, or cut off)"},
            {"age1pq1MixedCase", "a key in it is not a valid Bech32 string (a typo, or cut off)"},
            {"#{r("alpha")},#{r("bravo")}/x", "a key in it is not a valid Bech32 string"},
            {"# only a comment\n", "it holds no key"},
            {r("alphatypo"), "age refused a key in it (a typo, or cut off)"}
          ] do
        assert {out, 1} = backup(ctx, "all", [{"BACKUP_ENCRYPTION_RECIPIENT", value}]), value
        assert out =~ prefix <> why, value
        assert out =~ "Its value is not shown. Backups are not written in plaintext instead"
        refute out =~ String.trim(value), value
        assert_nothing_dumped!(ctx)
      end

      assert {out, 1} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_RECIPIENT_FILE", Path.join(ctx.tmp, "missing")}
               ])

      assert out =~ "BACKUP_ENCRYPTION_RECIPIENT_FILE does not name a readable file"
    end

    test "more than 16 recipients, the key's own counted", ctx do
      sixteen = for i <- 1..16, do: r("key#{i}")

      assert {out, 1} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", Enum.join([r("key17") | sixteen], ",")}
               ])

      assert out =~
               "BACKUP_ENCRYPTION_RECIPIENT gives 17 different recipients; backups go to at most 16"

      assert {out, 1} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", Enum.join(sixteen, ",")},
                 {"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}
               ])

      assert out =~
               "BACKUP_ENCRYPTION_RECIPIENT gives 17 different recipients (counting the key's " <>
                 "own from BACKUP_ENCRYPTION_KEY); backups go to at most 16"

      assert_nothing_dumped!(ctx)

      # Sixteen, one of them twice, is fine.
      assert {_out, 0} =
               backup(ctx, "db", [
                 {"BACKUP_ENCRYPTION_RECIPIENT", Enum.join([hd(sixteen) | sixteen], ",")}
               ])

      assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".age"))
      assert {recipients, _} = read_sealed(ctx, "db/" <> dump)
      assert length(recipients) == 16
    end
  end

  describe "failures leave nothing behind" do
    test "age failing mid-write removes the plaintext and the ciphertext", ctx do
      env = [{"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")}, {"STUB_AGE_FAIL_ENCRYPT", "1"}]

      assert {out, status} = backup(ctx, "all", env)
      assert status != 0
      assert out =~ "could not encrypt the dump with age — this backup did NOT succeed"
      assert files(ctx, "db") == []
      refute manifest!(ctx)["ok"]

      assert {out, status} = backup(ctx, "media", env)
      assert status != 0
      assert out =~ "could not encrypt media archive part 1 of 1 with age"
      assert files(ctx, "media") == []
      assert File.ls!(ctx.scratch) == []
    end
  end

  describe "the free-space check" do
    test "counts the dump twice while encrypting", ctx do
      sparse!(Path.join(ctx.backups, "db/kiln-db-20260101-030000.dump"), 100 * @mb)
      # Plaintext needs 100 MB + 10% + 256 MB = 366 MB; encrypted 476 MB.
      stub_df!(ctx.bin, 400 * 1024)

      # Encrypted first: the plaintext run's own dump would be the next estimate.
      assert {out, 1} = backup(ctx, "db", [{"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")}])
      assert out =~ "Not enough free space for the database dump"
      assert {_out, 0} = backup(ctx, "db")
    end

    test "adds the largest part to the media set while encrypting", ctx do
      File.rm_rf!(ctx.media)
      sparse!(Path.join(ctx.media, "big.bin"), 100 * @mb)
      stub_df!(ctx.bin, 400 * 1024)

      assert {_out, 0} = backup(ctx, "media")
      assert {out, 1} = backup(ctx, "media", [{"BACKUP_ENCRYPTION_RECIPIENT", r("alpha")}])
      assert out =~ "Not enough free space for the media archive"
    end
  end

  describe "not configured" do
    test "writes plaintext, as before, and never calls age", ctx do
      for blank <- [nil, "  "] do
        reset!(ctx)
        env = Enum.map(@key_vars, &{&1, blank})
        assert {out, 0} = backup(ctx, "all", env)
        refute out =~ "Encrypting"

        assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".dump"))
        stamp = stamp_of(dump)
        assert File.read!(Path.join(ctx.backups, "db/" <> dump)) == "PGDMP pretend dump"
        assert "kiln-media-#{stamp}.tar.gz" in files(ctx, "media")
        refute Enum.any?(files(ctx, "db") ++ files(ctx, "media"), &String.ends_with?(&1, ".age"))

        for artifact <- manifest_artifacts(ctx) do
          refute Map.has_key?(artifact, "encrypted")
          refute Map.has_key?(artifact, "key_ids")
        end
      end

      refute File.exists?(ctx.age_log)
    end
  end

  # --- the real age ------------------------------------------------------------

  unless AgeStub.real_age(),
    do: @tag(skip: "needs age 1.3 or later (age-keygen -pq) on PATH")

  test "the real age: each key decrypts what backup.sh wrote, and verify passes", ctx do
    File.rm!(Path.join(ctx.bin, "age"))
    File.rm!(Path.join(ctx.bin, "age-keygen"))

    node_key = Path.join(ctx.tmp, "node.key")
    offline_key = Path.join(ctx.tmp, "offline.key")
    {_, 0} = System.cmd("age-keygen", ["-pq", "-o", node_key], stderr_to_stdout: true)
    {_, 0} = System.cmd("age-keygen", ["-pq", "-o", offline_key], stderr_to_stdout: true)
    {offline, 0} = System.cmd("age-keygen", ["-y", offline_key])
    {own, 0} = System.cmd("age-keygen", ["-y", node_key])

    env = [
      {"BACKUP_ENCRYPTION_KEY_FILE", node_key},
      {"BACKUP_ENCRYPTION_RECIPIENT", offline}
    ]

    assert {_out, 0} = backup(ctx, "all", env)
    assert [dump] = files(ctx, "db") |> Enum.filter(&String.ends_with?(&1, ".age"))
    stamp = stamp_of(dump)
    dump_path = Path.join(ctx.backups, "db/" <> dump)
    archive = Path.join(ctx.backups, "media/kiln-media-#{stamp}.tar.gz.age")

    for key <- [node_key, offline_key] do
      assert {"PGDMP pretend dump", 0} = System.cmd("age", ["-d", "-i", key, dump_path])
      assert {tarball, 0} = System.cmd("age", ["-d", "-i", key, archive])
      assert tar_list(ctx, tarball) == ["./f1.bin", "./f2.bin", "./f3.bin"]
    end

    # Key ids at parity with the app's, from the real recipients.
    expected =
      for text <- [own, offline] do
        {:ok, recipient} = Crypt.parse_recipient(String.trim(text))
        Crypt.key_id(recipient)
      end
      |> Enum.sort()

    for artifact <- manifest_artifacts(ctx), do: assert(artifact["key_ids"] == expected)

    assert {out, 0} = backup(ctx, "verify", [{"BACKUP_ENCRYPTION_KEY_FILE", node_key}])
    assert out =~ "dump: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)"
    assert out =~ "media: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)"

    # A recipient age itself refuses (its checksum broken) fails before the dump.
    reset!(ctx)
    offline = String.trim(offline)
    <<head::binary-40, c, tail::binary>> = offline
    broken = head <> if(c == ?q, do: "p", else: "q") <> tail

    assert {out, 1} = backup(ctx, "db", [{"BACKUP_ENCRYPTION_RECIPIENT", broken}])
    assert out =~ "age refused a key in it (a typo, or cut off)"
    assert_nothing_dumped!(ctx)
  end

  # --- helpers -----------------------------------------------------------------

  defp key_id(recipient),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, recipient), case: :lower)

  defp assert_nothing_dumped!(ctx) do
    refute File.exists?(ctx.pg_log)
    assert files(ctx, "db") == []
    assert files(ctx, "media") == []
  end

  defp reset!(ctx) do
    File.rm_rf!(ctx.backups)
    File.mkdir_p!(Path.join(ctx.backups, "db"))
    File.rm_rf!(ctx.pg_log)
  end

  defp files(ctx, kind) do
    case File.ls(Path.join(ctx.backups, kind)) do
      {:ok, names} -> Enum.sort(names)
      {:error, :enoent} -> []
    end
  end

  defp stamp_of(name) do
    [_, stamp] = Regex.run(~r/^kiln-(?:db|media)-(\d{8}-\d{6})\./, name)
    stamp
  end

  defp read_sealed(ctx, rel), do: ctx.backups |> Path.join(rel) |> File.read!() |> AgeStub.open()

  defp private?(path), do: Bitwise.band(File.stat!(path).mode, 0o077) == 0

  defp manifest!(ctx),
    do: ctx.backups |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

  defp manifest_artifacts(ctx) do
    case File.read(Path.join(ctx.backups, "manifest.json")) do
      {:ok, json} -> Jason.decode!(json)["artifacts"]
      {:error, :enoent} -> []
    end
  end

  defp tar_list(ctx, tarball) do
    path = Path.join(ctx.tmp, "list.tar.gz")
    File.write!(path, tarball)
    {out, 0} = System.cmd("tar", ["-tzf", path])
    out |> String.split("\n", trim: true) |> Enum.sort()
  end

  defp sparse!(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, io} = :file.open(path, [:write, :raw, :binary])
    {:ok, _} = :file.position(io, bytes - 1)
    :ok = :file.write(io, <<0>>)
    :ok = :file.close(io)
  end

  defp stub!(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp stub_df!(bin, available_kb) do
    stub!(bin, "df", """
    #!/bin/sh
    echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'
    echo '/dev/stub 999999999 0 #{available_kb} 1% /'
    """)
  end

  # PATH with no age: the test's bin without the stubs, and every PATH
  # directory that holds no age. A tool that lived beside age (both in
  # /usr/bin) is linked into a directory of its own.
  defp path_without_age(ctx) do
    File.rm!(Path.join(ctx.bin, "age"))
    File.rm!(Path.join(ctx.bin, "age-keygen"))
    tools = Path.join(ctx.tmp, "tools")
    File.mkdir_p!(tools)

    {kept, dropped} =
      System.get_env("PATH")
      |> String.split(":", trim: true)
      |> Enum.split_with(fn dir ->
        not (File.exists?(Path.join(dir, "age")) or File.exists?(Path.join(dir, "age-keygen")))
      end)

    for dir <- dropped,
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        name not in ["age", "age-keygen"],
        not File.exists?(Path.join(tools, name)) do
      File.ln_s!(Path.join(dir, name), Path.join(tools, name))
    end

    Enum.join([ctx.bin, tools | kept], ":")
  end

  defp env(ctx) do
    [
      {"BACKUP_DIR", ctx.backups},
      {"MEDIA_DIR", ctx.media},
      {"DATABASE_URL", "postgres://stub/stub"},
      {"BACKUP_KEEP_DAYS", "14"},
      {"BACKUP_RCLONE_REMOTE", nil},
      {"BACKUP_PING_URL", nil},
      {"S3_BUCKET", nil},
      {"BACKUP_MEDIA_PART_MB", nil},
      {"BACKUP_MEDIA_EXCLUDE", nil},
      {"BACKUP_LOCK_WAIT_SECONDS", nil},
      {"BACKUP_FREE_SPACE_CHECK", nil},
      {"PGSSLMODE", nil},
      {"PGSSLROOTCERT", nil},
      {"STUB_AGE_FAIL_ENCRYPT", nil},
      {"TMPDIR", ctx.scratch},
      {"COPYFILE_DISABLE", "1"},
      {"PATH", ctx.bin <> ":" <> System.get_env("PATH")}
    ] ++ Enum.map(@key_vars, &{&1, nil})
  end

  defp backup(ctx, command, extra \\ []) do
    overrides = Map.new(extra)
    base = env(ctx)

    env =
      Enum.map(base, fn {k, v} -> {k, Map.get(overrides, k, v)} end) ++
        Enum.reject(extra, fn {k, _} -> List.keymember?(base, k, 0) end)

    System.cmd("bash", [@script, command], env: env, stderr_to_stdout: true)
  end
end
