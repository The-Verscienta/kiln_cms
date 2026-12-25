defmodule KilnCMS.Accounts.Changes.RevokeLegacyTier do
  @moduledoc """
  On `KilnCMS.Accounts.OrgMembership`'s `:destroy`: when the row removed was
  the account's last membership, its standing `User.role` drops to `:viewer`,
  a live temporary role on the account ends and its `User.audiences` are
  cleared, in the removal's transaction.

  An account with no memberships at all is *unaffiliated*, and
  `KilnCMS.Accounts.Scoping` gives it its standing `User.role` on the default
  org (the legacy branch of `effective_tier/2`, and the third branch of
  `users_with_tier/2`). So removing a person's last membership used to hand
  that role back: a pre-1.0 editor, or one carried by
  `KilnCMS.Accounts.LegacyAffiliation`, was an editor on the default site again
  the moment an admin removed them from it. Lowering the role here leaves the
  account a `:viewer` on the default site, with no write tier anywhere.
  Erasure lowers the same two columns on its own path
  (`Changes.AnonymizeUser`).

  ## When the default site requires approval

  Even `:viewer` there is a decision its admins make, and the removal would
  hand it out unreviewed. So then, whichever site the row was on, the removal
  also leaves a `:rejected` row on that site
  (`OrgMembership.:keep_removed`, ADR 0118): the account stays affiliated and
  holds nothing anywhere until an admin of that site approves it or a newer
  invitation lets it in. The setting is read before the transaction; one that
  cannot be read counts as "requires approval", which grants less. Not for a
  platform admin or an erased account.

  A **platform admin** is left alone: a standing one (`User.role == :admin`)
  entirely, and a temporary one keeps its grant while the standing role under
  it still drops. It is `:admin` on every site whatever its memberships say, so
  removing one of them neither takes that away nor gives it back, and a site's
  administration has no say over it: that is `User.:manage_access` and
  `User.:revoke_temporary_role`.

  `User.audiences` grants nothing by itself, but it is what
  `LegacyAffiliation` copies onto an unaffiliated account's first membership,
  and billing keeps every site's paid audiences in it. An account whose last
  row was just removed is not a pre-1.0 account to be carried. A paid
  membership that still entitles the person puts the column back at billing's
  next recompute. Cleared for a platform admin too: it takes no tier away.

  ## Locks

  The removal takes, in this order:

    1. the invitation still pending for the person on the site
       (`Changes.RetirePendingInvitation`, declared before this change);
    2. the account's `users` row `FOR NO KEY UPDATE`
       (`KilnCMS.Accounts.AccountLock.no_key_update/1`, a `before_action`),
       the lock the demotion's UPDATE takes anyway, taken early;
    3. the membership row, by deleting it.

  Two removals of the same account conflict on step 2, so the second waits
  for the first to commit before it deletes its row, and then counts the rows
  the first left (READ COMMITTED reads a fresh snapshot per statement): of
  the last two memberships removed at once, the second sees it is the last.

  The order is the accept paths' (invitation, then account, then membership)
  and erasure's (account, then membership), so it deadlocks with neither. The
  users row taken *before* the invitation, in any mode that excludes another
  removal, would: an unconfirmed account's takeover holds the invitation and
  then wants the account `FOR NO KEY UPDATE`, against a removal holding the
  account and waiting for the invitation. `FOR NO KEY UPDATE` does not wait
  for `FOR KEY SHARE`, so a membership being created at the same moment is
  not seen: the account is then lowered to `:viewer` while it gains a row,
  which is harmless, since a member's tier comes from the membership.

  ## The writes

  Each is the account's own action, run as a system call (no actor), so its
  own audit event and session eviction come with it:
  `User.:revoke_temporary_role` (`:role_revoked`, `"change" => "grant_revoked"`)
  and `User.:manage_access` (`:role_revoked`, `"level" => "platform"`,
  `"change" => "demoted"`). The demotion passes only `role`, and
  `:manage_access` checks the shape of `field_grants` and
  `field_read_grants` only when a write changes them, so a malformed value an
  earlier release stored cannot fail the removal. No actor, because both
  declare `Validations.StandingAdminOnly`, which would refuse a temporary
  platform admin who may remove a member; the removal's own event, in the
  same transaction, names who acted. The events land in the removed
  membership's org.

  Both drop the account's open sockets, which join again at once, so that waits
  for the removal's commit: it is held (`KilnCMS.AfterCommit.capture/1`) and
  replayed from the removal's own `after_transaction`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountLock
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.AfterCommit
  alias KilnCMS.Security.Recorder
  alias KilnCMS.SystemActor

  # The metadata key the held effects ride on, from `after_action` to
  # `after_transaction`.
  @effects :revoked_legacy_tier_effects

  # The context key saying whether a last row is kept as a rejected one.
  @keep_removed :keep_removed_membership?

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_transaction(&read_default_setting/1)
    |> Ash.Changeset.before_action(&lock_account/1)
    |> Ash.Changeset.after_action(fn changeset, membership ->
      {result, effects} = AfterCommit.capture(fn -> revoke_if_last(membership, changeset) end)

      with :ok <- result,
           do: {:ok, Ash.Resource.put_metadata(membership, @effects, effects)}
    end)
    |> Ash.Changeset.after_transaction(&replay/2)
  end

  defp read_default_setting(changeset) do
    keep? = RegistrationPolicy.approval_required(Accounts.default_org_id()) != {:ok, false}
    Ash.Changeset.set_context(changeset, %{@keep_removed => keep?})
  end

  defp replay(_changeset, {:ok, membership}) do
    membership.__metadata__ |> Map.get(@effects, []) |> AfterCommit.replay()
    {:ok, %{membership | __metadata__: Map.delete(membership.__metadata__, @effects)}}
  end

  defp replay(_changeset, result), do: result

  defp lock_account(changeset) do
    # `:not_found` is the foreign key's to refuse; an erased account is
    # already `:viewer` with no grant, and its row may still be removed.
    case AccountLock.no_key_update(changeset.data.user_id) do
      {:ok, _state} -> changeset
      {:error, :not_found} -> changeset
    end
  end

  defp revoke_if_last(%{user_id: user_id, organization_id: org_id}, changeset) do
    with {:ok, []} <- remaining(user_id),
         {:ok, %Accounts.User{} = user} <- account(user_id) do
      with :ok <- revoke(user, context(changeset, org_id)),
           do: keep_removed(user, org_id, changeset)
    else
      {:ok, _rows_or_no_account} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp remaining(user_id) do
    # authorize?: false — counts the account's rows to decide this write, and
    # returns nothing to the caller; an actor-scoped read would see only the
    # actor's own rows and miscount.
    Accounts.list_memberships_for_user(user_id, authorize?: false, query: [limit: 1])
  end

  defp account(user_id) do
    # authorize?: false — a system read of the removed member's own row, which
    # the acting admin may not read (`User`'s read is self-only); nothing read
    # leaves this change.
    Accounts.get_user(user_id, authorize?: false, not_found_error?: false)
  end

  # An erased account holds nothing to revoke (`AnonymizeUser`), and a
  # platform admin is not the site's to demote (see the moduledoc).
  defp revoke(%{anonymized_at: %DateTime{}}, _context), do: :ok

  defp revoke(%{role: :admin} = user, context) do
    with {:ok, _user} <- clear_audiences(user, context), do: :ok
  end

  defp revoke(user, context) do
    with {:ok, user} <- clear_audiences(user, context),
         {:ok, user} <- end_grant(user, context),
         {:ok, _user} <- demote(user, context),
         do: :ok
  end

  # After the demotion, so a failure undoes both. A platform admin, standing or
  # temporary, is not this removal's to hold back, and an erased account
  # cannot be given a row.
  defp keep_removed(user, org_id, changeset) do
    if changeset.context[@keep_removed] == true and is_nil(user.anonymized_at) and
         RoleGrant.effective_role(user) != :admin do
      with {:ok, _row} <-
             Accounts.keep_removed_membership(
               %{organization_id: org_id, user_id: user.id},
               actor: SystemActor.new(:registrations)
             ),
           do: :ok
    else
      :ok
    end
  end

  defp clear_audiences(%{audiences: [_ | _]} = user, context) do
    # authorize?: false — as `end_grant/2`: authorized once as the
    # membership's `:destroy`, and it can only empty the column.
    Accounts.manage_user_access(user, %{audiences: []}, authorize?: false, context: context)
  end

  defp clear_audiences(user, _context), do: {:ok, user}

  # A live grant below admin only. An expired one already grants nothing, and
  # the expiry sweep clears it. A temporary platform admin keeps that grant, as
  # a standing one keeps its role, and is `:viewer` once it runs out.
  #
  # `RoleGrant.unexpired?/1`, not `live?/1`: a grant of a tier this release
  # does not know (#3508) elevates nobody here, but a release that knows it
  # would honour what is left of it.
  defp end_grant(user, context) do
    if RoleGrant.unexpired?(user) and user.granted_role != :admin do
      # authorize?: false — a system write the removal makes on the removed
      # account's behalf (see the moduledoc), authorized once as the
      # membership's `:destroy`; it can only clear a grant, never confer one.
      Accounts.revoke_user_temporary_role(user, authorize?: false, context: context)
    else
      {:ok, user}
    end
  end

  # Anything but `:viewer` (a standing admin never gets here, `revoke/2`): a
  # role this release does not know (#3508) is no tier here, and is demoted
  # with the rest rather than left for a release that knows it.
  defp demote(user, context) do
    if user.role != :viewer do
      # authorize?: false — as `end_grant/2`: authorized once as the
      # membership's `:destroy`, and it writes only `role: :viewer`, the tier
      # every signed-up account holds.
      Accounts.manage_user_access(user, %{role: :viewer}, authorize?: false, context: context)
    else
      {:ok, user}
    end
  end

  # The request context, for the audit events, and the removed membership's
  # org as their log: a user's role is global, so `RecordRoleChange` records it
  # in the org the Ash context names.
  defp context(changeset, org_id) do
    changeset.context
    |> Map.take([Recorder.context_key()])
    |> Map.put(Recorder.tenant_key(), org_id)
    |> Map.merge(AfterCommit.context())
  end
end
