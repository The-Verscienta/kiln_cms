defmodule KilnCMS.Billing.MembershipCompRaceTest do
  @moduledoc """
  A comp racing another insert of the same (org, user, tier) row (#3300).

  `KilnCMS.Billing.Changes.RecordTransition` reads the row a comp may land on
  `FOR UPDATE` before the upsert. The account lock is `FOR KEY SHARE`, so it
  does not keep a second writer out: a `:start` or another comp can insert
  the row after that read found nothing, and the upsert then updates a row
  whose earlier status the comp never saw. The comp must fail and roll back
  rather than record a transition from a status it guessed.

  Made deterministic with two real connections: the other insert is held
  uncommitted, so the comp's read cannot see it and its `INSERT ... ON
  CONFLICT` waits on the unique index. Once that wait shows in
  `pg_locks`, the insert commits and the comp's upsert lands on it.

  The sandbox runs every test on one connection, where nothing ever waits on
  a lock, so this runs **outside** it (`Ecto.Adapters.SQL.Sandbox.unboxed_run/2`),
  as `KilnCMS.Accounts.ErasureRaceTest` does. Everything committed is deleted
  again on exit.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.Repo

  @moduletag :capture_log

  @gated hd(Audiences.gated())

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp uniq, do: System.unique_integer([:positive])

  setup do
    {org, member, tier} =
      unboxed(fn ->
        org =
          Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
            name: "comp race",
            slug: "comp-race-#{uniq()}",
            status: :active
          })

        member =
          Ash.Seed.seed!(User, %{
            email: "comp-race-#{uniq()}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("comp-race-123456"),
            confirmed_at: DateTime.utc_now(),
            role: :viewer
          })

        tier =
          Billing.create_tier!(
            %{
              name: "Race tier",
              slug: "race-tier-#{uniq()}",
              audience: @gated,
              provider_price_id: "price_#{uniq()}"
            },
            authorize?: false,
            tenant: org.id
          )

        {org, member, tier}
      end)

    on_exit(fn -> unboxed(fn -> cleanup(org.id, member.id) end) end)

    %{org: org, member: member, tier: tier}
  end

  # The other writer: inserts the row and holds it uncommitted until told.
  defp held_insert(ctx) do
    parent = self()
    hold = fn -> Repo.transaction(fn -> insert_and_hold(ctx, parent) end) end
    Task.async(fn -> unboxed(hold) end)
  end

  defp insert_and_hold(ctx, parent) do
    row =
      Ash.Seed.seed!(Billing.Membership, %{
        org_id: ctx.org.id,
        user_id: ctx.member.id,
        tier_id: ctx.tier.id,
        status: :incomplete
      })

    send(parent, {:inserted, row.id})

    receive do
      :commit -> row.id
    after
      10_000 -> Repo.rollback(:never_released)
    end
  end

  # Until some backend waits on a lock for an insert into the memberships
  # table: the comp, blocked on the held row's unique key.
  defp await_blocked_insert(tries \\ 100)

  defp await_blocked_insert(0), do: flunk("the comp never waited on the held insert")

  defp await_blocked_insert(tries) do
    %{rows: [[waiting]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(*) FROM pg_stat_activity
        WHERE datname = current_database()
          AND wait_event_type = 'Lock'
          AND query ILIKE 'INSERT INTO "billing_memberships"%'
        """)
      end)

    if waiting > 0 do
      :ok
    else
      Process.sleep(50)
      await_blocked_insert(tries - 1)
    end
  end

  test "a comp whose upsert lands on a row inserted after its read fails and records nothing",
       ctx do
    inserting = held_insert(ctx)
    assert_receive {:inserted, row_id}, 5_000

    comping =
      Task.async(fn ->
        unboxed(fn ->
          # authorize?: false — the test is about the read and the upsert
          # racing, not about who may comp (`MembershipCompTest`'s).
          Billing.comp_membership(
            %{user_id: ctx.member.id, tier_id: ctx.tier.id, note: "press pass"},
            authorize?: false,
            tenant: ctx.org.id
          )
        end)
      end)

    await_blocked_insert()
    send(inserting.pid, :commit)

    assert {:ok, ^row_id} = Task.await(inserting)
    assert {:error, %Ash.Error.Invalid{} = error} = Task.await(comping)
    assert Exception.message(error) =~ "created while this change was waiting"

    unboxed(fn ->
      stored = Billing.get_membership!(row_id, authorize?: false, tenant: ctx.org.id)
      assert stored.status == :incomplete
      assert stored.note == nil

      assert Billing.membership_events!(row_id, authorize?: false, tenant: ctx.org.id) == []

      %{rows: [[jobs]]} =
        Repo.query!(
          "SELECT count(*) FROM oban_jobs WHERE worker = $1 AND args->>'membership_id' = $2",
          ["KilnCMS.Billing.MembershipWebhookWorker", row_id]
        )

      assert jobs == 0
    end)
  end

  # Every org-scoped row of the test's site, then the site and the account.
  defp cleanup(org_id, user_id) do
    orgs = [Ecto.UUID.dump!(org_id)]
    users = [Ecto.UUID.dump!(user_id)]

    %{rows: tables} =
      Repo.query!("""
      SELECT table_name FROM information_schema.columns
      WHERE column_name = 'org_id' AND table_schema = 'public'
      """)

    sweep(Enum.map(tables, &hd/1), orgs, 10)
    Repo.query!("DELETE FROM org_memberships WHERE organization_id = ANY($1)", [orgs])
    Repo.query!("DELETE FROM organizations WHERE id = ANY($1)", [orgs])
    Repo.query!("DELETE FROM oban_jobs WHERE args::text ~ ANY($1)", [[org_id, user_id]])
    Repo.query!("DELETE FROM users WHERE id = ANY($1)", [users])
  end

  defp sweep([], _orgs, _passes), do: :ok
  defp sweep(_tables, _orgs, 0), do: :ok

  defp sweep(tables, orgs, passes) do
    left =
      Enum.reject(tables, fn table ->
        match?({:ok, _}, Repo.query(~s|DELETE FROM "#{table}" WHERE org_id = ANY($1)|, [orgs]))
      end)

    sweep(left, orgs, passes - 1)
  end
end
