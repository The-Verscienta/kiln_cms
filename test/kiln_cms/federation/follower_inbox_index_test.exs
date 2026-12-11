defmodule KilnCMS.Federation.FollowerInboxIndexTest do
  @moduledoc """
  Settling a delivery to a shared inbox reads the followers at that inbox
  (`Follower`'s `:at_inbox`, #2753). That read is answered from the
  `(org_id, shared_inbox_uri)` and `(org_id, inbox_uri)` indexes, not by
  scanning every follower the site has (#3187).

  `:at_inbox` is an `OR` of two branches: followers whose shared inbox is the
  URI, and followers with no shared inbox whose personal inbox is. Each branch
  needs its own index, or the planner falls back to a scan for the whole read.

  The plan assertion runs against a few thousand followers, where the indexes
  win on cost at default planner settings. At fixture scale a scan is the
  cheaper plan and the question has no answer. It EXPLAINs the SQL Ash
  actually issues, captured off the repo's telemetry, so a change to the
  filter that stops matching the indexes fails here.
  """
  # Not async: the ANALYZE below writes `pg_class.reltuples` in place, which
  # the sandbox does not roll back, and holds a lock on the table until the
  # test ends. This module owns the table's statistics while it runs.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Federation
  alias KilnCMS.Federation.Follower
  alias KilnCMS.Repo

  @indexes %{
    "federation_followers_org_shared_inbox_index" => "(org_id, shared_inbox_uri)",
    "federation_followers_org_inbox_index" => "(org_id, inbox_uri)"
  }

  test "both indexes exist, on the columns :at_inbox filters" do
    for {name, columns} <- @indexes do
      %{rows: rows} =
        Repo.query!(
          "SELECT indexdef FROM pg_indexes WHERE tablename = 'federation_followers' AND indexname = $1",
          [name]
        )

      assert [[indexdef]] = rows, "federation_followers has no #{name}"
      assert indexdef =~ columns
    end
  end

  describe "on a realistic follower list" do
    setup do
      org_id = KilnCMS.Accounts.default_org_id()

      # 4,000 followers spread over 200 instances that publish a shared inbox,
      # and 1,000 on servers that do not.
      Repo.query!(
        """
        INSERT INTO federation_followers
          (id, org_id, actor_uri, inbox_uri, shared_inbox_uri, consecutive_failures,
           inserted_at, updated_at)
        SELECT gen_random_uuid(), $1,
               'https://i' || (i % 200) || '.example/users/u' || i,
               'https://i' || (i % 200) || '.example/users/u' || i || '/inbox',
               CASE WHEN i <= 4000 THEN 'https://i' || (i % 200) || '.example/inbox' END,
               0, now(), now()
        FROM generate_series(1, 5000) AS i
        """,
        [Ecto.UUID.dump!(org_id)]
      )

      # Statistics for the rows just written, so the planner costs the table
      # it has rather than the near-empty one it last sampled. Its
      # `pg_statistic` rows roll back with the sandbox; `reltuples` does not
      # (written in place), which only moves the planner's row estimate.
      Repo.query!("ANALYZE federation_followers")

      %{org_id: org_id}
    end

    test "a shared inbox's followers are read through the indexes", %{org_id: org_id} do
      plan = at_inbox_plan("https://i7.example/inbox", org_id)

      for {name, _columns} <- @indexes, do: assert(plan =~ name, plan)
      refute plan =~ "Seq Scan on federation_followers", plan
    end

    test "so are a personal inbox's", %{org_id: org_id} do
      plan = at_inbox_plan("https://i7.example/users/u4207/inbox", org_id)

      for {name, _columns} <- @indexes, do: assert(plan =~ name, plan)
      refute plan =~ "Seq Scan on federation_followers", plan
    end

    # What a settle actually runs: the atomic `UPDATE` the delivery worker
    # issues over `:at_inbox` (`record_failure`, with the rows returned so it
    # can drop the dead). EXPLAIN without ANALYZE plans it without running it.
    test "the settle's atomic UPDATE is planned through them too", %{org_id: org_id} do
      {sql, params} =
        capture_query("federation_followers", fn ->
          Follower
          |> Ash.Query.for_read(:at_inbox, %{inbox_uri: "https://i7.example/inbox"},
            actor: Federation.system(),
            tenant: org_id
          )
          |> Federation.record_follower_failure(
            actor: Federation.system(),
            tenant: org_id,
            bulk_options: [strategy: :atomic, return_records?: true]
          )
        end)

      assert sql =~ "UPDATE", sql

      plan =
        Repo.query!("EXPLAIN (FORMAT TEXT) " <> sql, params).rows
        |> Enum.map_join("\n", &hd/1)

      for {name, _columns} <- @indexes, do: assert(plan =~ name, plan)
      refute plan =~ "Seq Scan on federation_followers", plan
    end

    # The read the plan is for still returns what it did before the indexes.
    test "and the read answers the same", %{org_id: org_id} do
      shared = read_at_inbox("https://i7.example/inbox", org_id)
      assert length(shared) == 20
      assert Enum.all?(shared, &(&1.shared_inbox_uri == "https://i7.example/inbox"))

      assert [personal] = read_at_inbox("https://i7.example/users/u4207/inbox", org_id)
      assert personal.shared_inbox_uri == nil

      # A follower with a shared inbox is not reached through its personal one.
      assert [] = read_at_inbox("https://i7.example/users/u7/inbox", org_id)
    end
  end

  # As the delivery worker reads it: the federation system actor, through the
  # policy it passes.
  defp read_at_inbox(inbox_uri, org_id) do
    Federation.followers_at_inbox!(inbox_uri, actor: Federation.system(), tenant: org_id)
  end

  defp at_inbox_plan(inbox_uri, org_id) do
    {sql, params} =
      capture_query("federation_followers", fn -> read_at_inbox(inbox_uri, org_id) end)

    Repo.query!("EXPLAIN (FORMAT TEXT) " <> sql, params).rows
    |> Enum.map_join("\n", &hd/1)
  end

  # The SQL and parameters of the one query `fun` issues against `source`.
  defp capture_query(source, fun) do
    test = self()
    handler = "fii-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta[:source] == source,
          do: send(test, {:captured, meta[:query], meta[:params]})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    assert_received {:captured, sql, params}
    {sql, params}
  end
end
