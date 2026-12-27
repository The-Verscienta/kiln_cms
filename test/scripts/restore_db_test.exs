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
  alias KilnCMS.Test.AgeStub
  alias KilnCMS.Test.RestoreStubs
  alias KilnCMS.Test.ShellTools

  # CI's `backup_scripts_portability` job runs this file under bash 3.2 and
  # under bsdtar (`--only shell_portability`).
  @moduletag :shell_portability

  @script Path.expand("../../scripts/restore.sh", __DIR__)
  @no_checksum "WARNING: no checksum found for this database dump"
  # The kept admin every run names, unless a test says otherwise.
  @keeper "keeper-marker-4c1d@kiln.test"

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

    # On the URL's own server, with its password through PGPASSWORD (#3329).
    assert [
             "createdb",
             "hunter2",
             "--no-password",
             "--maintenance-db=postgres://kiln@db:5432/kiln_restore?dbname=postgres",
             "--",
             "kiln_restore"
           ] in calls(ctx)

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

    assert [
             "createdb",
             "hunter2",
             "--no-password",
             "--maintenance-db=postgres://kiln@db/kiln_drill?sslmode=require&dbname=postgres",
             "--",
             "kiln_drill"
           ] in calls(ctx)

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

    # And how to drop it on that same server, not libpq's default one (#3329).
    assert out =~
             "dropdb --maintenance-db='postgres://kiln@db/kiln_drill?sslmode=require&dbname=postgres' -- 'kiln_drill'"

    refute out =~ "hunter2"
    refute out =~ "p%40ss"
    refute out =~ "p@ss"
  end

  describe "createdb, the drill's drop hint and its name check (#3329)" do
    test "createdb falls back to template1 and the restore goes on when both fail", ctx do
      stub!(ctx.bin, "createdb", """
      #!/bin/sh
      { printf '%s|%s' createdb "${PGPASSWORD--}"; printf '|%s' "$@"; echo; } >> "#{ctx.log}"
      exit 1
      """)

      assert {out, 0} = restore(ctx, ["db", ctx.dump], "postgres://kiln:pw@db/kiln_restore")
      assert out =~ "(createdb skipped — assuming kiln_restore exists)"

      assert [
               ["createdb", "pw", "--no-password", first, "--", "kiln_restore"],
               ["createdb", "pw", "--no-password", second, "--", "kiln_restore"]
             ] = Enum.filter(calls(ctx), &(hd(&1) == "createdb"))

      assert first == "--maintenance-db=postgres://kiln@db/kiln_restore?dbname=postgres"
      assert second == "--maintenance-db=postgres://kiln@db/kiln_restore?dbname=template1"
    end

    test "a key=value string reaches its own server; a bare name libpq's default", ctx do
      for {url, maint} <- [
            {"host=db user=kiln dbname=kiln_drill",
             "host=db user=kiln dbname=kiln_drill dbname=postgres"},
            {"kiln_drill", "postgres"}
          ] do
        File.rm(ctx.log)

        assert {out, 0} =
                 restore(ctx, ["drill", ctx.dump], url, [{"STUB_PSQL_DB", "kiln_drill"}]),
               url

        assert [
                 "createdb",
                 "-",
                 "--no-password",
                 "--maintenance-db=" <> ^maint,
                 "--",
                 "kiln_drill"
               ] =
                 Enum.find(calls(ctx), &(hd(&1) == "createdb"))

        assert out =~ "dropdb --maintenance-db='#{maint}' -- 'kiln_drill'", url
      end
    end

    test "the drop hint quotes a name with a quote in it", ctx do
      url = "postgres://kiln@db/kiln_drill%27s"

      assert {out, 0} = restore(ctx, ["drill", ctx.dump], url, [{"STUB_PSQL_DB", "kiln_drill's"}])

      assert out =~
               ~S(dropdb --maintenance-db='postgres://kiln@db/kiln_drill%27s?dbname=postgres' -- 'kiln_drill'\''s')
    end

    test "the drill reads its throwaway markers in any case", ctx do
      assert {out, 0} = restore(ctx, ["drill", ctx.dump], "postgres://kiln@db/KILN_Drill_Scratch")
      assert out =~ "Drill restore looks sane"
      assert ["createdb" | _] = Enum.find(calls(ctx), &(hd(&1) == "createdb"))

      File.rm(ctx.log)

      for name <- ["kiln_prod", "KILN_PROD"] do
        assert {out, 1} = restore(ctx, ["drill", ctx.dump], "postgres://kiln@db/#{name}")
        assert out =~ "drill target '#{name}' must look throwaway", name
        refute File.exists?(ctx.log), "a tool ran for #{name}"
      end
    end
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
    @line "KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked"

    test "after the load: each table in its own transaction, the hold, then a separate check",
         ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        assert {out, 0} = restore(ctx, [command, ctx.dump], drill_url()), command

        assert Enum.take(sql_calls(ctx), 13) == [
                 "<current_database>",
                 "<inventory>",
                 "<end:tokens>",
                 "<end:api_keys>",
                 "<end:invitations>",
                 "<end:updater_credentials>",
                 "<end:upgrade_requests>",
                 "<accounts>",
                 "<keeper>",
                 "<hold>",
                 "<inventory>",
                 "<accounts>",
                 "<check>"
               ],
               command

        assert out =~ "held: 2 accounts", command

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

    test "the updater's credentials and the open upgrade requests are ended too (ADR 0121)",
         ctx do
      {out, 0} = restore(ctx, ["db", ctx.dump], drill_url())

      assert out =~ "ended: public.updater_credentials"
      assert out =~ "ended: public.upgrade_requests"

      assert out =~
               "checked: tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1"
    end

    test "a backup from before one-button upgrades has neither table: absent, exit 0", ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)

        {out, 0} =
          restore(ctx, [command, ctx.dump], drill_url(), [{"STUB_PSQL_UPGRADES", "absent"}])

        assert out =~ "absent: public.updater_credentials (nothing stored to end)", command
        assert out =~ "absent: public.upgrade_requests (nothing stored to end)", command
        assert out =~ "updater_credentials=absent upgrade_requests=absent migration=1", command
        assert out =~ @line, command
        refute "<end:updater_credentials>" in sql_calls(ctx), command
        refute "<end:upgrade_requests>" in sql_calls(ctx), command
        # The three older tables are ended as before.
        assert "<end:invitations>" in sql_calls(ctx), command
      end
    end

    test "an upgrade table that cannot be ended, or is left live: exit 3, the rest still ended",
         ctx do
      for extra <- [
            [{"STUB_PSQL_FAIL", "end:updater_credentials"}],
            [{"STUB_PSQL_FAIL", "end:upgrade_requests"}],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=1 upgrade_requests=0 migration=1 unheld_staff=0 held_passkeys=0 keeper=1 held=2"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=1 migration=1 unheld_staff=0 held_passkeys=0 keeper=1 held=2"}
            ],
            # The check a release before these tables printed.
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 migration=1 unheld_staff=0 held_passkeys=0 keeper=1 held=2"}
            ]
          ] do
        File.rm(ctx.log)
        {out, 3} = restore(ctx, ["db", ctx.dump], drill_url(), extra)

        assert out =~ "OLD ACCESS MAY STILL WORK", inspect(extra)
        refute out =~ @line, inspect(extra)
        assert "<end:tokens>" in sql_calls(ctx), inspect(extra)
        assert "<end:upgrade_requests>" in sql_calls(ctx), inspect(extra)
        assert "<check>" in sql_calls(ctx), inspect(extra)
      end
    end

    test "a check that finds live access, or does not run: exit 3, no status line", ctx do
      for extra <- [
            [
              {"STUB_PSQL_CHECK",
               "tokens=2 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=0"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 extra"}
            ],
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
            [
              {"STUB_PSQL_CHECK",
               "tokens=1 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1"}
            ]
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

  describe "holding staff accounts" do
    @held "KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked"
    @kept "KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept"

    test "the kept admin's address reaches psql through its environment only, never argv",
         ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        File.rm(ctx.log <> ".sql")
        assert {out, 0} = restore(ctx, [command, ctx.dump], drill_url()), command
        refute out =~ @keeper, command
        refute out =~ "keeper-marker", command

        # In no argument of any tool, nor as a psql variable on the command line.
        for [_tool, _pw | args] <- calls(ctx), arg <- args do
          refute arg =~ "keeper-marker", command
          refute arg =~ "keep=", command
        end

        # The lookup, the hold and the check read it with \getenv, from stdin.
        lines = sql_log(ctx.log)
        assert lines != [], command

        for line <- lines, line =~ ":'keep'" do
          assert String.starts_with?(line, "\\getenv keep KILN_RESTORE_KEEP_ADMIN "), command
          refute line =~ "keeper-marker", command
        end

        assert Enum.any?(lines, &(&1 =~ "kiln-restore:hold")), command
        # The stub saw the whole address in KILN_RESTORE_KEEP_ADMIN: the
        # lookup's keep_bytes matched, or the run would have stopped at 3.
        assert out =~ "keeper=1", command
      end
    end

    test "a psql older than 15 is refused before anything changes, when a kept admin is named",
         ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)

        {out, 1} =
          restore(ctx, [command, ctx.dump], drill_url(), [{"STUB_PSQL_VERSION", "14.11"}])

        assert out =~ "psql 14 is too old: RESTORE_KEEP_ADMIN needs psql 15 or later", command
        assert out =~ "nothing was restored or ended", command
        refute File.exists?(ctx.log), command
      end

      {out, 1} =
        restore(ctx, ["end-access"], drill_url(), [{"STUB_PSQL_VERSION", "13.2"}])

      assert out =~ "psql 13 is too old"
      assert out =~ "nothing was ended"

      # Nothing to look up: an older psql still does.
      for extra <- [
            [{"RESTORE_KEEP_ADMIN", nil}, {"RESTORE_KEEP_ACCOUNTS", "1"}],
            [{"RESTORE_KEEP_ADMIN", nil}]
          ] do
        command = if extra == [{"RESTORE_KEEP_ADMIN", nil}], do: "drill", else: "db"

        {_out, 0} =
          restore(ctx, [command, ctx.dump], drill_url(), [{"STUB_PSQL_VERSION", "14.11"} | extra])
      end
    end

    test "the hold transaction asserts the kept admin, then holds and deletes passkeys", ctx do
      assert {_out, 0} = restore(ctx, ["db", ctx.dump], drill_url())
      [hold] = ctx.log |> sql_log() |> Enum.filter(&(&1 =~ "kiln-restore:hold"))

      assert hold =~ "BEGIN ISOLATION LEVEL READ COMMITTED"
      assert hold =~ "LOCK TABLE public.users IN SHARE ROW EXCLUSIVE MODE"
      assert hold =~ "LOCK TABLE public.passkeys IN SHARE ROW EXCLUSIVE MODE"
      assert hold =~ "SELECT 1 / (SELECT CASE WHEN pg_catalog.count(*) = 1 THEN 1 ELSE 0 END"
      assert hold =~ "UPDATE public.users u SET hashed_password = '!kiln-restore-held:'"
      assert hold =~ "DELETE FROM public.passkeys p USING public.users u"
      assert hold =~ ~r/COMMIT;\s*\z/
      # The assertion comes before the update it guards.
      {assert_at, _} = :binary.match(hold, "SELECT 1 /")
      {update_at, _} = :binary.match(hold, "UPDATE public.users")
      assert assert_at < update_at
    end

    test "RESTORE_KEEP_ACCOUNTS=1: nothing held, its own status line, a banner on both streams",
         ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)

        {out, 0} =
          restore(ctx, [command, ctx.dump], drill_url(), [
            {"RESTORE_KEEP_ADMIN", nil},
            {"RESTORE_KEEP_ACCOUNTS", "1"}
          ])

        assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @kept,
               command

        refute out =~ @held
        refute out =~ "KILN_RESTORE_ACCESS_STATUS=ended-and-checked\n"
        refute Enum.any?(sql_calls(ctx), &(&1 in ["<accounts>", "<keeper>", "<hold>"])), command
        # Before the restore and again at the end.
        assert length(String.split(out, "ACCOUNTS NOT HELD")) >= 3, command
      end

      for stream <- [:stdout, :stderr] do
        {out, 0} =
          restore_split(ctx, ["db", ctx.dump], [
            {"RESTORE_KEEP_ADMIN", nil},
            {"RESTORE_KEEP_ACCOUNTS", "1"}
          ])

        assert out[stream] =~ "ACCOUNTS NOT HELD", inspect(stream)
      end
    end

    test "refused before any tool runs: missing, malformed or contradictory variables", ctx do
      for {command, extra, message} <- [
            {"db", [{"RESTORE_KEEP_ADMIN", nil}], "RESTORE_KEEP_ADMIN is required"},
            {"db", [{"RESTORE_KEEP_ADMIN", ""}], "RESTORE_KEEP_ADMIN is required"},
            {"db", [{"RESTORE_KEEP_ADMIN", "no-at-sign"}], "not an address this script accepts"},
            {"db", [{"RESTORE_KEEP_ADMIN", "a@b@kiln.test"}], "not an address"},
            {"db", [{"RESTORE_KEEP_ADMIN", "a b@kiln.test"}], "not an address"},
            {"db", [{"RESTORE_KEEP_ADMIN", "a'b@kiln.test"}], "not an address"},
            {"db", [{"RESTORE_KEEP_ADMIN", "é@kiln.test"}], "not an address"},
            {"db", [{"RESTORE_KEEP_ADMIN", String.duplicate("a", 250) <> "@k.te"}],
             "not an address"},
            {"db", [{"RESTORE_KEEP_ACCOUNTS", "yes"}], "RESTORE_KEEP_ACCOUNTS accepts only 1"},
            {"db", [{"RESTORE_KEEP_ACCOUNTS", "1"}], "contradict each other"},
            {"drill", [{"RESTORE_KEEP_ACCOUNTS", "1"}], "contradict each other"},
            {"end-access", [{"RESTORE_KEEP_ADMIN", nil}], "RESTORE_KEEP_ADMIN is required"},
            {"end-access", [{"RESTORE_KEEP_ACCOUNTS", "true"}], "accepts only 1"}
          ] do
        File.rm(ctx.log)
        args = if command == "end-access", do: [command], else: [command, ctx.dump]
        {out, status} = restore(ctx, args, drill_url(), extra)

        assert status == 1, inspect({command, extra})
        assert out =~ message, inspect({command, extra})
        assert out =~ "nothing was", inspect({command, extra})
        refute File.exists?(ctx.log), inspect({command, extra})

        for {_k, v} <- extra, is_binary(v) and v != "" and v != "1" do
          refute out =~ v, inspect({command, extra})
        end
      end
    end

    test "a 254-byte address is accepted", ctx do
      keeper = String.duplicate("a", 249) <> "@k.te"
      assert byte_size(keeper) == 254

      assert {_out, 0} =
               restore(ctx, ["db", ctx.dump], drill_url(), [{"RESTORE_KEEP_ADMIN", keeper}])
    end

    test "no usable kept admin: exit 5, access ended and checked, nothing held", ctx do
      for {command, result, reason} <- [
            {"db", "addr=0 keeper=0", "no account has that address"},
            {"db", "addr=1 keeper=0", "is not a standing admin"},
            {"drill", "addr=2 keeper=2", "more than one account"}
          ] do
        File.rm(ctx.log)
        keeper = "keep_bytes=#{byte_size(@keeper)} #{result}"
        {out, 5} = restore(ctx, [command, ctx.dump], drill_url(), [{"STUB_PSQL_KEEPER", keeper}])

        assert out =~ "NO ACCOUNT WAS HELD", command
        assert out =~ reason, command
        assert out =~ "end-access", command
        refute out =~ "KILN_RESTORE_ACCESS_STATUS", command
        refute out =~ @keeper, command
        refute "<hold>" in sql_calls(ctx), command
        assert List.last(sql_calls(ctx)) == "<check>", command
      end
    end

    test "exit 3 beats exit 5: a failed cleanup with no kept admin", ctx do
      {out, 3} =
        restore(ctx, ["db", ctx.dump], drill_url(), [
          {"STUB_PSQL_KEEPER", "keep_bytes=#{byte_size(@keeper)} addr=0 keeper=0"},
          {"STUB_PSQL_FAIL", "end:api_keys"}
        ])

      assert out =~ "OLD ACCESS MAY STILL WORK"
      refute out =~ "NO ACCOUNT WAS HELD"
    end

    test "a hold, inventory or lookup that fails, or a check that finds unheld staff: exit 3",
         ctx do
      for extra <- [
            [{"STUB_PSQL_FAIL", "hold"}],
            [{"STUB_PSQL_FAIL", "accounts"}],
            [{"STUB_PSQL_FAIL", "keeper"}],
            # The address did not reach the server: \getenv found no value.
            [{"STUB_PSQL_KEEPER", "keep_bytes=0 addr=0 keeper=0"}],
            [{"STUB_PSQL_ACCOUNTS", "users=r"}],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 unheld_staff=1 held_passkeys=0 keeper=1 held=2"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 unheld_staff=0 held_passkeys=1 keeper=1 held=2"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 unheld_staff=0 held_passkeys=0 keeper=0 held=2"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 unheld_staff=0 held_passkeys=0 keeper=1"}
            ],
            [
              {"STUB_PSQL_CHECK",
               "tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1"}
            ]
          ] do
        File.rm(ctx.log)
        {out, 3} = restore(ctx, ["db", ctx.dump], drill_url(), extra)
        assert out =~ "OLD ACCESS MAY STILL WORK", inspect(extra)
        assert out =~ "staff accounts may not be held", inspect(extra)
        assert out =~ "RESTORE_KEEP_ADMIN=<an admin's email>", inspect(extra)
        refute out =~ "KILN_RESTORE_ACCESS_STATUS", inspect(extra)
        refute out =~ @keeper, inspect(extra)
      end
    end

    test "a users table missing is named as not a Kiln database", ctx do
      {out, 3} =
        restore(ctx, ["db", ctx.dump], drill_url(), [
          {"STUB_PSQL_ACCOUNTS", String.replace(RestoreStubs.accounts(), "users=r", "users=-")}
        ])

      assert out =~ "public.users is missing: this does not look like a Kiln database"
    end

    test "account tables the hold cannot use: exit 3, and the way out is the opt-out", ctx do
      accounts = RestoreStubs.accounts()

      for {from, to, message} <- [
            {"users.role=ok", "users.role=bad", "users.role is missing or not of the type"},
            {"users=r", "users=v", "public.users is not a table"},
            {"passkeys.user_id=ok", "passkeys.user_id=-", "passkeys.user_id is missing"},
            # Created by a recorded migration, then lost.
            {"passkeys=r passkeys.user_id=ok", "passkeys=- passkeys.user_id=-",
             "public.passkeys is missing, but schema_migrations records"}
          ] do
        extra = [{"STUB_PSQL_ACCOUNTS", String.replace(accounts, from, to)}]
        {out, 3} = restore(ctx, ["db", ctx.dump], drill_url(), extra)

        assert out =~ message, to
        assert out =~ "OLD ACCESS MAY STILL WORK", to
        assert out =~ "end-access would refuse", to
        assert out =~ "RESTORE_KEEP_ACCOUNTS=1 ", to
        assert out =~ "review every account by hand", to
        refute out =~ "RESTORE_KEEP_ADMIN=<an admin's email>", to
        refute out =~ "KILN_RESTORE_ACCESS_STATUS", to
      end
    end

    test "no passkeys table in a dump from before passkeys is no failure", ctx do
      accounts =
        RestoreStubs.accounts()
        |> String.replace("passkeys=r passkeys.user_id=ok", "passkeys=- passkeys.user_id=-")
        |> String.replace("passkeys_migration=1", "passkeys_migration=0")

      for accounts <- [
            accounts,
            String.replace(accounts, "passkeys_migration=0", "passkeys_migration=-")
          ] do
        {out, 0} =
          restore(ctx, ["db", ctx.dump], drill_url(), [{"STUB_PSQL_ACCOUNTS", accounts}])

        assert out =~ "KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked", accounts
      end
    end

    test "a drill without a kept admin holds every staff account and checks keeper=none", ctx do
      {out, 0} = restore(ctx, ["drill", ctx.dump], drill_url(), [{"RESTORE_KEEP_ADMIN", nil}])

      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @held
      assert out =~ "keeper=none"
      assert out =~ "Its staff accounts were held too"
      refute "<keeper>" in sql_calls(ctx)
      assert "<hold>" in sql_calls(ctx)
      [hold] = ctx.log |> sql_log() |> Enum.filter(&(&1 =~ "kiln-restore:hold"))
      refute hold =~ ":'keep'"
      refute hold =~ "SELECT 1 /"
    end

    test "end-access looks the kept admin up before the prompt; no match ends nothing", ctx do
      for {extra, message} <- [
            {[{"STUB_PSQL_KEEPER", "keep_bytes=#{byte_size(@keeper)} addr=0 keeper=0"}],
             "names no usable standing admin"},
            {[{"STUB_PSQL_FAIL", "keeper"}], "could not look up the admin"},
            {[{"STUB_PSQL_ACCOUNTS", "users=r"}], "cannot be held"}
          ] do
        File.rm(ctx.log)

        {out, 1} =
          restore(
            ctx,
            ["end-access"],
            drill_url(),
            extra,
            "bash",
            nil,
            "END ALL ACCESS IN kiln_drill\n"
          )

        assert out =~ message, inspect(extra)
        assert out =~ "nothing was ended", inspect(extra)
        refute out =~ "Type END ALL ACCESS", inspect(extra)
        refute "<end:tokens>" in sql_calls(ctx), inspect(extra)
      end
    end

    test "end-access holds, says a rerun holds approved staff again, and prints the line", ctx do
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

      assert out =~ "It also holds every staff account but the admin RESTORE_KEEP_ADMIN names"
      assert out =~ "running end-access again holds every staff account again"
      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @held

      assert Enum.drop_while(sql_calls(ctx), &(&1 != "<end:tokens>")) == [
               "<end:tokens>",
               "<end:api_keys>",
               "<end:invitations>",
               "<end:updater_credentials>",
               "<end:upgrade_requests>",
               "<accounts>",
               "<keeper>",
               "<hold>",
               "<inventory>",
               "<accounts>",
               "<check>"
             ]
    end

    test "end-access with RESTORE_KEEP_ACCOUNTS=1: banner before the prompt, the kept line",
         ctx do
      {out, 0} =
        restore(
          ctx,
          ["end-access"],
          drill_url(),
          [{"RESTORE_KEEP_ADMIN", nil}, {"RESTORE_KEEP_ACCOUNTS", "1"}],
          "bash",
          nil,
          "END ALL ACCESS IN kiln_drill\n"
        )

      [before_prompt | _] = String.split(out, "Type END ALL ACCESS")
      assert before_prompt =~ "ACCOUNTS NOT HELD"
      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @kept
      refute "<hold>" in sql_calls(ctx)
    end

    test "the usage names both variables", ctx do
      {out, 1} = restore(ctx, ["nonsense"], drill_url())
      assert out =~ "RESTORE_KEEP_ADMIN"
      assert out =~ "RESTORE_KEEP_ACCOUNTS=1"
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

  # #3824, with no key set: an encrypted dump is checked against its sidecar
  # when one is beside it, then refused with how to give a key and the command
  # that decrypts it, before the target is touched. `age` is never run.
  describe "an encrypted dump with no key (#3824)" do
    if !(System.find_executable("sha256sum") || System.find_executable("shasum")),
      do: @describetag(skip: "needs sha256sum or shasum on PATH")

    setup ctx do
      dump = Path.join(ctx.tmp, "kiln-db-20261112-000000.dump.age")
      File.write!(dump, "age-encryption.org/v1\npretend ciphertext")
      %{age_dump: dump}
    end

    test "is checked against its sidecar, then refused with the hint; nothing runs", ctx do
      :ok =
        Checksum.write_sidecar(sidecar_path(ctx), [
          {"kiln-db-20261112-000000.dump.age", sha256(ctx.age_dump)}
        ])

      for command <- ["db", "drill"] do
        assert {out, 1} = restore(ctx, [command, ctx.age_dump], drill_url()), command
        assert out =~ "==> Verifying checksum from kiln-db-20261112-000000.sha256", command
        assert out =~ "kiln-db-20261112-000000.dump.age: OK", command

        assert out =~
                 "#{ctx.age_dump} is encrypted (age), and no key is set to decrypt it. " <>
                   "Set RESTORE_IDENTITY_FILE to the file holding its private key " <>
                   "(AGE-SECRET-KEY-PQ-1…) and run this again, or decrypt it into another " <>
                   "directory first: age -d -i <key file> " <>
                   "-o <dir>/kiln-db-20261112-000000.dump #{ctx.age_dump}\n",
               command

        assert out =~
                 "Its sidecar kiln-db-20261112-000000.sha256 lists the encrypted file, " <>
                   "which was checked just now. If you decrypt by hand, run restore.sh on the decrypted file " <>
                   "(from <dir>, which has no sidecar; it warns that there is no checksum, " <>
                   "and RESTORE_REQUIRE_CHECKSUM=1 refuses it) — nothing was restored.",
               command

        refute File.exists?(ctx.log), command
      end
    end

    test "with no sidecar it is refused, and says so", ctx do
      for {command, extra} <- [
            {"db", []},
            {"drill", []},
            {"db", [{"RESTORE_REQUIRE_CHECKSUM", "1"}]}
          ] do
        assert {out, 1} = restore(ctx, [command, ctx.age_dump], drill_url(), extra), command
        assert out =~ "is encrypted (age), and no key is set to decrypt it", command
        assert out =~ "It has no sidecar. If you decrypt by hand, run restore.sh", command
        refute out =~ "WARNING", command
        refute File.exists?(ctx.log), command
      end
    end

    test "a sidecar mismatch is refused as a mismatch", ctx do
      :ok =
        Checksum.write_sidecar(sidecar_path(ctx), [
          {"kiln-db-20261112-000000.dump.age", sha256(ctx.age_dump)}
        ])

      File.write!(ctx.age_dump, "age-encryption.org/v1\npretend ciphertexu")

      for command <- ["db", "drill"] do
        assert {out, status} = restore(ctx, [command, ctx.age_dump], drill_url())
        assert status != 0, command
        assert out =~ "checksum verification FAILED for kiln-db-20261112-000000.dump.age", command
        refute out =~ "is encrypted (age)", command
        refute File.exists?(ctx.log), command
      end
    end

    test "a sidecar listing the plaintext dump does not vouch for the encrypted one", ctx do
      sidecar!(ctx)

      assert {out, status} = restore(ctx, ["db", ctx.age_dump], drill_url())
      assert status != 0

      assert out =~
               "kiln-db-20261112-000000.sha256 does not list exactly kiln-db-20261112-000000.dump.age"

      refute File.exists?(ctx.log)
    end

    test "a file not named by Kiln is refused all the same, with no sidecar to check", ctx do
      other = Path.join(ctx.tmp, "backup.dump.age")
      File.cp!(ctx.age_dump, other)

      assert {out, 1} = restore(ctx, ["db", other], drill_url())
      assert out =~ "-o <dir>/backup.dump #{other}"
      assert out =~ "It has no sidecar"
      refute File.exists?(ctx.log)
    end

    # bash 3.2 is what macOS ships as /bin/bash; CI builds it (KILN_BASH32).
    unless ShellTools.bash32(),
      do: @tag(skip: "needs bash 3.2 (/bin/bash on macOS, or KILN_BASH32)")

    test "under bash 3.2: checked, then refused", ctx do
      :ok =
        Checksum.write_sidecar(sidecar_path(ctx), [
          {"kiln-db-20261112-000000.dump.age", sha256(ctx.age_dump)}
        ])

      assert {out, 1} = restore(ctx, ["db", ctx.age_dump], drill_url(), [], ShellTools.bash32())
      assert out =~ "kiln-db-20261112-000000.dump.age: OK"
      assert out =~ "is encrypted (age)"
      refute File.exists?(ctx.log)
    end
  end

  # #3824, with a key: the dump is checked against its sidecar, decrypted once
  # into nothing (which authenticates all of it), then streamed into
  # pg_restore for the listing and the load. Nothing decrypted is written to
  # disk, and the key is in no argv and no output. `age` is the stub in
  # `KilnCMS.Test.AgeStub` (CI has no age 1.3); the last test runs the real
  # one where it is installed.
  describe "an encrypted dump with a key (#3824)" do
    if !(System.find_executable("sha256sum") || System.find_executable("shasum")),
      do: @describetag(skip: "needs sha256sum or shasum on PATH")

    setup ctx do
      age_log = Path.join(ctx.tmp, "age.log")
      AgeStub.install!(ctx.bin, log: age_log)

      # More than a pipe buffer, so a reader that stops early would leave age
      # to die of SIGPIPE.
      plaintext = :crypto.strong_rand_bytes(300_000)
      dir = Path.join(ctx.tmp, "backups/db")
      File.mkdir_p!(dir)
      dump = Path.join(dir, "kiln-db-20261112-000000.dump.age")
      File.write!(dump, AgeStub.seal(plaintext))
      sidecar = Path.join(dir, "kiln-db-20261112-000000.sha256")
      :ok = Checksum.write_sidecar(sidecar, [{Path.basename(dump), sha256(dump)}])

      key = Path.join(ctx.tmp, "restore.key")
      File.write!(key, "# a comment\n#{AgeStub.identity()}\n")

      # pg_restore reads stdin as the real one does: --list only the start of
      # it, a load all of it, into restored.bin.
      restored = Path.join(ctx.tmp, "restored.bin")

      stub!(ctx.bin, "pg_restore", """
      #!/bin/sh
      { printf '%s|%s' "pg_restore" "${PGPASSWORD--}"; printf '|%s' "$@"; echo; } >> "#{ctx.log}"
      case " $* " in
        *" --list "*) head -c 100 >/dev/null; exit 0 ;;
      esac
      cat > "#{restored}"
      """)

      %{
        age_log: age_log,
        plaintext: plaintext,
        enc_dir: dir,
        enc_dump: dump,
        key: key,
        restored: restored
      }
    end

    test "RESTORE_IDENTITY_FILE: checked, authenticated, listed and loaded from a pipe", ctx do
      for command <- ["db", "drill"] do
        File.rm(ctx.log)
        File.rm(ctx.restored)

        assert {out, 0} =
                 restore(ctx, [command, ctx.enc_dump], drill_url(), [
                   {"RESTORE_IDENTITY_FILE", ctx.key}
                 ]),
               command

        assert out =~ "kiln-db-20261112-000000.dump.age: OK", command

        assert out =~
                 "==> Decrypting kiln-db-20261112-000000.dump.age to check it " <>
                   "(key from RESTORE_IDENTITY_FILE)",
               command

        assert File.read!(ctx.restored) == ctx.plaintext, command

        # Both pg_restore calls read stdin: no file argument.
        restores =
          ctx.log |> File.read!() |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/^pg_restore\|/))

        assert [list, load] = restores, command
        assert list =~ "|--list" and not (list =~ ".dump"), command
        assert load =~ "|--dbname=" and not (load =~ ".dump"), command

        assert_no_plaintext_and_no_key!(ctx, out)
      end
    end

    test "the backup node's own key: BACKUP_ENCRYPTION_KEY_FILE, or the value", ctx do
      for extra <- [
            [{"BACKUP_ENCRYPTION_KEY_FILE", ctx.key}],
            [{"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}]
          ] do
        File.rm(ctx.restored)
        [{var, _}] = extra
        assert {out, 0} = restore(ctx, ["db", ctx.enc_dump], drill_url(), extra), var
        assert out =~ "(key from #{var})", var
        assert File.read!(ctx.restored) == ctx.plaintext, var
        assert_no_plaintext_and_no_key!(ctx, out)
      end
    end

    test "RESTORE_IDENTITY_FILE wins over the node's key", ctx do
      extra = [
        {"RESTORE_IDENTITY_FILE", ctx.key},
        {"BACKUP_ENCRYPTION_KEY", AgeStub.other_identity()}
      ]

      assert {out, 0} = restore(ctx, ["db", ctx.enc_dump], drill_url(), extra)
      assert out =~ "(key from RESTORE_IDENTITY_FILE)"
    end

    test "both of the node's key variables set: refused before the target", ctx do
      extra = [
        {"BACKUP_ENCRYPTION_KEY_FILE", ctx.key},
        {"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}
      ]

      assert {out, 1} = restore(ctx, ["db", ctx.enc_dump], drill_url(), extra)
      assert out =~ "both BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE are set"
      refute File.exists?(ctx.log)
    end

    test "a key file that isn't there: refused before the target", ctx do
      extra = [{"RESTORE_IDENTITY_FILE", Path.join(ctx.tmp, "missing.key")}]
      assert {out, 1} = restore(ctx, ["db", ctx.enc_dump], drill_url(), extra)
      assert out =~ "RESTORE_IDENTITY_FILE does not name a readable file — nothing was restored"
      refute File.exists?(ctx.log)
    end

    test "the wrong key: says so with its key id, and nothing is read or restored", ctx do
      File.write!(ctx.key, AgeStub.other_identity() <> "\n")

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert out =~
               "could not decrypt kiln-db-20261112-000000.dump.age: it was encrypted to " <>
                 "another key (this one's key id is #{AgeStub.key_id(AgeStub.other_identity())}), " <>
                 "or its header is damaged (age: no identity matched any of the recipients) " <>
                 "— nothing was restored"

      refute_restored!(ctx)
      refute out =~ AgeStub.other_identity()
    end

    test "a file cut short: damaged, and nothing is read or restored", ctx do
      File.write!(ctx.enc_dump, binary_part(File.read!(ctx.enc_dump), 0, 1000))
      File.rm!(Path.join(ctx.enc_dir, "kiln-db-20261112-000000.sha256"))

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert out =~
               "could not decrypt kiln-db-20261112-000000.dump.age: the file is damaged " <>
                 "or cut short (age: failed to decrypt and authenticate payload chunk)"

      refute_restored!(ctx)
    end

    test "a key file with stray spaces and a CR is read as the app reads it", ctx do
      File.write!(ctx.key, "  #{AgeStub.identity()} \r\n")

      assert {_out, 0} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert File.read!(ctx.restored) == ctx.plaintext
    end

    test "a key age can't read is blamed on the key, not the backup", ctx do
      File.write!(ctx.key, "not a key\n")

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert out =~
               "could not decrypt kiln-db-20261112-000000.dump.age: the key in " <>
                 "RESTORE_IDENTITY_FILE could not be read"

      refute out =~ "damaged"
      refute_restored!(ctx)
    end

    test "a blank node key counts as unset", ctx do
      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [{"BACKUP_ENCRYPTION_KEY", "  "}])

      assert out =~ "no key is set to decrypt it"
    end

    test "age failing on a later pass (the file changed after its check) fails the restore",
         ctx do
      counter = Path.join(ctx.tmp, "age.count")
      key = [{"RESTORE_IDENTITY_FILE", ctx.key}, {"STUB_AGE_COUNTER", counter}]

      # Pass 1 checks the file, pass 2 lists it, pass 3 loads it.
      File.rm(counter)

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [{"STUB_AGE_FAIL_ON", "2"} | key])

      assert out =~
               "pg_restore cannot read kiln-db-20261112-000000.dump.age — nothing was restored or ended"

      File.rm(counter)

      assert {out, status} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [{"STUB_AGE_FAIL_ON", "3"} | key])

      assert status != 0

      assert out =~
               "age stopped part way through decrypting kiln-db-20261112-000000.dump.age"

      assert out =~ "DO NOT SERVE THIS DATABASE"
    end

    test "an age older than 1.3: refused before the target", ctx do
      AgeStub.install!(ctx.bin, old: true)

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert out =~ "cannot read post-quantum keys: decrypting a backup needs age 1.3 or later"
      refute File.exists?(ctx.log)
    end

    test "no age at all: refused before the target", ctx do
      File.rm!(Path.join(ctx.bin, "age"))
      File.rm!(Path.join(ctx.bin, "age-keygen"))
      path = Enum.join([ctx.bin, "/usr/bin", "/bin"], ":")

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key},
                 {"PATH", path}
               ])

      # A host with an older age in /usr/bin gets the other refusal.
      assert out =~ "age is not installed: decrypting a backup needs age 1.3 or later" or
               out =~ "cannot read post-quantum keys"

      refute File.exists?(ctx.log)
    end

    unless ShellTools.bash32(),
      do: @tag(skip: "needs bash 3.2 (/bin/bash on macOS, or KILN_BASH32)")

    test "under bash 3.2", ctx do
      assert {out, 0} =
               restore(
                 ctx,
                 ["db", ctx.enc_dump],
                 drill_url(),
                 [{"BACKUP_ENCRYPTION_KEY", AgeStub.identity()}],
                 ShellTools.bash32()
               )

      assert File.read!(ctx.restored) == ctx.plaintext
      assert_no_plaintext_and_no_key!(ctx, out)
    end

    unless AgeStub.real_age(),
      do: @tag(skip: "needs age 1.3 or later (age-keygen -pq) on PATH")

    test "with the real age", ctx do
      File.rm!(Path.join(ctx.bin, "age"))
      File.rm!(Path.join(ctx.bin, "age-keygen"))
      key = new_real_key!()
      File.write!(ctx.key, key)

      {recipient, 0} = System.cmd("age-keygen", ["-y", ctx.key])
      plain = Path.join(ctx.tmp, "plain.bin")
      File.write!(plain, ctx.plaintext)
      {_, 0} = System.cmd("age", ["-r", String.trim(recipient), "-o", ctx.enc_dump, plain])
      File.rm!(plain)
      File.rm!(Path.join(ctx.enc_dir, "kiln-db-20261112-000000.sha256"))

      assert {out, 0} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert File.read!(ctx.restored) == ctx.plaintext
      refute out =~ "AGE-SECRET-KEY"

      # A wrong real key is told apart from a damaged file.
      other = new_real_key!()
      File.write!(ctx.key, other)

      assert {out, 1} =
               restore(ctx, ["db", ctx.enc_dump], drill_url(), [
                 {"RESTORE_IDENTITY_FILE", ctx.key}
               ])

      assert out =~ "it was encrypted to another key (this one's key id is sha256:"
    end

    # age-keygen prints the public key on stderr: kept out of the test output.
    defp new_real_key! do
      {key, 0} = System.cmd("sh", ["-c", "age-keygen -pq 2>/dev/null"])
      key
    end

    defp assert_no_plaintext_and_no_key!(ctx, out) do
      assert ctx.enc_dir |> File.ls!() |> Enum.sort() ==
               ["kiln-db-20261112-000000.dump.age", "kiln-db-20261112-000000.sha256"]

      refute out =~ "AGE-SECRET-KEY"

      # age got the key only through a pipe, and wrote nothing but /dev/null.
      for line <- ctx.age_log |> File.read!() |> String.split("\n", trim: true) do
        assert_age_call_safe!(line)
      end
    end

    defp assert_age_call_safe!(line) do
      refute line =~ "AGE-SECRET-KEY"
      args = line |> String.split("|") |> tl()
      pairs = Enum.zip(args, tl(args) ++ [nil])

      for {"-i", value} <- pairs, do: assert(value =~ ~r{\A/dev/fd/\d+\z}, line)
      for {"-o", value} <- pairs, do: assert(value == "/dev/null", line)
    end

    defp refute_restored!(ctx) do
      calls = if File.exists?(ctx.log), do: File.read!(ctx.log), else: ""
      refute calls =~ "pg_restore|"
      refute calls =~ "createdb|"
      refute File.exists?(ctx.restored)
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
      {"RESTORE_KEEP_ADMIN", @keeper},
      {"RESTORE_KEEP_ACCOUNTS", nil},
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

  # The SQL the script sent psql on stdin, one statement list per call.
  defp sql_log(log), do: (log <> ".sql") |> File.read!() |> String.split("\n", trim: true)

  # As restore/4, with stdout and stderr apart.
  defp restore_split(ctx, args, extra) do
    err = Path.join(ctx.tmp, "stderr-#{System.unique_integer([:positive])}")

    env =
      Enum.reduce(extra, env(ctx, drill_url()), fn {k, v}, acc ->
        List.keystore(acc, k, 0, {k, v})
      end)

    {out, status} =
      System.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" 2> "$KILN_ERR"), "bash", @script | args],
        env: [{"KILN_ERR", err} | env]
      )

    {%{stdout: out, stderr: File.read!(err)}, status}
  end

  # The name of the SQL each psql call ran, in order.
  defp sql_calls(ctx) do
    for ["psql", _pw | args] <- calls(ctx), do: Enum.find(args, &(&1 =~ "<"))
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
        {"RESTORE_KEEP_ADMIN", @keeper},
        {"RESTORE_KEEP_ACCOUNTS", nil},
        {"PGPASSWORD", nil},
        {"PGSSLMODE", nil},
        {"PGSSLROOTCERT", nil},
        {"RESTORE_IDENTITY_FILE", nil},
        {"BACKUP_ENCRYPTION_KEY", nil},
        {"BACKUP_ENCRYPTION_KEY_FILE", nil},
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
