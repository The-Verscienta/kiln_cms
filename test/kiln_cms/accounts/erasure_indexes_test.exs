defmodule KilnCMS.Accounts.ErasureIndexesTest do
  @moduledoc """
  The registration-erasure check (`Registrations.Erasure.check/1`) runs one
  `EXISTS (SELECT 1 FROM t x WHERE x.c = u.id)` per column of
  `Erasure.blocking/0` while the account's row is locked `FOR UPDATE`, and the
  account it is asked about normally has no rows anywhere, so an unindexed
  lookup reads its whole table (#2526). The same holds for
  `newsletter_subscribers.user_id`, which every erasure deletes by (#3009).

  Two pins:

    * every one of those columns is the FIRST key of some index. The lookup
      carries no `org_id`, and Postgres 17 has no skip scan, so a tenant-led
      `(org_id, c)` composite does not serve it. A blocking column added later
      without an index fails here;
    * the statement `check/1` actually issues is planned through those indexes
      on realistic tables: one of each shape (a table with no tenant, a
      tenant table, a content versions table, one of the migration checker's
      large tables) plus the subscriber link. At fixture scale a scan is the
      cheaper plan, so each is seeded with a few thousand rows and ANALYZEd
      first (see `KilnCMS.Search.TitleLegIndexTest`).

  Not async: `ANALYZE` rewrites `pg_class.reltuples` in place, which the
  sandbox's rollback does not undo, and it locks some of the suite's most
  shared tables until the test ends (as `KilnCMS.Federation.FollowerInboxIndexTest`
  explains).

  Core build only: a project overlay's content tables (`author_id`) are not
  in this suite's registry.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts.Registrations.Erasure
  alias KilnCMS.Repo

  # Not in `blocking/0`: an erasure deletes these rows rather than being
  # stopped by them, but it finds them by this column (#3009).
  @also_indexed [{"newsletter_subscribers", "user_id"}]

  @rows 4000

  describe "every column the check scans" do
    test "leads an index" do
      columns = Erasure.blocking() ++ @also_indexed

      # Sanity: the registry part is there, not only the static list.
      assert {"pages_versions", "user_id"} in columns
      assert {"entries", "author_id"} in columns

      unindexed =
        Enum.reject(columns, fn {table, column} ->
          %{rows: [[led?]]} =
            Repo.query!(
              """
              SELECT EXISTS (
                SELECT 1
                FROM pg_index i
                JOIN pg_class c ON c.oid = i.indrelid
                JOIN pg_namespace n ON n.oid = c.relnamespace
                JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
                WHERE n.nspname = current_schema()
                  AND c.relname = $1
                  AND a.attname = $2
                  AND i.indisvalid
                  AND i.indpred IS NULL
              )
              """,
              [table, column]
            )

          led?
        end)

      assert unindexed == [],
             "no valid, non-partial index leads with: " <>
               Enum.map_join(unindexed, ", ", fn {t, c} -> "#{t}.#{c}" end)
    end
  end

  describe "the check's statement" do
    test "is index lookups on realistic tables, not scans" do
      org_id = Ecto.UUID.dump!(KilnCMS.Accounts.default_org_id())

      # Accounts for the seeded rows to point at (most of these columns carry
      # a foreign key to `users`), so each column holds many distinct values
      # rather than one the planner could cost oddly.
      Repo.query!("""
      INSERT INTO users (id, email, hashed_password)
      SELECT gen_random_uuid(), 'eix-' || i || '@example.com', 'x'
      FROM generate_series(1, 200) AS i
      """)

      users = "(SELECT array_agg(id) AS ids FROM users WHERE email::text LIKE 'eix-%')"
      pick = "u.ids[1 + (i % 200)]"

      # No tenant column.
      Repo.query!("""
      INSERT INTO api_keys (name, api_key_hash, expires_at, user_id)
      SELECT 'k' || i, decode(md5('eix-' || i), 'hex'), now() + interval '1 day', #{pick}
      FROM generate_series(1, #{@rows}) AS i, #{users} u
      """)

      # A tenant table, whose existing index on the column is `(org_id, …)`.
      Repo.query!(
        """
        INSERT INTO tasks (org_id, content_type, content_id, assignee_id, creator_id)
        SELECT $1, 'page', gen_random_uuid(), #{pick}, #{pick}
        FROM generate_series(1, #{@rows}) AS i, #{users} u
        """,
        [org_id]
      )

      # A content type's versions, indexed through `VersionPolicies`.
      Repo.query!(
        """
        INSERT INTO pages_versions
          (version_action_type, version_action_name, version_source_id, org_id, user_id)
        SELECT 'update', 'update', gen_random_uuid(), $1, #{pick}
        FROM generate_series(1, #{@rows}) AS i, #{users} u
        """,
        [org_id]
      )

      # One of `mix kiln.migrations.check`'s large tables.
      Repo.query!(
        """
        INSERT INTO notifications (org_id, event, content_type, content_id, title, user_id, actor_id)
        SELECT $1, 'published', 'page', gen_random_uuid(), 'n' || i, #{pick}, #{pick}
        FROM generate_series(1, #{@rows}) AS i, #{users} u
        """,
        [org_id]
      )

      # The subscriber link (#3009).
      Repo.query!(
        """
        INSERT INTO newsletter_subscribers (email, org_id, user_id)
        SELECT 'eix-sub-' || i || '@example.com', $1, #{pick}
        FROM generate_series(1, #{@rows}) AS i, #{users} u
        """,
        [org_id]
      )

      # Statistics for the rows just written. Their `pg_statistic` rows roll
      # back with the sandbox; `reltuples` does not (see the moduledoc).
      for table <- ~w(users api_keys tasks pages_versions notifications newsletter_subscribers),
          do: Repo.query!("ANALYZE #{table}")

      # The account asked about has no rows anywhere, as an erasable one does:
      # the case where an unindexed lookup reads to the end of the table.
      {sql, params} =
        capture_check(fn ->
          Erasure.check(%{id: Ecto.UUID.generate(), user_id: Ecto.UUID.generate()})
        end)

      plan =
        Repo.query!("EXPLAIN (FORMAT TEXT) " <> sql, params).rows
        |> Enum.map_join("\n", &hd/1)

      for table <- ~w(api_keys tasks pages_versions notifications),
          do: refute(plan =~ ~r/Seq Scan on #{table}\b/, plan)

      for index <- ~w(
            api_keys_user_id_account_ref_index
            tasks_creator_id_account_ref_index
            tasks_completed_by_id_account_ref_index
            page_versions_user_id_account_ref_index
            notifications_actor_id_account_ref_index
          ),
          do: assert(plan =~ index, plan)

      # `forget_member/2`'s and the backfill's lookup, with and without the
      # site: the index leads with `user_id`, so both seek.
      for {lookup, args} <- [
            {"user_id = $1", [Ecto.UUID.dump!(Ecto.UUID.generate())]},
            {"org_id = $2 AND user_id = $1", [Ecto.UUID.dump!(Ecto.UUID.generate()), org_id]}
          ] do
        plan =
          Repo.query!(
            "EXPLAIN (FORMAT TEXT) SELECT id FROM newsletter_subscribers WHERE #{lookup}",
            args
          ).rows
          |> Enum.map_join("\n", &hd/1)

        refute plan =~ "Seq Scan", plan
        assert plan =~ "newsletter_subscribers_user_id_account_ref_index", plan
      end
    end
  end

  # The SQL and parameters of the check's one statement, off the repo's
  # telemetry, so this plans what `check/1` really sends.
  defp capture_check(fun) do
    test = self()
    handler = "eix-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta[:query] =~ "FROM users u",
          do: send(test, {:captured, meta[:query], meta[:params]})
      end,
      nil
    )

    try do
      assert {:keep, :not_found} = fun.()
    after
      :telemetry.detach(handler)
    end

    assert_received {:captured, sql, params}
    {sql, params}
  end
end
