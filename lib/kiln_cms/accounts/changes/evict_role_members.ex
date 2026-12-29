defmodule KilnCMS.Accounts.Changes.EvictRoleMembers do
  @moduledoc """
  Drops the live sockets of everyone holding a role whose grants changed (#675).

  `KilnCMS.Accounts.Changes.EvictSessions` evicts the user a record names. A
  `Role` names none: `Scoping` resolves membership → role → user, so a role
  carries `editable_types`, `readable_types`, `field_grants` and `field_read_grants` on behalf of
  every member pointing at it. Narrowing one role is therefore a narrowing for
  an unbounded set of people, and evicting "the record's user" reaches nobody.

  So this fans out over the memberships instead. One edit to one role would
  otherwise silently miss every member of it — which is the worst shape this
  class of bug takes, because the admin doing the narrowing has every reason to
  believe it took effect.

  Deleting a role changes its members' grants too: each falls back to the
  scopes of their membership or account, which may be narrower than the role's.
  The foreign key takes the role off them as the row goes, so on a destroy the
  members are read first, in a `before_action`. Declare this after
  `get_and_lock_for_update()`, so nobody can be given the role in between.

  ## After the commit

  A dropped client reconnects at once and is authorized against what the
  database says then, so the broadcast waits for the commit (as `EvictSessions`
  does with `after_commit?: true`). Sent earlier, it could be answered with the
  old grants, and nothing would send it again. Inside a
  `KilnCMS.AfterCommit.deferring/1` block (a role grants import, #2439) it
  waits for that block's commit; a dry run or a rolled-back import ends
  nobody's session.

  An update reads the members twice. The read in the transaction means a failed
  read fails the edit, rather than committing it with nobody told. The one after
  the commit adds whoever was given the role in between; if only that one fails,
  the first list is still evicted.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.AfterCommit

  @holders :kiln_role_holders

  @impl true
  def change(%{action_type: :destroy} = changeset, opts, _context) do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Ash.Changeset.put_context(changeset, @holders, holder_ids(changeset.data.id))
    end)
    |> Ash.Changeset.after_action(fn changeset, role ->
      {:ok, Ash.Resource.put_metadata(role, @holders, changeset.context[@holders])}
    end)
    |> evict_after_commit(opts, fn role -> role.__metadata__[@holders] end)
  end

  def change(changeset, opts, _context) do
    changeset
    |> Ash.Changeset.after_action(fn _changeset, role ->
      {:ok, Ash.Resource.put_metadata(role, @holders, holder_ids(role.id))}
    end)
    |> evict_after_commit(opts, fn role ->
      Enum.uniq(role.__metadata__[@holders] ++ holders_after_commit(role.id))
    end)
  end

  defp evict_after_commit(changeset, opts, holders) do
    reason = Keyword.get(opts, :reason, changeset.action.name)

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, role} = result ->
        AfterCommit.run(fn ->
          role |> holders.() |> Enum.each(&SessionEviction.evict(&1, reason))
        end)

        result

      _changeset, result ->
        result
    end)
  end

  defp holders_after_commit(role_id) do
    holder_ids(role_id)
  rescue
    # The grant has changed by now, and the caller must not be told it failed.
    error ->
      require Logger
      Logger.warning("Role member re-read failed for #{role_id}: #{Exception.message(error)}")
      []
  end

  defp holder_ids(role_id) do
    # authorize?: false — the eviction must reach EVERY member of the role,
    # whoever narrowed it. A policy-filtered read (the editing admin's, or a
    # system actor's) that missed a row would leave that member's socket on
    # the old grant with nothing logged — the fail-open this change exists to
    # prevent. A system grant would also be a standing read over every org's
    # memberships, wider than this one role (the #1402 argument).
    OrgMembership
    |> Ash.Query.filter(role_id == ^role_id)
    |> Ash.Query.select([:user_id])
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.user_id)
    |> Enum.uniq()
  end
end
