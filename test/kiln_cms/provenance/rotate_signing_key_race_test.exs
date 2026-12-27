defmodule KilnCMS.Provenance.RotateSigningKeyRaceTest do
  @moduledoc """
  Two rotations of the same key at once (#3829): one replaces it, and the other
  is refused instead of replacing the replacement. They are made to meet: the
  first stays in a transaction that has written but not committed, and the second
  is let go only once Postgres says it waits for it.

  The sandbox runs on one connection, where no lock ever waits, so this runs
  **outside** it on real connections whose writes commit. What they commit is
  deleted on exit. `async: false`: committed rows, one active key for the
  installation, and the provenance config.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import KilnCMS.Test.ProvenanceKeys

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Repo
  alias KilnCMS.Test.Upgrades

  @moduletag :capture_log
  @moduletag :ml_dsa

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    configure!()
    # What was committed here before, which is nothing but this test's own.
    clean = fn ->
      Repo.delete_all(from(k in "provenance_signing_keys"))

      Repo.delete_all(
        from(e in "instance_security_events", where: e.type == "provenance_key_rotated")
      )
    end

    {:ok, key} = Signing.generate(:mldsa65)

    {admins, old} =
      unboxed(fn ->
        clean.()
        {[Upgrades.user(:admin), Upgrades.user(:admin)], store_pair!(key)}
      end)

    on_exit(fn ->
      unboxed(fn ->
        clean.()
        ids = Enum.map(admins, &Ecto.UUID.dump!(&1.id))
        Repo.delete_all(from(u in "users", where: u.id in ^ids))
      end)
    end)

    %{admins: admins, old: old}
  end

  # A rotation in a transaction that stays open until it is told to commit.
  defp hold_open!(fun) do
    test = self()

    body = fn ->
      result = fun.()
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
      send(test, {:written, backend})

      receive do
        :commit -> result
      after
        20_000 -> Repo.rollback(:never_committed)
      end
    end

    task = Task.async(fn -> unboxed(fn -> Repo.transaction(body) end) end)
    assert_receive {:written, backend}, 10_000
    {task, backend}
  end

  defp await_blocked(_backend, _task, 0), do: flunk("the second never waited for the first")

  defp await_blocked(backend, task, tries) do
    query =
      "SELECT count(*) FROM pg_stat_activity " <>
        "WHERE datname = current_database() AND $1 = ANY (pg_blocking_pids(pid))"

    case unboxed(fn -> Repo.query!(query, [backend]) end) do
      %{rows: [[0]]} ->
        assert Process.alive?(task.pid), "it finished without waiting"
        Process.sleep(25)
        await_blocked(backend, task, tries - 1)

      %{rows: [[_some]]} ->
        :ok
    end
  end

  test "one key is replaced once", %{admins: [one, two], old: old} do
    {first, backend} = hold_open!(fn -> MlDsaKey.rotate(old.id, actor: one) end)

    # It still reads the old key as active: the first has not committed.
    second = Task.async(fn -> unboxed(fn -> MlDsaKey.rotate(old.id, actor: two) end) end)
    await_blocked(backend, second, 200)

    send(first.pid, :commit)
    assert {:ok, {:ok, new}} = Task.await(first, 20_000)
    assert {:error, %SigningKeyRefused{reason: :not_active}} = Task.await(second, 20_000)

    unboxed(fn ->
      assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
      assert id == new.key_id

      assert Repo.all(from k in "provenance_signing_keys", select: {k.key_id, k.status})
             |> Enum.sort() == Enum.sort([{old.key_id, "retired"}, {new.key_id, "active"}])

      assert 1 ==
               Repo.aggregate(
                 from(e in "instance_security_events", where: e.type == "provenance_key_rotated"),
                 :count
               )
    end)
  end
end
