defmodule KilnCMS.Backups.Restore.ArchiveTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Archive` and `KilnCMS.Backups.ArchiveHeader` (part
  of #2226): what is read from a dump without a database, and that nothing
  but versions, checked names and fixed codes ever comes back.

  `pg_restore` is a stand-in script. The `:pg_tools` tests make a real
  archive with `pg_dump` from this suite's own database, and read it from its
  path and, decrypted, from standard input (#3824).

  `async: false`: it captures the log, which is VM-wide.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Backups.ArchiveHeader
  alias KilnCMS.Backups.Restore.Archive

  @limits [max_bytes: 1_000_000, max_lines: 10_000, timeout: 10_000]

  setup do
    %{dir: backup_dir!()}
  end

  defp tool!(dir, opts \\ []) do
    {:ok, tool} = Archive.tool(pg_restore!(dir, opts))
    tool
  end

  defp versions(dir, opts),
    do: Archive.versions(tool!(dir, opts), Path.join(dir, "made-up.dump"), @limits)

  describe "tool/1" do
    test "names its version", %{dir: dir} do
      assert {:ok, %{major: 17, exe: "/" <> _}} = Archive.tool(pg_restore!(dir))

      assert {:ok, %{major: 18}} =
               Archive.tool(pg_restore!(dir, version: "pg_restore (PostgreSQL) 18beta1"))
    end

    # Before PostgreSQL 12, `--file=-` may be a file named `-` rather than
    # standard output, so such a client is never asked to read.
    test "refuses a missing, an old and an unknown pg_restore", %{dir: dir} do
      assert Archive.tool(Path.join(dir, "absent")) == {:error, :pg_restore_missing}

      assert Archive.tool(pg_restore!(dir, version: "pg_restore (PostgreSQL) 11.22")) ==
               {:error, :pg_restore_too_old}

      for text <- ["", "something else 17.1", "pg_restore (PostgreSQL) x"] do
        assert Archive.tool(pg_restore!(dir, version: text)) ==
                 {:error, :pg_restore_version_unknown}
      end
    end
  end

  describe "versions/3" do
    test "reads the one complete block", %{dir: dir} do
      assert versions(dir, copy: copy_output([20_240_101_000_000, 20_260_101_000_000])) ==
               {:ok, MapSet.new([20_240_101_000_000, 20_260_101_000_000])}
    end

    test "a null date is a date, and an empty table is an empty set", %{dir: dir} do
      text = String.replace(copy_output([1]), "2026-01-01 00:00:00", "\\N")
      assert versions(dir, copy: text) == {:ok, MapSet.new([1])}

      empty = String.replace(copy_output([1]), "1\t2026-01-01 00:00:00\n", "")
      assert versions(dir, copy: empty) == {:ok, MapSet.new()}
    end

    test "anything but one complete, expected block is unknown", %{dir: dir} do
      good = copy_output([1, 2])
      copy = "COPY public.schema_migrations (version, inserted_at) FROM stdin;"

      for {why, text} <- [
            {"no block", ""},
            {"another table",
             String.replace(good, "public.schema_migrations (", "public.users (")},
            {"another schema", String.replace(good, "public.schema_m", "other.schema_m")},
            {"other columns",
             String.replace(good, "(version, inserted_at)", "(inserted_at, version)")},
            {"an extra column", String.replace(good, "inserted_at)", "inserted_at, note)")},
            {"no end marker", String.replace(good, "\\.\n", "")},
            {"cut short", good |> String.split("2\t") |> hd()},
            {"no final newline in a block", String.replace(good, ~r/\\\..*/s, "\\.")},
            {"a second block", good <> good},
            {"a forged block after it", good <> "#{copy}\n3\t\\N\n\\.\n"},
            {"a forged header in the rows", String.replace(good, "2\t", "#{copy}\n2\t")},
            {"an end marker twice", String.replace(good, "\\.\n", "\\.\n\\.\n")},
            {"a row with a third field", String.replace(good, "2\t", "2\tx\t")},
            {"a version that isn't a number", String.replace(good, "2\t", "2x\t")},
            {"a negative version", String.replace(good, "2\t", "-2\t")},
            {"a version past bigint", String.replace(good, "2\t", "9223372036854775808\t")},
            {"a version twice", String.replace(good, "2\t", "1\t")},
            {"a warning among the rows",
             String.replace(good, "2\t", "pg_restore: warning: x\n2\t")},
            {"SQL outside the block", good <> "DROP TABLE users;\n"},
            {"a psql command", good <> "\\! touch /tmp/x\n"}
          ] do
        assert {:error, :versions_unreadable} == versions(dir, copy: text), why
      end
    end

    test "rows followed by a failure are unknown", %{dir: dir} do
      assert versions(dir, copy: copy_output([1, 2]), copy_status: 1) ==
               {:error, :command_failed}
    end

    test "a huge schema_migrations table stops at the limit, not the clock", %{dir: dir} do
      script =
        script!(dir, "endless", """
        case "$1" in --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;; esac
        echo 'COPY public.schema_migrations (version, inserted_at) FROM stdin;'
        while :; do printf '1\\tROWMARKER\\n'; done
        """)

      {:ok, tool} = Archive.tool(script)

      assert Archive.versions(tool, "/x",
               max_bytes: 50_000,
               max_lines: 1_000_000,
               timeout: 120_000
             ) ==
               {:error, :byte_limit}

      assert Archive.versions(tool, "/x", max_bytes: 50_000_000, max_lines: 100, timeout: 120_000) ==
               {:error, :line_limit}
    end

    test "a small archive that expands to a huge one stops at the limit", %{dir: dir} do
      copy = "COPY public.schema_migrations (version, inserted_at) FROM stdin;\n"
      row = "1\t2026-01-01 00:00:00\n"
      packed = Path.join(dir, "packed.gz")
      File.write!(packed, :zlib.gzip([copy, String.duplicate(row, 2_000_000)]))
      assert File.stat!(packed).size < 200_000

      script =
        script!(dir, "expands", """
        case "$1" in --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;; esac
        exec gzip -dc '#{packed}'
        """)

      {:ok, tool} = Archive.tool(script)
      limits = [max_bytes: 4_000_000, max_lines: 100_000_000, timeout: 120_000]
      assert Archive.versions(tool, "/x", limits) == {:error, :byte_limit}

      limits = [max_bytes: 100_000_000, max_lines: 100_000, timeout: 120_000]
      assert Archive.versions(tool, "/x", limits) == {:error, :line_limit}
    end

    test "no row text reaches the result or the log, whatever goes wrong", %{dir: dir} do
      marker = "ROWMARKER#{System.unique_integer([:positive])}"
      good = copy_output([1, 2])
      marked = String.replace(good, "2026-01-01 00:00:00", marker)

      log =
        capture_log(fn ->
          for {text, status} <- [
                {marked, 0},
                {marked, 1},
                {good <> marker, 0},
                {String.replace(good, "public.", marker <> "."), 0},
                {<<255, 254>> <> marked, 0}
              ] do
            result = versions(dir, copy: text, copy_status: status)
            assert {:error, code} = result
            assert code in [:command_failed, :versions_unreadable]
            refute inspect(result) =~ marker
          end

          Logger.flush()
        end)

      refute log =~ marker
    end

    test "a warning on standard error doesn't break or join the block", %{dir: dir} do
      File.write!(Path.join(dir, "copy"), copy_output([7]))

      script =
        script!(dir, "noisy", """
        case "$1" in --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;; esac
        echo 'pg_restore: warning: ROWMARKER' >&2
        cat '#{dir}/copy'
        echo 'pg_restore: warning: ROWMARKER' >&2
        """)

      {:ok, tool} = Archive.tool(script)
      assert Archive.versions(tool, "/x", @limits) == {:ok, MapSet.new([7])}
    end

    test "never passes a database, and reads to standard output only", %{dir: dir} do
      File.write!(Path.join(dir, "copy"), copy_output([7]))

      # Fails unless the arguments are exactly the fixed ones.
      script =
        script!(dir, "strict", """
        case "$1" in --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;; esac
        [ "$*" = "--data-only --schema=public --table=schema_migrations --file=- /x.dump" ] || exit 9
        cat '#{dir}/copy'
        """)

      {:ok, tool} = Archive.tool(script)
      assert {:ok, _} = Archive.versions(tool, "/x.dump", @limits)
    end
  end

  describe "contents/3" do
    test "names the source version and the extensions, and nothing else", %{dir: dir} do
      assert Archive.contents(tool!(dir), "/x", @limits) ==
               {:ok, %{source_major: 17, format: :custom, extensions: {:ok, ["citext"]}}}
    end

    test "an archive that can't be listed is a code, never its text", %{dir: dir} do
      assert Archive.contents(tool!(dir, list: "ROWMARKER", list_status: 1), "/x", @limits) ==
               {:error, :command_failed}
    end

    test "what it can't read exactly is unknown", %{dir: dir} do
      listing = listing()

      bad_name = String.replace(listing, "EXTENSION - citext \n", "EXTENSION - ci\etext \n")

      assert {:ok, %{extensions: :unknown}} =
               Archive.contents(tool!(dir, list: bad_name), "/x", @limits)

      no_version = String.replace(listing, "Dumped from database version", "Something else")

      assert {:ok, %{source_major: :unknown}} =
               Archive.contents(tool!(dir, list: no_version), "/x", @limits)
    end

    test "only the header names the version: a later comment can't", %{dir: dir} do
      forged = listing() <> ";     Dumped from database version: 99.0\n"

      assert {:ok, %{source_major: 17}} =
               Archive.contents(tool!(dir, list: forged), "/x", @limits)
    end
  end

  describe "ArchiveHeader" do
    test "names the source database, or nil" do
      assert ArchiveHeader.source_database(listing()) == "made_up"
      assert ArchiveHeader.source_database("; no header here\n") == nil
    end

    test "Demo.Restore still answers the same" do
      assert KilnCMS.Demo.Restore.source_database(listing()) == "made_up"
      assert KilnCMS.Demo.Restore.source_database("; no header here\n") == nil
    end
  end

  # `pg_dump` connects to this suite's own database and dumps only
  # `schema_migrations`. The code under test connects to nothing.
  @tag :pg_tools
  test "reads a real custom-format archive with no database to connect to", %{dir: dir} do
    config = KilnCMS.Repo.config()
    path = Path.join(dir, "real.dump")

    {_out, 0} =
      System.cmd(
        "pg_dump",
        [
          "--format=custom",
          "--no-owner",
          "--no-privileges",
          "--table=public.schema_migrations",
          "--file=#{path}",
          "--host=#{config[:hostname]}",
          "--username=#{config[:username]}",
          config[:database]
        ],
        env: [{"PGPASSWORD", config[:password]}],
        stderr_to_stdout: true
      )

    expected =
      KilnCMS.Repo.query!("SELECT version FROM schema_migrations").rows
      |> List.flatten()
      |> MapSet.new()

    assert MapSet.size(expected) > 100

    # An unreachable server in the VM's own environment: it is neither used
    # nor passed on.
    before = System.get_env("PGHOST")
    System.put_env("PGHOST", "/nonexistent")

    on_exit(fn ->
      if before, do: System.put_env("PGHOST", before), else: System.delete_env("PGHOST")
    end)

    listing_before = dir |> File.ls!() |> Enum.sort()
    {:ok, tool} = Archive.tool("pg_restore")
    assert Archive.versions(tool, path, @limits) == {:ok, expected}

    assert {:ok, %{source_major: major, format: :custom}} = Archive.contents(tool, path, @limits)
    assert is_integer(major)
    assert dir |> File.ls!() |> Enum.sort() == listing_before
  end

  # #3824: the dump decrypted into pg_restore's standard input, which it
  # can't seek. The whole database, so `schema_migrations` isn't at the
  # start; both reads must give what the path gives.
  @tag :pg_tools
  test "reads a real archive from standard input, decrypted, as from its path", %{dir: dir} do
    alias KilnCMS.Backups.Crypt
    alias KilnCMS.Backups.Restore.{Decrypt, Preflight}
    alias KilnCMS.Test.FakeAge

    config = KilnCMS.Repo.config()
    path = Path.join(dir, "real.dump")

    {_out, 0} =
      System.cmd(
        "pg_dump",
        [
          "--format=custom",
          "--no-owner",
          "--no-privileges",
          # Another test's DDL must not hold it up for long.
          "--lock-wait-timeout=60000",
          "--file=#{path}",
          "--host=#{config[:hostname]}",
          "--username=#{config[:username]}",
          config[:database]
        ],
        env: [{"PGPASSWORD", config[:password]}],
        stderr_to_stdout: true
      )

    {:ok, tool} = Archive.tool("pg_restore")
    {:ok, from_path} = Archive.versions(tool, path, @limits)
    {:ok, contents} = Archive.contents(tool, path, @limits)
    assert MapSet.size(from_path) > 100

    # The stand-in decryptor everywhere; the real one where this node has
    # ML-KEM-768.
    identity = new_identity()
    plaintext = File.read!(path)

    decryptors =
      [{FakeAge.encrypt(plaintext, identity), FakeAge.decryptor()}] ++
        if Crypt.available?(),
          do: [
            {[plaintext] |> Crypt.encrypt(Crypt.to_recipient(identity)) |> Enum.join(),
             Decrypt.default_decryptor()}
          ],
          else: []

    for {ciphertext, decryptor} <- decryptors do
      age = Path.join(dir, "real.dump.age")
      File.write!(age, ciphertext)
      assert {:ok, {length, _stream} = input} = Decrypt.plaintext(age, identity, decryptor)
      assert length == byte_size(plaintext)

      limits = Preflight.stdin_limits(@limits, length)
      assert Archive.versions(tool, {:stdin, input}, limits) == {:ok, from_path}
      assert Archive.contents(tool, {:stdin, input}, limits) == {:ok, contents}
    end
  end

  defp new_identity do
    {:ok, identity} =
      "age-secret-key-pq-"
      |> KilnCMS.Backups.Crypt.Bech32.encode(:crypto.strong_rand_bytes(32))
      |> KilnCMS.Backups.Crypt.parse_identity()

    identity
  end
end
