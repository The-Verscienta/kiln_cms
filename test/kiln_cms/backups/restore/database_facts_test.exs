defmodule KilnCMS.Backups.Restore.DatabaseFactsTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.DatabaseFacts` (part of #2226): fixed reads, each
  in a read-only transaction of its own that is always rolled back, with
  deadlines, and only facts and fixed codes returned.

  Uses this suite's database only. A second connection to it holds the lock
  in the locked-table test: a sandboxed connection can't block itself.

  `async: false`: it locks and renames `schema_migrations`, and captures the
  log, which is VM-wide.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Backups.Restore.DatabaseFacts
  alias KilnCMS.Repo

  describe "read/1" do
    test "returns every fact, typed" do
      facts = DatabaseFacts.read()

      assert {:ok, %{major: major, version: version}} = facts.server
      assert major >= 16
      assert version =~ ~r/\A\d{6}\z/
      assert {:ok, %{encoding: "UTF8", collate: collate, ctype: ctype}} = facts.encoding
      assert is_binary(collate) and is_binary(ctype)
      assert {:ok, installed} = facts.extensions_installed
      assert "citext" in installed
      assert {:ok, available} = facts.extensions_available
      assert installed -- available == []
      assert {:ok, size} = facts.size_bytes
      assert size > 0
      assert {:ok, %{superuser: s, createdb: c, owner: o}} = facts.role
      assert Enum.all?([s, c, o], &is_boolean/1)
      assert {:ok, false} = facts.replica

      expected = Repo.query!("SELECT version FROM schema_migrations").rows |> List.flatten()
      assert facts.migrations == {:ok, MapSet.new(expected)}
    end

    test "asks for nothing about sessions, grants or slots" do
      sql = DatabaseFacts.statements() |> Enum.join("\n") |> String.downcase()

      for banned <- ~w(pg_stat_activity pg_stat_replication pg_replication_slots aclexplode
                       datacl pg_authid rolpassword pg_auth_members pg_locks pg_shadow) do
        refute sql =~ banned
      end
    end

    test "every statement is one SELECT that calls only these functions" do
      allowed =
        ~w(current_setting current_database current_user pg_encoding_to_char pg_database_size
           pg_is_in_recovery pg_get_userbyid)

      for sql <- DatabaseFacts.statements() do
        assert String.starts_with?(sql, "SELECT ")
        refute sql =~ ";"

        refute sql =~
                 ~r/\b(insert|update|delete|create|alter|drop|grant|revoke|copy|lock|for|set|call|do|into|nextval)\b/i

        called = ~r/([a-z_]+)\(/ |> Regex.scan(sql, capture: :all_but_first) |> List.flatten()
        assert called -- allowed == [], sql
      end
    end
  end

  describe "read_only/2" do
    test "refuses every kind of write, and leaves nothing behind" do
      for sql <- [
            "CREATE TABLE r226_made_up (id int)",
            "INSERT INTO schema_migrations (version) VALUES (1)",
            "UPDATE schema_migrations SET inserted_at = now()",
            "COMMENT ON TABLE schema_migrations IS 'x'",
            "SELECT nextval('oban_jobs_id_seq')"
          ] do
        assert {:error, :query_failed} =
                 DatabaseFacts.read_only(fn -> Repo.query!(sql, [], log: false) end),
               sql
      end

      refute Repo.exists?(
               from(v in "schema_migrations", where: v.version == 1, select: v.version)
             )

      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('r226_made_up')")
    end

    test "is always rolled back, and later work can write again" do
      assert {:ok, "on"} =
               DatabaseFacts.read_only(fn ->
                 %{rows: [[value]]} = Repo.query!("SHOW transaction_read_only")
                 # Allowed in a read-only transaction, and kept only if it commits.
                 Repo.query!("SELECT set_config('kiln_r226.made_up', 'kept', false)")
                 value
               end)

      assert %{rows: [[value]]} =
               Repo.query!("SELECT current_setting('kiln_r226.made_up', true)")

      assert value in [nil, ""]
      assert %{rows: [["off"]]} = Repo.query!("SHOW transaction_read_only")
      Repo.query!("CREATE TEMP TABLE r226_writable (id int)")
    end

    test "sets statement and lock timeouts, for that transaction only" do
      before = Repo.query!("SHOW statement_timeout").rows

      assert {:ok, {statement, lock}} =
               DatabaseFacts.read_only(fn ->
                 %{rows: [[statement]]} = Repo.query!("SHOW statement_timeout")
                 %{rows: [[lock]]} = Repo.query!("SHOW lock_timeout")
                 {statement, lock}
               end)

      assert statement == "5s"
      assert lock == "2s"
      assert Repo.query!("SHOW statement_timeout").rows == before
    end

    test "each read stands alone: one failure doesn't stop the next" do
      assert {:error, :table_missing} =
               DatabaseFacts.read_only(fn -> Repo.query!("SELECT 1 FROM r226_absent") end)

      assert {:ok, %{rows: [[1]]}} = DatabaseFacts.read_only(fn -> Repo.query!("SELECT 1") end)
    end

    test "a failure is a fixed code, and its text is never logged" do
      marker = "ROWMARKER#{System.unique_integer([:positive])}"

      log =
        capture_log(fn ->
          for fun <- [
                fn -> raise marker end,
                fn -> exit(marker) end,
                fn -> Repo.query!("SELECT '#{marker}'::int", [], log: false) end
              ] do
            assert {:error, code} = DatabaseFacts.read_only(fun)
            assert code in [:query_failed, :read_failed]
          end

          Logger.flush()
        end)

      refute log =~ marker
    end

    test "a refusal by policy has its own code" do
      assert {:error, :refused} =
               DatabaseFacts.read_only(fn -> raise Ash.Error.Forbidden.exception([]) end)
    end

    test "waits no longer than its deadline, whatever it waits for" do
      started = System.monotonic_time(:millisecond)

      assert {:error, :timeout} =
               DatabaseFacts.read_only(fn -> Process.sleep(:infinity) end, deadline: 300)

      assert System.monotonic_time(:millisecond) - started < 5_000
    end
  end

  describe "schema_migrations" do
    @tag :table_lock
    test "missing: a code, and it isn't created" do
      Repo.query!("ALTER TABLE schema_migrations RENAME TO schema_migrations_moved")

      facts = DatabaseFacts.read()
      assert facts.migrations == {:error, :table_missing}
      assert {:ok, _} = facts.server
      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('public.schema_migrations')")
    end

    @tag :table_lock
    test "locked by another session: unknown within the deadline, and the rest is read" do
      conn = connect!()
      Postgrex.query!(conn, "BEGIN", [])
      Postgrex.query!(conn, "LOCK TABLE schema_migrations IN ACCESS EXCLUSIVE MODE", [])

      started = System.monotonic_time(:millisecond)
      facts = DatabaseFacts.read()
      elapsed = System.monotonic_time(:millisecond) - started

      assert facts.migrations == {:error, :locked}
      assert {:ok, _} = facts.server
      assert {:ok, _} = facts.replica
      assert elapsed < 15_000

      Postgrex.query!(conn, "ROLLBACK", [])
      assert {:ok, _} = DatabaseFacts.read().migrations
    end
  end

  defp connect! do
    opts =
      Repo.config()
      |> Keyword.take([:hostname, :username, :password, :database, :port])
      |> Keyword.merge(pool_size: 1, idle_interval: 60_000)

    start_supervised!({Postgrex, opts})
  end
end
