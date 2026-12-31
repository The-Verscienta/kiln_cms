defmodule KilnCMS.Accounts do
  @moduledoc """
  The Accounts domain — authentication and identity (`User`, `Token`).

  Authentication is handled by AshAuthentication (password strategy). The
  `User.role` attribute (`:admin`/`:editor`/`:viewer`) drives RBAC across the
  CMS domain.
  """
  use Ash.Domain,
    otp_app: :kiln_cms

  require Ash.Query
  require Logger

  resources do
    resource KilnCMS.Accounts.Token do
      # The actions on this resource that are ours rather than
      # AshAuthentication's — see `:spend_jti` (#743) and the hold pair (#742).
      # All three are `forbid_if always()`, so these names buy a caller nothing
      # without the `authorize?: false` only `KilnCMS.Accounts.PendingSignIn`
      # passes.
      define :spend_pending_sign_in, action: :spend_jti
      define :hold_first_factor_token, action: :hold_for_second_factor
      define :release_first_factor_token, action: :release_second_factor_hold

      # The by-purpose lookup those two need has no name here: `PendingSignIn`
      # finds the row through `AshAuthentication.TokenResource.Actions.get_token/3`,
      # which `KilnCMSWeb.BearerAuth` already uses for the same question.
      #
      # This one is different and does need a name, because `:get_token` filters
      # `expires_at > now()` and therefore cannot answer "is there a row for this
      # jti *at all*" — which tells a failed release (a row that is there but
      # not held) apart from a token the store no longer holds, which ends the
      # exchange. No policy matches `:read` on this resource, so the name buys
      # a caller nothing.
      define :get_stored_token_by_jti, action: :read, get_by: [:jti]

      # The settings page's session list (#1823) — the actor's own sessions
      # only, by the `OwnsToken` policy. Pass `actor: user`. Revoking takes a
      # query (a bulk update), so one call can sign out several rows; prefer
      # `KilnCMS.Accounts.Sessions`, which also drops the live sockets.
      define :list_own_sessions, action: :own_sessions
      define :get_own_session, action: :own_sessions, get_by: [:jti]
      define :list_own_tokens, action: :own_tokens
      define :revoke_own_sessions, action: :revoke_own_session
      # System bookkeeping (`forbid_if always()`); `KilnCMS.Accounts.Sessions`
      # passes `authorize?: false`.
      define :record_session_sign_in, action: :record_sign_in
      define :record_session_use, action: :record_session_use
      define :bind_sessions_to_site, action: :bind_session_to_site
      # The idle timeout and "sign out everyone" (#2246), system bookkeeping
      # likewise: `KilnCMS.Accounts.IdleTimeout` and `KilnCMS.Accounts.Sessions`
      # pass `authorize?: false`. The writes take a query (bulk updates).
      define :get_session_activity, action: :session_activity, args: [:jti]
      define :expire_idle_sessions, action: :expire_idle_session
      define :revoke_stale_sessions, action: :revoke_stale_session
      define :lock_org_sessions, action: :lock_org_sessions
      define :revoke_org_sessions, action: :revoke_org_session
      # "Sign out everyone on every site" (#2491), system bookkeeping likewise:
      # `KilnCMS.Accounts.Sessions.revoke_everywhere/1` passes
      # `authorize?: false` after `InstanceSessions` authorized the caller.
      define :lock_all_sessions, action: :lock_all_sessions
      define :revoke_all_sessions, action: :revoke_all_sessions
    end

    # "Sign out everyone on every site" (#2491): platform admins only, by
    # policy, confirmed with `KilnCMS.Accounts.SignOutEveryone.phrase/0`.
    # Pass `actor:`. No data layer and no tenant.
    resource KilnCMS.Accounts.InstanceSessions do
      define :sign_out_everyone_on_every_site, action: :sign_out_everyone
    end

    # External IdP links for OIDC SSO (#331) — managed by AshAuthentication.
    # The two below are an unconfirmed account's takeover's (#2453, #2594), as
    # `SystemActor.new(:account_takeover)` only.
    resource KilnCMS.Accounts.UserIdentity do
      define :list_user_identities_for_takeover, action: :for_user, args: [:user_id]
      define :forget_user_identity_on_takeover, action: :forget_on_takeover
    end

    # WebAuthn credentials (#331 passkeys) — written only by the verified
    # ceremony (KilnCMS.Accounts.WebAuthn); self-managed from /editor/settings.
    resource KilnCMS.Accounts.Passkey do
      define :list_passkeys, action: :for_user, args: [:user_id]
      define :get_passkey, action: :read, get_by: [:id]
      define :get_passkey_by_credential_id, action: :read, get_by: [:credential_id]
      define :remove_passkey, action: :destroy
      # An unconfirmed account's takeover (#2453, #2594), as `SystemActor.new(:account_takeover)`.
      define :forget_passkey_on_takeover, action: :forget_on_takeover
      # An admin's second-factor reset (#2536), as `SystemActor.new(:second_factor_reset)`.
      define :forget_passkey_on_second_factor_reset, action: :forget_on_second_factor_reset
      # Ceremony-only writes (KilnCMS.Accounts.WebAuthn, `authorize?: false`
      # after Wax verification).
      define :register_passkey_credential, action: :register
      define :bump_passkey_usage, action: :bump_usage
    end

    # Web Push subscriptions (#628) — one row per browser per account.
    # `subscribe` runs as the device's own user; `for_users` is the sender's
    # read, as `KilnCMS.Push.system/0` (#1659).
    resource KilnCMS.Accounts.PushSubscription do
      define :list_push_subscriptions, action: :for_user, args: [:user_id]
      define :get_push_subscription, action: :read, get_by: [:id]
      define :touch_push_subscription, action: :touch_delivered
      define :push_subscriptions_for, action: :for_users, args: [:user_ids]

      define :push_subscriptions_bound_to_key,
        action: :bound_to_key,
        args: [:org_id, :vapid_public_key]

      define :subscribe_to_push, action: :subscribe
      define :remove_push_subscription, action: :destroy
      # An unconfirmed account's takeover (#2453, #2594), as `SystemActor.new(:account_takeover)`.
      define :forget_push_subscription_on_takeover, action: :forget_on_takeover
    end

    # The tenant registry (epic #336) + the user↔org membership join. The org is
    # not itself multitenant — it *is* the tenant list every scoped resource is
    # partitioned by.
    resource KilnCMS.Accounts.Organization do
      define :list_organizations, action: :read
      define :get_organization, action: :read, get_by: [:id]
      define :get_organization_by_slug, action: :by_slug, args: [:slug]
      define :get_organization_by_domain, action: :by_custom_domain, args: [:custom_domain]
      define :create_organization, action: :create
      define :update_organization, action: :update
    end

    resource KilnCMS.Accounts.OrgMembership do
      define :list_org_memberships, action: :read
      define :list_memberships_for_user, action: :for_user, args: [:user_id]
      define :list_memberships_for_org, action: :for_org, args: [:organization_id]

      # The policy checks' membership lookup (KilnCMS.Accounts.Scoping): one
      # (user, org) row, read with `authorize?: false` by the checks themselves.
      define :get_org_membership, action: :read, get_by: [:user_id, :organization_id]
      define :update_org_membership, action: :update
      define :create_org_membership, action: :create
      define :remove_org_membership, action: :destroy

      # Add and remove audiences on the row as it stands, under its lock
      # (#3394): the console's audiences save and billing's recompute.
      define :change_membership_audiences, action: :change_audiences

      # Time-boxed per-site tiers (KilnCMS.Accounts.RoleGrant). Pass both fields
      # to grant, both blank to revoke early; `expire_membership_role_grant` is
      # the hourly sweep's write and takes no input.
      define :grant_membership_temporary_role, action: :grant_temporary_role
      define :expire_membership_role_grant, action: :expire_role_grant
      # End a site grant early; the one form of it allowed while the console
      # shares an origin (`KilnCMS.Accounts.ConsoleOrigin`).
      define :revoke_membership_temporary_role, action: :revoke_temporary_role

      # Erasure's write (#2774), system-only: see `Changes.AnonymizeUser`.
      define :erase_org_membership, action: :erase

      # Registration approval (#2251) — see `KilnCMS.Accounts.Registrations`.
      # `queue_registration` is system-only (`Changes.QueueRegistration`); the
      # queue and the two decisions are an admin of the membership's own org.
      define :queue_registration, action: :queue_registration

      # The same write on a site that needs no approval, and the row a last
      # removal leaves (ADR 0118): both system-only.
      define :register_member, action: :register_member
      define :keep_removed_membership, action: :keep_removed
      define :approve_registration, action: :approve_registration
      define :reject_registration, action: :reject_registration

      # The registration expiry (#2515), system-only: `Registrations.ExpiryWorker`.
      define :expire_registration, action: :expire_registration

      # An expired registration back in the queue (#2515): the system on the
      # applicant's confirmation, or the applicant from `/account`.
      define :requeue_expired_registration, action: :requeue_expired_registration

      # An invitation honoured over a registration (#2514): system-only from
      # `Invitations.grant_membership/4`, or a platform admin's direct add.
      define :approve_registration_by_invitation, action: :approve_registration_by_invitation

      # An accepted invitation raising a lower membership on its site (#2452):
      # system-only, from `Invitations.grant_membership/4`.
      define :raise_membership_role_by_invitation, action: :raise_role_by_invitation

      define :list_registration_queue,
        action: :registration_queue,
        args: [:organization_id, {:optional, :status}]
    end

    # Site invitations by email (#2135) — see `KilnCMS.Accounts.Invitations`.
    # Inviting, resending, revoking and listing are platform-admin actions: pass
    # `actor: admin`. The Team page goes through `add_or_invite_member`, which
    # adds an address that already has a confirmed account and invites any
    # other.
    resource KilnCMS.Accounts.Invitation do
      define :add_or_invite_member, action: :add_or_invite
      define :invite_to_org, action: :invite
      define :resend_invitation, action: :resend
      define :revoke_invitation, action: :revoke
      define :list_invitations_for_org, action: :for_org, args: [:organization_id]
      define :list_invitations, action: :read
      # System-only (`forbid_if always()` above the admin bypass): the accept
      # page passes `authorize?: false`, holding the emailed token.
      define :get_invitation_by_token, action: :by_token, args: [:token]
      # System-only too: single sign-on for an address with no account
      # (#2450), with `authorize?: false` once the provider verified it.
      define :list_live_invitations_for_address, action: :live_for_address, args: [:email]

      define :get_live_invitation_for_address,
        action: :live_for_address,
        args: [:organization_id, :email],
        get?: true

      define :accept_invitation_for_existing_account, action: :accept_existing, args: [:token]
      define :consume_invitation, action: :consume
      # A membership change superseding an invitation (#2452): system-only,
      # from `Changes.RetirePendingInvitation`.
      define :retire_invitation, action: :retire
      # The daily sweep's write (AshOban trigger on the resource).
      define :prune_expired_invitations, action: :prune_expired
    end

    # Custom roles (#332 slice 4) — named bundles of the grant axes, assigned
    # to memberships via `role_id`. Admin-managed from /editor/team.
    resource KilnCMS.Accounts.Role do
      define :list_roles_for_org, action: :for_org, args: [:organization_id]
      define :get_role, action: :read, get_by: [:id]
      define :list_roles, action: :read
      define :create_role, action: :create
      define :update_role, action: :update
      define :destroy_role, action: :destroy
    end

    # API keys for third-party / headless access (admin-managed). Pass
    # `actor: admin` — the resource policies restrict management to admins.
    # `access` defaults to :read; pass it in the params map for an authoring
    # (MCP/LLM) key: `mint_api_key(id, name, at, %{access: :read_write}, ...)`.
    # (Not a positional arg: an optional arg followed by the opts keyword list
    # is ambiguous at the call site.)
    resource KilnCMS.Accounts.ApiKey do
      define :mint_api_key, action: :create, args: [:user_id, :name, :expires_at]
      define :list_api_keys, action: :for_user, args: [:user_id]
      define :list_all_api_keys, action: :read
      define :get_api_key, action: :read, get_by: [:id]
      define :revoke_api_key, action: :revoke
      # A `:draft_write` key exchanging itself for a fresh one: pass the actor
      # the key authenticated as (`actor_from_api_key/1`). Takes no input.
      define :rotate_api_key, action: :rotate
      define :retire_rotated_api_key, action: :retire_rotated
      define :list_live_api_keys_in_lineage, action: :live_in_lineage, args: [:lineage_id]
      # Bookkeeping (#2523), `authorize?: false` from `KilnCMS.Accounts.ApiKeyUse` only.
      define :touch_api_key_last_used, action: :touch_last_used
    end

    # The `Idempotency-Key` ledger (`KilnCMSWeb.Plugs.Idempotency`). Every
    # caller is that plug, as a system component — the resource forbids
    # everything else — but the interfaces exist because every domain action
    # gets one.
    resource KilnCMS.Accounts.IdempotentRequest do
      define :claim_idempotent_request, action: :claim
      define :lookup_idempotent_request, action: :lookup, args: [:scope, :key]
      define :reclaim_idempotent_request, action: :reclaim
      define :complete_idempotent_request, action: :complete
      define :destroy_idempotent_request, action: :destroy
      define :release_idempotent_request, action: :release
    end

    # The shared auth budgets' counter table (#1619). Charged by
    # `KilnCMS.Accounts.ThrottleStore` in raw SQL — see its moduledoc — so the
    # only actions are the forbidden read and the system-only prune.
    resource KilnCMS.Accounts.ThrottleCounter do
      define :list_throttle_counters, action: :read
      define :prune_throttle_counters, action: :prune
    end

    resource KilnCMS.Accounts.User do
      define :list_users, action: :read
      define :get_user, action: :read, get_by: [:id]
      define :get_user_by_email, action: :get_by_email, args: [:email]
      define :get_unheld_user_by_email, action: :get_unheld_by_email, args: [:email]
      # The columns a known-device stamp is computed from
      # (`KilnCMS.Accounts.KnownDevice`); `nil` for an account that is gone.
      # As `KilnCMS.SystemActor.new(:known_device)` only.
      define :known_device_stamp,
        action: :known_device_stamp,
        args: [:id],
        not_found_error?: false

      # Accounts left on the `User.audiences` fallback 1.0 removed (#1543) — the
      # post-deploy safety net and the `mix kiln.deprecations` report;
      # system-only, pass `authorize?: false`.
      define :list_legacy_audience_accounts, action: :legacy_audience_accounts
      define :list_removed_audience_accounts, action: :removed_audience_accounts
      # Accounts whose account-wide audiences may sit on no site membership —
      # the `mix kiln.deprecations` report; system-only, pass `authorize?: false`.
      define :list_account_wide_audience_accounts, action: :account_wide_audience_accounts
      # Accounts held after a database restore (`KilnCMS.Accounts.RestoreHold`),
      # waiting for approval — platform admins only; pass `actor:`. Keyset-paged
      # and countable: `page: [limit: 1, count: true]` for the count alone.
      define :list_restore_held_accounts, action: :restore_held_accounts
      define :update_notification_prefs, action: :update_notification_prefs
      # The display name (the public byline) — self, or an admin; pass `actor:`.
      define :update_profile, action: :update_profile
      # The console sidebar preset — self only; pass `actor: user`.
      define :set_nav_preset, action: :set_nav_preset, args: [:nav_preset]
      # The content list's status marks — self only; pass `actor: user`.
      define :set_status_marks, action: :set_status_marks, args: [:status_marks]

      define :set_content_list_columns,
        action: :set_content_list_columns,
        args: [:org_id, :type, :names]

      # Self-service password change — pass `actor: user` (self). The settings
      # page drives it through an AshPhoenix form.
      define :change_password, action: :change_password

      # Two-factor (TOTP) self-service (issue #331) — pass `actor: user` (self).
      define :setup_totp, action: :setup_totp
      define :confirm_totp, action: :confirm_totp
      define :disable_totp, action: :disable_totp
      define :regenerate_totp_recovery_codes, action: :regenerate_totp_recovery_codes
      define :consume_totp_recovery_code, action: :consume_totp_recovery_code
      # Passkey sign-in completion (#331) — system-only (`authorize?: false`
      # from the ceremony after Wax verification; see the action + preparation).
      define :complete_passkey_sign_in, action: :sign_in_with_passkey, args: [:user_id]
      # The remember-me cookie's sign-in, as `AshAuthentication.Plug` runs it:
      # system-only, the cookie's token is the credential.
      define :sign_in_with_remember_me, action: :sign_in_with_remember_me, args: [:token]
      # A site's own identity provider (#1561) — both system-only
      # (`authorize?: false` from `KilnCMS.Accounts.SiteSso.Admission`, after
      # the ID token, the verified domain and the cross-site rule all passed).
      define :complete_site_sso_sign_in, action: :sign_in_with_site_sso, args: [:user_id]
      define :register_with_site_sso, action: :register_with_site_sso
      # Accepting a site invitation (#2135) — both system-only
      # (`authorize?: false` from `KilnCMSWeb.InviteLive`; the token is the
      # credential): a new account, or a new password over an unconfirmed one.
      define :register_with_invitation, action: :register_with_invitation

      define :accept_invitation_with_password, action: :accept_invitation_with_password
      # A magic-link sign-in to an unconfirmed account takes it over for the
      # address's owner (#2594) — system-only (`authorize?: false` from
      # `Preparations.ClaimUnconfirmedAccount`; the link is the credential).
      define :take_over_by_magic_link, action: :take_over_by_magic_link
      define :take_over_by_sso, action: :take_over_by_sso
      # The emailed link that lifts a sign-in pause (#2250) — both system-only
      # (`authorize?: false` from `KilnCMSWeb.SignInUnlockController`, with the
      # request host's org in `context:`; an actor-carrying call is refused).
      define :request_sign_in_unlock, action: :request_sign_in_unlock, args: [:email]
      define :redeem_sign_in_unlock, action: :redeem_sign_in_unlock, args: [:token]
      # Admin-only: assign role + consumer audiences; pass `actor: admin`.
      define :manage_user_access, action: :manage_access
      # Time-boxed elevation above the standing role (KilnCMS.Accounts.RoleGrant).
      # Pass both grant fields to grant, both blank to revoke early.
      define :grant_user_temporary_role, action: :grant_temporary_role
      # The hourly expiry sweep's write; takes no input. Authorization never waits
      # for it — see KilnCMS.Accounts.RoleGrant.
      define :expire_user_role_grant, action: :expire_role_grant
      # End a grant early; the one form of it allowed while the console shares
      # an origin (`KilnCMS.Accounts.ConsoleOrigin`).
      define :revoke_user_temporary_role, action: :revoke_temporary_role
      # Email a named account a password-reset link, on an operator's behalf
      # (admin-only). Answers `{:ok, :sent}` or a named error — unlike the
      # anonymous `:request_password_reset_token`, which cannot.
      define :send_user_password_reset, action: :send_password_reset, args: [:user_id]
      # Lift a named account's sign-in pause (#2511) — standing platform admin
      # only, for a member of the site in `context:`. `{:ok, :lifted}` or
      # `{:ok, :not_paused}`; see KilnCMS.Accounts.AdminSignInUnlock.
      define :lift_user_sign_in_pause, action: :lift_sign_in_pause, args: [:user_id]
      # Let an account held after a restore back in and email it a link to set
      # a new password (standing platform admin only; pass `actor:`). The
      # record's `:mail` metadata says whether the mail went.
      define :approve_restore_hold, action: :approve_restore_hold
      # Reset another person's two-step sign-in when they have lost every
      # factor (#2536): authenticator app, recovery codes and passkeys gone,
      # every session ended. Standing platform admin only, for a live member of
      # the site in `context:`, never their own account; the admin proves their
      # own second factor (a fresh `:second_factor_verified_at` in `context:`,
      # or `%{code: ...}`). See KilnCMS.Accounts.Changes.ResetSecondFactor.
      define :reset_second_factor, action: :reset_second_factor
      # The same reset done on the server (#3844), the only way to reset a
      # platform admin's: `KilnCMS.Release.reset_second_factor/2` runs it as
      # `SystemActor.new(:release_second_factor_reset)`, which nothing else
      # holds, and no person (a platform admin included) may run it. Records
      # the events with `via: "release"`, mails the owner and tells every
      # platform admin. See KilnCMS.Accounts.Changes.ResetSecondFactor.
      define :reset_second_factor_from_server, action: :reset_second_factor_from_server
      # Revoke every stored token for an account (AshAuthentication's
      # `log_out_everywhere` add-on). Signs the account out of every browser on
      # its next request; pair it with `KilnCMS.Accounts.SessionEviction.evict/2`
      # to drop the sockets that are already connected.
      define :log_out_user_everywhere, action: :log_out_everywhere, args: [:user]
      # System-only (`authorize?: false`) — called by KilnCMS.Billing.Entitlements,
      # the declarative recompute. An actor-carrying call is refused by the change
      # module, since the admin policy bypass would defeat a `forbid_if` alone.
      define :sync_billing_audiences, action: :sync_billing_audiences
      # GDPR Art. 17 erasure (#212) — admin-only; pass `actor: admin`.
      define :anonymize_user, action: :anonymize
    end
  end

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor the accounts domain's own system reads run as (#1402, #1659): the
  tenant list behind every all-orgs sweep (`list_org_ids/0`), the default-org
  fallback (`default_org/0`) and the paid-membership half of a data-subject
  export (`export_user_data/2`).

  A `KilnCMS.SystemActor` labelled `:accounts`, admitted by name on
  `Accounts.Organization` for the plain `read` only and already admitted on
  `Billing.Membership`'s reads (see `docs/policy-matrix.md`, "The system
  actor"), rather than `authorize?: false`, which would skip every policy on
  them.

  The pre-auth flows (sign-in, second factor, passkeys, SSO, the `/setup`
  wizard) keep their justified bypass: there is no actor yet, and a grant over
  `Accounts.User` or `Accounts.Token` to every system caller would be wider than
  any one of those call sites.
  """
  @spec system() :: KilnCMS.SystemActor.t() | term()
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:accounts)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process, so a test can take the grant away and prove the migrated reads
  # fail CLOSED (raise or `:error`) rather than filtering to `[]` or `nil`,
  # which is how a refused read answers. Process-local, and nothing on a
  # request path calls it; code that could call it could equally pass any
  # actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  @doc """
  The id of the default organization (epic #336).

  The fixed sentinel every existing/tenant-less row belongs to: seeded by the
  backfill migration and stamped as the `org_id` default whenever a scoped
  resource is created without a tenant (non-strict `global?: true` rollout). A
  compile-time constant — no per-write database lookup.
  """
  @spec default_org_id() :: Ash.UUID.t()
  def default_org_id, do: KilnCMS.Accounts.Organization.default_id()

  @doc """
  The org id behind an `Organization` struct, a bare id, or `nil` (#527).

  Ash's `tenant:` accepts all three, so a request's org is passed around as any
  of them; the functions that take an id and not a tenant need it narrowed. Ten
  private copies of this had grown across the console and the core, and they
  disagreed on `nil` — some raised, some fell back to the sole org, one had no
  `is_binary` guard at all.

  `nil` resolves to `default_org_id/0`, the same fallback every tenant-less write
  already takes under the non-strict rollout, so a missing org reads as "no
  tenant" does everywhere else. Anything else raises: matching `%{id: id}`
  loosely — as several of the copies did — quietly accepts a `User`, a `Page`, or
  a socket and hands its id downstream as a tenant, where it surfaces not as an
  error but as an empty registry. Only these three shapes are an org.
  """
  @spec org_id(KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) :: Ash.UUID.t()
  def org_id(%KilnCMS.Accounts.Organization{id: id}) when is_binary(id), do: id
  def org_id(id) when is_binary(id), do: id
  def org_id(nil), do: default_org_id()

  @doc """
  Every organization id (#419 strict-tenancy prep) — the tenant list for
  cross-org iteration: AshOban scheduler scans (`KilnCMS.Accounts.ListOrgIds`)
  and deliberate all-orgs sweeps (GDPR actor erasure). System-level read, run
  as `system/0`.

  Raises when the read is refused rather than answering `[]`: every caller
  iterates the result, so an empty list would turn a lost grant into erasure,
  audit verification and every scheduled sweep silently doing nothing and
  reporting success.
  """
  @spec list_org_ids() :: [Ash.UUID.t()]
  def list_org_ids do
    list_organizations!(actor: system(), authorize_with: :error, query: [select: [:id]])
    |> Enum.map(& &1.id)
  end

  @doc """
  The default organization struct (epic #336). Loaded by id; used as the tenant
  fallback when a request's host doesn't resolve to a specific org. Returns `nil`
  only if the seed row is missing (it's created by the backfill migration), and
  `:error` on any other failure — a refused read included, so a lost grant is
  never mistaken for a missing seed row. Read as `system/0`.
  """
  @spec default_org() :: KilnCMS.Accounts.Organization.t() | nil | :error
  def default_org do
    case get_organization(default_org_id(), actor: system(), authorize_with: :error) do
      {:ok, %KilnCMS.Accounts.Organization{} = org} -> org
      {:ok, nil} -> nil
      {:error, error} -> if not_found?(error), do: nil, else: :error
      _ -> :error
    end
  end

  # Ash wraps a get_by miss in an `Invalid`/`Query` envelope whose `errors`
  # list carries the real class, so this recurses rather than matching the
  # top-level struct (same pattern as `Firing.References.not_found?/1`).
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_other), do: false

  @doc "Whether the user has completed two-factor (TOTP) enrolment (issue #331)."
  @spec totp_enabled?(KilnCMS.Accounts.User.t()) :: boolean()
  def totp_enabled?(%KilnCMS.Accounts.User{totp_confirmed_at: at}), do: not is_nil(at)

  @typedoc "Which second factors an account holds (#2247)."
  @type second_factors :: %{totp?: boolean(), passkeys: non_neg_integer()}

  @doc """
  Which second factors `user` holds (#2247): whether the authenticator app is
  enrolled, and how many passkeys are registered.

  A passkey counts because every Kiln passkey is registered and asserted with
  user verification required, so one assertion is possession and a PIN or
  biometric together. The passkeys are read as the account itself, which the
  `Passkey` read policy allows for its own rows; nothing else is loaded.
  """
  @spec second_factors(KilnCMS.Accounts.User.t()) :: second_factors()
  def second_factors(%KilnCMS.Accounts.User{} = user) do
    passkeys = list_passkeys!(user.id, actor: user, query: [select: [:id]])
    %{totp?: totp_enabled?(user), passkeys: length(passkeys)}
  end

  @doc """
  Whether `user` holds any second factor (#2247): the authenticator app or at
  least one passkey. Pass the map `second_factors/1` returned to skip the read.
  """
  @spec has_second_factor?(KilnCMS.Accounts.User.t() | second_factors()) :: boolean()
  def has_second_factor?(%KilnCMS.Accounts.User{} = user),
    do: user |> second_factors() |> has_second_factor?()

  def has_second_factor?(%{totp?: totp?, passkeys: passkeys}), do: totp? or passkeys > 0

  @doc """
  Whether mail may still go to the account `user` (an account or its id)
  names, now (#3019, #3035): `{:ok, user}` with the account as it is now,
  `{:skip, reason}` when nothing is to be sent to it, or `{:error, error}`
  when it could not be read.

  An account erased since (`:erased`), gone (`:no_account`), holding no
  address (`:no_address`) or held after a database restore (`:held`,
  `KilnCMS.Accounts.RestoreHold`) is skipped. A mail job can wait hours for a
  retry, so the workers that send account mail ask this when they run, not
  only the code that queued them. Preferences are not this function's
  business: `KilnCMS.Notifications.mail_recipient/2` adds them for the mail
  they govern.

  A held account's mail is dropped, not deferred: a restore brings back
  `oban_jobs` as they stood in the backup, so a queued mail to a held account
  (a reset link, a notice) was meant for whoever the account was then. The
  mail its approval sends (`:restore_approved`) goes after the hold is
  lifted, so it is not skipped.
  """
  @spec mail_recipient(KilnCMS.Accounts.User.t() | String.t()) ::
          {:ok, KilnCMS.Accounts.User.t()}
          | {:skip, :erased | :no_account | :no_address | :held}
          | {:error, term()}
  def mail_recipient(%KilnCMS.Accounts.User{anonymized_at: %DateTime{}}), do: {:skip, :erased}
  def mail_recipient(%KilnCMS.Accounts.User{email: nil}), do: {:skip, :no_address}

  def mail_recipient(%KilnCMS.Accounts.User{} = user) do
    if KilnCMS.Accounts.RestoreHold.held?(user), do: {:skip, :held}, else: {:ok, user}
  end

  def mail_recipient(user_id) when is_binary(user_id) do
    # authorize?: false — an `Accounts.User` read (self-only policy) of the one
    # account a mail job already names, only to decide whether it still goes:
    # a system grant would cover every account on the deployment.
    case get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, %KilnCMS.Accounts.User{} = user} -> mail_recipient(user)
      {:ok, nil} -> {:skip, :no_account}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  A JSON-serializable snapshot of a user's own data for an access/portability
  request (GDPR Art. 15/20, #212): profile fields and notification preferences,
  paid memberships, the newsletter subscriptions linked to the account
  (#2991), and its site memberships in any status, with what each grants
  (#3010) and the name of the custom role it holds (#3033). No secrets (password hash, tokens, the subscriber's confirm and
  unsubscribe tokens) are included.

  With `only_org: org_id` the three lists hold that site's rows only, for a file that a
  script on the site could read too (`KilnCMSWeb.AccountController`). Of the account it
  then says only who the person is: the rest is one value for every site, and can tell
  of another.
  """
  @spec export_user_data(KilnCMS.Accounts.User.t(), only_org: Ash.UUID.t()) :: map()
  def export_user_data(%KilnCMS.Accounts.User{} = user, opts \\ []) do
    case Keyword.fetch(opts, :only_org) do
      :error -> user_data(user, :all)
      {:ok, org_id} when is_binary(org_id) -> user |> user_data(org_id) |> without_account_wide()
    end
  end

  # Names what stays, so a field added to the export is left out until it is judged.
  defp without_account_wide(export) do
    export
    |> Map.take([:memberships, :newsletter_subscriptions, :site_memberships])
    |> Map.put(:account, Map.take(export.account, [:id, :email, :name]))
  end

  defp user_data(user, sites) do
    %{
      account: %{
        id: user.id,
        email: to_string(user.email),
        name: user.name,
        role: user.role,
        audiences: user.audiences,
        confirmed_at: user.confirmed_at,
        anonymized_at: user.anonymized_at
      },
      notification_preferences: %{
        notify_on_review_request: user.notify_on_review_request,
        notify_on_publish: user.notify_on_publish,
        notify_on_return_to_draft: user.notify_on_return_to_draft,
        notify_on_comment: user.notify_on_comment,
        notify_on_registration: user.notify_on_registration,
        notify_on_security_alert: user.notify_on_security_alert,
        notify_on_webhook_failure: user.notify_on_webhook_failure,
        notify_on_backup: export_atom(user.notify_on_backup)
      },
      # Paid memberships (#337 Phase 2). The provider ids ARE included: they are
      # identifiers a subprocessor holds about this person, so GDPR Art. 15/20
      # covers them, and having them lets the subject exercise their rights
      # against the provider directly. They are not credentials.
      memberships: membership_export(user, sites),
      newsletter_subscriptions: newsletter_export(user, sites),
      site_memberships: site_membership_export(user, sites)
    }
  end

  defp on_sites(rows, :all, _org_field), do: rows

  defp on_sites(rows, org_id, org_field),
    do: Enum.filter(rows, &(Map.get(&1, org_field) == org_id))

  # The account's site memberships (#3010), on every site and in any status:
  # a registration waiting for approval, or a rejected one kept, is data about
  # the person too. Read as the account itself, because memberships are global
  # (not tenant-scoped) and their only read grant is the member's own rows; no
  # system actor is admitted, so a system read would export nothing.
  # `authorize_with: :error`, as `membership_export/1`. The site names come
  # from the system's org read; when that fails the rows still go out, with no
  # name.
  defp site_membership_export(user, sites) do
    case list_memberships_for_user(user.id, actor: user, authorize_with: :error) do
      {:ok, memberships} ->
        memberships = on_sites(memberships, sites, :organization_id)
        names = site_names(user, memberships)
        custom_roles = custom_role_names(user, memberships)

        memberships
        |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.organization_id})
        |> Enum.map(&site_membership_entry(&1, names, custom_roles))

      {:error, error} ->
        Logger.error(
          "data-subject export could not read site memberships for #{user.id}: " <>
            Exception.message(error)
        )

        []
    end
  end

  defp site_names(_user, []), do: %{}

  defp site_names(user, memberships) do
    ids = Enum.map(memberships, & &1.organization_id)
    query = KilnCMS.Accounts.Organization |> Ash.Query.filter(id in ^ids)

    case list_organizations(
           actor: system(),
           authorize_with: :error,
           query: Ash.Query.select(query, [:id, :name])
         ) do
      {:ok, orgs} ->
        Map.new(orgs, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "data-subject export could not read the site names for #{user.id}: " <>
            Exception.message(error)
        )

        %{}
    end
  end

  # The custom roles' names, keyed by role and site (#3033). `memberships` are
  # the rows just read as the account itself, and the only source of the ids.
  # Keyed by site too, so a row that names another site's role, which
  # `Validations.RoleBelongsToOrg` refuses on write, exports no name.
  defp custom_role_names(user, memberships) do
    case memberships |> Enum.map(& &1.role_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> %{}
      ids -> read_custom_role_names(user, ids)
    end
  end

  defp read_custom_role_names(user, ids) do
    query =
      KilnCMS.Accounts.Role
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :org_id, :name])

    # authorize?: false — the names of the roles this account's own memberships
    # hold, for its own data export: `ids` come from the rows it was just
    # allowed to read, never from a caller, and only the name leaves. `Role`
    # admits platform admins alone, and a policy for the holder would open the
    # read, grants included, to every caller.
    case list_roles(authorize?: false, query: query) do
      {:ok, roles} ->
        Map.new(roles, &{{&1.id, &1.org_id}, &1.name})

      {:error, error} ->
        Logger.error(
          "data-subject export could not read the custom role names for #{user.id}: " <>
            Exception.message(error)
        )

        %{}
    end
  end

  defp site_membership_entry(membership, names, custom_roles) do
    %{
      org_id: membership.organization_id,
      site: Map.get(names, membership.organization_id),
      status: membership.status,
      role: membership.role,
      custom_role: Map.get(custom_roles, {membership.role_id, membership.organization_id}),
      granted_role: membership.granted_role,
      granted_role_expires_at: membership.granted_role_expires_at,
      audiences: membership.audiences,
      editable_types: membership.editable_types,
      readable_types: membership.readable_types,
      field_grants: membership.field_grants,
      field_read_grants: membership.field_read_grants,
      inserted_at: membership.inserted_at,
      decided_at: membership.decided_at,
      # When the site's expiry turned the registration away (#2515); nil otherwise.
      expired_at: membership.expired_at
    }
  end

  # The subscriber rows linked to the account (#2991), on every site, with the
  # names of the segments each is on. Read org by org as the newsletter's own
  # actor (`KilnCMS.Newsletter.system/0`, admitted for the plain `:read` and
  # the segment reads), because `:for_user`, the one cross-org read, is the
  # member's own. `authorize_with: :error`, as `membership_export/1`: a refusal
  # is logged, not mistaken for "no subscriptions". Only the linked rows: a
  # row added by hand at the same address was not given through the account.
  # The confirm and unsubscribe tokens are left out; they are working links,
  # not data about the person. The org list is read without raising, for the
  # same reason: one refused read must not take down the rest of the export.
  defp newsletter_export(user, :all) do
    case list_organizations(actor: system(), authorize_with: :error, query: [select: [:id]]) do
      {:ok, orgs} ->
        Enum.flat_map(orgs, &newsletter_export(user, &1.id))

      {:error, error} ->
        Logger.error(
          "data-subject export could not list sites for newsletter subscriptions of " <>
            "#{user.id}: " <> Exception.message(error)
        )

        []
    end
  end

  defp newsletter_export(user, org_id) do
    query =
      KilnCMS.Newsletter.Subscriber
      |> Ash.Query.filter(user_id == ^user.id)
      |> Ash.Query.load(:segments)

    case KilnCMS.Newsletter.list_subscribers(
           query: query,
           actor: KilnCMS.Newsletter.system(),
           authorize_with: :error,
           tenant: org_id
         ) do
      {:ok, subscribers} ->
        Enum.map(subscribers, &subscription_entry/1)

      {:error, error} ->
        Logger.error(
          "data-subject export could not read newsletter subscriptions for #{user.id} " <>
            "on org #{org_id}: " <> Exception.message(error)
        )

        []
    end
  end

  defp subscription_entry(subscriber) do
    %{
      org_id: subscriber.org_id,
      email: to_string(subscriber.email),
      name: subscriber.name,
      status: subscriber.status,
      confirmed_at: subscriber.confirmed_at,
      unsubscribed_at: subscriber.unsubscribed_at,
      subscribed_at: subscriber.inserted_at,
      segments: subscriber.segments |> Enum.map(& &1.name) |> Enum.sort()
    }
  end

  # A stored value a newer release wrote loads as an `UnknownAtom`, which has
  # no JSON form of its own: the export says the stored text.
  defp export_atom(%KilnCMS.Types.UnknownAtom{value: value}), do: value
  defp export_atom(value), do: value

  # A data-subject export is inherently cross-organization — the request arrives
  # on one host, but the person may hold memberships on several sites — so this
  # reads with `multitenancy :bypass` (the sanctioned exception) rather than the
  # request's tenant. Read as `system/0`, which `Billing.Membership` admits for
  # reads; `authorize_with: :error` so a refusal is an error that says so in
  # the log, not an empty list that reads as "no memberships".
  defp membership_export(user, sites) do
    case KilnCMS.Billing.memberships_for_export(user.id,
           actor: system(),
           authorize_with: :error
         ) do
      {:ok, memberships} ->
        memberships
        |> on_sites(sites, :org_id)
        |> Enum.map(fn membership ->
          %{
            org_id: membership.org_id,
            tier_id: membership.tier_id,
            status: membership.status,
            current_period_end: membership.current_period_end,
            cancel_at_period_end: membership.cancel_at_period_end,
            activated_at: membership.activated_at,
            canceled_at: membership.canceled_at,
            provider_customer_id: membership.provider_customer_id,
            provider_subscription_id: membership.provider_subscription_id
          }
        end)

      {:error, error} ->
        Logger.error(
          "data-subject export could not read memberships for #{user.id}: " <>
            Exception.message(error)
        )

        []
    end
  end

  @doc """
  Resolve a plaintext `kiln_…` API key to its owning user (the Ash actor), or
  `:error`. Verifies the key exactly like the HTTP `ApiKeyAuth` plug — through
  the `:sign_in_with_api_key` strategy action — so the returned actor carries the
  `using_api_key?` metadata the content policies key off. Used off the request
  cycle by the visual-editing bridge socket (#355).
  """
  @spec actor_from_api_key(String.t()) :: {:ok, KilnCMS.Accounts.User.t()} | :error
  def actor_from_api_key(key) when is_binary(key) do
    # authorize?: false — a pre-auth read — the key IS the credential being
    # verified, so there is no actor yet; AshAuthentication's sign-in
    # preparation (the same one the HTTP `ApiKeyAuth` plug runs) is the grant.
    KilnCMS.Accounts.User
    |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: key})
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %KilnCMS.Accounts.User{} = user} -> {:ok, user}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def actor_from_api_key(_), do: :error
end
