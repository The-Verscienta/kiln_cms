defmodule KilnCMS.Security.UpgradeRequestRaceTest do
  @moduledoc """
  Two sessions on the installation's one upgrade request at once (ADR 0121):
  the unique index decides between two admins pressing the button together,
  and the row lock between a claim and a cancel, and between a claim and
  the revocation of the credential claiming. Each test makes them meet:
  one session stays in a transaction that has written but not committed, and
  the other is let go only after Postgres says it waits for it.

  The sandbox runs on one connection, where no lock ever waits, so these run
  **outside** it on real connections whose writes commit. What they commit
  is deleted on exit. `async: false`: committed rows, and one open request
  for the installation.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Test.Upgrades

  @moduletag :capture_log

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    admins = unboxed(fn -> {Upgrades.user(:admin), Upgrades.user(:admin)} end)
    credential = unboxed(fn -> Upgrades.credential!(%{}, elem(admins, 0)) end)

    types =
      Enum.map(
        Upgrades.upgrade_types() ++ [:updater_credential_minted, :updater_credential_revoked],
        &Atom.to_string/1
      )

    on_exit(fn ->
      unboxed(fn ->
        ids = admins |> Tuple.to_list() |> Enum.map(&Ecto.UUID.dump!(&1.id))
        Repo.delete_all(from(r in "upgrade_requests"))
        Repo.delete_all(from(c in "updater_credentials"))
        Repo.delete_all(from(e in "instance_security_events", where: e.type in ^types))
        Repo.delete_all(from(u in "users", where: u.id in ^ids))
      end)
    end)

    %{admins: admins, credential: credential, updater: Upgrades.updater(credential.id)}
  end

  # `fun` in a transaction that stays open, its writes uncommitted, until
  # `commit!/1`.
  defp hold_open!(fun) do
    test = self()

    body = fn ->
      result = fun.()
      send(test, {:written, backend()})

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

  defp commit!({task, _backend}) do
    send(task.pid, :commit)
    assert {:ok, result} = Task.await(task, 20_000)
    result
  end

  defp backend do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  # `fun` in another session, returned once that session waits for `backend`.
  defp blocked_by!({_task, backend}, fun) do
    task = Task.async(fn -> unboxed(fun) end)
    await_blocked(backend, task, 200)
    task
  end

  defp await_blocked(_backend, _task, 0), do: flunk("no session came to wait for the other")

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

  defp stored_states do
    unboxed(fn -> Repo.all(from(r in "upgrade_requests", select: r.state)) end)
  end

  test "two admins ask at once: one request is stored, and the other gets the clean error",
       %{admins: {one, two}} do
    first =
      hold_open!(fn -> Security.request_upgrade!(%{target_version: "1.18.2"}, actor: one) end)

    # It finds no row to lock (the first is not committed), inserts, and
    # waits on the unique index.
    second =
      blocked_by!(first, fn ->
        Security.request_upgrade(%{target_version: "1.18.3"}, actor: two)
      end)

    assert %{state: :pending, target_version: "1.18.2"} = commit!(first)

    assert {:error, error} = Task.await(second, 20_000)
    assert UpgradeRequestRefused.reason(error) == :already_open
    assert Exception.message(error) =~ "an upgrade request is already open"

    assert stored_states() == ["pending"]
  end

  test "a cancel that meets a claim waits for it, and is then refused",
       %{admins: {one, _two}, updater: updater} do
    request =
      unboxed(fn -> Security.request_upgrade!(%{target_version: "1.18.2"}, actor: one) end)

    claim =
      hold_open!(fn ->
        Security.claim_upgrade_request!(request, %{claim_id: Upgrades.claim_id()}, actor: updater)
      end)

    cancel = blocked_by!(claim, fn -> Security.cancel_upgrade_request(request, actor: one) end)

    assert %{state: :claimed} = commit!(claim)

    assert {:error, error} = Task.await(cancel, 20_000)
    assert UpgradeRequestRefused.reason(error) == :claimed
    assert stored_states() == ["claimed"]
  end

  test "a claim that meets a cancel waits for it, and is then refused",
       %{admins: {one, _two}, updater: updater} do
    request =
      unboxed(fn -> Security.request_upgrade!(%{target_version: "1.18.2"}, actor: one) end)

    cancel = hold_open!(fn -> Security.cancel_upgrade_request!(request, actor: one) end)

    claim =
      blocked_by!(cancel, fn ->
        Security.claim_upgrade_request(request, %{claim_id: Upgrades.claim_id()}, actor: updater)
      end)

    assert %{state: :cancelled} = commit!(cancel)

    assert {:error, error} = Task.await(claim, 20_000)
    assert UpgradeRequestRefused.reason(error) == :not_open
    assert stored_states() == ["cancelled"]
  end

  defp live_credentials do
    unboxed(fn ->
      Repo.all(from(c in "updater_credentials", where: is_nil(c.revoked_at), select: c.id))
    end)
  end

  # The revoke has written `revoked_at` and holds the slot's lock; the claim
  # waits for that lock, and reads the credential only once it has it.
  test "a claim that meets the revocation of its credential waits, and claims nothing",
       %{admins: {one, _two}, credential: credential, updater: updater} do
    request =
      unboxed(fn -> Security.request_upgrade!(%{target_version: "1.18.2"}, actor: one) end)

    revoke = hold_open!(fn -> Security.revoke_updater_credential!(credential, actor: one) end)

    claim =
      blocked_by!(revoke, fn ->
        Security.claim_upgrade_request(request, %{claim_id: Upgrades.claim_id()}, actor: updater)
      end)

    assert %{revoked_at: %DateTime{}} = commit!(revoke)

    assert {:error, error} = Task.await(claim, 20_000)
    assert UpgradeRequestRefused.reason(error) == :credential_not_live
    assert stored_states() == ["pending"]
    assert live_credentials() == []
  end

  # The claim holds the request's lock, uncommitted; the revoke has written
  # `revoked_at` and waits for the slot. It then sees the claim and ends it.
  test "a revocation that meets its credential's claim waits, and releases it",
       %{admins: {one, _two}, credential: credential, updater: updater} do
    request =
      unboxed(fn -> Security.request_upgrade!(%{target_version: "1.18.2"}, actor: one) end)

    claim =
      hold_open!(fn ->
        Security.claim_upgrade_request!(request, %{claim_id: Upgrades.claim_id()}, actor: updater)
      end)

    revoke =
      blocked_by!(claim, fn -> Security.revoke_updater_credential(credential, actor: one) end)

    assert %{state: :claimed} = commit!(claim)

    assert {:ok, %{revoked_at: %DateTime{}}} = Task.await(revoke, 20_000)
    assert stored_states() == ["expired"]
    assert live_credentials() == []

    # The slot is free at once.
    assert %{state: :pending} =
             unboxed(fn -> Security.request_upgrade!(%{target_version: "1.18.3"}, actor: one) end)
  end
end
