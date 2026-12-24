defmodule KilnCMS.Accounts.Invitations.AddOrInvite do
  @moduledoc """
  The body of `Invitation.:add_or_invite` (#2135) — what the Team page's
  "Add or invite" does with an address:

  | The address | Result |
  |---|---|
  | belongs to someone already on this site | refused, `:already_member` |
  | has a **confirmed** account with a registration here awaiting approval | the registration approved with the chosen tier, and a notice mail (`:approved`) |
  | has a **confirmed** account with a registration here that was rejected | the same, said as overriding the rejection (`:approved_over_rejection`) |
  | has a **confirmed** account | a membership now, and a notice mail (`:added`) |
  | has a **confirmed** account with no membership, and a legacy tier above the one picked for the default site | that tier kept on a membership of its own, and a notice mail naming it (`:kept_legacy_tier`) |
  | has a live invitation here | refused, `:already_invited` |
  | has an expired invitation here | sent again with a new token (`:reinvited`) |
  | anything else, an unconfirmed account included | invited (`:invited`) |

  An unconfirmed account is invited, not added: anyone can register an
  unconfirmed account for any address, so adding it would hand a site role to
  whoever did. The invitee proves the address by clicking. That holds for an
  unconfirmed account with a registration here too: accepting the invitation
  approves the registration (`Invitations.grant_membership/4`).

  Approving a registration by adding the address (#2514) is the admin's
  decision, made now, so it overrides a rejection whenever that was made
  (`OrgMembership.:approve_registration_by_invitation`, `via: :added`). The
  outcome names that case, so the Team page can say a rejection was reversed
  rather than let it pass as an ordinary add.

  A direct add never lowers anyone either (#3178), as an accepted invitation
  never does (`Invitations.grant_membership/4`, #2574). An account with no
  membership at all holds its standing `User.role` on the default site; when
  that outranks the tier picked for the default site, the standing tier is
  carried onto a membership of its own (`Invitations.carry_and_relist/5`) and
  kept: the outcome is `:kept_legacy_tier`, its `membership` the carried row,
  and the notice mail names that tier. The picked custom role is not applied
  then (it belongs to the lower tier), and `custom_role_dropped?` in the result
  says whether there was one (#3180); the admin changes the row with Edit
  afterwards if they meant to lower it. A pick at or above the standing tier
  is an ordinary `:added`. An add to another site carries the legacy tier onto
  the default site first, as it always has, and then writes the pick.

  ## A site admin only invites

  A standing site admin inviting to their own site (#2451,
  `KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg`) gets the last three rows
  of the table and nothing else: the address is invited (`:invited`), or an
  expired invitation sent again (`:reinvited`), or a live one reported
  (`:already_invited`, a row their own Registrations page lists). No account
  or membership is looked up, so nothing is added, no registration is
  approved, and the answer is the same whether the address has an account,
  or a membership on the site, or neither. Membership writes stay a platform
  admin's. Accepting decides the rest, as for any invitation
  (`Invitations.grant_membership/4`; such an invitation never raises an
  existing member). The path is chosen by the decision the policies' bypass
  makes (`KilnCMS.Accounts.Checks.PlatformAdmin`): anyone it does not admit,
  a platform admin whose power the shared console origin withholds included,
  takes the site-admin path, with the request's tenant passed on to every
  read and write so the same check decides each one.

  ## As the actor, all the way down

  Every read and write here runs as the calling admin with authorization on —
  the address lookup, the membership, the invitation — so the policies on
  `User`, `OrgMembership` and `Invitation` decide, not this module. The one
  exception is retiring an invitation a direct add has superseded, a
  system-only write.

  Not one transaction (`transaction? false` is the generic action default): the
  invitation's mail budget is charged in `before_transaction`, which cannot run
  inside one, and the notice mail goes after the membership commits. A direct
  add opens its own, around the legacy carry and the membership only.
  """
  use Ash.Resource.Actions.Implementation

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Checks.PlatformAdmin
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.User.Senders.SendMembershipNotice
  alias KilnCMS.AfterCommit
  alias KilnCMS.Repo
  alias KilnCMS.Security.Recorder

  @impl true
  def run(input, _opts, context) do
    args = %{
      organization_id: Ash.ActionInput.get_argument(input, :organization_id),
      email: input |> Ash.ActionInput.get_argument(:email) |> to_string() |> String.trim(),
      role: Ash.ActionInput.get_argument(input, :role) || :viewer,
      role_id: Ash.ActionInput.get_argument(input, :role_id)
    }

    opts = [
      actor: context.actor,
      context: Map.take(input.context, [Recorder.context_key(), Recorder.tenant_key()])
    ]

    if PlatformAdmin.match?(context.actor, %{resource: input.resource, action: input.action}, []),
      do: add_or_invite(args, opts),
      else: invite(args, Keyword.put(opts, :tenant, input.tenant))
  end

  # A platform admin: the whole table.
  defp add_or_invite(args, opts) do
    with {:ok, user} <- find_user(args.email, opts),
         {:ok, membership} <- membership(user, args.organization_id, opts) do
      cond do
        match?(%{status: :active}, membership) -> refuse(:already_member)
        not confirmed?(user) -> invite(args, opts)
        is_nil(membership) -> add(user, args, opts)
        true -> approve(user, membership, args, opts)
      end
    end
  end

  defp find_user(email, opts) do
    case Accounts.get_user_by_email(email, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, user} -> {:ok, user}
      {:error, error} -> {:error, error}
    end
  end

  # The address's row on this site, if any: an active membership, or a
  # registration waiting or rejected (#2251).
  defp membership(nil, _org_id, _opts), do: {:ok, nil}

  defp membership(user, org_id, opts),
    do: Accounts.get_org_membership(user.id, org_id, Keyword.put(opts, :not_found_error?, false))

  defp confirmed?(%{confirmed_at: %DateTime{}}), do: true
  defp confirmed?(_none_or_unconfirmed), do: false

  # --- a confirmed account: a membership now -------------------------------

  # The carry and the membership in one transaction: the default-site carry
  # reads the standing tier under `AccountLock.share/1`, which holds only
  # until the commit. The notice and the retirement wait for it.
  defp add(user, args, opts) do
    # Every effect the writes leave for after the commit goes through
    # `AfterCommit.run/1`, held here until this transaction commits.
    opts =
      Keyword.update(opts, :context, AfterCommit.context(), &Map.merge(&1, AfterCommit.context()))

    result =
      AfterCommit.deferring(fn ->
        Repo.transaction(fn -> committed(carry_then_create(user, args, opts)) end)
      end)

    with {:ok, {outcome, membership}} <- result do
      retire_pending(args, opts)
      notify(user, membership, opts)
      {:ok, added(outcome, membership, args)}
    end
  end

  # The carried row has no custom role, so one that was picked is one it lacks.
  defp added(:kept_legacy_tier, membership, args),
    do: %{
      outcome: :kept_legacy_tier,
      membership: membership,
      custom_role_dropped?: not is_nil(args.role_id)
    }

  defp added(outcome, membership, _args), do: %{outcome: outcome, membership: membership}

  defp committed({:ok, added}), do: added
  defp committed({:error, error}), do: Repo.rollback(error)

  # An account with no membership whose standing legacy tier outranks the
  # picked one has that tier carried onto a row of its own here first, and
  # the add then finds it: the tier is kept, never lowered (#3178), as an
  # invitation never lowers (#2574). The picked custom role goes with the
  # picked tier. An equal or higher pick carries nothing and is written.
  #
  # A row here that the carry did not lead to (another admin's add committed
  # since the first read) is someone else's write: refused as a member, as
  # the identity would refuse the create. So is a row the carry's upsert
  # returned that does not outrank the pick: the upsert writes nothing on a
  # conflict, so that row is another admin's add that won the race, not the
  # legacy tier, and reporting it as kept would claim a tier it never held.
  defp carry_then_create(user, args, opts) do
    with {:ok, memberships} <- Accounts.list_memberships_for_user(user.id, opts),
         {:ok, carried?, memberships} <-
           Invitations.carry_and_relist(
             user,
             memberships,
             args.organization_id,
             args.role,
             opts
           ) do
      case {carried?, Enum.find(memberships, &(&1.organization_id == args.organization_id))} do
        {_carried_or_skipped, nil} -> create_membership(user, args, opts)
        {:carried, %{} = row} -> kept(row, args)
        {:skipped, %{}} -> refuse(:already_member)
      end
    end
  end

  defp kept(row, args) do
    if RoleGrant.elevation?(row.role, args.role),
      do: {:ok, {:kept_legacy_tier, row}},
      else: refuse(:already_member)
  end

  defp create_membership(user, args, opts) do
    with {:ok, membership} <-
           Accounts.create_org_membership(
             %{
               user_id: user.id,
               organization_id: args.organization_id,
               role: args.role,
               role_id: args.role_id
             },
             opts
           ),
         do: {:ok, {:added, membership}}
  end

  # --- a confirmed account with a registration here: approved now ----------

  defp approve(user, registration, args, opts) do
    with {:ok, membership} <-
           Accounts.approve_registration_by_invitation(
             registration,
             # No invitation: a direct add, recorded `via: added` (#2515).
             %{role: args.role, role_id: args.role_id},
             opts
           ) do
      retire_pending(args, opts)
      notify(user, membership, opts)
      {:ok, %{outcome: approved_outcome(registration), membership: membership}}
    end
  end

  defp approved_outcome(%{status: :rejected}), do: :approved_over_rejection
  defp approved_outcome(_pending), do: :approved

  # An invitation for an address that has just been added directly is moot;
  # left behind, its link would still work and show a page for a membership
  # that already exists. Retired as `Changes.RetirePendingInvitation` retires
  # one (#2575): `Invitation.:retire` as the invitations system actor, the one
  # actor it admits, with the admin who added the address as the person in
  # the `invitation_revoked` it records.
  #
  # The membership has already committed (this action is not one
  # transaction), so a failure here cannot undo the add: it is logged and the
  # add still reported. The leftover link stays harmless: accepting it finds
  # the membership and changes nothing.
  defp retire_pending(args, opts) do
    with {:ok, %Invitation{} = invitation} <- pending(args, opts),
         :ok <- retire(invitation, opts) do
      :ok
    else
      {:ok, nil} ->
        :ok

      # The error's kind only: an Ash error can carry the address.
      {:error, error} ->
        Logger.warning(
          "Could not retire the invitation a direct add superseded on site " <>
            "#{args.organization_id}: #{inspect(error_kind(error))}"
        )

        :ok
    end
  end

  defp error_kind(%{__struct__: kind}), do: kind
  defp error_kind(other), do: other

  defp retire(invitation, opts) do
    Accounts.retire_invitation(invitation,
      actor: KilnCMS.SystemActor.new(:invitations),
      context: Map.put(Keyword.get(opts, :context, %{}), :retired_by, opts[:actor])
    )
  end

  defp notify(user, membership, opts) do
    case Accounts.get_organization(membership.organization_id, Keyword.take(opts, [:actor])) do
      {:ok, org} -> SendMembershipNotice.deliver(user, org, membership.role)
      _unreadable -> :ok
    end
  end

  # --- anything else: an invitation ----------------------------------------

  defp invite(args, opts) do
    case pending(args, opts) do
      {:ok, nil} -> create(args, opts)
      {:ok, %Invitation{} = invitation} -> again(invitation, args, opts)
      {:error, error} -> {:error, error}
    end
  end

  defp create(args, opts) do
    case Accounts.invite_to_org(args, opts) do
      {:ok, invitation} ->
        {:ok, %{outcome: :invited, invitation: invitation}}

      {:error, error} ->
        # Two admins inviting one address at once: the identity caught the
        # second, which is the same answer as a pending invitation.
        if pending_conflict?(error), do: refuse(:already_invited), else: {:error, error}
    end
  end

  defp again(invitation, args, opts) do
    if Invitations.live?(invitation) do
      refuse(:already_invited)
    else
      with {:ok, invitation} <-
             Accounts.resend_invitation(
               invitation,
               %{role: args.role, role_id: args.role_id},
               opts
             ) do
        {:ok, %{outcome: :reinvited, invitation: invitation}}
      end
    end
  end

  defp pending(args, opts) do
    case Accounts.list_invitations_for_org(
           args.organization_id,
           Keyword.put(opts, :query, filter: [email: args.email])
         ) do
      {:ok, [invitation | _]} -> {:ok, invitation}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp pending_conflict?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &pending_conflict?/1)

  defp pending_conflict?(%{message: message}), do: message == Invitation.pending_message()
  defp pending_conflict?(_other), do: false

  defp refuse(reason),
    do: {:error, InvitationRefused.exception(field: :email, reason: reason)}
end
