defmodule KilnCMS.Scripts.RestoreHoldTest do
  @moduledoc """
  `scripts/restore.sh` holding staff accounts after a restore, against a real
  PostgreSQL server with the real client tools.

  Every staff account but the kept admin (`RESTORE_KEEP_ADMIN`) gets the
  sentinel `!kiln-restore-held:<time>` as its password hash and loses its
  passkeys; everything else in the database stays as it was. Pinned here,
  on fixture schemas shaped like a dump from an early release (`users` only),
  a middle one (memberships without `status` or grants, no billing) and the
  current one, plus one with a column of the wrong type:

    * exactly who is held, per schema, and that nothing but their password
      hash and passkeys changes: no second factor, role, membership, other
      account's hash, or schema object;
    * that `end-access` run twice holds the same accounts and keeps their
      sentinels;
    * the refusals (exit 1), the missing kept admin (exit 5, nothing held,
      stored access still ended), a shape the hold cannot use (exit 3), the
      opt-out (`RESTORE_KEEP_ACCOUNTS=1`), a drill without a kept admin, and
      exit 5 winning over a signal;
    * that the hold transaction itself refuses when the kept admin stops
      being one between the lookup and the hold;
    * that the address reaches psql only through its environment (read with
      `\\getenv`), arrives whole, is in no argv and no SQL text, and is
      never printed.

  The app side, which refuses held accounts at every sign-in, is pinned by
  its own tests; a round trip through both comes with it.

  Every database is a scratch one (`KilnCMS.Test.ScratchDatabase`).
  `:pg_tools`: excluded where `pg_dump`/`pg_restore` are missing.
  `async: false`: it spawns processes that connect to the server.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Test.ScratchDatabase
  alias KilnCMS.Test.ShellTools

  @moduletag :pg_tools
  @moduletag :shell_portability
  @moduletag timeout: 600_000

  @script Path.expand("../../scripts/restore.sh", __DIR__)
  @held_line "KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked"
  @kept_line "KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept"
  @prefix "!kiln-restore-held:"
  # Row data that must never be printed: every email holds it.
  @marker "holdrow-marker-91c2"
  @keeper "keeper-#{@marker}@example.com"
  @dump_sentinel "!kiln-restore-held:20200101T000000Z"

  @org_a "aaaaaaaa-0000-0000-0000-000000000001"
  @org_b "bbbbbbbb-0000-0000-0000-000000000002"

  unless System.find_executable("bash"), do: @moduletag(skip: "needs bash on PATH")

  # name, what it has, and the schemas it is held in. `old` has `users`
  # only; `mid` adds `users.audiences`/`anonymized_at`, memberships without
  # status or grants, and passkeys, but no billing table (so every audience
  # counts); `current` has everything.
  @all [:old, :mid, :current]
  @accounts [
    %{name: "platform-admin", role: "admin", held: @all},
    %{name: "platform-editor", role: "editor", held: @all},
    %{name: "stale-editor", role: "editor", membership: %{}, held: @all},
    %{name: "legacy-audience", audiences: ["staff-news"], held: [:mid, :current]},
    %{name: "legacy-paid", audiences: ["paid"], held: [:mid]},
    %{name: "member-admin", membership: %{role: "admin"}, held: [:mid, :current]},
    %{name: "member-editor", membership: %{role: "editor"}, held: [:mid, :current]},
    %{name: "grant-live", grant: {"editor", :future}, held: [:current]},
    %{name: "grant-expired", grant: {"admin", :past}, held: []},
    %{name: "member-grant-live", membership: %{grant: {"editor", :future}}, held: [:current]},
    %{name: "member-grant-expired", membership: %{grant: {"admin", :past}}, held: []},
    %{name: "pending-admin", membership: %{role: "admin", status: "pending"}, held: [:mid]},
    %{name: "member-paid", membership: %{audiences: ["paid"]}, held: [:mid]},
    %{name: "member-audience", membership: %{audiences: ["staff-news"]}, held: [:mid, :current]},
    # `public` is what everyone reads, with or without a billing table.
    %{name: "legacy-public", audiences: ["public"], held: []},
    %{name: "member-public", membership: %{audiences: ["public"]}, held: []},
    %{name: "narrowed", narrowed: true, membership: %{narrowed: true}, held: []},
    %{name: "erased-editor", role: "editor", anonymized: true, held: [:old]},
    %{name: "erased-admin", role: "admin", anonymized: true, held: [:old]},
    %{name: "member", membership: %{}, held: []},
    %{name: "viewer", held: []},
    %{name: "keeper", role: "admin", held: []},
    %{name: "held-editor", role: "editor", held_in_dump: true, held: @all},
    %{name: "held-admin", role: "admin", held_in_dump: true, held: @all}
  ]

  setup do
    tmp = Path.join(System.tmp_dir!(), "kiln_restore_hold_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  # --- fixtures ---------------------------------------------------------------

  defp email("keeper"), do: @keeper
  defp email(name), do: "#{name}-#{@marker}@example.com"

  defp id(name) do
    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
      e::binary-size(12)>> =
      :crypto.hash(:md5, name) |> Base.encode16(case: :lower)

    Enum.join([a, b, c, d, e], "-")
  end

  defp hash(%{held_in_dump: true}), do: @dump_sentinel
  defp hash(%{name: name}), do: "$2b$12$#{name}"

  defp schema_sql(:old) do
    base_sql() ++
      [
        "CREATE TABLE users (id uuid PRIMARY KEY, email citext NOT NULL UNIQUE, hashed_password text NOT NULL, role text NOT NULL DEFAULT 'viewer')"
      ]
  end

  defp schema_sql(:mid) do
    base_sql() ++
      [
        """
        CREATE TABLE users (id uuid PRIMARY KEY, email citext NOT NULL UNIQUE, hashed_password text NOT NULL,
          role text NOT NULL DEFAULT 'viewer', audiences text[] NOT NULL DEFAULT '{}', anonymized_at timestamp)
        """,
        """
        CREATE TABLE org_memberships (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          user_id uuid NOT NULL REFERENCES users(id), organization_id uuid NOT NULL,
          role text NOT NULL DEFAULT 'viewer', audiences text[] NOT NULL DEFAULT '{}')
        """,
        "CREATE TABLE passkeys (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL REFERENCES users(id), credential_id text NOT NULL)"
      ]
  end

  defp schema_sql(:current) do
    base_sql() ++
      [
        """
        CREATE TABLE users (id uuid PRIMARY KEY, email citext NOT NULL UNIQUE, hashed_password text NOT NULL,
          role text NOT NULL DEFAULT 'viewer', granted_role text, granted_role_expires_at timestamp,
          audiences text[] NOT NULL DEFAULT '{}', editable_types text[] NOT NULL DEFAULT '{}',
          field_grants jsonb NOT NULL DEFAULT '{}', anonymized_at timestamp,
          totp_secret bytea, totp_confirmed_at timestamp, totp_recovery_hashes text[] NOT NULL DEFAULT '{}')
        """,
        "CREATE TABLE roles (id uuid PRIMARY KEY, name text NOT NULL)",
        "INSERT INTO roles VALUES ('cccccccc-0000-0000-0000-000000000003', 'Proofreader')",
        """
        CREATE TABLE org_memberships (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          user_id uuid NOT NULL REFERENCES users(id), organization_id uuid NOT NULL,
          role text NOT NULL DEFAULT 'viewer', granted_role text, granted_role_expires_at timestamp,
          audiences text[] NOT NULL DEFAULT '{}', editable_types text[] NOT NULL DEFAULT '{}',
          field_grants jsonb NOT NULL DEFAULT '{}', status text NOT NULL DEFAULT 'active',
          role_id uuid REFERENCES roles(id))
        """,
        "CREATE TABLE passkeys (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL REFERENCES users(id), credential_id text NOT NULL)",
        """
        CREATE TABLE billing_membership_tiers (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
          org_id uuid NOT NULL, audience text NOT NULL)
        """,
        # Claimed in the other org: "any tier, in any org".
        "INSERT INTO billing_membership_tiers (org_id, audience) VALUES ('#{@org_b}', 'paid')"
      ]
  end

  defp schema_sql(:bad_type) do
    base_sql() ++
      [
        "CREATE TABLE users (id uuid PRIMARY KEY, email citext NOT NULL UNIQUE, hashed_password text NOT NULL, role integer NOT NULL DEFAULT 0)",
        "INSERT INTO users VALUES ('#{id("keeper")}', '#{@keeper}', '$2b$12$keeper', 3)",
        "INSERT INTO users VALUES ('#{id("platform-editor")}', '#{email("platform-editor")}', '$2b$12$platform-editor', 2)"
      ]
  end

  defp base_sql do
    [
      "CREATE EXTENSION IF NOT EXISTS citext",
      "CREATE TABLE schema_migrations (version bigint PRIMARY KEY, inserted_at timestamp(0))",
      "INSERT INTO schema_migrations VALUES (20260621222514, now())",
      """
      CREATE TABLE tokens (jti text PRIMARY KEY, subject text NOT NULL, purpose text NOT NULL,
        expires_at timestamp NOT NULL)
      """,
      "INSERT INTO tokens VALUES ('t-#{@marker}', 'user?id=1', 'user', now() + interval '1 day')",
      "CREATE TABLE pages (id int)",
      "CREATE TABLE posts (id int)",
      "CREATE TABLE media_items (id int)",
      "INSERT INTO pages VALUES (1)",
      "INSERT INTO posts VALUES (1)",
      "INSERT INTO media_items VALUES (1)"
    ]
  end

  defp seed_sql(:bad_type), do: []

  defp seed_sql(schema) do
    Enum.flat_map(@accounts, fn account -> account_sql(schema, account) end)
  end

  defp account_sql(schema, account) do
    cols =
      base_user_cols(account) ++
        mid_user_cols(schema, account) ++ current_user_cols(schema, account)

    user = insert("users", cols)

    membership =
      case {schema, account[:membership]} do
        {:old, _} -> []
        {_, nil} -> []
        {schema, m} -> [insert("org_memberships", membership_cols(schema, account, m))]
      end

    passkey =
      if schema in [:mid, :current],
        do: [
          insert("passkeys", [
            {"user_id", lit(id(account.name))},
            {"credential_id", lit("pk-" <> account.name)}
          ])
        ],
        else: []

    [user | membership] ++ passkey
  end

  defp base_user_cols(account) do
    [
      {"id", lit(id(account.name))},
      {"email", lit(email(account.name))},
      {"hashed_password", lit(hash(account))},
      {"role", lit(Map.get(account, :role, "viewer"))}
    ]
  end

  defp mid_user_cols(:old, _account), do: []

  defp mid_user_cols(_schema, account) do
    [
      {"audiences", array(Map.get(account, :audiences, []))},
      {"anonymized_at", if(account[:anonymized], do: "now()", else: "NULL")}
    ]
  end

  defp current_user_cols(:current, account) do
    grant_cols(account[:grant]) ++
      [
        {"editable_types", array(if(account[:narrowed], do: ["page"], else: []))},
        {"field_grants", if(account[:narrowed], do: ~s('{"post": ["title"]}'), else: "'{}'")},
        {"totp_secret", "'\\x#{Base.encode16(account.name)}'"},
        {"totp_confirmed_at", "'2026-01-01 00:00:00'"},
        {"totp_recovery_hashes", array(["r-#{account.name}"])}
      ]
  end

  defp current_user_cols(_schema, _account), do: []

  defp membership_cols(schema, account, m) do
    base = [
      {"user_id", lit(id(account.name))},
      {"organization_id", lit(@org_a)},
      {"role", lit(Map.get(m, :role, "viewer"))},
      {"audiences", array(Map.get(m, :audiences, []))}
    ]

    if schema == :current do
      base ++
        grant_cols(m[:grant]) ++
        [
          {"status", lit(Map.get(m, :status, "active"))},
          {"editable_types", array(if(m[:narrowed], do: ["page"], else: []))},
          {"role_id",
           if(m[:narrowed], do: lit("cccccccc-0000-0000-0000-000000000003"), else: "NULL")}
        ]
    else
      base
    end
  end

  defp grant_cols(nil), do: []

  defp grant_cols({role, when_}) do
    at = if when_ == :future, do: "+ interval '7 days'", else: "- interval '7 days'"
    [{"granted_role", lit(role)}, {"granted_role_expires_at", "(now() AT TIME ZONE 'utc') #{at}"}]
  end

  defp insert(table, cols) do
    {names, values} = Enum.unzip(cols)
    "INSERT INTO #{table} (#{Enum.join(names, ", ")}) VALUES (#{Enum.join(values, ", ")})"
  end

  defp lit(value), do: "'" <> String.replace(value, "'", "''") <> "'"
  defp array(values), do: "ARRAY[#{Enum.map_join(values, ", ", &lit/1)}]::text[]"

  defp expected_held(schema) do
    for %{held: held, name: name} <- @accounts, schema in held, do: email(name)
  end

  # A database holding `schema` and its accounts. Returns its name.
  defp database!(tag, schema) do
    db = ScratchDatabase.create!(tag)
    sql!(db, schema_sql(schema) ++ seed_sql(schema))
    db
  end

  defp dump!(ctx, schema) do
    src = database!("src", schema)
    path = Path.join(ctx.tmp, "kiln-db-20261205-000000.dump")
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

  defp sql!(db, statements) do
    {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(db))

    try do
      ScratchDatabase.assert_connected!(conn, db)
      Enum.each(statements, &Postgrex.query!(conn, &1, []))
    after
      GenServer.stop(conn)
    end
  end

  defp rows(db, sql) do
    {:ok, conn} = Postgrex.start_link(ScratchDatabase.conn_opts(db))

    try do
      Postgrex.query!(conn, sql, []).rows
    after
      GenServer.stop(conn)
    end
  end

  defp held(db) do
    db
    |> rows(
      "SELECT email::text FROM users WHERE starts_with(hashed_password, '#{@prefix}') ORDER BY 1"
    )
    |> List.flatten()
  end

  defp hashes(db) do
    db
    |> rows("SELECT email::text, hashed_password FROM users ORDER BY 1")
    |> Map.new(&List.to_tuple/1)
  end

  # Every column of every account but its password hash.
  defp users_but_hash(db) do
    rows(db, "SELECT to_jsonb(u) - 'hashed_password' FROM users u ORDER BY id")
  end

  defp table_rows(db, table) do
    rows(db, "SELECT to_jsonb(t) FROM #{table} t ORDER BY to_jsonb(t)::text")
  end

  defp passkey_owners(db) do
    db
    |> rows("SELECT u.email::text FROM passkeys p JOIN users u ON u.id = p.user_id ORDER BY 1")
    |> List.flatten()
  end

  defp live_tokens(db) do
    [[n]] = rows(db, "SELECT count(*) FROM tokens WHERE purpose <> 'revocation'")
    n
  end

  # Tables, columns, functions, types and extensions: none may change.
  defp catalog(db) do
    rows(db, """
    SELECT x FROM (
      SELECT 'rel ' || n.nspname || '.' || c.relname || ' ' || c.relkind::text AS x
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
      UNION ALL
      SELECT 'col ' || a.attrelid::regclass::text || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text
        FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND a.attnum > 0 AND NOT a.attisdropped
      UNION ALL
      SELECT 'fn ' || p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      UNION ALL
      SELECT 'type ' || t.oid::regtype::text FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      UNION ALL
      SELECT 'ext ' || extname || ' ' || extversion FROM pg_extension
    ) s ORDER BY x
    """)
  end

  defp shells, do: ["bash"] ++ if(b = ShellTools.bash32(), do: [b], else: [])

  # Runs the script; stdout and stderr apart.
  defp run(ctx, args, db, opts \\ []) do
    err = Path.join(ctx.tmp, "stderr-#{System.unique_integer([:positive])}")
    stdin = Path.join(ctx.tmp, "stdin-#{System.unique_integer([:positive])}")
    File.write!(stdin, Keyword.get(opts, :stdin, ""))

    env =
      [
        {"RESTORE_DATABASE_URL", ScratchDatabase.url(db)},
        {"RESTORE_CONFIRM", "yes"},
        {"RESTORE_REQUIRE_CHECKSUM", nil},
        {"RESTORE_KEEP_ADMIN", @keeper},
        {"RESTORE_KEEP_ACCOUNTS", nil},
        {"PGPASSWORD", nil},
        {"KILN_ERR", err},
        {"KILN_STDIN", stdin}
      ]

    env =
      Enum.reduce(Keyword.get(opts, :env, []), env, fn {k, v}, acc ->
        List.keystore(acc, k, 0, {k, v})
      end)

    {cmd, cmd_args} =
      case Keyword.get(opts, :sigpipe, :inherit) do
        :inherit ->
          {"/bin/sh",
           [
             "-c",
             ~s(exec "$0" "$@" <"$KILN_STDIN" 2>"$KILN_ERR"),
             Keyword.get(opts, :bash, "bash"),
             @script | args
           ]}

        :default ->
          {System.find_executable("perl"),
           [
             "-e",
             ~S|$SIG{$_} = "DEFAULT" for qw(PIPE INT QUIT HUP TERM USR1 USR2 ALRM); exec @ARGV or die|,
             "/bin/sh",
             "-c",
             ~s(exec "$0" "$@" <"$KILN_STDIN" 2>"$KILN_ERR"),
             Keyword.get(opts, :bash, "bash"),
             @script | args
           ]}
      end

    {out, status} = System.cmd(cmd, cmd_args, env: env)
    {out, File.read!(err), status}
  end

  defp phrase(db), do: "END ALL ACCESS IN #{db}\n"

  defp last_line(out), do: out |> String.trim_trailing() |> String.split("\n") |> List.last()

  defp assert_no_row_data(text) do
    refute text =~ @marker
    refute text =~ "@example.com"
    refute text =~ "$2b$"
    refute text =~ "user?id="
  end

  # --- who is held -------------------------------------------------------------

  describe "end-access holds exactly the staff accounts" do
    for schema <- [:old, :mid, :current] do
      @schema schema
      test "on a #{schema} schema, and changes nothing else", ctx do
        for bash <- if(@schema == :current, do: shells(), else: ["bash"]) do
          db = database!("ea", @schema)
          before_hashes = hashes(db)
          before_users = users_but_hash(db)
          before_catalog = catalog(db)

          before_tables =
            for t <- ~w(org_memberships roles billing_membership_tiers),
                @schema == :current or (t == "org_memberships" and @schema == :mid),
                do: {t, table_rows(db, t)}

          before_passkeys = if @schema == :old, do: [], else: passkey_owners(db)

          {out, err, status} = run(ctx, ["end-access"], db, bash: bash, stdin: phrase(db))

          assert status == 0, "#{bash}: #{err}"
          assert last_line(out) == @held_line, bash
          assert_no_row_data(out <> err)

          expected = Enum.sort(expected_held(@schema))
          assert held(db) == expected, bash
          assert out =~ "held: #{length(expected)} accounts", bash
          assert live_tokens(db) == 0

          # Accounts held in the dump keep their sentinel; the others get one
          # of today, and no other account's hash changes.
          after_hashes = hashes(db)

          for {email, hash} <- before_hashes do
            cond do
              String.starts_with?(hash, @prefix) ->
                assert after_hashes[email] == hash, email

              email in expected ->
                assert after_hashes[email] =~ ~r/\A!kiln-restore-held:\d{8}T\d{6}Z\z/, email
                assert byte_size(after_hashes[email]) <= 60

              true ->
                assert after_hashes[email] == hash, email
            end
          end

          assert users_but_hash(db) == before_users, bash
          assert catalog(db) == before_catalog, bash

          for {t, before} <- before_tables, do: assert(table_rows(db, t) == before, t)

          if @schema != :old do
            assert passkey_owners(db) == Enum.reject(before_passkeys, &(&1 in expected))
            assert @keeper in passkey_owners(db)
          end
        end
      end
    end

    test "twice: the same accounts, with the sentinels the first run wrote", ctx do
      db = database!("twice", :current)
      {_out, _err, 0} = run(ctx, ["end-access"], db, stdin: phrase(db))
      first = hashes(db)
      Process.sleep(1100)
      {out, _err, 0} = run(ctx, ["end-access"], db, stdin: phrase(db))
      assert last_line(out) == @held_line
      assert hashes(db) == first
    end

    test "the kept admin's address matches whatever its case", ctx do
      db = database!("case", :current)

      {_out, _err, 0} =
        run(ctx, ["end-access"], db,
          stdin: phrase(db),
          env: [{"RESTORE_KEEP_ADMIN", String.upcase(@keeper)}]
        )

      refute @keeper in held(db)
    end
  end

  describe "db" do
    test "restores, ends access, holds, and checks; the output carries no row", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("dst")
      {out, err, 0} = run(ctx, ["db", dump], dst)

      assert last_line(out) == @held_line
      assert out =~ "unheld_staff=0 held_passkeys=0 keeper=1"
      assert out =~ "held: #{length(expected_held(:current))} accounts"
      assert err =~ "DO NOT SERVE THIS DATABASE"
      assert_no_row_data(out <> err)
      assert held(dst) == Enum.sort(expected_held(:current))
      assert live_tokens(dst) == 0
    end

    test "an old dump is held by what it has", ctx do
      dump = dump!(ctx, :old)
      dst = ScratchDatabase.create!("dst")
      {out, _err, 0} = run(ctx, ["db", dump], dst)
      assert out =~ "held_passkeys=absent"
      assert held(dst) == Enum.sort(expected_held(:old))
    end

    test "no usable kept admin: exit 5, nothing held, stored access still ended", ctx do
      dump = dump!(ctx, :current)

      for {keeper, reason} <- [
            {"nobody-#{@marker}@example.com", "no account has that address"},
            {email("member"), "is not a standing admin"},
            {email("grant-live"), "is not a standing admin"},
            {email("erased-admin"), "is not a standing admin"},
            {email("held-admin"), "is not a standing admin"}
          ] do
        dst = ScratchDatabase.create!("dst")
        {out, err, status} = run(ctx, ["db", dump], dst, env: [{"RESTORE_KEEP_ADMIN", keeper}])

        assert status == 5, keeper
        assert out =~ "NO ACCOUNT WAS HELD"
        assert err =~ "NO ACCOUNT WAS HELD"
        assert err =~ reason, keeper
        assert out =~ "checked: tokens=0"
        refute out <> err =~ "KILN_RESTORE_ACCESS_STATUS"
        assert_no_row_data(out <> err)
        assert live_tokens(dst) == 0
        # Only what the dump itself held.
        assert held(dst) == Enum.sort([email("held-admin"), email("held-editor")])
      end
    end

    test "a column of the wrong type: exit 3, nothing held, access still ended", ctx do
      dump = dump!(ctx, :bad_type)
      dst = ScratchDatabase.create!("dst")
      {out, err, 3} = run(ctx, ["db", dump], dst)

      assert err =~ "users.role is missing or not of the type this script expects"
      assert out =~ "OLD ACCESS MAY STILL WORK"
      # end-access would refuse the same way: the opt-out is the way out.
      assert out =~ "end-access would refuse"
      assert out =~ "RESTORE_KEEP_ACCOUNTS=1 "
      refute out =~ "RESTORE_KEEP_ADMIN=<an admin's email>"
      assert_no_row_data(out <> err)
      assert held(dst) == []
      assert live_tokens(dst) == 0
    end

    test "a passkeys table its recorded migration created, then lost: exit 3", ctx do
      src = database!("src", :current)

      sql!(src, [
        "DROP TABLE passkeys",
        "INSERT INTO schema_migrations VALUES (20260719171435, now())"
      ])

      path = Path.join(ctx.tmp, "kiln-db-20261205-000001.dump")
      opts = ScratchDatabase.conn_opts(src)

      {_, 0} =
        System.cmd(
          System.find_executable("pg_dump"),
          ["-Fc", "--no-owner", "--no-privileges", "-f", path, ScratchDatabase.url(src)],
          env: [{"PGPASSWORD", opts[:password]}],
          stderr_to_stdout: true
        )

      dst = ScratchDatabase.create!("dst")
      {out, err, 3} = run(ctx, ["db", path], dst)

      assert err =~
               "public.passkeys is missing, but schema_migrations records the migration that created it"

      assert out =~ "end-access would refuse"
      assert held(dst) == Enum.sort([email("held-admin"), email("held-editor")])
      assert live_tokens(dst) == 0
    end

    test "RESTORE_KEEP_ACCOUNTS=1: nothing held, its own line, a banner on both streams", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("dst")

      {out, err, 0} =
        run(ctx, ["db", dump], dst,
          env: [{"RESTORE_KEEP_ADMIN", nil}, {"RESTORE_KEEP_ACCOUNTS", "1"}]
        )

      assert last_line(out) == @kept_line
      assert out =~ "ACCOUNTS NOT HELD"
      assert err =~ "ACCOUNTS NOT HELD"
      # Before the restore and at the end, on both streams.
      assert length(String.split(out, "ACCOUNTS NOT HELD")) == 3
      assert length(String.split(err, "ACCOUNTS NOT HELD")) == 3
      assert held(dst) == Enum.sort([email("held-admin"), email("held-editor")])
      assert live_tokens(dst) == 0
    end

    test "refused before anything changes: missing, malformed or contradictory variables",
         ctx do
      dump = dump!(ctx, :current)
      dst = database!("dst", :current)
      before = hashes(dst)

      for env <- [
            [{"RESTORE_KEEP_ADMIN", nil}],
            [{"RESTORE_KEEP_ADMIN", "not-an-address"}],
            [{"RESTORE_KEEP_ADMIN", "#{@marker} x@example.com"}],
            [{"RESTORE_KEEP_ACCOUNTS", "1"}],
            [{"RESTORE_KEEP_ADMIN", nil}, {"RESTORE_KEEP_ACCOUNTS", "yes"}]
          ] do
        {out, err, status} = run(ctx, ["db", dump], dst, env: env)
        assert status == 1, inspect(env)
        assert err =~ "nothing was restored or ended", inspect(env)
        refute out <> err =~ "DO NOT SERVE", inspect(env)
        assert_no_row_data(out <> err)
        assert hashes(dst) == before
        assert live_tokens(dst) == 1
      end
    end
  end

  describe "end-access refuses before the prompt" do
    test "a kept admin who is not one, or a users table it cannot hold", ctx do
      for {schema, keeper, message} <- [
            {:current, email("platform-editor"), "names no usable standing admin"},
            {:current, "nobody-#{@marker}@example.com", "names no usable standing admin"},
            {:bad_type, @keeper, "cannot be held"}
          ] do
        db = database!("refuse", schema)
        before = hashes(db)

        {out, err, 1} =
          run(ctx, ["end-access"], db, stdin: phrase(db), env: [{"RESTORE_KEEP_ADMIN", keeper}])

        assert err =~ message, keeper
        assert err =~ "nothing was ended"
        refute err =~ "Type END ALL ACCESS"
        assert_no_row_data(out <> err)
        assert hashes(db) == before
        assert live_tokens(db) == 1
      end
    end
  end

  describe "drill" do
    test "without a kept admin every staff account is held, the admins included", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("drill")
      {out, err, 0} = run(ctx, ["drill", dump], dst, env: [{"RESTORE_KEEP_ADMIN", nil}])

      assert last_line(out) == @held_line
      assert out =~ "keeper=none"
      assert_no_row_data(out <> err)
      assert held(dst) == Enum.sort([@keeper | expected_held(:current)])
      # The roles are untouched: an admin row still exists, so /setup stays shut.
      assert rows(dst, "SELECT count(*) FROM users WHERE role = 'admin'") == [[4]]
    end

    test "with a kept admin that is not one: exit 5", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("drill")

      {_out, err, 5} =
        run(ctx, ["drill", dump], dst, env: [{"RESTORE_KEEP_ADMIN", email("viewer")}])

      assert err =~ "NO ACCOUNT WAS HELD"
    end
  end

  # --- the transaction and the address ----------------------------------------

  # A psql that logs every argument, and the SQL it is sent on stdin, then
  # runs the real one. With KILN_TEST_BEFORE_HOLD set it runs that SQL first,
  # on its own connection, when it is handed the hold.
  defp psql_shim!(ctx) do
    bin = Path.join(ctx.tmp, "shim-bin")
    File.mkdir_p!(bin)
    real = System.find_executable("psql")
    log = Path.join(ctx.tmp, "psql.log")
    path = Path.join(bin, "psql")

    File.write!(path, """
    #!/bin/sh
    stdin=0
    prev=""
    for a in "$@"; do
      printf 'arg %s\\n' "$a" >> "#{log}"
      if [ "$prev" = "-f" ] && [ "$a" = "-" ]; then stdin=1; fi
      prev="$a"
    done
    echo "--" >> "#{log}"
    if [ "$stdin" = 1 ]; then
      sql="$(cat)"
      printf 'stdin %s\\n' "$(printf '%s' "$sql" | tr '\\n' ' ')" >> "#{log}"
      printf 'keepenv %s\\n' "${KILN_RESTORE_KEEP_ADMIN-<unset>}" >> "#{log}"
      case "$sql" in
        *kiln-restore:hold*)
          if [ -n "${KILN_TEST_BEFORE_HOLD:-}" ]; then
            "#{real}" -X -q "$KILN_TEST_URL" -c "$KILN_TEST_BEFORE_HOLD" >/dev/null 2>&1
          fi
          ;;
      esac
      printf '%s\\n' "$sql" | "#{real}" "$@"
      exit $?
    fi
    exec "#{real}" "$@"
    """)

    File.chmod!(path, 0o755)
    {bin, log}
  end

  test "the address reaches psql only through its environment: no argv, SQL text or output",
       ctx do
    {bin, log} = psql_shim!(ctx)
    dump = dump!(ctx, :current)
    dst = ScratchDatabase.create!("dst")

    {out, err, 0} =
      run(ctx, ["db", dump], dst, env: [{"PATH", bin <> ":" <> System.get_env("PATH")}])

    assert last_line(out) == @held_line
    assert_no_row_data(out <> err)

    lines = log |> File.read!() |> String.split("\n", trim: true)

    # No argument of any psql call carries it, nor a `-v keep=`.
    args = for "arg " <> arg <- lines, do: arg
    assert args != []
    refute Enum.any?(args, &String.contains?(&1, @marker))
    refute Enum.any?(args, &String.starts_with?(&1, "keep="))

    # It arrives whole, in the environment of the calls that read it.
    assert Enum.uniq(for "keepenv " <> v <- lines, do: v) == [@keeper]

    stdin_sql = for "stdin " <> sql <- lines, do: sql
    assert Enum.any?(stdin_sql, &(&1 =~ "kiln-restore:hold"))
    assert Enum.all?(stdin_sql, &(not String.contains?(&1, @marker)))

    for sql <- stdin_sql, sql =~ ":'keep'" do
      assert String.starts_with?(sql, "\\getenv keep KILN_RESTORE_KEEP_ADMIN ")
    end

    # The address matched the kept admin on the server: keep_bytes agreed and
    # the check found exactly one.
    assert out =~ "keeper=1"
  end

  test "the hold transaction refuses when the kept admin stops being one before it runs",
       ctx do
    {bin, _log} = psql_shim!(ctx)
    db = database!("race", :current)

    {out, err, 3} =
      run(ctx, ["end-access"], db,
        stdin: phrase(db),
        env: [
          {"PATH", bin <> ":" <> System.get_env("PATH")},
          {"KILN_TEST_URL", ScratchDatabase.url(db)},
          {"KILN_TEST_BEFORE_HOLD", "UPDATE users SET role = 'editor' WHERE email = '#{@keeper}'"}
        ]
      )

    assert err =~ "could not hold the staff accounts; none was held"
    assert out =~ "OLD ACCESS MAY STILL WORK"
    assert_no_row_data(out <> err)
    # Only what the fixture itself held.
    assert held(db) == Enum.sort([email("held-admin"), email("held-editor")])
    assert live_tokens(db) == 0
  end

  # --- exit 5 and signals --------------------------------------------------------

  describe "a signal during the load" do
    unless System.find_executable("perl"),
      do: @describetag(skip: "needs perl, to start the script with SIGPIPE at its default")

    test "with no usable kept admin: 5 wins over 128+N", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("dst")
      bin = signal_bin!(ctx, "pg_restore", "--clean")

      {_out, err, status} =
        run(ctx, ["db", dump], dst,
          sigpipe: :default,
          env: [
            {"PATH", bin <> ":" <> System.get_env("PATH")},
            {"KILN_TEST_SIGNAL", "TERM"},
            {"RESTORE_KEEP_ADMIN", email("viewer")}
          ]
        )

      assert status == 5
      assert err =~ "NO ACCOUNT WAS HELD"
      assert live_tokens(dst) == 0
    end

    test "with a kept admin: 128+N, the accounts still held and checked", ctx do
      dump = dump!(ctx, :current)
      dst = ScratchDatabase.create!("dst")
      bin = signal_bin!(ctx, "pg_restore", "--clean")

      {out, err, status} =
        run(ctx, ["db", dump], dst,
          sigpipe: :default,
          env: [{"PATH", bin <> ":" <> System.get_env("PATH")}, {"KILN_TEST_SIGNAL", "TERM"}]
        )

      assert status == 128 + 15
      assert err =~ "Interrupted (signal"
      refute out =~ "KILN_RESTORE_ACCESS_STATUS"
      assert held(dst) == Enum.sort(expected_held(:current))
    end
  end

  # A `tool` that, when its arguments contain `trigger`, signals the script
  # (the topmost process running restore.sh), then runs the real tool.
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
end
