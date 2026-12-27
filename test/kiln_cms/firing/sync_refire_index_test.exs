defmodule KilnCMS.Firing.SyncRefireIndexTest do
  @moduledoc """
  A delta's second source, the documents re-fired in its window
  (`KilnCMS.Firing.Sync`, #2584), is read from
  `published_artifacts_org_json_fired_at_index` alone (#3933), or for a window
  holding the whole corpus, in id order through the identity index. The table has a
  row per published document and surface, and every mirror polls it, so a scan
  here costs the whole site on each poll.

  The plan assertions EXPLAIN the SQL `Sync.page/4` issues, captured off the
  repo's telemetry with its real parameters, against 40,000 artifacts after
  `ANALYZE`, at default planner settings: at fixture scale a scan is the
  cheaper plan and the question has no answer. Each is planned both for its
  values and as a forced generic plan, which is what a prepared statement may
  settle on after its fifth run.

  Not async: `ANALYZE` writes `pg_class.reltuples` in place, which the
  sandbox's rollback does not undo, and it holds a lock on the table until the
  test ends (as `KilnCMS.Federation.FollowerInboxIndexTest` explains).
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Firing.Sync
  alias KilnCMS.Repo

  @index "published_artifacts_org_json_fired_at_index"
  @identity_index "published_artifacts_doc_surface_index"

  # Documents per type; each has all four surfaces.
  @documents 5_000

  # The corpus was fired one document a minute, up to here.
  @last_fire ~U[2026-06-01 00:00:00.000000Z]

  setup do
    org_id = KilnCMS.Accounts.default_org_id()
    org = Ecto.UUID.dump!(org_id)

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "sync-index-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    type =
      CMS.create_type_definition!(
        %{name: "syncidx#{System.unique_integer([:positive])}", label: "Indexed"},
        actor: admin
      )

    Repo.query!(
      """
      INSERT INTO entries (id, title, slug, org_id, locale, state, type_definition_id)
      SELECT gen_random_uuid(), 'sri ' || i, 'sri-' || i, $1, 'en', 'published', $3
      FROM generate_series(1, $2) AS i
      """,
      [org, @documents, Ecto.UUID.dump!(type.id)]
    )

    Repo.query!(
      """
      INSERT INTO published_artifacts (id, org_id, document_type, document_id, surface, fired_at)
      SELECT gen_random_uuid(), $1, d.type, d.id, s.surface, $2::timestamp - d.i * interval '1 minute'
      FROM (
        SELECT 'page' AS type, gen_random_uuid() AS id, i FROM generate_series(1, $3) AS i
        UNION ALL
        SELECT 'entry', id, row_number() OVER () FROM entries WHERE type_definition_id = $4
      ) d
      CROSS JOIN unnest(ARRAY['web', 'json', 'json_ld', 'llm']) AS s(surface)
      """,
      [org, DateTime.to_naive(@last_fire), @documents, Ecto.UUID.dump!(type.id)]
    )

    Repo.query!("ANALYZE published_artifacts")
    Repo.query!("ANALYZE entries")

    %{org_id: org_id, type: type}
  end

  test "an ordinary poll's window is read from the index", %{org_id: org_id} do
    assert_index_only(capture(org_id, "page", minutes_ago(60), nil))
  end

  test "so is the page after the first one", %{org_id: org_id} do
    after_key = {inspect(CMS.Page), "80000000-0000-4000-8000-000000000000"}

    assert_index_only(capture(org_id, "page", minutes_ago(60), after_key))
  end

  # An upgrade sweep: every document of the type is in the window. The time
  # range then selects nothing, and with the values in hand the planner walks
  # the documents in id order through the unique index instead, stopping at the
  # page's limit rather than reading and sorting the whole window. Either index
  # is a good answer; reading the table is not.
  test "a window holding the whole re-fired corpus is read through an index",
       %{org_id: org_id} do
    for {mode, plan} <- plans(capture(org_id, "page", minutes_ago(@documents + 1), nil)) do
      assert plan =~ @index or plan =~ "Index Scan using #{@identity_index}", "#{mode}: #{plan}"
      refute plan =~ "Seq Scan on published_artifacts", "#{mode}: #{plan}"
    end
  end

  test "so is a dynamic type's window", %{org_id: org_id, type: type} do
    assert_index_only(capture(org_id, type.name, minutes_ago(60), nil))
  end

  defp minutes_ago(minutes), do: DateTime.add(@last_fire, -minutes, :minute)

  # The changed-ids query of one delta page, as the sync API runs it.
  defp capture(org_id, type, since, after_key) do
    test = self()
    handler = "sync-refire-index-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta[:query] =~ "UNION (SELECT a.document_id",
          do: send(test, {:captured, meta[:query], meta[:params]})
      end,
      nil
    )

    try do
      assert {:ok, _items, _next, _more?, _pending} =
               Sync.page(org_id, type, {:delta, since, @last_fire, after_key}, bodies: false)
    after
      :telemetry.detach(handler)
    end

    assert_received {:captured, sql, params}
    {sql, params}
  end

  defp assert_index_only(query) do
    for {mode, plan} <- plans(query) do
      assert plan =~ "Index Only Scan using #{@index}", "#{mode}: #{plan}"
      refute plan =~ "Seq Scan on published_artifacts", "#{mode}: #{plan}"
    end
  end

  defp plans({sql, params}) do
    name = "sri_#{System.unique_integer([:positive])}"
    Repo.query!("PREPARE #{name} AS " <> sql)
    execute = "EXPLAIN EXECUTE #{name}(#{Enum.map_join(params, ", ", &literal/1)})"

    for mode <- ["force_custom_plan", "force_generic_plan"] do
      Repo.query!("SET LOCAL plan_cache_mode = #{mode}")
      {mode, Enum.map_join(Repo.query!(execute).rows, "\n", &hd/1)}
    end
  end

  defp literal(nil), do: "NULL"
  defp literal(value) when is_integer(value), do: to_string(value)
  defp literal(%NaiveDateTime{} = value), do: "'#{value}'"
  defp literal(<<_::128>> = uuid), do: "'#{Ecto.UUID.load!(uuid)}'"
  defp literal(value) when is_binary(value), do: "'#{value}'"
end
