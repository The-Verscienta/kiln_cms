defmodule KilnCMS.Accounts.AccountLock do
  @moduledoc """
  A row lock on one `users` row, so erasing a rejected registration (#2514)
  cannot race a write that makes the account more than that registration.

  Erasing an unconfirmed, rejected account (`Changes.EraseRejectedAccount`)
  first checks that the account is nothing but its application: no other
  membership, no paid membership, no API key, nothing authored
  (`KilnCMS.Accounts.Registrations.Erasure`). Under READ COMMITTED that check
  cannot see a membership another transaction is creating at the same moment,
  so the erasure takes the user row `exclusive/1` (`FOR UPDATE`) before it
  checks, and every path that attaches something to an account takes it
  `share/1` (`FOR KEY SHARE`) before it writes:

    * every `OrgMembership` create (`Changes.LockAccount`, resource-wide),
      and the two approvals, before they lock the membership;
    * `OrgMembership` `:update` and `:grant_temporary_role` (#2774), first:
      an erasure demotes every membership it finds, and a tier written after
      it would put one back on the tombstone;
    * `OrgMembership` `:change_audiences` (#3394), first, then the membership
      row `FOR UPDATE` (`get_and_lock_for_update()`), so the audiences are
      changed on the row as it stands. The entitlement recompute in
      `KilnCMS.Billing.Entitlements` takes the account first too and then
      every one of the account's membership rows `FOR UPDATE`, in id order,
      so it and a console save take turns on a row;
    * `Billing.Membership` `:start` and `:comp`, and the entitlement
      recompute's write in `KilnCMS.Billing.Entitlements`, first;
    * `Billing.Membership` `:apply_provider_state` and `:uncomp`, first
      (`KilnCMS.Billing.Changes.SettleErasedAccount`): for an erased account
      the transition is a successful no-op rather than a refusal, so a late
      webhook settles without reviving the membership erasure cancelled;
    * `ApiKey` `:create`;
    * the five updates that confirm an unconfirmed account
      (`:confirm_new_user`, `:reset_password_with_token`,
      `:accept_invitation_with_password`, `:take_over_by_magic_link`,
      `:take_over_by_sso`);
    * `User` `:manage_access` and `:grant_temporary_role` (#3010), after
      `Changes.GuardLastAdmin`'s bootstrap lock: a platform tier or audiences
      given to an erased account would put it back on the rosters erasure
      took it off. Erasing an admin takes the bootstrap lock and then this
      row, so a demotion must take them in that order too, or the two
      deadlock.

  The two modes conflict, so whichever transaction locks first goes first and
  the other waits for its commit:

    * the erasure first: the writer waits, then reads the row the erasure
      left and is refused (`{:error, :erased}`), rather than attaching a
      membership, a key, a password or a tier to a tombstone;
    * the writer first: the erasure waits, then checks against what the writer
      committed (READ COMMITTED takes a fresh snapshot per statement), and the
      account is kept.

  Every erasure takes the row `exclusive/1` too, not only a rejected
  registration's (#2774): `Changes.AnonymizeUser` locks it before any other
  row it writes, so a membership edit or a billing transition waiting on the
  account sees the tombstone, and one that got there first is demoted or
  cancelled by the erasure after it commits.

  `FOR KEY SHARE` is the weakest mode that conflicts with `FOR UPDATE`, so
  writers never wait on each other. A foreign-key insert takes it too, which
  covers a create path nobody listed (an `api_keys` row, say), but only in one
  direction: it waits for an erasure, then succeeds against the tombstone.
  That is why the paths above lock explicitly and re-read `anonymized_at`.

  **Lock order** is the bootstrap advisory lock when the write takes it
  (`KilnCMS.Accounts.Bootstrap.lock!/0`, demoting or erasing an admin), then
  the users row, then any membership row (site or paid), on every path, so
  no two of them can deadlock. A billing
  transition used to take its membership row first and the account in the
  recompute after it, and deadlocked with an erasure cancelling that row.

  Deleting a custom role (`Accounts.Role` `:destroy`, #4042) takes no users
  row: it locks the role, then the memberships holding it in id order, and the
  foreign keys then clear the role from those and from any invitation naming
  it. An invitation to one of those members, accepted at the same moment, can
  hold the invitation and wait for the role or the membership; Postgres then
  aborts one of the two, and nothing is half-written.

  The invitation row is the exception to "the users row first": the accept
  paths lock the invitation and then the account (`FOR KEY SHARE` through
  `Changes.LockAccount`, or `FOR NO KEY UPDATE` for an unconfirmed account's
  takeover), while `OrgMembership` `:update` takes the account `FOR KEY SHARE`
  and then the invitation (`Changes.RetirePendingInvitation`). That is safe
  only because `FOR KEY SHARE` conflicts with neither the other's
  `FOR KEY SHARE` nor `FOR NO KEY UPDATE`.

  `OrgMembership` `:destroy` (`Changes.RevokeLegacyTier`) therefore takes the
  account after the invitation, with `no_key_update/1`, and before the
  membership row it deletes: invitation, users row, membership row, the
  accept paths' order. The lock also keeps two removals of one account apart,
  which deciding "was this the last row?" needs. Taken before the invitation
  it would deadlock with the takeover, which holds the invitation and then
  wants the account `FOR NO KEY UPDATE`.

  Every function here must run inside a transaction (they raise otherwise): a row
  lock taken outside one ends with its statement and protects nothing.
  """

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Repo

  @typedoc """
  The account's state as read under the lock. `held?`: held after a restore
  (`KilnCMS.Accounts.RestoreHold`).
  """
  @type state :: %{confirmed?: boolean(), erased?: boolean(), held?: boolean()}

  @doc """
  Take the user row `FOR KEY SHARE` for the rest of the transaction. `:ok`
  for a live account, `{:error, :erased}` for an erased one, `{:error,
  :not_found}` when there is no such row.
  """
  @spec share(Ash.UUID.t()) :: :ok | {:error, :erased | :not_found}
  def share(user_id) do
    case lock(user_id, :key_share) do
      {:ok, %{erased?: false}} -> :ok
      {:ok, %{erased?: true}} -> {:error, :erased}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  @doc """
  `share/1`'s lock, returning the account's state as it stands once the lock
  is held rather than a verdict on it. For `Changes.RefuseRestoreHeld`, which
  refuses a held account where `share/1` refuses an erased one.
  """
  @spec share_state(Ash.UUID.t()) :: {:ok, state()} | {:error, :not_found}
  def share_state(user_id), do: lock(user_id, :key_share)

  @doc """
  Take the user row `FOR UPDATE` for the rest of the transaction, and return
  its state as it stands once the lock is held.
  """
  @spec exclusive(Ash.UUID.t()) :: {:ok, state()} | {:error, :not_found}
  def exclusive(user_id), do: lock(user_id, :update)

  @doc """
  Take the user row `FOR NO KEY UPDATE` for the rest of the transaction, and
  return its state as it stands once the lock is held. The lock an UPDATE of
  the row takes anyway, taken early: it waits for an erasure (`exclusive/1`)
  and for another update of the row, never for `share/1`.
  """
  @spec no_key_update(Ash.UUID.t()) :: {:ok, state()} | {:error, :not_found}
  def no_key_update(user_id), do: lock(user_id, :no_key_update_state)

  @typedoc "The account's credentials as read under the lock."
  #
  # `totp_pending_secret` is the raw plaintext column and
  # `totp_pending_secret_encrypted` the raw vault ciphertext;
  # `KilnCMS.Accounts.TotpSecrets.from_columns/2` reads
  # the pair.
  @type credentials :: %{
          hashed_password: String.t() | nil,
          totp_pending_secret: binary() | nil,
          totp_pending_secret_encrypted: binary() | nil
        }

  @doc """
  Take the user row in `mode` for the rest of the transaction and return the
  credentials a stale request is checked against
  (`KilnCMS.Accounts.Changes.GuardAccountTakeover`, #2453):

    * `:share` (`FOR SHARE`) — for a write that attaches a credential to the
      account (`Passkey.:register`, `PushSubscription.:subscribe`). It waits for
      an invitation's takeover of the account, which holds the row
      `FOR NO KEY UPDATE`, and two such writers never wait on each other;
    * `:no_key_update` (`FOR NO KEY UPDATE`) — for an update of the row itself
      (`User.:confirm_totp`), the lock its own UPDATE takes anyway.

  Neither conflicts with `share/1`'s `FOR KEY SHARE`. Both conflict with
  `exclusive/1`.
  """
  @spec credentials(Ash.UUID.t(), :share | :no_key_update) ::
          {:ok, credentials()} | {:error, :not_found}
  def credentials(user_id, mode) when mode in [:share, :no_key_update],
    do: lock(user_id, mode)

  defp lock(user_id, mode) do
    if not Repo.in_transaction?() do
      raise ArgumentError,
            "KilnCMS.Accounts.AccountLock must run inside a transaction: " <>
              "a lock taken outside one is released before the write it guards"
    end

    case Repo.one(locked(user_id, mode)) do
      nil -> {:error, :not_found}
      state -> {:ok, state}
    end
  end

  defp locked(user_id, :key_share), do: from(_u in row(user_id), lock: "FOR KEY SHARE")
  defp locked(user_id, :update), do: from(_u in row(user_id), lock: "FOR UPDATE")

  defp locked(user_id, :no_key_update_state),
    do: from(_u in row(user_id), lock: "FOR NO KEY UPDATE")

  defp locked(user_id, :share), do: from(_u in credentials_row(user_id), lock: "FOR SHARE")

  defp locked(user_id, :no_key_update),
    do: from(_u in credentials_row(user_id), lock: "FOR NO KEY UPDATE")

  defp credentials_row(user_id) do
    from(u in "users",
      where: u.id == type(^user_id, Ecto.UUID),
      select: %{
        hashed_password: u.hashed_password,
        totp_pending_secret: u.totp_pending_secret,
        totp_pending_secret_encrypted: u.totp_pending_secret_encrypted
      }
    )
  end

  defp row(user_id) do
    from(u in "users",
      where: u.id == type(^user_id, Ecto.UUID),
      select: %{
        confirmed?: not is_nil(u.confirmed_at),
        erased?: not is_nil(u.anonymized_at),
        held?: fragment("starts_with(?, ?)", u.hashed_password, ^RestoreHold.prefix())
      }
    )
  end
end
