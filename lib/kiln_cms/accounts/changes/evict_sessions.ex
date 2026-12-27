defmodule KilnCMS.Accounts.Changes.EvictSessions do
  @moduledoc """
  Drops a user's live sockets after an action that narrows what they may do
  (#675).

  Declared on the actions that change a grant rather than called from their
  callers, for the reason `ThrottleSignIn`'s moduledoc gives about plugs: a list
  of call sites is a list to forget to add to, and the thing forgotten here is
  invisible — the socket simply stays connected, doing what it was allowed to do
  before.

  Runs `after_action` (or later, see below), so an action that fails evicts
  nobody. Failures inside
  the eviction are swallowed by `KilnCMS.Accounts.SessionEviction` itself: a
  broadcast that could roll back the change would leave the grant narrowed and
  the socket still holding the old one, which is the worst of both.

  ## `after_commit?: true` — when the reconnect must meet the commit

  An evicted client reconnects at once, and that reconnect is re-authorized
  against whatever the database says *then*. From an `after_action` the
  broadcast leaves before the COMMIT, so when the same transaction also revokes
  the tokens the reconnect would be checked against (the password actions,
  #734/#1637), a fast enough reconnect reads the old, still-live row and mounts
  again — on a token that is revoked a moment later. A changed role is the same:
  the page would open under the old role, and note the old end of a temporary
  one (`KilnCMSWeb.RoleExpiry`). `after_commit?: true` moves the broadcast into
  `after_transaction`, on success only. Every action that changes a role passes
  it, the membership's `destroy` included.

  The broadcast goes through `KilnCMS.AfterCommit.run/1`. Called on its own,
  the action's `after_transaction` runs after its own COMMIT and the broadcast
  goes at once, as before. Run inside a transaction it did not open (accepting
  an invitation approves a registration inside the accept's, #2514), the hook
  fires before the outer COMMIT; the caller then holds the broadcast with
  `AfterCommit.deferring/1` or `capture/1`, so it leaves after the outer commit
  and is dropped on a rollback.

  ## Narrowing only, and every change counts as narrowing

  A widened grant needs no eviction — the socket simply has less than it could
  — but nothing here tries to tell the two apart. Comparing old and new
  `editable_types`, audiences and role for "is this strictly larger" is a
  subtle question with a silent failure mode, and being wrong in the permissive
  direction is exactly the bug. Evicting on a widening costs a reconnect.

  ## Which field names the user

  `:user_id` says where to read it, because this runs on two resources whose
  primary key means different things: on `User` the record *is* the user, and on
  `OrgMembership` `id` is the membership — evicting that would broadcast on a
  topic no socket listens on, and fail silently in the direction of not
  evicting.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.AfterCommit

  @impl true
  def change(changeset, opts, _context) do
    reason = Keyword.get(opts, :reason, changeset.action.name)
    field = Keyword.get(opts, :user_id, :id)

    if Keyword.get(opts, :after_commit?, false) do
      Ash.Changeset.after_transaction(changeset, fn
        _changeset, {:ok, record} = result ->
          evict_after_commit(Map.get(record, field), reason)
          result

        _changeset, result ->
          result
      end)
    else
      Ash.Changeset.after_action(changeset, fn _changeset, record ->
        SessionEviction.evict(Map.get(record, field), reason)
        {:ok, record}
      end)
    end
  end

  defp evict_after_commit(user_id, reason),
    do: AfterCommit.run(fn -> SessionEviction.evict(user_id, reason) end)
end
