defmodule KilnCMS.Accounts.LastMembershipRemovalRaceTest do
  @moduledoc """
  The locks a membership removal takes (`KilnCMS.Accounts.Changes.RevokeLegacyTier`),
  against the transactions it can meet on the same account.

    * **Two removals of the last two memberships.** Each counts the rows left
      after its own delete. Under READ COMMITTED, two side by side would each
      still see the other's row and neither would lower the role. The
      removal's lock on the account (`FOR NO KEY UPDATE`, before its delete)
      makes the second wait and count what the first committed.
    * **An invitation accept.** The accept paths lock the invitation and then
      the account; the removal retires the pending invitation and then locks
      the account. A removal that locked the account first would deadlock with
      them. Both lock orders the accepts use are pinned: `FOR KEY SHARE`
      (`Invitations.AcceptExisting`, through `Changes.LockAccount`) and
      `FOR NO KEY UPDATE` (an unconfirmed account's takeover,
      `Changes.GuardAccountTakeover`).

  The accept is held between its two locks, which no hook in the accept
  itself allows, so `accept_holding_invitation/3` runs its steps in its order:
  the invitation by token `FOR UPDATE` (as `AcceptExisting.locked/1` and
  `AcceptInvitation.relock/2` read it), then the account.

  The sandbox runs every test on one connection inside one transaction, where
  a row lock never makes anything wait, so these run **outside** it
  (`Ecto.Adapters.SQL.Sandbox.unboxed_run/2`), as
  `KilnCMS.Accounts.RegistrationErasureRaceTest` does. The removals run as
  system calls (`authorize?: false`), so no platform admin is committed: who
  may remove is `KilnCMS.Accounts.LastMembershipRemovalTest`'s. Everything
  committed is deleted again on exit.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountLock
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.Test.Latch

  @moduletag :capture_log

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp uniq, do: System.unique_integer([:positive])

  defp seed_org(slug),
    do:
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "race #{slug}",
        slug: "#{slug}-#{uniq()}",
        status: :active
      })

  setup do
    start_supervised!({Latch, name: :last_membership_race, listener: self()})

    {orgs, editor, sender, rows, token} =
      unboxed(fn ->
        orgs = [seed_org("last-race-a"), seed_org("last-race-b")]

        editor =
          Ash.Seed.seed!(User, %{
            email: "last-race-#{uniq()}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("last-membership-race-123"),
            confirmed_at: DateTime.utc_now(),
            role: :editor
          })

        rows =
          Enum.map(orgs, fn org ->
            Ash.Seed.seed!(OrgMembership, %{
              user_id: editor.id,
              organization_id: org.id,
              role: :viewer
            })
          end)

        # Only a standing platform admin's invitation raises (#2451).
        sender =
          Ash.Seed.seed!(User, %{
            email: "last-race-sender-#{uniq()}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("last-membership-race-123"),
            confirmed_at: DateTime.utc_now(),
            role: :admin
          })

        # A pending invitation to the first site, raising the account there:
        # the row `RetirePendingInvitation` locks on a removal from it.
        token = Invitations.generate_token()

        Ash.Seed.seed!(Invitation, %{
          organization_id: hd(orgs).id,
          email: editor.email,
          role: :editor,
          token_hash: Invitations.hash(token),
          expires_at: Invitations.expiry(DateTime.utc_now()),
          last_sent_at: DateTime.utc_now(),
          sent_count: 1,
          invited_by_id: sender.id
        })

        {orgs, editor, sender, rows, token}
      end)

    on_exit(fn ->
      unboxed(fn -> cleanup(Enum.map(orgs, & &1.id), [editor.id, sender.id]) end)
    end)

    %{editor: editor, rows: rows, token: token}
  end

  # authorize?: false — the test is about the locks, not the policy; a system
  # call keeps a platform admin out of the committed data.
  defp remove(row), do: Accounts.remove_org_membership(row, authorize?: false)

  defp in_flight(fun), do: Task.async(fn -> unboxed(fun) end)

  # Once the first transaction is holding, start `second` and show it waits;
  # then let the first go on. Returns the second's task.
  defp race(second) do
    assert_receive {:latch_started, :last_membership_race, 1}, 5_000
    task = in_flight(second)
    refute Task.yield(task, 300), "the second transaction did not wait for the first"
    assert [_] = Latch.release_all(:last_membership_race)
    task
  end

  # The removal, holding after its own delete until released.
  defp held_remove(row) do
    held =
      row
      |> Ash.Changeset.new()
      |> Ash.Changeset.after_action(fn _changeset, record ->
        Latch.enter(:last_membership_race)
        {:ok, record}
      end)

    in_flight(fn -> remove(held) end)
  end

  # An accept's locks in its order: the invitation first, held, then the
  # account through `take_account`.
  defp accept_holding_invitation(token, take_account) do
    in_flight(fn ->
      Repo.transaction(fn ->
        # authorize?: false — the accept's own system-only token lookup.
        {:ok, %Invitation{} = invitation} =
          Accounts.get_invitation_by_token(token,
            authorize?: false,
            query: Ash.Query.lock(Invitation, :for_update)
          )

        Latch.enter(:last_membership_race)
        take_account.(invitation)
      end)
    end)
  end

  defp reload(user), do: unboxed(fn -> Accounts.get_user!(user.id, authorize?: false) end)

  defp memberships(user),
    do: unboxed(fn -> Accounts.list_memberships_for_user!(user.id, authorize?: false) end)

  test "the second of two removals waits for the first, then lowers the role", ctx do
    [first, second] = ctx.rows

    holding = held_remove(first)
    removing = race(fn -> remove(second) end)

    assert :ok = Task.await(holding)
    assert :ok = Task.await(removing)
    refute_received {:latch_timeout, _, _}

    assert reload(ctx.editor).role == :viewer
    assert memberships(ctx.editor) == []
  end

  describe "a removal during an invitation accept" do
    test "an existing account's accept (account FOR KEY SHARE): both commit", ctx do
      [first, second] = ctx.rows
      :ok = unboxed(fn -> remove(second) end)

      # `AcceptExisting`'s body after its invitation lock: the membership
      # raised (through `LockAccount`), then the invitation consumed.
      accept =
        accept_holding_invitation(ctx.token, fn invitation ->
          {:ok, %{outcome: :raised}} =
            Invitations.grant_membership(ctx.editor, invitation, %{})

          # authorize?: false — the accept's system-only consume.
          :ok = Accounts.consume_invitation(invitation, authorize?: false)
        end)

      removing = race(fn -> remove(first) end)

      assert {:ok, :ok} = Task.await(accept)
      assert :ok = Task.await(removing)
      refute_received {:latch_timeout, _, _}

      assert memberships(ctx.editor) == []
      assert reload(ctx.editor).role == :viewer
    end

    test "an unconfirmed account's takeover (account FOR NO KEY UPDATE): both commit", ctx do
      [first, second] = ctx.rows
      :ok = unboxed(fn -> remove(second) end)

      accept =
        accept_holding_invitation(ctx.token, fn _invitation ->
          {:ok, _credentials} = AccountLock.credentials(ctx.editor.id, :no_key_update)
          :ok
        end)

      removing = race(fn -> remove(first) end)

      assert {:ok, :ok} = Task.await(accept)
      assert :ok = Task.await(removing)
      refute_received {:latch_timeout, _, _}

      assert memberships(ctx.editor) == []
      assert reload(ctx.editor).role == :viewer
    end
  end

  defp cleanup(org_ids, user_ids) do
    orgs = Enum.map(org_ids, &Ecto.UUID.dump!/1)
    users = Enum.map(user_ids, &Ecto.UUID.dump!/1)

    %{rows: tables} =
      Repo.query!("""
      SELECT table_name FROM information_schema.columns
      WHERE column_name = 'org_id' AND table_schema = 'public'
      """)

    sweep(Enum.map(tables, &hd/1), orgs, 10)
    Repo.query!("DELETE FROM invitations WHERE organization_id = ANY($1)", [orgs])
    Repo.query!("DELETE FROM org_memberships WHERE user_id = ANY($1)", [users])
    Repo.query!("DELETE FROM organizations WHERE id = ANY($1)", [orgs])
    Repo.query!("DELETE FROM oban_jobs WHERE args::text ~ ANY($1)", [org_ids ++ user_ids])

    Repo.query!("DELETE FROM security_events WHERE actor_id = ANY($1) OR target_id = ANY($1)", [
      users
    ])

    Repo.query!("DELETE FROM tokens WHERE subject ~ ANY($1)", [user_ids])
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
