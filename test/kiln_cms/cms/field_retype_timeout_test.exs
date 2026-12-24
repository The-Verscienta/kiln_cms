defmodule KilnCMS.CMS.FieldRetypeTimeoutTest do
  @moduledoc """
  The limit of a type change that converts stored values (#3881) reaches its raw
  statements, which ask for none of the repository's defaults.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`), which holds the connection
  itself and so lets no limit run out. Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.FieldRetype.Place
  alias KilnCMS.CMS.FieldRetype.Store
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup do
    opts = setup_org()
    %{opts: opts, count: field!(%{name: unique("count")}, opts)}
  end

  # The count of a conversion, over a table that takes `seconds` to read.
  defp slow_count(field, seconds) do
    {:ok, top, place} = Place.locate(field)
    {:ok, table, filter, params} = SyncFieldValues.target(top)
    slow = &"#{filter.(&1)} AND (SELECT pg_sleep(#{seconds})) IS NOT NULL"
    Store.count(field, %{field | field_type: :integer}, place, {table, slow, params})
  end

  test "each statement of a count, which runs in no transaction", ctx do
    posts!([%{ctx.count.name => "five"}], ctx.opts)

    # Far longer than the limit: cancelling takes a connection of its own, which
    # a busy host is slow to open.
    assert {:error, reason} =
             unboxed(fn -> Repo.with_timeout(100, fn -> slow_count(ctx.count, 5) end) end)

    assert reason =~ "the conversion took too long"

    assert {:ok, %{removed: 1}} =
             unboxed(fn -> Repo.with_timeout(20_000, fn -> slow_count(ctx.count, 0.3) end) end)
  end

  test "the wait for the field's lock, on its own and in the change", ctx do
    [post] = posts!([%{ctx.count.name => "5"}], ctx.opts)
    lock = fn -> SyncFieldValues.lock("posts", ctx.count) end
    held = open(lock)

    # Not the repository's own limit, which would come much later.
    {micros, result} = :timer.tc(fn -> unboxed(fn -> Repo.with_timeout(200, lock) end) end)
    assert {:error, _cancelled} = result
    assert micros < 10_000_000

    assert {:error, _cancelled} =
             unboxed(fn ->
               CMS.update_field_definition(
                 ctx.count,
                 %{field_type: :integer},
                 ctx.opts ++ [timeout: 500]
               )
             end)

    assert {:ok, :ok} = finish(held)
    assert row(post).custom_fields == %{ctx.count.name => "5"}

    stored = unboxed(fn -> CMS.get_field_definition!(ctx.count.id, ctx.opts) end)
    assert stored.field_type == :string
  end

  # What a busy host does to it now and then: the pool asks for the statement to
  # be cancelled and closes its socket, and the caller finds the socket closed
  # before it hears of the cancellation. `DBConnection` takes that for a lost
  # connection and sends the statement again, which production would run with the
  # whole limit once more and `unboxed/1` refuses ("DBConnection.OwnershipError
  # was raised"). A statement slow to stop when cancelled does it every time.
  test "a count whose connection closes before the cancellation is heard", ctx do
    posts!([%{ctx.count.name => "five"}], ctx.opts)
    {:ok, top, place} = Place.locate(ctx.count)
    {:ok, table, filter, params} = SyncFieldValues.target(top)
    sleep = stubborn_sleep!()
    slow = &"#{filter.(&1)} AND (SELECT #{sleep}(5)) IS NOT NULL"
    to = %{ctx.count | field_type: :integer}
    count = fn -> Store.count(ctx.count, to, place, {table, slow, params}) end

    assert {:error, reason} = unboxed(fn -> Repo.with_timeout(100, count) end)

    assert reason =~ "the conversion took too long"
  end

  # `pg_sleep/1` that goes on for a second after it is cancelled.
  defp stubborn_sleep! do
    name = "kiln_test_stubborn_sleep_#{System.unique_integer([:positive])}"

    unboxed(fn ->
      Repo.query!("""
      CREATE FUNCTION #{name}(seconds float) RETURNS text LANGUAGE plpgsql AS $$
      BEGIN
        PERFORM pg_sleep(seconds);
        RETURN 'slept';
      EXCEPTION WHEN query_canceled THEN
        PERFORM pg_sleep(1);
        RETURN 'cancelled';
      END $$
      """)
    end)

    on_exit(fn -> unboxed(fn -> Repo.query!("DROP FUNCTION #{name}(float)") end) end)
    name
  end

  test "statement_options/0 is empty outside with_timeout/2" do
    assert Repo.statement_options() == []
    assert Repo.with_timeout(5, &Repo.statement_options/0)[:timeout] == 5
    assert Repo.statement_options() == []
  end

  # A retry would run the statement again with the whole limit. Whether one
  # happens is a race in the pool, so the option is what is asserted.
  test "a statement that runs out of time is not sent again" do
    assert Repo.with_timeout(5, &Repo.statement_options/0)[:checkout_retries] == 0
    assert Repo.with_timeout(5, fn -> Repo.default_options(:all) end)[:checkout_retries] == 0
  end
end
