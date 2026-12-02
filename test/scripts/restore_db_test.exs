defmodule KilnCMS.Scripts.RestoreDbTest do
  @moduledoc """
  `scripts/restore.sh db` and `drill` and the connection they hand libpq
  (#2719, #2726, #2831, #2833): an `ecto://` `RESTORE_DATABASE_URL` reaches `pg_restore` and
  `psql` as a `postgres://` URI, and the password reaches them through
  `PGPASSWORD` only, never argv (world-readable through `/proc/<pid>/cmdline`
  and `ps`).

  `pg_restore`, `psql` and `createdb` are stubs on `PATH` that log their argv
  and whether `PGPASSWORD` reached them. Skipped where bash is missing.

  Both commands verify the dump against its `kiln-db-<stamp>.sha256` sidecar
  before they touch a database (#2877): a mismatch refuses the restore with no
  call logged, and a dump with no sidecar warns, or is refused under
  `RESTORE_REQUIRE_CHECKSUM=1`.

  `async: false`: it spawns processes and rewrites `PATH` for the child only,
  but shares the tmp namespace with the other script tests.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.Checksum
  alias KilnCMS.Test.RestoreStubs
  alias KilnCMS.Test.ShellTools

  # CI's `backup_scripts_portability` job runs this file under bash 3.2 and
  # under bsdtar (`--only shell_portability`).
  @moduletag :shell_portability

  @script Path.expand("../../scripts/restore.sh", __DIR__)
  @no_checksum "WARNING: no checksum found for this database dump"

  unless System.find_executable("bash"), do: @moduletag(skip: "needs bash on PATH")

  setup do
    tmp = Path.join(System.tmp_dir!(), "kiln_restore_db_#{System.unique_integer([:positive])}")
    bin = Path.join(tmp, "bin")
    log = Path.join(tmp, "calls.log")
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf!(tmp) end)

    # One line per call: the tool, PGPASSWORD (or `-`), then each argument.
    # `psql` answers the script's own queries as a healthy restored database
    # would (`KilnCMS.Test.RestoreStubs`).
    for tool <- ["pg_restore", "createdb"] do
      stub!(bin, tool, """
      #!/bin/sh
      { printf '%s|%s' "#{tool}" "${PGPASSWORD--}"; printf '|%s' "$@"; echo; } >> "#{log}"
      """)
    end

    stub!(bin, "psql", RestoreStubs.psql(log))

    dump = Path.join(tmp, "kiln-db-20261112-000000.dump")
    File.write!(dump, "PGDMP pretend dump")

    %{tmp: tmp, bin: bin, log: log, dump: dump}
  end

  test "db: pg_restore gets a postgres:// URL and the password through PGPASSWORD", ctx do
    assert {_out, 0} = restore(ctx, ["db", ctx.dump], "ecto://kiln:hunter2@db:5432/kiln_restore")

    assert ["createdb", "-", "--no-password", "kiln_restore"] in calls(ctx)
    assert ["pg_restore", "hunter2" | args] = load_call(ctx)

    assert "--dbname=postgres://kiln@db:5432/kiln_restore" in args
    assert "--no-password" in args
    assert List.last(args) == ctx.dump
    refute Enum.any?(args, &(&1 =~ "hunter2"))

    # Every psql the restore runs gets the same, without the password in argv.
    for ["psql", password | args] <- calls(ctx) do
      assert password == "hunter2"
      assert "--no-password" in args
      refute Enum.any?(args, &(&1 =~ "hunter2"))
    end
  end

  test "drill: pg_restore and every psql check get the same, without the password in argv",
       ctx do
    url = "ecto://kiln:p%40ss%3Aword@db/kiln_drill?sslmode=require&password=hunter2"

    assert {out, 0} = restore(ctx, ["drill", ctx.dump], url)
    assert out =~ "Drill restore looks sane"

    assert ["createdb", "-", "--no-password", "kiln_drill"] in calls(ctx)
    assert ["pg_restore", "hunter2" | restore_args] = load_call(ctx)

    assert "--dbname=postgres://kiln@db/kiln_drill?sslmode=require" in restore_args

    checks = for ["psql" | _] = call <- calls(ctx), sanity?(call), do: call
    assert length(checks) == 5

    for check <- checks do
      assert ["psql", "hunter2" | args] = check
      assert List.last(args) == "postgres://kiln@db/kiln_drill?sslmode=require"
    end

    for ["psql", "hunter2" | args] <- calls(ctx), not sanity?(["psql", "hunter2" | args]) do
      assert "--dbname=postgres://kiln@db/kiln_drill?sslmode=require" in args
    end

    for [_tool, _password | args] <- calls(ctx), arg <- args do
      refute arg =~ "hunter2"
      refute arg =~ "p%40ss"
    end

    # The closing hint shows the URL to scrub, without either password.
    assert out =~ ~s(STAGING_DATABASE_URL="postgres://kiln@db/kiln_drill?sslmode=require")
    refute out =~ "hunter2"
    refute out =~ "p%40ss"
    refute out =~ "p@ss"
  end

  test "without a password in the URL, the operator's own PGPASSWORD still applies", ctx do
    assert {_out, 0} =
             restore(ctx, ["db", ctx.dump], "ecto://kiln@db/kiln_restore", [
               {"PGPASSWORD", "from-env"}
             ])

    assert ["pg_restore", "from-env" | args] = load_call(ctx)
    assert "--dbname=postgres://kiln@db/kiln_restore" in args
  end

  test "a key=value string with a password is refused before any tool runs (#2831)", ctx do
    for command <- ["db", "drill"] do
      assert {out, status} =
               restore(ctx, [command, ctx.dump], "host=db password=hunter2 dbname=kiln_drill")

      assert status != 0, command
      assert out =~ "RESTORE_DATABASE_URL is not a postgres:// URL", command
      refute out =~ "hunter2", command
      refute File.exists?(ctx.log), command
    end
  end

  test "a URL carrying sslpassword is refused before any tool runs (#3049)", ctx do
    for command <- ["db", "drill"] do
      assert {out, status} =
               restore(
                 ctx,
                 [command, ctx.dump],
                 "postgres://kiln@db/kiln_drill?sslkey=/k.key&sslpassword=hunter2"
               )

      assert status != 0, command
      assert out =~ "RESTORE_DATABASE_URL carries sslpassword", command
      refute out =~ "hunter2", command
      refute File.exists?(ctx.log), command
    end
  end

  test "libpq gets Ecto's ssl=false as sslmode=disable; the printed hint keeps the URL as written (#2833)",
       ctx do
    url = "ecto://kiln:hunter2@db/kiln_drill?ssl=false&pool_size=5"

    assert {out, 0} = restore(ctx, ["drill", ctx.dump], url)

    assert ["pg_restore", "hunter2" | restore_args] = load_call(ctx)
    assert "--dbname=postgres://kiln@db/kiln_drill?sslmode=disable" in restore_args

    for ["psql", "hunter2" | args] = call <- calls(ctx), sanity?(call) do
      assert List.last(args) == "postgres://kiln@db/kiln_drill?sslmode=disable"
    end

    # The hint is an app's DATABASE_URL, which Ecto reads as written.
    assert out =~ ~s(STAGING_DATABASE_URL="postgres://kiln@db/kiln_drill?ssl=false&pool_size=5")
    refute out =~ "hunter2"
  end

  test "the script sets no TLS of its own (#2830)", ctx do
    stub!(ctx.bin, "pg_restore", """
    #!/bin/sh
    printf '%s|%s\\n' "${PGSSLMODE-unset}" "${PGSSLROOTCERT-unset}" >> "#{ctx.log}"
    """)

    assert {_out, 0} =
             restore(ctx, ["db", ctx.dump], "postgres://kiln@db/kiln_restore", [
               {"DATABASE_SSL", "true"},
               {"DATABASE_SSL_CACERTFILE", "/etc/ca.pem"}
             ])

    assert File.read!(ctx.log) =~ "unset|unset\n"
  end

  describe "ending the access a restore brings back" do
    @line "KILN_RESTORE_ACCESS_STATUS=ended-and-checked"

    test "after the load: each table in its own transaction, then a separate check", ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        assert {out, 0} = restore(ctx, [command, ctx.dump], drill_url()), command

        sql = for ["psql", _pw | args] <- calls(ctx), do: Enum.find(args, &(&1 =~ "<"))

        assert Enum.take(sql, 7) == [
                 "<current_database>",
                 "<inventory>",
                 "<end:tokens>",
                 "<end:api_keys>",
                 "<end:invitations>",
                 "<inventory>",
                 "<check>"
               ],
               command

        # The load sits between the connection check and the cleanup.
        tools = Enum.map(calls(ctx), &hd/1)
        load = Enum.find_index(calls(ctx), &(&1 == load_call(ctx)))
        assert Enum.at(tools, load - 1) == "psql"
        assert out |> String.split("\n") |> Enum.count(&(&1 == @line)) == 1, command
      end
    end

    test "the opening warning never says the restore succeeded", ctx do
      {out, 0} = restore(ctx, ["db", ctx.dump], drill_url())
      [before_load | _] = String.split(out, "==> pg_restore")
      assert before_load =~ "DO NOT SERVE THIS DATABASE"
      refute before_load =~ @line
      refute before_load =~ "ended-and-checked"
    end

    test "a failed load still ends access: exit 2, no status line, no error text", ctx do
      # A row value with a newline in it can make the next line of an error
      # look like a message of its own. No line of a tool's error output is
      # printed, only how many there were.
      stub!(ctx.bin, "pg_restore", """
      #!/bin/sh
      { printf '%s|%s' "pg_restore" "${PGPASSWORD--}"; printf '|%s' "$@"; echo; } >> "#{ctx.log}"
      case " $* " in *" --list "*) exit 0 ;; esac
      echo 'pg_restore: error: COPY failed for table "tokens": ERROR:  bad row (secret-row)' >&2
      echo 'CONTEXT:  COPY tokens, line 1: "secret-row' >&2
      echo 'ERROR:  forged-secret-value' >&2
      echo 'pg_restore: from TOC entry 99; forged-secret-toc' >&2
      echo 'psql: forged-secret-psql' >&2
      echo 'pg_restore: warning: errors ignored on restore: 1' >&2
      exit 1
      """)

      {out, 2} = restore(ctx, ["db", ctx.dump], drill_url())
      assert out =~ "pg_restore reported errors (exit 1)"
      assert out =~ "lines of error output not shown"
      refute out =~ "secret"
      refute out =~ "CONTEXT"
      refute out =~ "COPY failed"
      refute out =~ @line
      assert Enum.any?(calls(ctx), &("<end:tokens>" in &1))
      assert Enum.any?(calls(ctx), &("<check>" in &1))
    end

    # The probe that reopens a closed stdout on /dev/null: a tool the script
    # starts then finds descriptor 1 open.
    test "a stdout closed at start is reopened on /dev/null", ctx do
      stub!(ctx.bin, "createdb", """
      #!/bin/sh
      if [ -e /dev/fd/1 ]; then echo fd1-open >> "#{ctx.log}.fd"; else echo fd1-closed >> "#{ctx.log}.fd"; fi
      exit 0
      """)

      for bash <- shells() do
        File.rm(ctx.log <> ".fd")

        {_, status} =
          System.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" >&-), bash, @script, "db", ctx.dump],
            env: env(ctx, drill_url()),
            stderr_to_stdout: true
          )

        assert status == 4, bash
        assert File.read!(ctx.log <> ".fd") == "fd1-open\n", bash
      end
    end

    # The script's own probe lines, run alone: no command it runs inherits
    # descriptor 2 unredirected, so this is where a closed stderr shows.
    test "the probe reopens a closed stdout and a closed stderr on /dev/null" do
      source = File.read!(@script)
      [_, probe] = Regex.run(~r/\nSTDOUT_LOST=0\n(.*?)\nset -euo pipefail/s, source)

      for bash <- shells(), {fd, close} <- [{1, ">&-"}, {2, "2>&-"}] do
        check =
          ~s(#{probe}\nif [ -e /dev/fd/#{fd} ]; then echo open >&3; else echo closed >&3; fi)

        {out, 0} =
          System.cmd("/bin/sh", ["-c", ~s(exec 3>&1; "$0" -c "$1" #{close}), bash, check])

        assert out == "open\n", "#{bash} fd #{fd}"
      end
    end

    test "a signal at the confirmation prompt changes nothing: exit 1", ctx do
      for bash <- shells(), signal <- ["TERM", "INT", "HUP", "QUIT", "USR1"] do
        File.rm(ctx.log)
        err = Path.join(ctx.tmp, "prompt-err")
        File.rm(err)

        # `set -m`: without job control, a background job starts with INT and
        # QUIT ignored, and an ignored signal cannot be trapped. The prompt
        # reads a fifo this shell holds open, so it waits until signalled.
        command = ~S"""
        set -m
        fifo="$KILN_ERR.fifo"
        rm -f "$fifo"
        mkfifo "$fifo"
        "$KILN_BASH" "$KILN_SCRIPT" db "$KILN_DUMP" <"$fifo" 2>"$KILN_ERR" &
        pid=$!
        exec 4>"$fifo"
        n=0
        until grep -q "Type the database name" "$KILN_ERR" 2>/dev/null; do
          n=$((n + 1)); [ "$n" -lt 300 ] || exit 99; sleep 0.05
        done
        kill -"$KILN_SIGNAL" "$pid"
        wait "$pid"
        echo "rc=$?" > "$KILN_ERR.rc"
        exec 4>&-
        """

        {_out, 0} =
          System.cmd("/bin/bash", ["-c", command],
            env:
              List.keystore(env(ctx, drill_url()), "RESTORE_CONFIRM", 0, {"RESTORE_CONFIRM", nil}) ++
                [
                  {"KILN_BASH", bash},
                  {"KILN_SCRIPT", @script},
                  {"KILN_DUMP", ctx.dump},
                  {"KILN_ERR", err},
                  {"KILN_SIGNAL", signal}
                ]
          )

        assert File.read!(err <> ".rc") == "rc=1\n", "#{bash} #{signal}"
        assert File.read!(err) =~ "nothing was restored or ended", "#{bash} #{signal}"
        refute File.read!(err) =~ "DO NOT SERVE", "#{bash} #{signal}"
        refute load_call(ctx), "#{bash} #{signal}"
      end
    end

    test "a cleanup that fails: exit 3, the other tables still ended, no status line", ctx do
      {out, 3} =
        restore(ctx, ["db", ctx.dump], drill_url(), [{"STUB_PSQL_FAIL", "end:api_keys"}])

      assert out =~ "OLD ACCESS MAY STILL WORK"
      assert out =~ "end-access"
      refute out =~ @line
      assert Enum.any?(calls(ctx), &("<end:invitations>" in &1))
      assert Enum.any?(calls(ctx), &("<check>" in &1))
    end

    test "a check that finds live access, or does not run: exit 3, no status line", ctx do
      for extra <- [
            [{"STUB_PSQL_CHECK", "tokens=2 api_keys=0 invitations=0 migration=1"}],
            [{"STUB_PSQL_CHECK", "tokens=0 api_keys=0 invitations=0 migration=0"}],
            [{"STUB_PSQL_CHECK", "tokens=0 api_keys=0 invitations=0 migration=1 extra"}],
            [{"STUB_PSQL_FAIL", "check"}]
          ] do
        {out, 3} = restore(ctx, ["db", ctx.dump], drill_url(), extra)
        refute out =~ @line, inspect(extra)
      end
    end

    test "a server that reports another database: refused before the load", ctx do
      {out, 1} = restore(ctx, ["db", ctx.dump], drill_url(), [{"STUB_PSQL_DB", "kiln_prod"}])
      assert out =~ "nothing was restored or ended"
      refute out =~ "DO NOT SERVE"
      refute load_call(ctx)
      refute Enum.any?(calls(ctx), &("<end:tokens>" in &1))
    end

    test "a connection that fails: refused before the load, with no password prompt", ctx do
      {out, 1} = restore(ctx, ["db", ctx.dump], drill_url(), [{"STUB_PSQL_FAIL", "connect"}])
      assert out =~ "could not connect"
      assert out =~ "--no-password"
      refute load_call(ctx)
    end

    test "end-access: RESTORE_CONFIRM=yes is not a confirmation", ctx do
      for stdin <- ["", "yes\n", "kiln_drill\n"] do
        File.rm(ctx.log)
        {out, 1} = restore(ctx, ["end-access"], drill_url(), [], "bash", nil, stdin)
        assert out =~ "Type END ALL ACCESS IN kiln_drill to continue"
        assert out =~ "nothing was ended"
        refute Enum.any?(calls(ctx), &("<end:tokens>" in &1))
      end
    end

    test "end-access: a cleanup or check that fails is exit 3, with no status line", ctx do
      for extra <- [
            [{"STUB_PSQL_FAIL", "end:api_keys"}],
            [{"STUB_PSQL_CHECK", "tokens=1 api_keys=0 invitations=0 migration=1"}]
          ] do
        {out, 3} =
          restore(
            ctx,
            ["end-access"],
            drill_url(),
            extra,
            "bash",
            nil,
            "END ALL ACCESS IN kiln_drill\n"
          )

        assert out =~ "OLD ACCESS MAY STILL WORK", inspect(extra)
        refute out =~ @line, inspect(extra)
      end
    end

    test "end-access: the exact phrase ends and checks, then prints the line", ctx do
      {out, 0} =
        restore(
          ctx,
          ["end-access"],
          drill_url(),
          [],
          "bash",
          nil,
          "END ALL ACCESS IN kiln_drill\n"
        )

      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @line
      assert Enum.any?(calls(ctx), &("<sessions>" in &1))
      assert Enum.any?(calls(ctx), &("<end:invitations>" in &1))
      refute Enum.any?(calls(ctx), &(hd(&1) == "pg_restore"))
    end
  end

  describe "the dump's checksum sidecar (#2877)" do
    if !(System.find_executable("sha256sum") || System.find_executable("shasum")),
      do: @describetag(skip: "needs sha256sum or shasum on PATH")

    test "a matching sidecar is verified, then the dump is restored", ctx do
      sidecar!(ctx)

      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        assert {out, 0} = restore(ctx, [command, ctx.dump], drill_url()), command
        assert out =~ "==> Verifying checksum from kiln-db-20261112-000000.sha256", command
        assert out =~ "kiln-db-20261112-000000.dump: OK", command
        refute out =~ "WARNING", command
        assert ["pg_restore" | _] = load_call(ctx), command
      end
    end

    test "a mismatch refuses the restore before any tool runs", ctx do
      sidecar!(ctx)
      File.write!(ctx.dump, "PGDMP pretend dumq")

      for command <- ["db", "drill"] do
        assert {out, status} = restore(ctx, [command, ctx.dump], drill_url())
        assert status != 0, command
        assert out =~ "checksum verification FAILED for kiln-db-20261112-000000.dump", command
        assert out =~ "nothing was restored", command
        refute File.exists?(ctx.log), command
      end
    end

    test "without RESTORE_CONFIRM, a mismatch is refused before the prompt", ctx do
      sidecar!(ctx)
      File.write!(ctx.dump, "PGDMP pretend dumq")

      assert {out, status} =
               restore(ctx, ["db", ctx.dump], drill_url(), [{"RESTORE_CONFIRM", nil}])

      assert status != 0
      assert out =~ "checksum verification FAILED"
      refute out =~ "Type the database name"
      refute File.exists?(ctx.log)
    end

    test "no sidecar warns and restores", ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        assert {out, 0} = restore(ctx, [command, ctx.dump], drill_url()), command
        assert out =~ @no_checksum, command
        assert out =~ "Expected kiln-db-20261112-000000.sha256 next to the dump.", command
        assert ["pg_restore" | _] = load_call(ctx), command
      end
    end

    test "no sidecar is refused under RESTORE_REQUIRE_CHECKSUM=1", ctx do
      for command <- ["db", "drill"] do
        assert {out, status} =
                 restore(ctx, [command, ctx.dump], drill_url(), [
                   {"RESTORE_REQUIRE_CHECKSUM", "1"}
                 ])

        assert status != 0, command
        assert out =~ @no_checksum, command
        assert out =~ "RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found", command
        refute File.exists?(ctx.log), command
      end
    end

    test "a sidecar that lists another file, or more than the dump, is refused", ctx do
      hex = sha256(ctx.dump)
      sidecar = sidecar_path(ctx)

      for entries <- [
            [{"kiln-db-20261111-000000.dump", hex}],
            [{"kiln-db-20261112-000000.dump", hex}, {"kiln-media-20261112-000000.tar.gz", hex}]
          ] do
        File.rm(sidecar)
        :ok = Checksum.write_sidecar(sidecar, entries)

        for command <- ["db", "drill"] do
          assert {out, status} = restore(ctx, [command, ctx.dump], drill_url())
          assert status != 0, command

          assert out =~
                   "kiln-db-20261112-000000.sha256 does not list exactly kiln-db-20261112-000000.dump",
                 command

          refute File.exists?(ctx.log), command
        end
      end
    end

    test "a malformed sidecar is refused", ctx do
      for body <- ["", "deadbeef  kiln-db-20261112-000000.dump\n", "not a checksum\n"] do
        File.write!(sidecar_path(ctx), body)

        for command <- ["db", "drill"] do
          assert {out, status} = restore(ctx, [command, ctx.dump], drill_url())
          assert status != 0, command
          assert out =~ "has a missing or malformed checksum line", command
          refute File.exists?(ctx.log), command
        end
      end
    end

    test "a dump not named kiln-db-<stamp>.dump warns, or is refused under " <>
           "RESTORE_REQUIRE_CHECKSUM=1",
         ctx do
      other = Path.join(ctx.tmp, "backup.dump")
      File.cp!(ctx.dump, other)

      assert {out, 0} = restore(ctx, ["db", other], drill_url())
      assert out =~ @no_checksum
      assert out =~ "Expected a kiln-db-<stamp>.sha256 sidecar next to the dump."

      File.rm!(ctx.log)

      assert {out, status} =
               restore(ctx, ["db", other], drill_url(), [{"RESTORE_REQUIRE_CHECKSUM", "1"}])

      assert status != 0
      assert out =~ "RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found"
      refute File.exists?(ctx.log)
    end

    # An exported CDPATH makes `cd sub` print the directory it found, which
    # used to end up in the path the sidecar was looked for under: the
    # sidecar seemed missing and the dump was restored unverified.
    test "an exported CDPATH and a relative dump path still verify", ctx do
      sub = Path.join(ctx.tmp, "sub")
      File.mkdir_p!(sub)
      dump = Path.join(sub, "kiln-db-20261112-000000.dump")
      File.cp!(ctx.dump, dump)

      :ok =
        Checksum.write_sidecar(Path.join(sub, "kiln-db-20261112-000000.sha256"), [
          {"kiln-db-20261112-000000.dump", sha256(dump)}
        ])

      relative = "sub/kiln-db-20261112-000000.dump"
      cdpath = [{"CDPATH", ctx.tmp}]

      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        assert {out, 0} = restore(ctx, [command, relative], drill_url(), cdpath, "bash", ctx.tmp)
        assert out =~ "kiln-db-20261112-000000.dump: OK", command
        refute out =~ "WARNING", command
      end

      File.rm!(ctx.log)
      File.write!(dump, "PGDMP pretend dumq")

      for command <- ["db", "drill"] do
        assert {out, status} =
                 restore(ctx, [command, relative], drill_url(), cdpath, "bash", ctx.tmp)

        assert status != 0, command
        assert out =~ "checksum verification FAILED", command
        refute File.exists?(ctx.log), command
      end
    end

    # bash 3.2 is what macOS ships as /bin/bash; CI builds it (KILN_BASH32).
    unless ShellTools.bash32(),
      do: @tag(skip: "needs bash 3.2 (/bin/bash on macOS, or KILN_BASH32)")

    test "under bash 3.2: a match restores, a mismatch is refused", ctx do
      sidecar!(ctx)
      assert {out, 0} = restore(ctx, ["db", ctx.dump], drill_url(), [], ShellTools.bash32())
      assert out =~ "kiln-db-20261112-000000.dump: OK"
      assert ["pg_restore" | _] = load_call(ctx)

      File.rm!(ctx.log)
      File.write!(ctx.dump, "PGDMP pretend dumq")
      assert {out, status} = restore(ctx, ["db", ctx.dump], drill_url(), [], ShellTools.bash32())
      assert status != 0
      assert out =~ "checksum verification FAILED"
      refute File.exists?(ctx.log)
    end
  end

  defp drill_url, do: "postgres://kiln@db/kiln_drill"

  defp sidecar_path(ctx), do: Path.join(ctx.tmp, "kiln-db-20261112-000000.sha256")

  defp sidecar!(ctx) do
    :ok =
      Checksum.write_sidecar(sidecar_path(ctx), [
        {"kiln-db-20261112-000000.dump", sha256(ctx.dump)}
      ])
  end

  defp sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp shells, do: ["bash"] ++ if(b = ShellTools.bash32(), do: [b], else: [])

  defp env(ctx, url) do
    [
      {"RESTORE_DATABASE_URL", url},
      {"RESTORE_CONFIRM", "yes"},
      {"RESTORE_REQUIRE_CHECKSUM", nil},
      {"PGPASSWORD", nil},
      {"PGSSLMODE", nil},
      {"PGSSLROOTCERT", nil},
      {"PATH", ctx.bin <> ":" <> System.get_env("PATH")}
    ]
  end

  # The load, not the `--list` the preflight runs first.
  defp load_call(ctx) do
    Enum.find(calls(ctx), fn call -> hd(call) == "pg_restore" and "--list" not in call end)
  end

  # A drill's row counts, after the access check.
  defp sanity?(["psql" | args]), do: Enum.any?(args, &String.starts_with?(&1, "select count(*)"))
  defp sanity?(_call), do: false

  defp calls(ctx) do
    ctx.log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&String.split(&1, "|"))
  end

  defp restore(ctx, args, url, extra \\ [], bash \\ "bash", cd \\ nil, stdin \\ nil) do
    env =
      [
        {"RESTORE_DATABASE_URL", url},
        {"RESTORE_CONFIRM", "yes"},
        {"RESTORE_REQUIRE_CHECKSUM", nil},
        {"PGPASSWORD", nil},
        {"PGSSLMODE", nil},
        {"PGSSLROOTCERT", nil},
        {"PATH", ctx.bin <> ":" <> System.get_env("PATH")}
      ]

    env = Enum.reduce(extra, env, fn {k, v}, acc -> List.keystore(acc, k, 0, {k, v}) end)

    opts = [env: env, stderr_to_stdout: true] ++ if(cd, do: [cd: cd], else: [])

    if stdin do
      input = Path.join(ctx.tmp, "stdin")
      File.write!(input, stdin)

      System.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" < "$KILN_STDIN"), bash, @script | args],
        env: [{"KILN_STDIN", input} | env],
        stderr_to_stdout: true
      )
    else
      System.cmd(bash, [@script | args], opts)
    end
  end

  defp stub!(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end
end
