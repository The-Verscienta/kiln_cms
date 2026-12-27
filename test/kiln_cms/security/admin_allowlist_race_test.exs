defmodule KilnCMS.Security.AdminAllowlistRaceTest do
  @moduledoc """
  Two writes on one pending admin allowlist at once: two admins confirming it
  (#3942), and two lapse sweeps (#3941). Each test makes them meet: the first
  stays in a transaction that has written but not committed, and the second is
  let go only after Postgres says it waits for the row's lock.

  The sandbox runs on one connection, where no lock ever waits, so these run
  **outside** it on real connections whose writes commit. What they commit is
  deleted on exit. `async: false`: committed rows.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Repo

  @moduletag :capture_log

  @me {203, 0, 113, 7}

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    {site, admins} =
      unboxed(fn ->
        site = KilnCMS.OrgFixtures.org("aalrace")
        {site, {admin!(site), admin!(site)}}
      end)

    on_exit(fn ->
      unboxed(fn ->
        site_id = Ecto.UUID.dump!(site.id)
        ids = admins |> Tuple.to_list() |> Enum.map(&Ecto.UUID.dump!(&1.id))
        Repo.delete_all(from(s in "site_admin_allowlist", where: s.org_id == ^site_id))
        Repo.delete_all(from(e in "security_events", where: e.org_id == ^site_id))
        Repo.delete_all(from(m in "org_memberships", where: m.organization_id == ^site_id))
        Repo.delete_all(from(u in "users", where: u.id in ^ids))
        Repo.delete_all(from(o in "organizations", where: o.id == ^site_id))
      end)
    end)

    row =
      unboxed(fn ->
        CMS.save_site_admin_allowlist!(%{cidrs: ["203.0.113.0/24"]},
          actor: elem(admins, 0),
          tenant: site.id,
          context: %{client_ip: @me}
        )
      end)

    assert row.pending_at
    %{site: site, admins: admins, row: row}
  end

  defp admin!(site) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "aalrace-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: site.id,
      user_id: user.id,
      role: :admin
    })

    user
  end

  defp confirm(row, admin) do
    CMS.confirm_site_admin_allowlist(row, %{pending_at: row.pending_at},
      actor: admin,
      tenant: row.org_id,
      context: %{client_ip: @me, socket_ip: @me}
    )
  end

  defp lapse(row) do
    CMS.lapse_site_admin_allowlist_pending(row,
      actor: KilnCMS.SystemActor.new(:admin_allowlist),
      tenant: row.org_id
    )
  end

  # `fun` in a transaction that stays open, its writes uncommitted, until
  # `commit!/1`.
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

  defp commit!({task, _backend}) do
    send(task.pid, :commit)
    assert {:ok, result} = Task.await(task, 20_000)
    result
  end

  # `fun` in another session, returned once that session waits for the first.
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

  # `{type, state}` of every allowlist event the site has.
  defp recorded(site) do
    site_id = Ecto.UUID.dump!(site.id)

    unboxed(fn ->
      Repo.all(
        from(e in "security_events",
          where: e.org_id == ^site_id and like(e.type, "admin_allowlist%"),
          select: {e.type, fragment("?->>'state'", e.metadata)}
        )
      )
    end)
    |> Enum.sort()
  end

  test "two admins confirm at once: it applies once, is recorded once, and the other is told",
       %{site: site, admins: {one, two}, row: row} do
    first = hold_open!(fn -> confirm(row, one) end)
    second = blocked_by!(first, fn -> confirm(row, two) end)

    assert {:ok, %{cidrs: ["203.0.113.0/24"], pending_at: nil}} = commit!(first)

    assert {:error, error} = Task.await(second, 20_000)
    assert Exception.message(error) =~ "no pending list"

    assert recorded(site) == [
             {"admin_allowlist_changed", "pending"},
             {"admin_allowlist_confirmed", "on"}
           ]
  end

  test "two sweeps at once record a lapse once", %{site: site, row: row} do
    past = DateTime.add(row.pending_at, -SiteAdminAllowlist.pending_window_seconds() - 1)

    unboxed(fn ->
      Repo.query!("UPDATE site_admin_allowlist SET pending_at = $1 WHERE id = $2", [
        past,
        Ecto.UUID.dump!(row.id)
      ])
    end)

    first = hold_open!(fn -> lapse(row) end)
    second = blocked_by!(first, fn -> lapse(row) end)

    assert {:ok, %{pending_at: nil, cidrs: []}} = commit!(first)
    assert {:ok, %{pending_at: nil}} = Task.await(second, 20_000)

    assert recorded(site) == [
             {"admin_allowlist_changed", "lapsed"},
             {"admin_allowlist_changed", "pending"}
           ]
  end
end
