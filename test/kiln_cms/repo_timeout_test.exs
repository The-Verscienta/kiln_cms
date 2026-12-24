defmodule KilnCMS.RepoTimeoutTest do
  @moduledoc """
  What `KilnCMS.Repo.with_timeout/2` limits, as its documentation says (#3996):
  a statement outside a transaction, the whole of a transaction opened inside
  it, and nothing in one that is already open.

  Outside the sandbox, which holds the connection itself and so lets no limit
  run out. Reads only: nothing to clean up.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Repo

  @moduletag :capture_log

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp sleep(seconds, opts), do: Repo.query("SELECT pg_sleep(#{seconds})", [], opts)

  test "a raw statement outside a transaction only with statement_options/0" do
    unboxed(fn ->
      Repo.with_timeout(100, fn ->
        assert {:ok, _} = sleep(0.3, [])
        assert {:error, _cancelled} = sleep(0.3, Repo.statement_options())
      end)
    end)
  end

  test "a transaction opened inside, for its whole length" do
    # Each statement is well within the limit; the two together are not.
    assert_raise RuntimeError, "cut off", fn ->
      unboxed(fn ->
        Repo.with_timeout(1_000, fn ->
          Repo.transaction(fn ->
            assert {:ok, _} = sleep(0.6, [])
            assert {:error, _cancelled} = sleep(0.6, [])
            raise "cut off"
          end)
        end)
      end)
    end
  end

  test "not a transaction given a timeout of its own" do
    assert {:ok, {:ok, _}} =
             unboxed(fn ->
               Repo.with_timeout(100, fn ->
                 Repo.transaction(fn -> sleep(0.3, []) end, timeout: 10_000)
               end)
             end)
  end

  test "nothing in a transaction that is already open" do
    assert {:ok, {:ok, _}} =
             unboxed(fn ->
               Repo.transaction(fn ->
                 Repo.with_timeout(100, fn -> sleep(0.3, Repo.statement_options()) end)
               end)
             end)
  end
end
