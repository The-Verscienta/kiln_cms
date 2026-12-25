defmodule KilnCMS.Scripts.RestoreAccessTest do
  @moduledoc """
  `scripts/restore.sh` ending the stored access a restore brings back, against
  a real PostgreSQL server with the real client tools: `db` and `drill` load a
  real `pg_dump -Fc` archive, then end every session and sign-in link
  (`tokens`), API key and invitation, every credential of the updater and
  every open upgrade request (ADR 0121), and check on new connections that
  none is live, whatever the load returned. `end-access` does the same alone.

  Pinned here: every exit code and when the status line
  `KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked` appears (only after the
  check passed, last, never in a warning); which rows change and which never
  do; what the preflight refuses with nothing changed; that a closed or
  broken stdout or stderr, or a signal, never skips the cleanup and the
  check; and that no row of the dump reaches the output, even when
  `pg_restore` fails on one.

  Every database is a scratch one this file creates (`KilnCMS.Test.ScratchDatabase`)
  and checks it is connected to before writing. `:pg_tools`: excluded where
  `pg_dump`/`pg_restore` are missing. `async: false`: it spawns processes
  that connect to the server.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Test.ScratchDatabase
  alias KilnCMS.Test.ShellTools

  @moduletag :pg_tools
  @moduletag :shell_portability
  @moduletag timeout: 300_000

  @script Path.expand("../../scripts/restore.sh", __DIR__)
  @line "KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked"
  # Row data that must never be printed.
  @marker "rowdata-marker-7f3a"
  # The kept admin every run names (row data too: never printed).
  @keeper "keeper-#{@marker}@example.com"

  unless System.find_executable("bash"), do: @moduletag(skip: "needs bash on PATH")

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "kiln_restore_access_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  # --- fixtures ---------------------------------------------------------------

  # The shape of the three tables as Kiln's migrations leave them (only the
  # columns that matter here), live and spent rows of every kind, the tables
  # `drill` counts, and a lookalike `tokens` in another schema.
  @schema [
    "CREATE TABLE schema_migrations (version bigint PRIMARY KEY, inserted_at timestamp(0))",
    "INSERT INTO schema_migrations VALUES (20260621222514, now())",
    """
    CREATE TABLE tokens (jti text PRIMARY KEY, subject text NOT NULL, purpose text NOT NULL,
      expires_at timestamp NOT NULL, extra_data jsonb, revoked_reason text)
    """,
    """
    CREATE TABLE api_keys (id uuid PRIMARY KEY, name text, api_key_hash bytea,
      expires_at timestamp NOT NULL, revoked_at timestamp, rotated_from_id uuid REFERENCES api_keys(id))
    """,
    """
    CREATE TABLE invitations (id uuid PRIMARY KEY, email text NOT NULL, token_hash bytea,
      expires_at timestamp NOT NULL, accepted_at timestamp)
    """,
    "CREATE TABLE users (id uuid PRIMARY KEY, email text NOT NULL, hashed_password text NOT NULL, role text NOT NULL)",
    "CREATE TABLE pages (id int)",
    "CREATE TABLE posts (id int)",
    "CREATE TABLE media_items (id int)",
    "INSERT INTO pages VALUES (1)",
    "INSERT INTO posts VALUES (1)",
    "INSERT INTO media_items VALUES (1)",
    "CREATE SCHEMA other",
    "CREATE TABLE other.tokens (jti text PRIMARY KEY, purpose text NOT NULL)",
    "INSERT INTO other.tokens VALUES ('other-1', 'user')"
  ]

  @rows [
    """
    INSERT INTO tokens VALUES
      ('t-session', 'user?id=1', 'user', now() + interval '14 days', '{}', NULL),
      ('t-remember', 'user?id=1', 'remember_me', now() + interval '30 days', NULL, NULL),
      ('t-confirm', 'user?id=1', 'confirm_new_user', now() + interval '3 days', '{"email":"x"}', NULL),
      ('t-held', 'user?id=1', 'pending_second_factor', now() + interval '6 minutes', NULL, NULL),
      ('t-plugin', 'user?id=1', 'plugin_purpose', now() + interval '1 day', NULL, NULL),
      ('t-expired', 'user?id=1', 'user', now() - interval '2 days', NULL, NULL),
      ('t-spent', 'user?id=1', 'revocation', now() + interval '1 day', NULL, 'idle'),
      ('t-blob', 'user?id=1', 'pending_sign_in', now() + interval '5 minutes', NULL, NULL),
      ('#{@marker}-jti', 'user?id=1', 'user', now() + interval '1 day', NULL, NULL)
    """,
    """
    INSERT INTO api_keys VALUES
      ('00000000-0000-0000-0000-000000000001', 'live', '\\x01', now() + interval '30 days', NULL, NULL),
      ('00000000-0000-0000-0000-000000000002', 'revoked', '\\x02', now() + interval '30 days', '2026-01-02 03:04:05', NULL),
      ('00000000-0000-0000-0000-000000000003', 'rotated', '\\x03', now() + interval '30 days', NULL, '00000000-0000-0000-0000-000000000002'),
      ('00000000-0000-0000-0000-000000000004', 'expired', '\\x04', now() - interval '1 day', NULL, NULL)
    """,
    """
    INSERT INTO invitations VALUES
      ('00000000-0000-0000-0000-00000000000a', '#{@marker}@example.com', '\\x0a', now() + interval '7 days', NULL),
      ('00000000-0000-0000-0000-00000000000b', 'b@example.com', '\\x0b', (now() AT TIME ZONE 'utc') - interval '30 minutes', NULL),
      ('00000000-0000-0000-0000-00000000000c', 'c@example.com', '\\x0c', '2026-01-01 00:00:00', NULL)
    """,
    """
    INSERT INTO users VALUES
      ('00000000-0000-0000-0000-0000000000aa', '#{@marker}@example.com', '$2b$member', 'viewer'),
      ('00000000-0000-0000-0000-0000000000ab', '#{@keeper}', '$2b$keeper', 'admin'),
      ('00000000-0000-0000-0000-0000000000ac', 'editor-#{@marker}@example.com', '$2b$editor', 'editor')
    """
  ]

  # What one-button upgrades store (ADR 0121), as the migrations leave the two
  # tables (only the columns that matter here). `@schema` has neither, so
  # every other test here restores a backup from before they existed.
  @upgrades [
    """
    CREATE TABLE updater_credentials (id uuid PRIMARY KEY, name text NOT NULL, token_hash bytea NOT NULL,
      expires_at timestamp NOT NULL, revoked_at timestamp, last_used_at timestamp)
    """,
    """
    CREATE TABLE upgrade_requests (id uuid PRIMARY KEY, target_version text NOT NULL, state text NOT NULL,
      expires_at timestamp NOT NULL, claim_id text, claimed_by_credential_id uuid)
    """,
    """
    INSERT INTO updater_credentials VALUES
      ('00000000-0000-0000-0000-0000000000c1', 'live', '\\xc1', now() + interval '30 days', NULL, now()),
      ('00000000-0000-0000-0000-0000000000c2', 'revoked', '\\xc2', now() + interval '30 days', '2026-01-02 03:04:05', NULL),
      ('00000000-0000-0000-0000-0000000000c3', 'expired', '\\xc3', now() - interval '1 day', NULL, NULL),
      ('00000000-0000-0000-0000-0000000000c4', '#{@marker}', '\\xc4', now() + interval '1 day', NULL, NULL)
    """,
    """
    INSERT INTO upgrade_requests VALUES
      ('00000000-0000-0000-0000-0000000000d1', '1.19.0', 'pending', now() + interval '1 hour', NULL, NULL),
      ('00000000-0000-0000-0000-0000000000d2', '1.19.1', 'claimed', now() + interval '2 hours', '#{@marker}-claim', '00000000-0000-0000-0000-0000000000c1'),
      ('00000000-0000-0000-0000-0000000000d3', '1.18.3', 'cancelled', now() - interval '1 day', NULL, NULL),
      ('00000000-0000-0000-0000-0000000000d4', '1.18.2', 'closed', now() - interval '2 days', 'done', '00000000-0000-0000-0000-0000000000c2'),
      ('00000000-0000-0000-0000-0000000000d5', '1.18.1', 'expired', now() - interval '3 days', NULL, NULL),
      ('00000000-0000-0000-0000-0000000000d6', '1.20.0', 'from_a_later_release', now() + interval '1 hour', NULL, NULL)
    """
  ]

  defp shells do
    ["bash"] ++ if(b = ShellTools.bash32(), do: [b], else: [])
  end

  # A source database holding `extra` too, dumped. Returns the dump's path.
  defp dump!(ctx, extra \\ [], schema \\ @schema) do
    src = ScratchDatabase.create!("src")
    sql!(src, schema ++ @rows ++ extra)
    path = Path.join(ctx.tmp, "kiln-db-20261201-000000.dump")
    File.rm(path)

    opts = ScratchDatabase.conn_opts(src)

    {_, 0} =
      System.cmd(
        System.find_executable("pg_dump"),
        ["-Fc", "--no-owner", "--no-privileges", "-f", path, ScratchDatabase.url(src)],
        env: [{"PGPASSWORD", opts[:password]}],
        stderr_to_stdout: true
      )

    path
  end

  # A target holding live access of its own (what a restore in place
  # replaces). Returns its name. Its sessions default to a time zone far from
  # UTC and a search_path that finds the lookalike `other.tokens` first, so a
  # cleanup that used local time or an unqualified name would show.
  defp target!(tag \\ "dst") do
    dst = ScratchDatabase.create!(tag)

    ScratchDatabase.admin!(fn conn ->
      Postgrex.query!(conn, ~s(ALTER DATABASE "#{dst}" SET timezone = 'Pacific/Kiritimati'), [])
      Postgrex.query!(conn, ~s(ALTER DATABASE "#{dst}" SET search_path = other, public), [])
    end)

    sql!(dst, @schema ++ @rows)
    dst
  end

  defp sql!(db, statements) do
    {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(db))

    try do
      ScratchDatabase.assert_connected!(conn, db)
      # Not the database's default, which may put `other` first.
      Postgrex.query!(conn, "SET search_path = public", [])
      Enum.each(statements, &Postgrex.query!(conn, &1, []))
    after
      GenServer.stop(conn)
    end
  end

  defp rows(db, sql) do
    {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(db))

    try do
      Postgrex.query!(conn, "SET search_path = public", [])
      Postgrex.query!(conn, sql, []).rows
    after
      GenServer.stop(conn)
    end
  end

  defp live(db) do
    [[t]] =
      rows(
        db,
        "SELECT count(*) FROM tokens WHERE purpose NOT IN ('revocation', 'pending_sign_in')"
      )

    [[k]] = rows(db, "SELECT count(*) FROM public.api_keys WHERE revoked_at IS NULL")

    [[i]] =
      rows(
        db,
        "SELECT count(*) FROM public.invitations WHERE expires_at > (now() AT TIME ZONE 'utc') - interval '1 hour'"
      )

    {t, k, i}
  end

  # Runs the script under `bash`, stdout and stderr apart. `redirect` is shell
  # text appended to the command, to close or pipe its output.
  defp run(ctx, args, db_or_url, opts \\ []) do
    bash = Keyword.get(opts, :bash, "bash")
    err = Path.join(ctx.tmp, "stderr-#{System.unique_integer([:positive])}")
    rc_file = err <> ".rc"
    redirect = Keyword.get(opts, :redirect, "2>\"$KILN_ERR\"")
    stdin = Keyword.get(opts, :stdin, "")

    url =
      if String.contains?(db_or_url, "=") or String.contains?(db_or_url, "://"),
        do: db_or_url,
        else: ScratchDatabase.url(db_or_url)

    command = """
    printf '%s' "$KILN_STDIN" | "$KILN_BASH" "$KILN_SCRIPT" "$@" #{redirect}
    echo "${PIPESTATUS[1]}" > "$KILN_RC"
    """

    env =
      [
        {"KILN_BASH", bash},
        {"KILN_SCRIPT", @script},
        {"KILN_ERR", err},
        {"KILN_RC", rc_file},
        {"KILN_STDIN", stdin},
        {"RESTORE_DATABASE_URL", url},
        {"RESTORE_CONFIRM", "yes"},
        {"RESTORE_REQUIRE_CHECKSUM", nil},
        {"RESTORE_KEEP_ADMIN", @keeper},
        {"RESTORE_KEEP_ACCOUNTS", nil},
        {"PGPASSWORD", nil}
      ] ++ Keyword.get(opts, :env, [])

    # The BEAM ignores SIGPIPE and its children inherit that, as they would
    # under some supervisors; `sigpipe: :default` starts the script the way a
    # terminal does instead, with every signal the tests send at its default,
    # through perl, which can reset them.
    {cmd, cmd_args} =
      case Keyword.get(opts, :sigpipe, :inherit) do
        :inherit ->
          {"/bin/bash", ["-c", command, "kiln-test" | args]}

        :default ->
          {System.find_executable("perl"),
           [
             "-e",
             ~S|$SIG{$_} = "DEFAULT" for qw(PIPE INT QUIT HUP TERM USR1 USR2 ALRM); exec @ARGV or die|,
             "/bin/bash",
             "-c",
             command,
             "kiln-test" | args
           ]}
      end

    {out, _} = System.cmd(cmd, cmd_args, env: env)
    status = rc_file |> File.read!() |> String.trim() |> String.to_integer()
    {out, if(File.exists?(err), do: File.read!(err), else: ""), status}
  end

  defp assert_no_row_data(text) do
    refute text =~ @marker
    refute text =~ "user?id="
    refute text =~ "@example.com"
  end

  defp status_lines(out), do: out |> String.split("\n") |> Enum.filter(&(&1 == @line))

  # --- the restore ------------------------------------------------------------

  describe "db" do
    test "ends every live credential, keeps every row, and prints the status line last", ctx do
      dump = dump!(ctx)

      for bash <- shells() do
        dst = target!()
        {out, err, status} = run(ctx, ["db", dump], dst, bash: bash)

        assert status == 0, bash
        assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @line
        assert status_lines(out) == [@line]
        refute err =~ @line
        assert out =~ "DO NOT SERVE THIS DATABASE"
        assert err =~ "DO NOT SERVE THIS DATABASE"
        assert_no_row_data(out <> err)

        assert live(dst) == {0, 0, 0}

        # The editor is held; the kept admin and the member are not.
        assert rows(
                 dst,
                 "SELECT role, starts_with(hashed_password, '!kiln-restore-held:') FROM users ORDER BY role"
               ) == [["admin", false], ["editor", true], ["viewer", false]]

        assert out =~ "held: 1 accounts"

        # Nothing is deleted, and spent and earlier revocations stay as they were.
        assert rows(dst, "SELECT jti, purpose, revoked_reason FROM tokens ORDER BY jti") == [
                 ["#{@marker}-jti", "revocation", nil],
                 ["t-blob", "pending_sign_in", nil],
                 ["t-confirm", "revocation", nil],
                 ["t-expired", "revocation", nil],
                 ["t-held", "revocation", nil],
                 ["t-plugin", "revocation", nil],
                 ["t-remember", "revocation", nil],
                 ["t-session", "revocation", nil],
                 ["t-spent", "revocation", "idle"]
               ]

        assert rows(dst, "SELECT count(*) FROM tokens WHERE extra_data IS NOT NULL") == [[2]]

        # API keys: revoked now, in UTC; an earlier revocation is kept.
        assert rows(
                 dst,
                 """
                 SELECT name, revoked_at = '2026-01-02 03:04:05',
                   abs(extract(epoch FROM revoked_at - (now() AT TIME ZONE 'utc'))) < 600
                 FROM api_keys ORDER BY name
                 """
               ) == [
                 ["expired", false, true],
                 ["live", false, true],
                 ["revoked", true, false],
                 ["rotated", false, true]
               ]

        # Invitations: anything live, or expired within the hour, moves to a
        # day ago; an old expiry is kept.
        assert rows(
                 dst,
                 """
                 SELECT email, abs(extract(epoch FROM expires_at -
                   ((now() AT TIME ZONE 'utc') - interval '1 day'))) < 600
                 FROM invitations ORDER BY email
                 """
               ) == [
                 ["b@example.com", true],
                 ["c@example.com", false],
                 ["#{@marker}@example.com", true]
               ]

        assert rows(dst, "SELECT expires_at FROM invitations WHERE email = 'c@example.com'") ==
                 [[~N[2026-01-01 00:00:00.000000]]]

        # Another schema's lookalike is not Kiln's.
        assert rows(dst, "SELECT purpose FROM other.tokens") == [["user"]]
      end
    end

    test "a load that reports errors: exit 2, access ended and checked, no row printed", ctx do
      for bash <- shells() do
        # A normal pg_restore failure on a row: the CHECK passes in the source
        # and fails in the target, whose name the row holds, so COPY stops on
        # the row, and the server's error quotes it.
        dst = target!()

        dump =
          dump!(ctx, [
            "CREATE TABLE notes (body text CHECK (position(current_database() in body) = 0))",
            "INSERT INTO notes VALUES ('secret #{@marker} #{dst}')"
          ])

        {out, err, status} = run(ctx, ["db", dump], dst, bash: bash)

        assert status == 2, bash
        assert status_lines(out <> err) == []
        assert out =~ "pg_restore reported errors"
        assert err =~ "pg_restore reported errors"
        assert err =~ "lines of error output not shown"
        assert_no_row_data(out <> err)
        assert live(dst) == {0, 0, 0}
      end
    end

    test "a cleanup that fails on one table: exit 3, the others are still ended", ctx do
      dump =
        dump!(ctx, [
          """
          CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS
          $$ BEGIN RAISE EXCEPTION 'refused'; END $$
          """,
          "CREATE TRIGGER refuse BEFORE UPDATE ON api_keys FOR EACH ROW EXECUTE FUNCTION refuse()"
        ])

      dst = target!()
      {out, err, status} = run(ctx, ["db", dump], dst)

      assert status == 3
      assert status_lines(out <> err) == []
      assert out =~ "OLD ACCESS MAY STILL WORK"
      assert err =~ "OLD ACCESS MAY STILL WORK"
      assert err =~ "could not end the access stored in public.api_keys"
      assert live(dst) == {0, 3, 0}
    end

    test "an old dump without api_keys or invitations: they are absent, exit 0", ctx do
      schema =
        Enum.reject(@schema, &(&1 =~ "CREATE TABLE api_keys" or &1 =~ "CREATE TABLE invitations"))

      rows = Enum.reject(@rows, &(&1 =~ "INTO api_keys" or &1 =~ "INTO invitations"))
      src = ScratchDatabase.create!("old")
      sql!(src, schema ++ rows)
      dump = Path.join(ctx.tmp, "old.dump")
      opts = ScratchDatabase.conn_opts(src)

      {_, 0} =
        System.cmd("pg_dump", ["-Fc", "-f", dump, ScratchDatabase.url(src)],
          env: [{"PGPASSWORD", opts[:password]}]
        )

      dst = ScratchDatabase.create!("dst")
      {out, _err, 0} = run(ctx, ["db", dump], dst)
      assert out =~ "absent: public.api_keys"
      assert out =~ "absent: public.invitations"
      assert out =~ "absent: public.updater_credentials (nothing stored to end)"
      assert out =~ "absent: public.upgrade_requests (nothing stored to end)"

      assert out =~
               "checked: tokens=0 api_keys=absent invitations=absent updater_credentials=absent upgrade_requests=absent migration=1"

      assert status_lines(out) == [@line]

      assert rows(
               dst,
               "SELECT count(*) FROM tokens WHERE purpose NOT IN ('revocation', 'pending_sign_in')"
             ) == [[0]]
    end

    test "revokes every updater credential and expires every open upgrade request (ADR 0121)",
         ctx do
      dump = dump!(ctx, @upgrades)

      for bash <- shells() do
        dst = target!()
        {out, err, status} = run(ctx, ["db", dump], dst, bash: bash)

        assert status == 0, bash
        assert status_lines(out) == [@line]
        assert out =~ "ended: public.updater_credentials"
        assert out =~ "ended: public.upgrade_requests"

        assert out =~
                 "checked: tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1"

        assert_no_row_data(out <> err)

        # Credentials: revoked now, in UTC, expired or not; an earlier
        # revocation keeps its time. No row is deleted.
        assert rows(
                 dst,
                 """
                 SELECT name, revoked_at = '2026-01-02 03:04:05',
                   abs(extract(epoch FROM revoked_at - (now() AT TIME ZONE 'utc'))) < 600
                 FROM updater_credentials ORDER BY id
                 """
               ) == [
                 ["live", false, true],
                 ["revoked", true, false],
                 ["expired", false, true],
                 [@marker, false, true]
               ]

        # Requests: whatever had not ended is expired, a state from a later
        # release included; what had ended stays as it ended. Nothing else
        # on a row changes.
        assert rows(dst, "SELECT target_version, state FROM upgrade_requests ORDER BY id") == [
                 ["1.19.0", "expired"],
                 ["1.19.1", "expired"],
                 ["1.18.3", "cancelled"],
                 ["1.18.2", "closed"],
                 ["1.18.1", "expired"],
                 ["1.20.0", "expired"]
               ]

        assert rows(
                 dst,
                 "SELECT claim_id, claimed_by_credential_id::text FROM upgrade_requests WHERE target_version = '1.19.1'"
               ) == [["#{@marker}-claim", "00000000-0000-0000-0000-0000000000c1"]]
      end
    end

    test "end-access ends them in place, and a second run changes nothing", ctx do
      dst = target!()
      sql!(dst, @upgrades)
      confirm = [stdin: "END ALL ACCESS IN #{dst}\n"]

      {out, _err, 0} = run(ctx, ["end-access"], dst, confirm)
      assert out =~ "ended: public.updater_credentials"
      assert out =~ "ended: public.upgrade_requests"

      assert rows(dst, "SELECT count(*) FROM updater_credentials WHERE revoked_at IS NULL") ==
               [[0]]

      assert rows(
               dst,
               "SELECT count(*) FROM upgrade_requests WHERE state IN ('pending', 'claimed')"
             ) == [[0]]

      before = rows(dst, "SELECT id, revoked_at FROM updater_credentials ORDER BY id")
      {_out, _err, 0} = run(ctx, ["end-access"], dst, confirm)
      assert rows(dst, "SELECT id, revoked_at FROM updater_credentials ORDER BY id") == before
    end

    test "an upgrade table in a shape the cleanup cannot update: exit 3, the rest still ended",
         ctx do
      for {table, broken} <- [
            {"updater_credentials",
             "CREATE TABLE updater_credentials (id uuid PRIMARY KEY, revoked_at text)"},
            {"upgrade_requests",
             "CREATE TABLE upgrade_requests (id uuid PRIMARY KEY, state int)"},
            {"upgrade_requests",
             "CREATE VIEW upgrade_requests AS SELECT 'pending'::text AS state"}
          ] do
        dst = target!()
        sql!(dst, [broken])

        {out, err, status} =
          run(ctx, ["end-access"], dst, stdin: "END ALL ACCESS IN #{dst}\n")

        assert status == 3, broken
        assert status_lines(out <> err) == [], broken
        assert err =~ "public.#{table} is not a table this script can safely update", broken
        assert live(dst) == {0, 0, 0}, broken
      end
    end

    test "a credential table that refuses the update: exit 3, the requests still expired", ctx do
      dst = target!()

      sql!(
        dst,
        @upgrades ++
          [
            "CREATE FUNCTION refuse_updater() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'refused #{@marker}'; END $$",
            "CREATE TRIGGER refuse BEFORE UPDATE ON updater_credentials FOR EACH ROW EXECUTE FUNCTION refuse_updater()"
          ]
      )

      {out, err, status} = run(ctx, ["end-access"], dst, stdin: "END ALL ACCESS IN #{dst}\n")

      assert status == 3
      assert status_lines(out <> err) == []
      assert err =~ "could not end the access stored in public.updater_credentials"
      assert_no_row_data(out <> err)

      assert rows(dst, "SELECT count(*) FROM updater_credentials WHERE revoked_at IS NULL") ==
               [[3]]

      assert rows(
               dst,
               "SELECT count(*) FROM upgrade_requests WHERE state IN ('pending', 'claimed')"
             ) == [[0]]

      assert live(dst) == {0, 0, 0}
    end

    test "a dump with no tokens table is not a Kiln database: exit 3, the rest still ended",
         ctx do
      schema = Enum.reject(@schema, &(&1 =~ "CREATE TABLE tokens"))
      rows = Enum.reject(@rows, &(&1 =~ "INTO tokens"))
      src = ScratchDatabase.create!("notok")
      sql!(src, schema ++ rows)
      dump = Path.join(ctx.tmp, "notokens.dump")
      opts = ScratchDatabase.conn_opts(src)

      {_, 0} =
        System.cmd("pg_dump", ["-Fc", "-f", dump, ScratchDatabase.url(src)],
          env: [{"PGPASSWORD", opts[:password]}]
        )

      dst = ScratchDatabase.create!("dst")
      {out, err, status} = run(ctx, ["db", dump], dst)

      assert status == 3
      assert status_lines(out <> err) == []
      assert err =~ "public.tokens is missing"
      assert rows(dst, "SELECT count(*) FROM api_keys WHERE revoked_at IS NULL") == [[0]]
    end

    test "a passwordless key=value connection still works, its password in PGPASSWORD", ctx do
      dump = dump!(ctx)
      dst = target!()
      opts = ScratchDatabase.conn_opts(dst)

      kv =
        "host=#{opts[:hostname]} port=#{opts[:port]} user=#{opts[:username]} dbname=#{dst}"

      {out, _err, 0} = run(ctx, ["db", dump], kv, env: [{"PGPASSWORD", opts[:password]}])
      assert status_lines(out) == [@line]
      assert live(dst) == {0, 0, 0}
    end
  end

  describe "the preflight refuses with nothing restored or ended" do
    setup ctx do
      %{dump: dump!(ctx), dst: target!()}
    end

    test "an unreadable dump", ctx do
      bad = Path.join(ctx.tmp, "kiln-db-20261201-000001.dump")
      File.write!(bad, "this is not an archive")

      {out, err, 1} = run(ctx, ["db", bad], ctx.dst)
      assert err =~ "nothing was restored or ended"
      refute out <> err =~ "DO NOT SERVE"
      assert live(ctx.dst) == {7, 3, 2}
    end

    test "a URL naming two databases", ctx do
      url = ScratchDatabase.url(ctx.dst) <> "?dbname=#{ctx.dst}x"
      {_out, err, 1} = run(ctx, ["db", ctx.dump], url)
      assert err =~ "names two databases"
      assert live(ctx.dst) == {7, 3, 2}
    end

    test "a key=value string that names no database", ctx do
      opts = ScratchDatabase.conn_opts(ctx.dst)
      kv = "host=#{opts[:hostname]} port=#{opts[:port]} user=#{opts[:username]}"

      {_out, err, 1} = run(ctx, ["db", ctx.dump], kv, env: [{"PGPASSWORD", opts[:password]}])
      assert err =~ "cannot tell which database"
      assert live(ctx.dst) == {7, 3, 2}
    end

    test "a server that cannot be reached", ctx do
      url = "postgres://nobody@127.0.0.1:1/#{ctx.dst}"
      {_out, err, 1} = run(ctx, ["db", ctx.dump], url)
      assert err =~ "could not connect"
      assert err =~ "nothing was restored or ended"
      assert live(ctx.dst) == {7, 3, 2}
    end

    test "a confirmation that does not match", ctx do
      {_out, err, 1} =
        run(ctx, ["db", ctx.dump], ctx.dst,
          env: [{"RESTORE_CONFIRM", nil}],
          stdin: "not-the-name\n"
        )

      assert err =~ "Type the database name"
      assert err =~ "nothing was restored or ended"
      assert live(ctx.dst) == {7, 3, 2}
    end
  end

  describe "drill" do
    test "runs the same restore, cleanup and check, then its sanity counts", ctx do
      dump = dump!(ctx)
      dst = target!("drill")
      {out, _err, 0} = run(ctx, ["drill", dump], dst)

      assert out =~ "ended: public.tokens"
      assert out =~ "Drill restore looks sane"
      assert out =~ "ok   pages: 1 rows"
      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @line
      assert live(dst) == {0, 0, 0}
    end

    test "a failed sanity check is exit 2, after access was ended", ctx do
      dump = dump!(ctx, [], Enum.reject(@schema, &(&1 =~ "posts")))
      dst = target!("drill")
      sql!(dst, ["DROP TABLE posts"])
      {out, err, 2} = run(ctx, ["drill", dump], dst)

      assert out =~ "FAIL posts"
      assert err =~ "drill FAILED"
      assert status_lines(out <> err) == []
      assert live(dst) == {0, 0, 0}
    end
  end

  describe "end-access" do
    setup do
      %{dst: target!()}
    end

    test "ends everything after the exact phrase, and prints the status line", ctx do
      {out, err, 0} = run(ctx, ["end-access"], ctx.dst, stdin: "END ALL ACCESS IN #{ctx.dst}\n")

      assert err =~ "Type END ALL ACCESS IN #{ctx.dst} to continue"
      assert out |> String.trim_trailing() |> String.split("\n") |> List.last() == @line
      assert_no_row_data(out <> err)
      assert live(ctx.dst) == {0, 0, 0}
    end

    test "RESTORE_CONFIRM=yes is not a confirmation, nor is a wrong phrase", ctx do
      for stdin <- ["", "yes\n", "END ALL ACCESS\n", "#{ctx.dst}\n"] do
        {out, err, 1} = run(ctx, ["end-access"], ctx.dst, stdin: stdin)
        assert err =~ "nothing was ended"
        assert status_lines(out <> err) == []
        assert live(ctx.dst) == {7, 3, 2}
      end
    end

    test "with nothing live it changes nothing, and still checks", ctx do
      phrase = "END ALL ACCESS IN #{ctx.dst}\n"
      {_out, _err, 0} = run(ctx, ["end-access"], ctx.dst, stdin: phrase)
      before = rows(ctx.dst, "SELECT name, revoked_at FROM api_keys ORDER BY name")

      {out, _err, 0} = run(ctx, ["end-access"], ctx.dst, stdin: phrase)
      assert status_lines(out) == [@line]
      assert rows(ctx.dst, "SELECT name, revoked_at FROM api_keys ORDER BY name") == before
    end

    test "a token committed while the cleanup waits for its lock is ended too", ctx do
      # The lock is a statement of its own, and each table's UPDATE takes its
      # snapshot after the lock is granted, so a row committed during the
      # wait is not missed.
      {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(ctx.dst) ++ [pool_size: 1])
      ScratchDatabase.assert_connected!(conn, ctx.dst)
      Postgrex.query!(conn, "BEGIN", [])

      Postgrex.query!(
        conn,
        "INSERT INTO public.tokens VALUES ('t-late', 'user?id=2', 'user', now() + interval '1 day', NULL, NULL)",
        []
      )

      phrase = "END ALL ACCESS IN #{ctx.dst}\n"
      task = Task.async(fn -> run(ctx, ["end-access"], ctx.dst, stdin: phrase) end)
      wait_for_lock_wait!(ctx.dst)
      Postgrex.query!(conn, "COMMIT", [])

      assert {out, _err, 0} = Task.await(task, 120_000)
      GenServer.stop(conn)
      assert status_lines(out) == [@line]
      assert live(ctx.dst) == {0, 0, 0}
      assert rows(ctx.dst, "SELECT purpose FROM tokens WHERE jti = 't-late'") == [["revocation"]]
    end

    test "refuses while a pg_restore is connected to the database", ctx do
      opts = ScratchDatabase.conn_opts(ctx.dst) ++ [parameters: [application_name: "pg_restore"]]
      {:ok, conn} = Postgrex.start_link(opts)
      ScratchDatabase.assert_connected!(conn, ctx.dst)

      {_out, err, 1} =
        run(ctx, ["end-access"], ctx.dst, stdin: "END ALL ACCESS IN #{ctx.dst}\n")

      GenServer.stop(conn)
      assert err =~ "a pg_restore is still connected"
      assert live(ctx.dst) == {7, 3, 2}
    end

    test "after a restore killed outright, ends what the orphaned load brought back", ctx do
      # `kill -9` cannot run a trap: the run prints no status line, and the
      # orphaned pg_restore goes on loading live rows. That is the gap the
      # opening warning and `end-access` are for.
      dump = dump!(ctx)
      bin = signal_bin!(ctx, "pg_restore", "--clean")

      {out, err, status} =
        run(ctx, ["db", dump], ctx.dst,
          env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", "KILL"}]
        )

      assert status == 137
      assert status_lines(out <> err) == []
      wait_for_no_restore!(ctx.dst)
      assert live(ctx.dst) != {0, 0, 0}

      {out, _err, 0} =
        run(ctx, ["end-access"], ctx.dst, stdin: "END ALL ACCESS IN #{ctx.dst}\n")

      assert status_lines(out) == [@line]
      assert live(ctx.dst) == {0, 0, 0}
    end
  end

  # --- lost output and signals (bash 3.2) -------------------------------------

  # Under every shell this machine has: the `bash` on PATH (bash 5 on CI's
  # test shards) and bash 3.2 where there is one (/bin/bash on macOS).
  describe "lost output and signals never skip the cleanup and the check" do
    unless System.find_executable("perl"),
      do: @describetag(skip: "needs perl, to start the script with SIGPIPE at its default")

    setup ctx do
      %{dump: dump!(ctx)}
    end

    for {name, redirect, expected} <- [
          {"stdout closed", ">&- 2>\"$KILN_ERR\"", 4},
          {"stderr closed", "2>&-", 0},
          {"stdout and stderr closed", ">&- 2>&-", 4},
          {"stdout into a pipe whose reader has gone (| true)", "2>\"$KILN_ERR\" | true", 4},
          {"stdout into | head -1", "2>\"$KILN_ERR\" | head -1 >/dev/null", 4},
          {"stderr into a pipe whose reader has gone", "2>&1 >/dev/null | true", 0}
        ] do
      @redirect redirect
      @expected expected
      test "#{name}: exit #{expected}, access ended and checked", ctx do
        for bash <- shells(), sigpipe <- [:default, :inherit] do
          dst = target!()

          {_out, _err, status} =
            run(ctx, ["db", ctx.dump], dst, bash: bash, redirect: @redirect, sigpipe: sigpipe)

          assert status == @expected, "#{bash} #{sigpipe}"
          assert live(dst) == {0, 0, 0}, "#{bash} #{sigpipe}"
        end
      end
    end

    for signal <- ~w(TERM HUP INT PIPE QUIT USR1) do
      @signal signal
      test "#{signal} to the script during the load: 128+N, access ended and checked", ctx do
        for bash <- shells() do
          dst = target!()
          bin = signal_bin!(ctx, "pg_restore", "--clean")

          {out, err, status} =
            run(ctx, ["db", ctx.dump], dst,
              bash: bash,
              sigpipe: :default,
              env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", @signal}]
            )

          assert status == 128 + signal_number(@signal), bash
          assert err =~ "Interrupted (signal", bash
          assert status_lines(out <> err) == [], bash
          assert live(dst) == {0, 0, 0}, bash
        end
      end
    end

    for signal <- ~w(INT TERM HUP) do
      @signal signal
      test "#{signal} to end-access during its cleanup: 128+N, access ended and checked", ctx do
        for bash <- shells() do
          dst = target!()
          bin = signal_bin!(ctx, "psql", "UPDATE public.tokens")

          {out, err, status} =
            run(ctx, ["end-access"], dst,
              bash: bash,
              sigpipe: :default,
              stdin: "END ALL ACCESS IN #{dst}\n",
              env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", @signal}]
            )

          assert status == 128 + signal_number(@signal), bash
          assert err =~ "Interrupted (signal", bash
          assert status_lines(out <> err) == [], bash
          assert live(dst) == {0, 0, 0}, bash
        end
      end
    end

    test "a signal and a failed cleanup: exit 3 wins", ctx do
      dump =
        dump!(ctx, [
          """
          CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS
          $$ BEGIN RAISE EXCEPTION 'refused'; END $$
          """,
          "CREATE TRIGGER refuse BEFORE UPDATE ON invitations FOR EACH ROW EXECUTE FUNCTION refuse()"
        ])

      dst = target!()
      bin = signal_bin!(ctx, "pg_restore", "--clean")

      {_out, err, 3} =
        run(ctx, ["db", dump], dst,
          sigpipe: :default,
          env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", "TERM"}]
        )

      assert err =~ "OLD ACCESS MAY STILL WORK"
      assert live(dst) == {0, 0, 2}
    end
  end

  test "a SIGPIPE the script was started ignoring is not an interruption", ctx do
    dump = dump!(ctx)
    dst = target!()
    bin = signal_bin!(ctx, "pg_restore", "--clean")

    {out, _err, 0} =
      run(ctx, ["db", dump], dst,
        env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", "PIPE"}]
      )

    assert status_lines(out) == [@line]
    assert live(dst) == {0, 0, 0}
  end

  # A `tool` that, when its arguments contain `trigger`, signals the script
  # itself (the topmost process running restore.sh: the tools run in its
  # subshells), then runs the real tool.
  defp signal_bin!(ctx, tool, trigger) do
    bin = Path.join(ctx.tmp, "signal-bin-#{tool}")
    File.mkdir_p!(bin)
    real = System.find_executable(tool)
    path = Path.join(bin, tool)

    File.write!(path, """
    #!/bin/sh
    case " $* " in *"#{trigger}"*) ;; *) exec "#{real}" "$@" ;; esac
    p=$PPID
    while :; do
      up=$(ps -o ppid= -p "$p" | tr -d ' ')
      case "$(ps -o command= -p "$up")" in *restore.sh*) p=$up ;; *) break ;; esac
    done
    kill -"$KILN_TEST_SIGNAL" "$p"
    sleep 0.3
    exec "#{real}" "$@"
    """)

    File.chmod!(path, 0o755)
    bin
  end

  defp signal_number(name) do
    {n, 0} = System.cmd("bash", ["-c", "kill -l #{name}"])
    n |> String.trim() |> String.to_integer()
  end

  defp wait_for_lock_wait!(db, tries \\ 300) do
    [[n]] =
      rows(
        db,
        "SELECT count(*) FROM pg_locks l JOIN pg_class c ON c.oid = l.relation WHERE c.relname = 'tokens' AND NOT l.granted"
      )

    cond do
      n > 0 -> :ok
      tries == 0 -> flunk("the cleanup never waited for the lock on tokens")
      true -> Process.sleep(50) && wait_for_lock_wait!(db, tries - 1)
    end
  end

  defp wait_for_no_restore!(db, tries \\ 300) do
    [[n]] =
      rows(
        db,
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = 'pg_restore'"
      )

    cond do
      n == 0 -> :ok
      tries == 0 -> flunk("pg_restore still connected to #{db}")
      true -> Process.sleep(100) && wait_for_no_restore!(db, tries - 1)
    end
  end
end
