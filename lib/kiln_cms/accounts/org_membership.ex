defmodule KilnCMS.Accounts.OrgMembership do
  @moduledoc """
  A user's membership in an organization, carrying their **per-org** authoring
  role and read scope (epic #336).

  Users stay global (one account, usable across orgs); this join is where a
  user's effective role in a *given* org lives. The fields mirror the ones
  currently on `KilnCMS.Accounts.User` (`role`, `audiences`, `editable_types`)
  so a later PR can move the authorization source from the user onto the
  membership without another migration — for now they are populated (the
  backfill copies each user's `users.role` into their default-org membership)
  but the content policies still read the user's own `role` until that RBAC
  rewiring lands.

  The join itself is global (not tenant-scoped): it is queried by
  `organization_id`/`user_id` to build the org switcher and, later, to resolve a
  user's role for the request's tenant.
  """
  use Ash.Resource,
    otp_app: :kiln_cms,
    domain: KilnCMS.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOban]

  postgres do
    table "org_memberships"
    repo KilnCMS.Repo

    references do
      # A membership is meaningless without its org/user — clean up on delete.
      reference :organization, on_delete: :delete
      reference :user, on_delete: :delete
      # Deleting a custom role must not delete memberships — they fall back to
      # their own / the user's scope axes.
      reference :custom_role, on_delete: :nilify
    end

    # The unique identity is `(user_id, organization_id)` (user_id-leading), which
    # can't serve `organization_id`-only lookups — the `:for_org` read and the
    # org-delete cascade both probe by `organization_id` alone. Postgres doesn't
    # auto-index FK columns, so add one to avoid a sequential scan.
    custom_indexes do
      index [:organization_id]
      # The registration queue (#2251) lists one org's rows by status.
      index [:organization_id, :status]
    end
  end

  # Expired per-site temporary tiers, on the same hourly sweep and for the same
  # reasons as `KilnCMS.Accounts.User`'s — see that resource's trigger and
  # `KilnCMS.Accounts.RoleGrant`. Authorization never waits for it.
  oban do
    triggers do
      trigger :expire_role_grants do
        action :expire_role_grant
        queue :default
        scheduler_cron "10 * * * *"
        where expr(not is_nil(granted_role) and granted_role_expires_at <= now())

        worker_module_name KilnCMS.Accounts.OrgMembership.AshOban.Worker.ExpireRoleGrants
        scheduler_module_name KilnCMS.Accounts.OrgMembership.AshOban.Scheduler.ExpireRoleGrants
      end
    end
  end

  actions do
    defaults [:read]

    # Explicit so the audit event (#2241) rides the transaction: a membership is
    # a role granted on this site.
    create :create do
      primary? true
      change KilnCMS.Security.Changes.RecordRoleChange
      # A legacy account's carried row starts when the account did (ADR 0118).
      change KilnCMS.Accounts.Changes.KeepMemberSince
      # A membership created with audiences (#3395).
      change KilnCMS.Security.Changes.RecordAudienceChange
      # Or with field grants of its own (#4031).
      change KilnCMS.Security.Changes.RecordMemberFieldGrants
      # Or with a custom role (#4042).
      change KilnCMS.Security.Changes.RecordMemberCustomRole
    end

    # Explicit, so removing someone from an org drops the sockets that were
    # already authorized under it (#675). A membership is the per-org tier, so
    # deleting one narrows what its holder may do exactly as a demotion does.
    destroy :destroy do
      primary? true
      require_atomic? false

      # A removal stays on ConsoleOrigin's power-reducing list only while it
      # can't raise a tier through the legacy branch (ADR 0093).
      validate KilnCMS.Accounts.Validations.RemovalReducesPower

      # The invitation still pending for this person here goes too (#2452):
      # left behind, its link would put back a membership just removed.
      # First, so the invitation's row is locked before the membership's.
      change KilnCMS.Accounts.Changes.RetirePendingInvitation

      # The account's last membership takes its standing `User.role` down to
      # `:viewer` with it: with no rows left, `Scoping` would give the account
      # that role on the default org again. After the invitation, because it
      # locks the users row, which the accept paths take after the invitation
      # (see the change for its lock order).
      change KilnCMS.Accounts.Changes.RevokeLegacyTier

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :membership_removed, user_id: :user_id, after_commit?: true}

      # Audit log (#2241), in the transaction: the role the person no longer has.
      change KilnCMS.Security.Changes.RecordRoleChange
      # And the field grants that went with it (#4031).
      change KilnCMS.Security.Changes.RecordMemberFieldGrants
      # And the custom role (#4042).
      change KilnCMS.Security.Changes.RecordMemberCustomRole
    end

    # Explicit (not a default) so the grant-shape validation — which inspects
    # the whole map and has no atomic expression — can run.
    update :update do
      primary? true
      require_atomic? false

      # The account's row first, refusing an erased one (#2774): an erasure
      # demotes every membership it finds, and an edit committed after it
      # would put a tier back on the tombstone. Before every other change, so
      # the lock order is the users row, then the invitation, then this row
      # (`KilnCMS.Accounts.AccountLock`).
      change KilnCMS.Accounts.Changes.LockAccount

      # A changed tier or custom role retires the invitation still pending for
      # this person here (#2452), so an older link cannot raise them back over
      # the decision just made. First, so the invitation's row is locked before
      # the membership's (the accept path's order).
      change KilnCMS.Accounts.Changes.RetirePendingInvitation

      # A new standing tier at or above a live temporary one makes that grant
      # meaningless. Mirrors `User.:manage_access` — see the change module.
      change KilnCMS.Accounts.Changes.ClearRedundantRoleGrant

      # An admin decided this tier or scope: from here on a site admin's
      # invitation no longer raises the row (ADR 0118).
      change KilnCMS.Accounts.Changes.ClearSelfRegistered

      # The per-org role, audiences and type scopes all live here, so an edit
      # narrows a live socket's grant the same way `manage_access` does (#675).
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :membership_changed, user_id: :user_id, after_commit?: true}

      # Audit log (#2241), in the transaction: a raised or lowered role (an edit
      # that leaves the role alone records nothing).
      change KilnCMS.Security.Changes.RecordRoleChange

      # And changed audiences (#3395); an edit that leaves them alone records
      # nothing.
      change KilnCMS.Security.Changes.RecordAudienceChange

      # And changed field grants (#4031), likewise.
      change KilnCMS.Security.Changes.RecordMemberFieldGrants

      # A form read before a field rename moved its grants must not write the
      # old key back (#3902).
      change KilnCMS.Accounts.Changes.GrantsUnchangedSinceRead

      # Audit log (#4042): another custom role. Last, as its hook locks this
      # row, after the account's and the invitation's.
      change KilnCMS.Security.Changes.RecordMemberCustomRole
    end

    # The audiences console's save and billing's recompute (#3394): add and
    # remove audiences on the row as it stands, under its lock, rather than
    # writing a whole set read earlier. `:update` with `audiences:` writes the
    # set it is given, so a stale page, a second admin or a recompute that
    # read the row before another write committed would put back what that
    # write changed.
    update :change_audiences do
      description "Add and remove audiences on the membership as it stands now."
      accept []
      require_atomic? false

      argument :add, {:array, :atom} do
        constraints items: [one_of: KilnCMS.CMS.Audiences.all()]
        default []
        allow_nil? false
      end

      argument :remove, {:array, :atom} do
        constraints items: [one_of: KilnCMS.CMS.Audiences.all()]
        default []
        allow_nil? false
      end

      # `AccountLock`'s order: the users row (refusing an erased account,
      # #2774), then this row, then the change on the row re-read under it.
      change KilnCMS.Accounts.Changes.LockAccount
      change get_and_lock_for_update()
      change KilnCMS.Accounts.Changes.ApplyAudienceChange

      # Audit log (#3395), in the transaction: against the row re-read under
      # the lock, so a change that turned out to be none records nothing.
      change KilnCMS.Security.Changes.RecordAudienceChange

      # After the commit, so the reconnect is authorized against the new set.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :membership_changed, user_id: :user_id, after_commit?: true}
    end

    # Time-boxed per-site elevation (`KilnCMS.Accounts.RoleGrant`) — the
    # membership twin of `User.:grant_temporary_role`, and its own action for the
    # same reason: it leaves the standing tier alone. Clearing both fields revokes
    # a grant early.
    update :grant_temporary_role do
      description "Grant or revoke a time-boxed elevation above the standing site tier."
      accept [:granted_role, :granted_role_expires_at]
      require_atomic? false
      validate KilnCMS.Accounts.Validations.TemporaryRoleGrant

      # As `:update`: the account's row first, refusing an erased one (#2774).
      change KilnCMS.Accounts.Changes.LockAccount

      # An admin's decision about this row, as an edit of its tier is.
      change set_attribute(:self_registered, false)

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_changed, user_id: :user_id, after_commit?: true}

      # Audit log (#2241), in the transaction: an elevation granted or revoked.
      change KilnCMS.Security.Changes.RecordElevation
    end

    # Ending a site grant early, on its own (ADR 0093): the membership twin of
    # `User.:revoke_temporary_role`, on
    # `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0` for the reason it gives.
    update :revoke_temporary_role do
      description "End a time-boxed site elevation early."
      accept []
      require_atomic? false
      change KilnCMS.Accounts.Changes.LockAccount
      change set_attribute(:granted_role, nil)
      change set_attribute(:granted_role_expires_at, nil)

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_changed, user_id: :user_id, after_commit?: true}

      change KilnCMS.Security.Changes.RecordElevation
    end

    # The expiry sweep's write (AshOban trigger above): clears the two dead
    # columns and drops sockets that authorized while the grant was live.
    update :expire_role_grant do
      description "Clear an expired temporary site tier (system sweep)."
      accept []
      require_atomic? false
      change set_attribute(:granted_role, nil)
      change set_attribute(:granted_role_expires_at, nil)

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_expired, user_id: :user_id, after_commit?: true}
    end

    # Erasure's write (#2774, `KilnCMS.Accounts.Changes.AnonymizeUser`, and
    # `KilnCMS.Accounts.ErasureBackfill` for an account erased before it):
    # the row stays, as the record of who belonged where, and grants nothing.
    # Only the columns that grant: the standing tier drops to `:viewer`, a
    # temporary one and the audiences go. The type scopes, the field grants
    # and the custom role are restrictions (empty means unrestricted), so
    # clearing them would widen the row, and `status` keeps the registration
    # history. No role-change event (`RecordRoleChange` is not declared) and
    # no session eviction: the erasure evicts the account's sessions itself.
    # System-only (see the policies).
    update :erase do
      description "Strip an erased account's membership of every grant (system-only)."
      accept []
      # Runs atomically, as one UPDATE over every row the filter names, so a
      # row removed meanwhile is simply not updated: the resource's
      # validations exclude this action (see `validations`). Ash's
      # compile-time check cannot see a `where:` exclusion, so the flag
      # stays off; the erasure and the backfill ask for the atomic strategy
      # first.
      require_atomic? false
      change set_attribute(:role, :viewer)
      change set_attribute(:granted_role, nil)
      change set_attribute(:granted_role_expires_at, nil)
      change set_attribute(:audiences, [])
    end

    default_accept [
      :organization_id,
      :user_id,
      :role,
      :audiences,
      :editable_types,
      :readable_types,
      :field_grants,
      :field_read_grants,
      :role_id
    ]

    read :for_user do
      description "The orgs a user belongs to (backs the org switcher)."
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id))
    end

    # Active rows only (#2251): a registration awaiting approval, or a rejected
    # one kept, is not a member. The rosters built on this read (the Team page,
    # the mention roster, `CMS.ReadGrants.named?/3`) must not count it, and
    # `:registration_queue` below is where those rows are listed. `:for_user`
    # and `get_org_membership` stay unfiltered: affiliation needs every row.
    read :for_org do
      description "The members of an org (backs per-org RBAC administration)."
      argument :organization_id, :uuid, allow_nil?: false
      filter expr(organization_id == ^arg(:organization_id) and status == :active)
    end

    # ── registration approval (#2251) ──────────────────────────────────────
    #
    # A self-registration on a site that requires approval records a `:pending`
    # membership here; `KilnCMS.Accounts.Scoping` grants nothing through a row
    # that is not `:active`. `status` is in no `accept` list: the registration
    # actions below are the only writes that set it.

    # The registration's own write, from `Changes.QueueRegistration` inside the
    # user's create, or from `SiteSso.Admission` for an account a site's own
    # single sign-on provisions (#2514). System-only (see the policies): a person cannot queue
    # anyone, themselves included.
    create :queue_registration do
      description "Record a self-registration awaiting a site admin's approval (system-only)."
      accept [:organization_id, :user_id]

      # Whether the registration created the account (#2514): a password
      # sign-up always does, a site's own single sign-on does for an address
      # it provisions. Recorded on the row as `created_account`.
      argument :new_account?, :boolean, default: false, allow_nil?: false

      # How the account registered, for the audit event.
      argument :method, :atom do
        constraints one_of: [:password, :site_sso]
        default :password
        allow_nil? false
      end

      change set_attribute(:status, :pending)
      change set_attribute(:role, :viewer)
      change set_attribute(:audiences, [])
      change set_attribute(:created_account, arg(:new_account?))
      change KilnCMS.Security.Changes.RecordRegistration
    end

    # The same write on a site that does not require approval (ADR 0118): the
    # account belongs to the site it signed up on from the start, as an active
    # `:viewer`. From `Changes.QueueRegistration` inside the user's create, or
    # from `SiteSso.Admission`, for a new account or an existing one with no
    # row on the site. Its own action, not `:create`, so that no person can
    # reach it and the log says `member_registered`: nobody granted anything.
    # System-only (see the policies).
    create :register_member do
      description "Record a self-registration on a site that needs no approval (system-only)."
      accept [:organization_id, :user_id]

      # As on `:queue_registration`: whether this registration created the
      # account.
      argument :new_account?, :boolean, default: false, allow_nil?: false

      # How the account registered, for the audit event.
      argument :method, :atom do
        constraints one_of: [:password, :site_sso]
        allow_nil? false
      end

      change set_attribute(:status, :active)
      change set_attribute(:role, :viewer)
      change set_attribute(:audiences, [])
      change set_attribute(:self_registered, true)
      change set_attribute(:created_account, arg(:new_account?))
      change KilnCMS.Accounts.Changes.KeepMemberSince
      change KilnCMS.Security.Changes.RecordRegistration
    end

    # What is left of an account's last membership when the default site
    # requires approval (ADR 0118), written by `Changes.RevokeLegacyTier` in
    # the removal's transaction. With no row at all the account would be a
    # viewer on the default site, let in there unreviewed; a `:rejected` row
    # keeps it affiliated and grants nothing. An admin of the site it was
    # removed from lets it back in by approving it under Registrations, or by
    # a newer invitation. No event of its own: the removal's `role_revoked`
    # says what happened. System-only (see the policies).
    create :keep_removed do
      description "Keep a removed last membership as a rejected row that grants nothing (system-only)."
      accept [:organization_id, :user_id]
      change set_attribute(:status, :rejected)
      change set_attribute(:role, :viewer)
      change set_attribute(:audiences, [])
      change set_attribute(:decided_at, &DateTime.utc_now/0)
    end

    # A site admin lets the applicant in: the row becomes an ordinary `:viewer`
    # membership, with the role and audiences it was queued with. A `:rejected`
    # row may be approved too, so a mistaken rejection is not final. Re-read and
    # locked first, so two admins deciding at once (or a stale page) cannot both
    # win: `DecideRegistration` refuses a row that is no longer `:pending`.
    update :approve_registration do
      description "Approve a registration awaiting a decision on this site."
      accept []
      require_atomic? false

      # The account's row before the membership's (#2514, `AccountLock`'s lock
      # order); an erased applicant is `DecideRegistration`'s to refuse.
      change {KilnCMS.Accounts.Changes.LockAccount, refuse_erased?: false}
      change get_and_lock_for_update()
      change {KilnCMS.Accounts.Changes.DecideRegistration, outcome: :approve}

      # After the commit, so the reconnect it causes is re-authorized against
      # the decided row, not the pending one still visible before COMMIT.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :registration_approved, user_id: :user_id, after_commit?: true}

      # After the commit too: the applicant hears the decision (#2251).
      change {KilnCMS.Accounts.Changes.MailRegistrationDecision, outcome: :approve}

      change KilnCMS.Security.Changes.RecordRegistration
    end

    # An invitation honoured over a registration on its site (#2514): the
    # invitee accepted (`Invitations.grant_membership/4`, as
    # `SystemActor.new(:invitations)`), or a platform admin added a confirmed
    # address directly (`Invitations.AddOrInvite`, `via: :added`). The row
    # becomes `:active` with the tier the invitation names, rather than
    # being left waiting behind a membership that never arrives.
    #
    # `DecideRegistration` refuses as for `:approve_registration` (a row no
    # longer waiting, an unconfirmed or an erased applicant) and one more
    # case: a `:rejected` row is approved only when the invitation was sent
    # after the rejection (sent later than `decided_at`). An older
    # invitation was sent before a site admin turned the applicant away, so it
    # does not overrule that decision. The invitation is named by id and read
    # here (#2515), so when it was sent, and whether it was an invitation at
    # all, is the database's answer, not the caller's.
    #
    # No decision mail: the invitee accepted, or is told they were added.
    update :approve_registration_by_invitation do
      description "Approve a registration because an invitation to its site was honoured (system-only)."
      accept []
      require_atomic? false

      argument :role, :atom do
        constraints one_of: [:admin, :editor, :viewer]
        default :viewer
        allow_nil? false
      end

      argument :role_id, :uuid

      # The invitation being honoured (#2515); nil for a platform admin's
      # direct add. `via` and the time it was sent are read from it
      # (`Changes.ResolveRegistrationInvitation`), never taken from the caller.
      argument :invitation_id, :uuid

      # The role_id the row will take is the argument, not the row's own
      # (validations run before the hook that writes it).
      validate {KilnCMS.Accounts.Validations.RoleBelongsToOrg, argument: :role_id}

      # The account's row before the membership's, as `:approve_registration`.
      change {KilnCMS.Accounts.Changes.LockAccount, refuse_erased?: false}
      change get_and_lock_for_update()
      change KilnCMS.Accounts.Changes.ResolveRegistrationInvitation
      change {KilnCMS.Accounts.Changes.DecideRegistration, outcome: :approve_by_invitation}

      # After the commit, so the reconnect it causes is re-authorized against
      # the decided row, not the pending one still visible before COMMIT.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :registration_approved, user_id: :user_id, after_commit?: true}

      change KilnCMS.Security.Changes.RecordRegistration
      # And the custom role the invitation names (#4042).
      change KilnCMS.Security.Changes.RecordMemberCustomRole
    end

    # An invitation accepted by someone already on its site (#2452,
    # `Invitations.grant_membership/4`, as `SystemActor.new(:invitations)`):
    # the membership takes the invited tier when that is higher than its
    # standing one, and is never lowered. `RaiseRoleByInvitation` judges the
    # row as locked here, not as the caller read it, and refuses an equal or
    # lower tier (`:not_higher`) before anything is written, and a row that is
    # not `:active`. The other axes (audiences, type scopes, field grants) are
    # kept; `role_id` becomes the invitation's custom role when it names one.
    #
    # Not `:update`: that accepts every grant axis and retires the pending
    # invitation (`RetirePendingInvitation`), which this write consumes itself.
    update :raise_role_by_invitation do
      description "Raise an active membership to the tier an accepted invitation names (system-only)."
      accept []
      require_atomic? false

      argument :role, :atom do
        constraints one_of: [:admin, :editor, :viewer]
        allow_nil? false
      end

      argument :role_id, :uuid

      # Set for an invitation a standing platform admin did not send (ADR
      # 0118): raise the row only while it is still an untouched
      # self-registration, judged on the row as locked.
      argument :self_registered_only?, :boolean, default: false, allow_nil?: false

      # The role_id the row may take is the argument, not the row's own
      # (validations run before the hook that writes it).
      validate {KilnCMS.Accounts.Validations.RoleBelongsToOrg, argument: :role_id}

      # The account's row before the membership's (`AccountLock`'s lock order).
      change KilnCMS.Accounts.Changes.LockAccount
      change get_and_lock_for_update()
      change KilnCMS.Accounts.Changes.RaiseRoleByInvitation

      # After the commit, so the reconnect it causes is authorized against the
      # raised row, not the old one still visible before COMMIT.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :membership_changed, user_id: :user_id, after_commit?: true}

      # Audit log (#2241), in the transaction: `role_granted`, with the
      # previous role.
      change KilnCMS.Security.Changes.RecordRoleChange
      # And the custom role, when the invitation names another (#4042).
      change KilnCMS.Security.Changes.RecordMemberCustomRole
    end

    # A site admin turns the applicant away. The row is kept (`:rejected`), and
    # so is the account, so the address cannot simply register here again.
    # Allowed on an unconfirmed row too, so a wave of bot sign-ups can be
    # cleared without waiting for them.
    #
    # Unless the site erases unconfirmed rejected accounts (#2514,
    # `SiteRegistration.rejected_accounts`) and the caller asks for it
    # (`erase: true`, which the console passes only when its confirmation said
    # so): then `EraseRejectedAccount` erases the account in this transaction,
    # when its address was never confirmed and nothing but this application
    # hangs off it (`Registrations.Erasure`). Declared first, so the account's
    # row is locked before the membership's.
    update :reject_registration do
      description "Reject a registration awaiting a decision on this site."
      accept []
      require_atomic? false

      argument :erase, :boolean do
        description "Erase the account too, when the site's setting and the account allow it."
        default false
        allow_nil? false
      end

      change KilnCMS.Accounts.Changes.EraseRejectedAccount
      # The bulk "unconfirmed, older than N days" run only (#2515): refuses an
      # applicant who confirmed since the run read the row, under the
      # account's lock. Before the membership's lock, as every account lock.
      change KilnCMS.Accounts.Changes.RequireUnconfirmedApplicant
      change get_and_lock_for_update()
      change {KilnCMS.Accounts.Changes.DecideRegistration, outcome: :reject}

      # After the commit, so the reconnect it causes is re-authorized against
      # the decided row, not the pending one still visible before COMMIT.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :registration_rejected, user_id: :user_id, after_commit?: true}

      # After the commit too: the applicant hears the decision (#2251).
      change {KilnCMS.Accounts.Changes.MailRegistrationDecision, outcome: :reject}

      change KilnCMS.Security.Changes.RecordRegistration
    end

    # A registration whose address is still unconfirmed after the site's
    # `SiteRegistration.expire_unconfirmed_after_days` is turned away (#2515),
    # by `Registrations.ExpiryWorker` and nobody else: system-only, the
    # platform admin included (the policies). The row becomes `:rejected` as
    # `:reject_registration` would make it, with three differences:
    #
    #   * the account is always KEPT, whatever `rejected_accounts` says (no
    #     `EraseRejectedAccount`): an erasure takes a standing admin who saw a
    #     confirmation (ADR 0024);
    #   * the applicant must still be unconfirmed, checked under the account's
    #     lock whatever the context says (`always?: true`), so one who
    #     confirmed since the worker read the row is refused (`:confirmed`);
    #   * nobody is mailed (no `MailRegistrationDecision`; an unconfirmed
    #     applicant never is anyway).
    #
    # `RecordRegistration` records it as `registration_rejected`, `expired: true`.
    # The row's `expired_at` is set with `decided_at`, which is what lets
    # `:requeue_expired_registration` below undo it, and nothing else.
    update :expire_registration do
      description "Turn away a registration still unconfirmed after the site's expiry (system-only)."
      accept []
      require_atomic? false

      change {KilnCMS.Accounts.Changes.RequireUnconfirmedApplicant, always?: true}
      change get_and_lock_for_update()
      change {KilnCMS.Accounts.Changes.DecideRegistration, outcome: :reject, expired?: true}

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :registration_rejected, user_id: :user_id, after_commit?: true}

      change KilnCMS.Security.Changes.RecordRegistration
    end

    # A registration the expiry turned away goes back to `:pending` once the
    # applicant has confirmed their address (#2515): automatically when they
    # confirm through the confirmation link (`Changes.AnnouncePendingRegistration`,
    # as the `:registration_expiry` system actor), or when they ask on
    # `/account` (as themselves, on their own row; the policies). Only a row
    # with `expired_at` set: an admin's rejection is never undone here.
    #
    # The account's row first (`AccountLock`'s order), not refused here when
    # erased: `RequeueExpiredRegistration` refuses that as `:erased`, and an
    # unconfirmed applicant or a row the expiry did not reject, on the row as
    # locked. Nothing to evict (neither status grants anything) and nobody to
    # mail: the admins hear through the announcement that follows a
    # confirmation. Recorded as `registration_queued`, `requeued: true`.
    update :requeue_expired_registration do
      description "Put a registration the expiry turned away back in the queue once its address is confirmed."
      accept []
      require_atomic? false

      change {KilnCMS.Accounts.Changes.LockAccount, refuse_erased?: false}
      change get_and_lock_for_update()
      change KilnCMS.Accounts.Changes.RequeueExpiredRegistration

      change KilnCMS.Security.Changes.RecordRegistration
    end

    # The queue a site admin works through: one org's `:pending` rows, or its
    # `:rejected` ones. Admitted to an admin of the org the argument names (the
    # policies); `KilnCMS.Accounts.Registrations.queue/2` adds the applicant's
    # address to each row.
    read :registration_queue do
      description "One site's registrations awaiting a decision, or the rejected ones kept."
      argument :organization_id, :uuid, allow_nil?: false

      argument :status, :atom do
        constraints one_of: [:pending, :rejected]
        default :pending
        allow_nil? false
      end

      filter expr(organization_id == ^arg(:organization_id) and status == ^arg(:status))
      prepare build(sort: [inserted_at: :asc, id: :asc])
    end
  end

  policies do
    # Managing memberships is a platform-operator task for now — admins only.
    # Except queueing a registration (#2251), which is the registration's own
    # system write and no person's: the bypass does not grant it, so the
    # system-only policy below decides it for an admin too.
    bypass KilnCMS.Accounts.Checks.PlatformAdmin do
      forbid_if action(:queue_registration)
      # Nor the same write on an open site, nor the row a last removal
      # leaves (ADR 0118): both are system writes.
      forbid_if action(:register_member)
      forbid_if action(:keep_removed)
      # Erasure's own write (#2774), which no person makes: the erasure and
      # its backfill call it `authorize?: false`.
      forbid_if action(:erase)
      # The registration expiry's own write (#2515), which no person makes:
      # `Registrations.ExpiryWorker` only, as the `:registration_expiry` system actor
      # (`Registrations.system/0`).
      forbid_if action(:expire_registration)
      # Putting an expired registration back in the queue (#2515) is the
      # applicant's, or the system's on their confirmation: an admin approves
      # instead.
      forbid_if action(:requeue_expired_registration)
      authorize_if always()
    end

    # The hourly `expire_role_grants` trigger runs with no actor. Unconditional —
    # not scoped to `action(:expire_role_grant)` — because AshOban's scheduler
    # first *reads* the rows to sweep, and a write-scoped grant never matched that
    # read: the self-only read policy below filtered it to nothing, so the sweep
    # silently never ran. Mirrors `KilnCMS.Accounts.Token`.
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # Each policy below names its actions rather than an `action_type`, so the
    # registration actions (#2251) are decided by their own policies alone: Ash
    # ANDs every policy that applies, and the blanket write refusal or the
    # self-only read would otherwise refuse (or filter to nothing) a site admin
    # deciding a registration. An action no policy names is refused outright.

    # A user may read their own memberships (to populate their org switcher).
    # And, while the console shares an origin, a platform admin reads the
    # request's own org's rows (ADR 0093, `Checks.PlatformAdminOnRequestOrg`).
    policy action([:read, :for_user, :for_org]) do
      authorize_if expr(user_id == ^actor(:id))
      authorize_if KilnCMS.Accounts.Checks.PlatformAdminOnRequestOrg
    end

    # Creating/changing/removing memberships is admin-only (the bypass above).
    # `:erase` is refused to everyone, the platform admin included (above).
    policy action([
             :create,
             :update,
             :change_audiences,
             :destroy,
             :grant_temporary_role,
             :revoke_temporary_role,
             :expire_role_grant,
             :erase
           ]) do
      forbid_if always()
    end

    # The registration's own write — system code only, from
    # `Changes.QueueRegistration` and `SiteSso.Admission`.
    policy action(:queue_registration) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :registrations, action: :queue_registration}
    end

    # The same write on a site that needs no approval, and the row a last
    # removal leaves (ADR 0118) — system code only.
    policy action(:register_member) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :registrations, action: :register_member}
    end

    policy action(:keep_removed) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :registrations, action: :keep_removed}
    end

    # Honouring an invitation over a registration (#2514) — system code only,
    # from `Invitations.grant_membership/4`. A platform admin's direct add
    # passes the bypass above (a temporary one is refused by
    # `StandingAdminOnly`); a site admin decides registrations under
    # Registrations instead.
    policy action(:approve_registration_by_invitation) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :invitations, action: :approve_registration_by_invitation}
    end

    # Raising a membership to an accepted invitation's tier (#2452) — system
    # code only, from `Invitations.grant_membership/4`. A platform admin passes
    # the bypass above, as for every membership write; `:update` already lets
    # them set any tier.
    policy action(:raise_role_by_invitation) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :invitations, action: :raise_role_by_invitation}
    end

    # Listing and deciding registrations: an admin of the org the row (or, for
    # the queue, the argument) names — never the request's host, so another
    # site's admin is refused whichever host they ask from. A temporary platform
    # admin passes the bypass and is refused by `StandingAdminOnly` below.
    #
    # And the registration expiry (#2515), which lists one site's waiting rows
    # to turn the unconfirmed ones away, with no admin to read them as.
    policy action(:registration_queue) do
      authorize_if KilnCMS.Accounts.Checks.AdminOfMembershipOrg

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :registration_expiry, action: :registration_queue}
    end

    # The registration expiry's write (#2515) — system code only, from
    # `Registrations.ExpiryWorker`. No person, the platform admin included
    # (the bypass forbids it above).
    policy action(:expire_registration) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :registration_expiry, action: :expire_registration}
    end

    # Putting a registration the expiry turned away back in the queue
    # (#2515): the system, on the applicant's confirmation
    # (`Changes.AnnouncePendingRegistration`), or the applicant themselves on
    # their own row, from `/account`. No admin, the platform admin included
    # (the bypass forbids it above): an admin approves the row instead.
    policy action(:requeue_expired_registration) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :registration_expiry, action: :requeue_expired_registration}

      authorize_if expr(user_id == ^actor(:id))
    end

    # Deciding takes a STANDING admin of the row's org (#2515): an admin by a
    # temporary membership grant may read the queue above but not decide it,
    # as `StandingAdminOnly` refuses a temporary platform admin.
    policy action([:approve_registration, :reject_registration]) do
      authorize_if {KilnCMS.Accounts.Checks.AdminOfMembershipOrg, standing?: true}
    end
  end

  changes do
    # Every membership create takes the account's row first (#2514): an
    # erasure of a rejected registration then cannot miss a membership being
    # created elsewhere, and a create reaching an erased account is refused.
    # Resource-wide, so a create path added later cannot forget it.
    change KilnCMS.Accounts.Changes.LockAccount, on: [:create]
  end

  validations do
    # None of these runs on `:erase` (#2774): it writes no column they check,
    # and a stored value an earlier release let through (a malformed grant
    # map, a role since moved) must not fail a GDPR erasure or the staging
    # scrub. Excluding it also leaves `:erase` atomic: one UPDATE.

    # A malformed grant map must fail on the admin's write, not crash the
    # editor's next save (see the validation module).
    validate KilnCMS.Accounts.Validations.FieldGrantsShape,
      on: [:create, :update],
      where: [negate(action_is(:erase))]

    validate {KilnCMS.Accounts.Validations.FieldGrantsShape, attribute: :field_read_grants},
      on: [:create, :update],
      where: [negate(action_is(:erase))]

    validate KilnCMS.Accounts.Validations.ReadGrantsPrivate,
      on: [:create, :update],
      where: [negate(action_is(:erase))]

    # A client-supplied role_id must reference a role of THIS org.
    validate KilnCMS.Accounts.Validations.RoleBelongsToOrg,
      on: [:create, :update],
      where: [negate(action_is(:erase))]

    # A temporary platform admin must not confer a site tier — on anyone, itself
    # included — that would outlast the grant that let it act. Covers create,
    # `:update` and `:grant_temporary_role`; the actorless sweep and billing sync
    # pass. See the validation module.
    #
    # Nor on `:expire_registration` (#2515): system-only, so no person reaches
    # it, and it confers no tier (it only rejects). Nor on
    # `:requeue_expired_registration`: the system's or the applicant's own,
    # never an admin's, and it confers no tier either (the row waits again).
    validate KilnCMS.Accounts.Validations.StandingAdminOnly,
      on: [:create, :update],
      where: [
        negate(
          action_is([
            :erase,
            :approve_registration,
            :reject_registration,
            :expire_registration,
            :requeue_expired_registration
          ])
        )
      ]

    # Deciding a registration (#2515): the same refusal, except for an actor
    # who is a standing admin of the row's site, whom the `standing?: true`
    # policy admits whatever temporary platform grant they also hold.
    validate {KilnCMS.Accounts.Validations.StandingAdminOnly, site_admin_passes?: true},
      on: [:update],
      where: [action_is([:approve_registration, :reject_registration])]
  end

  attributes do
    uuid_primary_key :id

    # The per-org authoring role (mirrors `User.role`). Least-privileged default.
    # A `KnownAtom` (#3508), as `granted_role`, `audiences` and `status` below
    # are: a value a newer release wrote loads, and grants nothing
    # (`KilnCMS.Accounts.RoleGrant.tier/1`, `KilnCMS.Accounts.Scoping`).
    attribute :role, KilnCMS.Types.KnownAtom do
      constraints one_of: [:admin, :editor, :viewer]
      default :viewer
      allow_nil? false
      public? true
    end

    # A time-boxed elevation above the standing tier above — the per-site twin of
    # `User.granted_role`. Same modelling and same reasons: `role` keeps the
    # standing tier, `KilnCMS.Accounts.Scoping.effective_tier/2` applies this one
    # while it is live, and expiry is a comparison rather than a scheduled write.
    # See KilnCMS.Accounts.RoleGrant.
    attribute :granted_role, KilnCMS.Types.KnownAtom do
      constraints one_of: [:admin, :editor, :viewer]
      public? false
    end

    attribute :granted_role_expires_at, :utc_datetime_usec do
      public? false
    end

    # The per-org read axis (mirrors `User.audiences` — see KilnCMS.CMS.Audiences).
    attribute :audiences, {:array, KilnCMS.Types.KnownAtom} do
      constraints items: [one_of: KilnCMS.CMS.Audiences.all()]
      default []
      allow_nil? false
      public? false
    end

    # The per-org authoring scope (mirrors `User.editable_types`, #332). Empty
    # means no restriction.
    attribute :editable_types, {:array, :string} do
      default []
      allow_nil? false
      public? false
    end

    # The per-org editorial read scope (mirrors `User.readable_types`, #332
    # phase 2). Empty means no restriction. A non-empty value here wins over
    # the user column for this org (see KilnCMS.Accounts.Scoping).
    attribute :readable_types, {:array, :string} do
      default []
      allow_nil? false
      public? false
    end

    # The per-org per-field write grants (mirrors `User.field_grants`, #332
    # slice 3). Empty means no restriction; a non-empty map wins wholesale
    # over the user column for this org (see KilnCMS.Accounts.Scoping).
    attribute :field_grants, :map do
      default %{}
      allow_nil? false
      public? false
    end

    # Per-custom-field READ restrictions (#2281): content-type name → the
    # private custom fields (`custom_fields.<name>`, or the bare
    # `custom_fields`) the editor may see. No entry for a type = unrestricted;
    # `[]` hides every private field. Resolved like `field_grants`
    # (KilnCMS.Accounts.Scoping.field_read_grant/3).
    attribute :field_read_grants, :map do
      default %{}
      allow_nil? false
      public? false
    end

    # Whether this row grants anything (#2251). `:active` is every membership
    # that predates registration approval and every one written since by any
    # path but a queued registration; `:pending` awaits a site admin; `:rejected`
    # was turned away and is kept. `KilnCMS.Accounts.Scoping` treats a row that is
    # not `:active` as no tier, no audiences and no scope on its site. That
    # includes a status this release does not know (#3508).
    attribute :status, KilnCMS.Types.KnownAtom do
      constraints one_of: [:active, :pending, :rejected]
      default :active
      allow_nil? false
      public? true
    end

    # When a registration was approved or rejected; nil for every other row.
    attribute :decided_at, :utc_datetime_usec do
      public? true
    end

    # When the site's expiry turned this registration away (#2515,
    # `:expire_registration`); nil on every other row. Set only on a
    # `:rejected` row, with `decided_at`, and cleared by any later decision on
    # it (an approval, or `:requeue_expired_registration` putting it back in
    # the queue once the applicant confirms). It tells a rejection by the
    # expiry, which a confirmation may undo, from an admin's, which nothing
    # undoes but an admin. Private to the queue: not on any API.
    attribute :expired_at, :utc_datetime_usec do
      public? false
    end

    # Whether this row's registration created the account (#2514): true for a
    # password sign-up here and for an account a site's own single sign-on
    # provisioned, queued or not; false for every other row, including
    # every row written before the column existed.
    attribute :created_account, :boolean do
      default false
      allow_nil? false
      public? true
    end

    # Whether this active row is a self-registration no admin has decided
    # anything about (ADR 0118): set by `:register_member`, cleared by an edit
    # of the tier or scopes, a temporary tier or an accepted invitation. While
    # it is set, a site admin's invitation may raise the row, as it would have
    # created one; afterwards only a platform admin's may (#2451), so a site
    # admin's link never undoes a platform admin's decision. False on every
    # row written before the column existed.
    attribute :self_registered, :boolean do
      default false
      allow_nil? false
      public? false
    end

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      allow_nil? false
      attribute_writable? true
    end

    belongs_to :user, KilnCMS.Accounts.User do
      allow_nil? false
      attribute_writable? true
    end

    # The optional custom role (#332 slice 4) — a named bundle of the three
    # grant axes. Named `custom_role` because `:role` is the capability-tier
    # atom attribute above; nil = no bundle (the built-in behavior).
    belongs_to :custom_role, KilnCMS.Accounts.Role do
      source_attribute :role_id
      attribute_writable? true
      public? false
    end
  end

  identities do
    # One membership row per (user, org).
    identity :unique_membership, [:user_id, :organization_id]
  end
end
