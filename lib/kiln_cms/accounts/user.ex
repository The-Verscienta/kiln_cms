defmodule KilnCMS.Accounts.User do
  @moduledoc """
  A user account. Authenticates via AshAuthentication (email + password) and
  carries the `role` attribute (`:admin`/`:editor`/`:viewer`) that the CMS
  resource policies authorize against.
  """
  use Ash.Resource,
    otp_app: :kiln_cms,
    domain: KilnCMS.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    # `SecondFactorHoldExtension` carries no DSL of its own: it is the
    # compile-time pin on the `tokens` settings below that the two-factor hold
    # (#742) depends on. See `KilnCMS.Accounts.Verifiers.SecondFactorHoldContract`.
    # `OperatorSso.Extension` has none either: it points the `:sso` strategy
    # below at `KilnCMS.Accounts.OperatorSso.Strategy` (#4002).
    extensions: [
      AshAuthentication,
      AshOban,
      KilnCMS.Accounts.SecondFactorHoldExtension,
      KilnCMS.Accounts.OperatorSso.Extension
    ]

  # The remember-me cookie's name, which is `__Host-`-prefixed exactly when the
  # session cookie is (#699). Resolved here rather than written as a literal
  # because the *read* path keys on this DSL value while the *write* path goes
  # through `KilnCMSWeb.AuthController`, and the two spelling it differently
  # would fail open — the browser would send nothing and no one would be
  # remembered. `KilnCMSWeb.SessionCookie` owns the rule for both cookies; see
  # its moduledoc for why the prefix cannot be unconditional.
  @remember_me_cookie KilnCMSWeb.SessionCookie.remember_me_key(
                        Application.compile_env(:kiln_cms, :secure_session_cookie, false)
                      )

  # What restore.sh writes into a held account's `hashed_password`
  # (`KilnCMS.Accounts.RestoreHold`), for the `restore_held?` calculation.
  @restore_held_prefix KilnCMS.Accounts.RestoreHold.prefix()

  authentication do
    add_ons do
      # NOT what revokes tokens on a password change (#734): both password
      # actions below declare `KilnCMS.Accounts.Changes.RevokeAllTokens`
      # explicitly, and that is the control. Leave `apply_on_password_change?`
      # off. Since AshAuthentication 5.0.0-rc.16 it fires, as a resource-wide
      # change whose `after_action` runs after `GenerateTokenChange`, so it
      # would revoke the session a password reset just signed its user into.
      # The add-on itself is load-bearing: it defines the `:log_out_everywhere`
      # action that change (and the admin "Sign out everywhere") runs.
      log_out_everywhere do
      end

      confirmation :confirm_new_user do
        # The action is declared below (#2594): it asks for the sign-up
        # password as well as the token. Named here, or the add-on would
        # generate its own `:confirm` and use that instead.
        confirm_action_name :confirm_new_user
        monitor_fields [:email]
        confirm_on_create? true
        confirm_on_update? false
        require_interaction? true
        confirmed_at_field :confirmed_at
        # :register_with_sso — the OIDC provider has already verified the email
        # (the register change rejects unverified claims), so no second
        # confirmation loop.
        #
        # `:sign_in_with_magic_link` is not here: magic-link registration is
        # off, so it is a read, and the add-on confirms only on a create or an
        # update (#2516). A magic-link sign-in to an unconfirmed account
        # confirms it through `:take_over_by_magic_link` instead (#2594),
        # which also forgets every credential the earlier registrant set,
        # their password included: the link proves the mailbox, not the
        # password.
        auto_confirm_actions [
          :reset_password_with_token,
          :register_with_sso,
          # A site's own identity provider (#1561) vouched for the address, and
          # the site proved by DNS that it controls the address's domain
          # (`KilnCMS.Accounts.SiteSso.Admission`).
          :register_with_site_sso,
          # A site invitation accepted (#2135): the click on the token mailed to
          # the address proved it. The update is the unconfirmed-account case,
          # which also replaces the password and revokes every token.
          :register_with_invitation,
          :accept_invitation_with_password,
          # First-run bootstrap (#1317): the operator creating the instance's
          # first admin cannot receive a confirmation mail — SMTP is one of the
          # things they have not configured yet — and the account is created
          # from credentials they just typed at the console they control.
          :bootstrap_admin
        ]

        sender KilnCMS.Accounts.User.Senders.SendNewUserConfirmationEmail
      end
    end

    tokens do
      enabled? true
      token_resource KilnCMS.Accounts.Token
      signing_secret KilnCMS.Secrets
      store_all_tokens? true
      require_token_presence_for_authentication? true
    end

    strategies do
      password :password do
        identity_field :email
        hash_provider AshAuthentication.BcryptProvider

        resettable do
          sender KilnCMS.Accounts.User.Senders.SendPasswordResetEmail
          # these configurations will be the default in a future release
          password_reset_action_name :reset_password_with_token
          request_password_reset_action_name :request_password_reset_token
        end
      end

      magic_link :magic_link do
        identity_field :email
        # Magic links sign in existing users only; new accounts are created via
        # password registration (which deliberately defaults to the :viewer
        # role). This avoids passwordless self-provisioning.
        registration_enabled? false
        # Require a click on the sign-in page (`magic_sign_in_route`) to
        # complete sign-in, so email link-scanners can't consume the one-time
        # token.
        require_interaction? true
        # An account held after a restore is not found, as an unknown address
        # is not: no link is minted or mailed. See `:get_unheld_by_email`.
        lookup_action_name :get_unheld_by_email
        sender KilnCMS.Accounts.User.Senders.SendMagicLink
      end

      # "Remember me" on the sign-in form (#699). The token is a 30-day JWT, so
      # the cookie carrying it is a stronger credential than the session cookie
      # and gets the same `__Host-` treatment — see `KilnCMSWeb.SessionCookie`
      # and the `put_remember_me_cookie/3` override in `KilnCMSWeb.AuthController`.
      remember_me :remember_me do
        cookie_name @remember_me_cookie
        token_lifetime {30, :days}
      end

      # Third-party / headless read access. A key signs in as this user, so it
      # inherits the user's read scope; the relationship below is pre-filtered to
      # non-revoked, unexpired keys. See KilnCMS.Accounts.ApiKey.
      api_key :api_key do
        api_key_relationship :valid_api_keys
        api_key_hash_attribute :api_key_hash
      end

      # Enterprise SSO via any OpenID Connect provider (#331). Compile-gated
      # like invite-only mode: off by default so the lean install shows no SSO
      # button and exposes no OAuth routes; flip `config :kiln_cms, :sso_oidc,
      # enabled: true` (+ the OIDC_* env in runtime.exs) and recompile to
      # enable. Settings resolve at request time via SsoSecrets, so
      # credentials stay out of the build. See docs/sso.md. The algorithm its
      # ID tokens must be signed with is `KilnCMS.Accounts.OperatorSso`'s.
      if Application.compile_env(:kiln_cms, [:sso_oidc, :enabled], false) do
        oidc :sso do
          client_id KilnCMS.Accounts.SsoSecrets
          client_secret KilnCMS.Accounts.SsoSecrets
          base_url KilnCMS.Accounts.SsoSecrets
          redirect_uri KilnCMS.Accounts.SsoSecrets
          # PKCE (S256), beside the `state` and `nonce` the strategy always
          # sends: an authorization code is worth nothing without the verifier
          # in this browser's session. A provider that doesn't support PKCE
          # ignores the two parameters (RFC 6749, section 3.1).
          code_verifier true
          # Stable linking by the provider's iss/sub — after the first
          # (verified-email) link, sign-in matches the stored identity, not
          # the email claim.
          identity_resource KilnCMS.Accounts.UserIdentity
          # First-time linking to an existing local account goes by the
          # provider's `email_verified` claim. Only point Kiln at an IdP that
          # reliably asserts email ownership (docs/sso.md); an unverified
          # match is rejected outright (`on_untrusted_email_match` default).
          trust_email_verified? true
        end
      end
    end
  end

  postgres do
    table "users"
    repo KilnCMS.Repo
  end

  # Field-level policies are defense-in-depth on top of the resource policies
  # above (which already restrict *which* user rows an actor can read). They
  # cap *which fields* are visible, so if user reads are ever broadened (e.g. an
  # editor picking an author), the role still isn't leaked. Non-public
  # attributes (`hashed_password`, `confirmed_at`) are never returned by reads
  # at all, so they need no field policy here.
  field_policies do
    # AshAuthentication needs every field during its own
    # sign-in/registration/reset flows.
    field_policy_bypass :*, AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Author PII (#183): the `author` relationship on CMS content is public, so
    # these fields would otherwise serialize via JSON:API `?include=author` /
    # GraphQL `author { ... }`. Restrict email, role and notification preferences
    # to admins or the user themselves, so anonymous and bearer-other API callers
    # only ever get the public byline (`id`, `name`). Internal byline/JSON-LD
    # loads run with `authorize?: false`, so they still read `name`.
    # `granted_role`/`granted_role_expires_at` are NOT listed here, and cannot be:
    # field policies only cover public fields, and those two are `public? false`
    # (access-control config, like `audiences`) so they reach no API surface at
    # all. Nothing copies them into `role` on read, so this policy is the whole
    # of what an API caller can learn about a tier.
    field_policy [
      :email,
      :role,
      :notify_on_review_request,
      :notify_on_publish,
      :notify_on_return_to_draft,
      :notify_on_comment,
      :notify_on_registration,
      :notify_on_security_alert,
      :notify_on_webhook_failure,
      :notify_on_backup,
      :nav_preset,
      :status_marks,
      :content_list_columns
    ] do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if expr(id == ^actor(:id))
      # The address is part of the known-device stamp
      # (`KilnCMS.Accounts.KnownDevice`), read by that system actor only.
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :known_device, action: :known_device_stamp}
    end

    # Everything else (id, name, timestamps) follows the resource read policy.
    field_policy :* do
      authorize_if always()
    end
  end

  # Expired temporary roles (`KilnCMS.Accounts.RoleGrant`). Authorization does not
  # wait for this — every tier decision compares the expiry with the clock — so
  # the trigger is hygiene plus the session eviction, and a missed
  # run cannot leave anyone elevated. Hourly rather than nightly for the
  # eviction's sake: a grant that ran out at 09:00 should not leave its holder's
  # open console authorized until 04:00 tomorrow.
  oban do
    triggers do
      trigger :expire_role_grants do
        action :expire_role_grant
        queue :default
        scheduler_cron "5 * * * *"
        where expr(not is_nil(granted_role) and granted_role_expires_at <= now())

        worker_module_name KilnCMS.Accounts.User.AshOban.Worker.ExpireRoleGrants
        scheduler_module_name KilnCMS.Accounts.User.AshOban.Scheduler.ExpireRoleGrants
      end
    end
  end

  actions do
    defaults [:read]

    read :get_by_subject do
      description "Get a user by the subject claim in a JWT"
      argument :subject, :string, allow_nil?: false
      get? true
      prepare AshAuthentication.Preparations.FilterBySubject

      # An account held after a restore (`KilnCMS.Accounts.RestoreHold`) is not
      # found by its tokens. A backstop: restore.sh revoked every token, and
      # each sign-in refuses a held account before it mints one. But every
      # token-borne request loads its user here (the session plug, bearer
      # auth, the sockets and their re-check, the reset and confirmation
      # links), so a token that survived anyway authenticates nothing.
      filter expr(not restore_held?)
    end

    # Accounts held after a restore, waiting for a platform admin's approval
    # (`:approve_restore_hold`). Erased accounts are left out: they never sign
    # in again, so there is nothing to approve. The accounts console lists and
    # counts these; the policy below admits platform admins only.
    read :restore_held_accounts do
      description "Accounts held after a database restore, waiting for approval."
      filter expr(restore_held? and is_nil(anonymized_at))
      pagination keyset?: true, required?: false, countable: true
      prepare build(sort: [email: :asc])
    end

    # The accounts that read gated content through the `User.audiences`
    # fallback 1.0 removed (#1543) and have not been moved onto a membership
    # yet: audiences held, and no membership anywhere. Backs the post-deploy
    # safety net (`KilnCMS.Accounts.LegacyAudiencesWorker`) and
    # `mix kiln.deprecations` — see `KilnCMS.Deprecations`. An erased account
    # is on no fallback: it reads nothing gated (`Scoping.audiences/2`), and
    # moving it would give a tombstone a membership, which the account lock
    # refuses (#3010), so the worker would fail on it every boot.
    read :legacy_audience_accounts do
      description "Accounts on the deprecated User.audiences fallback (operator report)."

      filter expr(
               is_nil(anonymized_at) and fragment("cardinality(?) > 0", audiences) and
                 not exists(org_memberships, true) and not removed_from_site?
             )

      prepare build(sort: [email: :asc])
    end

    # Accounts in the same shape that are not pre-1.0 accounts: a membership of
    # theirs was removed (its `role_revoked` event is on record) by a release
    # that left `User.audiences` behind. `migrate_legacy_audiences/0` empties
    # the column rather than carrying it onto the default site.
    read :removed_audience_accounts do
      description "Accounts removed from every site that still hold User.audiences (operator repair)."

      filter expr(
               is_nil(anonymized_at) and fragment("cardinality(?) > 0", audiences) and
                 not exists(org_memberships, true) and removed_from_site?
             )

      prepare build(sort: [email: :asc])
    end

    # Accounts that hold account-wide audiences and at least one membership:
    # the candidates for `mix kiln.deprecations`' "account-wide audiences not
    # on a site membership" check, which compares each one's `User.audiences`
    # with its active memberships (`KilnCMS.Deprecations`). Delivery and the
    # read policies take audiences from the active membership on the site only,
    # so a value held here alone grants nothing. Membership-less accounts are
    # `:legacy_audience_accounts`; erased accounts read nothing gated.
    read :account_wide_audience_accounts do
      description "Accounts with account-wide audiences and a membership (operator report)."

      filter expr(
               is_nil(anonymized_at) and fragment("cardinality(?) > 0", audiences) and
                 exists(org_memberships, true)
             )

      prepare build(sort: [email: :asc], load: [:org_memberships])
    end

    # Sign in via an API key (`api_key` strategy). Resolves the presented key to
    # its owning user and stamps `using_api_key?` metadata, which the content
    # policy reads to keep API-key actors read-only.
    read :sign_in_with_api_key do
      description "Authenticate a request presenting a valid API key."
      argument :api_key, :string, allow_nil?: false, sensitive?: true
      prepare AshAuthentication.Strategy.ApiKey.SignInPreparation

      # A held account's key signs in as nothing; `valid_api_keys` filters it
      # out as well. See `KilnCMS.Accounts.RestoreHold`.
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
    end

    # Set the public display name (used as the JSON-LD author byline). A user can
    # edit their own; admins can edit anyone's (via the policy bypass).
    update :update_profile do
      accept [:name]

      # The name is the byline delivered pages show (#2765).
      change KilnCMS.Accounts.Changes.BustAuthorPayloads
    end

    # The console sidebar preset (`KilnCMSWeb.ConsoleNav.sidebar/3`). Its own
    # action, accepting nothing else, so the sidebar switch can never be a way
    # to write any other column. Self-only, like the notification prefs below.
    update :set_nav_preset do
      description "Choose how much of the console the sidebar shows."
      accept [:nav_preset]
    end

    # How the content list marks each row's schedule and translation status
    # (`KilnCMSWeb.CoreComponents.content_status_marks/1`). Its own action for
    # the same reason as `:set_nav_preset`: the switch on Your settings can
    # write this column and nothing else.
    update :set_status_marks do
      description "Choose how the content list marks each item's status."
      accept [:status_marks]
    end

    # The custom-field columns the content list shows per site and type
    # (`KilnCMS.CMS.ListFields`). Arguments rather than the whole map: the
    # change merges one `org_id => type` entry into what is stored now, so a
    # stale tab or another site's choice is never overwritten.
    update :set_content_list_columns do
      description "Choose which custom fields the content list shows as columns."
      require_atomic? false
      argument :org_id, :uuid, allow_nil?: false
      argument :type, :string, allow_nil?: false
      argument :names, {:array, :string}, allow_nil?: false
      change KilnCMS.Accounts.Changes.SetContentListColumns
    end

    # Self-service workflow-notification preferences (issue #46). A user can
    # toggle their own; admins can edit anyone's via the policy bypass.
    update :update_notification_prefs do
      accept [
        :notify_on_review_request,
        :notify_on_publish,
        :notify_on_return_to_draft,
        :notify_on_comment,
        :notify_on_registration,
        :notify_on_security_alert,
        :notify_on_webhook_failure,
        :notify_on_backup
      ]

      # The validation below compares the actor with the row being changed.
      require_atomic? false

      # The security alert mute is the account holder's own (#2245): a platform
      # admin may edit the other preferences of anyone, but not silence a site
      # admin's security alerts. Nor another platform admin's backup reports
      # (#2229): a failure alert someone else can turn off is one an intruder
      # turns off first.
      validate {KilnCMS.Accounts.Validations.OwnSecurityAlertMute,
                fields: [:notify_on_security_alert, :notify_on_backup]}
    end

    # Admin-only: assign a user's editorial role (authoring privilege) and the
    # consumer audiences (read access) they belong to. This is the single place
    # access is granted — self-registration always lands on `:viewer` with no
    # audiences. See KilnCMS.CMS.Audiences and the content read policy.
    update :manage_access do
      accept [
        :role,
        :audiences,
        :editable_types,
        :readable_types,
        :field_grants,
        :field_read_grants
      ]

      # The shape validation inspects the whole map — no atomic expression.
      require_atomic? false

      # Only on a write that changes the map: the mistake it catches lands on
      # the write that makes it, and a value an earlier release stored must
      # not refuse an unrelated change, such as the role a last membership's
      # removal lowers (`Changes.RevokeLegacyTier`). Skipping it writes no new
      # value: an unchanged map is the one already stored.
      validate KilnCMS.Accounts.Validations.FieldGrantsShape, where: [changing(:field_grants)]

      validate {KilnCMS.Accounts.Validations.FieldGrantsShape, attribute: :field_read_grants},
        where: [changing(:field_read_grants)]

      # A temporary admin must not be able to make itself a permanent one — the
      # bound on a grant is otherwise whatever the grantee decides. See the module.
      validate KilnCMS.Accounts.Validations.StandingAdminOnly

      # An admin demoting the last admin locks every operator out of `/editor`
      # with no route back through the UI — see the validation module.
      validate KilnCMS.Accounts.Validations.NotLastAdmin
      # The same question again, in the transaction and under the bootstrap
      # lock: two admins demoting each other at once both pass the validation.
      change KilnCMS.Accounts.Changes.GuardLastAdmin

      # A standing tier at or above a live temporary one makes the grant
      # meaningless; leaving it on the row would show a countdown that changes
      # nothing when it runs out.
      change KilnCMS.Accounts.Changes.ClearRedundantRoleGrant

      # Every socket authorizes once, at connect and join, and never again — so
      # a demotion or a narrowed scope left the live ones holding the grant they
      # had (#675). Dropping them makes the next message prove it again.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :access_changed, after_commit?: true}

      # Audit log (#2241), in the transaction: a raised or lowered role.
      change KilnCMS.Security.Changes.RecordRoleChange

      # And changed field grants (#4031); a write that leaves them alone
      # records nothing.
      change KilnCMS.Security.Changes.RecordMemberFieldGrants
    end

    # Time-boxed elevation (`KilnCMS.Accounts.RoleGrant`) — "admin until Friday".
    # Its own action rather than two more fields on `:manage_access`, because it
    # is the one write here that does NOT change what the person permanently is:
    # `role` is untouched, which is what lets expiry be a comparison rather than
    # a scheduled revert. Clearing both fields revokes a grant early.
    update :grant_temporary_role do
      description "Grant or revoke a time-boxed elevation above the standing role."
      accept [:granted_role, :granted_role_expires_at]
      # The validation compares two attributes plus the standing role — no atomic
      # expression.
      require_atomic? false

      # A grantee cannot extend or re-grant itself; see the validation module.
      validate KilnCMS.Accounts.Validations.StandingAdminOnly
      validate KilnCMS.Accounts.Validations.TemporaryRoleGrant

      # Both directions matter (#675). Revoking early narrows a live socket's
      # grant; granting widens it, and a socket authorized a moment ago would
      # otherwise keep the old tier until it happened to reconnect.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_changed, after_commit?: true}

      # Audit log (#2241), in the transaction: an elevation granted or revoked.
      change KilnCMS.Security.Changes.RecordElevation
    end

    # Ending a grant early, on its own (ADR 0093): `:grant_temporary_role` with
    # both fields blank does the same, but only this one is on
    # `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`, so an operator can
    # still take a grant away while the console shares an origin. It can only
    # clear, never confer, which is what keeps it on that list. The same
    # validations, eviction and audit event (`:role_revoked`) as the clear.
    update :revoke_temporary_role do
      description "End a time-boxed elevation early."
      accept []
      require_atomic? false
      validate KilnCMS.Accounts.Validations.StandingAdminOnly
      change set_attribute(:granted_role, nil)
      change set_attribute(:granted_role_expires_at, nil)

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_changed, after_commit?: true}

      change KilnCMS.Security.Changes.RecordElevation
    end

    # The expiry sweep's write (AshOban trigger below). Authorization never needs
    # it — `RoleGrant` already reads an expired grant as no grant — so this is
    # hygiene plus the eviction: it clears the two dead columns and drops sockets
    # that authorized while the grant was live.
    update :expire_role_grant do
      description "Clear an expired temporary role (system sweep)."
      accept []
      require_atomic? false
      change set_attribute(:granted_role, nil)
      change set_attribute(:granted_role_expires_at, nil)

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :role_grant_expired, after_commit?: true}
    end

    # Send an account a password-reset link on an operator's behalf. Separate
    # from the anonymous `:request_password_reset_token` above, which cannot
    # report what happened by design — see KilnCMS.Accounts.AdminPasswordReset.
    action :send_password_reset, :atom do
      description "Email a password-reset link to a named account (admin-only)."
      argument :user_id, :uuid, allow_nil?: false
      run KilnCMS.Accounts.AdminPasswordReset
    end

    # Lift a named account's sign-in pause on an operator's behalf (#2511): what
    # the emailed unlock link does, from `/editor/accounts`. A standing platform
    # admin's, for a member of the console's site; recorded in that site's
    # security log. See KilnCMS.Accounts.AdminSignInUnlock.
    action :lift_sign_in_pause, :atom do
      description "Lift a named account's sign-in pause (standing platform admin only)."
      constraints one_of: [:lifted, :not_paused]
      argument :user_id, :uuid, allow_nil?: false
      run KilnCMS.Accounts.AdminSignInUnlock
    end

    # Billing-derived read entitlements (#337 Phase 2). Written only by
    # `KilnCMS.Billing.Entitlements` — the declarative recompute — as a system
    # call. NOT a general audience editor: `:manage_access` above remains the
    # admin lever and is untouched.
    update :sync_billing_audiences do
      description "Apply billing-derived audiences (system-only)."
      accept [:audiences]
      # The guard change runs in Elixir — no atomic expression.
      require_atomic? false
      change KilnCMS.Accounts.Changes.SyncBillingAudiences

      # Audiences are the read axis, so a lapsed subscription narrows what a
      # live GraphQL subscription may see (#675).
      change {KilnCMS.Accounts.Changes.EvictSessions, reason: :audiences_changed}
    end

    # GDPR Art. 17 erasure (#212). Admin-only. Scrubs PII from the account and
    # revokes tokens + anonymizes audit-event actors, while keeping the row and
    # content/version history (audit retention — #219). See
    # KilnCMS.Accounts.Changes.AnonymizeUser and docs/data-flows.md.
    update :anonymize do
      description "Scrub personal data from a user while retaining audit history."
      require_atomic? false
      accept []

      # Erasure resets the role to `:viewer`, so it is a demotion — `demotes?`
      # rather than letting the validation read the attribute, because whether it
      # would see `:admin` or the already-forced `:viewer` depends on which of the
      # two lines below is declared first.
      validate {KilnCMS.Accounts.Validations.NotLastAdmin, demotes?: true}
      change {KilnCMS.Accounts.Changes.GuardLastAdmin, demotes?: true}

      # The registrations system actor may erase only the account a rejection
      # in this transaction has just turned away (#2514). Before the scrub, so
      # a refusal leaves the account untouched.
      change KilnCMS.Accounts.Changes.GuardRegistrationErasure

      change KilnCMS.Accounts.Changes.AnonymizeUser

      # The erasure revokes tokens, which stops new connections; the live ones
      # had to be dropped too (#675).
      change {KilnCMS.Accounts.Changes.EvictSessions, reason: :anonymized, after_commit?: true}

      # The scrubbed name was the byline of everything this user authored (#2765).
      change KilnCMS.Accounts.Changes.BustAuthorPayloads
    end

    # Lift the hold a database restore put on a staff account
    # (`KilnCMS.Accounts.RestoreHold`): the account gets a password nobody
    # knows and is emailed a link to set its own. Nothing else changes: role,
    # memberships, grants and the authenticator app are as the restore left
    # them. Confers access, so it is a standing platform admin's alone, and it
    # is not on `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`. See
    # `Changes.ApproveRestoreHold`.
    update :approve_restore_hold do
      description "Approve an account held after a database restore, and email it a password link."
      accept []
      require_atomic? false

      # A temporary admin must not let accounts back in: the grant would
      # outlive itself in every account it approved.
      validate {KilnCMS.Accounts.Validations.StandingAdminOnly,
                message:
                  "only a standing admin can approve an account held after a restore — a temporary admin cannot"}

      change KilnCMS.Accounts.Changes.ApproveRestoreHold

      # Defensive: restore.sh revoked every token, and a held account can mint
      # none, so there should be nothing here to revoke.
      change KilnCMS.Accounts.Changes.RevokeAllTokens

      # The instance log, in the transaction: who approved whom, and since when
      # the account had been held.
      change {KilnCMS.Security.Changes.Record,
              type: :restore_hold_approved,
              scope: :instance,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, changeset ->
                case KilnCMS.Accounts.RestoreHold.held_since(changeset.data) do
                  %DateTime{} = at -> %{"held_since" => DateTime.to_iso8601(at)}
                  nil -> %{}
                end
              end}

      metadata :mail, :atom do
        description "The password-link mail: `:sent`, `:over_budget` or `:failed`. The approval stands either way."
        constraints one_of: [:sent, :over_budget, :failed]
        allow_nil? true
      end
    end

    update :change_password do
      # Use this action to allow users to change their password by providing
      # their current password and a new password.

      require_atomic? false
      accept []
      argument :current_password, :string, sensitive?: true, allow_nil?: false

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      # Demo mode: every visitor shares this account, so one of them changing
      # its password would lock out the rest (docs/demo-mode.md). Admins pass.
      # The same line guards each credential action below.
      validate KilnCMS.Accounts.Validations.NotDemoSharedAccount

      validate confirm(:password, :password_confirmation)

      validate {AshAuthentication.Strategy.Password.PasswordValidation,
                strategy_name: :password, password_argument: :current_password}

      # Breached-password lookup (#2240), from a `before_transaction` hook so a
      # rejected form never calls out. After the validations above: a wrong
      # current password makes the changeset invalid and nothing is sent.
      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :change}

      # `PasswordValidation` above checks the current password against the
      # struct the request loaded, which may be from before an invitation took
      # the account over (#2453): the stranger's settings page, still open,
      # would accept the stranger's own old password and set a new one over the
      # invitee's. Under the row lock, the account's password must still be the
      # one that struct holds. Above the hash, so the lock comes first.
      change {KilnCMS.Accounts.Changes.GuardAccountTakeover, user_id: :id, lock: :no_key_update}

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      # Revokes every stored token the account holds — every session, the
      # remember-me cookie, a sign-in held at the code prompt — in this
      # transaction, failing the change if it cannot (#734). Not the
      # `log_out_everywhere` flag above, which is off; see its comment.
      #
      # That includes the session on the device making the change: a LiveView
      # cannot write a cookie to re-issue one, and the rotation is exactly the
      # moment the old password stops being evidence of who is holding a
      # session. The settings page sends the user to sign in again.
      change KilnCMS.Accounts.Changes.RevokeAllTokens

      # And drops the live sockets, which authorized once at connect and would
      # otherwise keep working with no token behind them (#675 pattern, same
      # pairing as admin "sign out everywhere"). After the commit, so a
      # reconnect cannot beat the revocation.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :password_changed, after_commit?: true}

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the new password is in a known breach and the site's policy allows it with a warning."
      end
    end

    read :sign_in_with_password do
      description "Attempt to sign in using a email and password."
      get? true

      argument :email, :ci_string do
        description "The email to use for retrieving the user."
        allow_nil? false
      end

      argument :password, :string do
        description "The password to check for the matching user."
        allow_nil? false
        sensitive? true
      end

      # Declared here rather than only on `:sign_in_with_token` because this is
      # the action the sign-in form is built from, and
      # `Components.Helpers.remember_me_field/1` looks for the preparation on
      # *this* action to decide whether to render the checkbox at all (#699).
      argument :remember_me, :boolean do
        description "Whether to issue a long-lived remember-me token."
        allow_nil? true
      end

      # Human verification (#2249): read by `ThrottleSignIn` only when the
      # attempt needs a challenge; ignored otherwise.
      argument :challenge_token, :string do
        description "A human-verification token, when the sign-in asks for one."
        allow_nil? true
        sensitive? true
      end

      # An account held after a restore fails its password as any wrong one
      # does (its `hashed_password` is no bcrypt hash), in the same time: this
      # pads the fast refusal with a bcrypt round. Its `after_action` must run
      # before `SignInPreparation`'s, so it stays above it. See the module.
      prepare {KilnCMS.Accounts.Preparations.RefuseRestoreHeld, pad_timing?: true}

      # validates the provided email and password and generates a token
      prepare AshAuthentication.Strategy.Password.SignInPreparation

      # Per-account budget on top of the per-IP `:auth` bucket (#478) — an
      # attacker rotating IPs gets a fresh window per address otherwise.
      # Refuses with the same `AuthenticationFailed` a wrong password produces.
      prepare KilnCMS.Accounts.Preparations.ThrottleSignIn

      # Audit log (#2241): wrong passwords and lockouts, observed only.
      prepare KilnCMS.Security.Preparations.AuditSignIn

      # An administrator's password, looked up in the breach corpus where a
      # site they administer asks for it (#2407). Its `after_action` must come
      # after `SignInPreparation`'s (only a verified password reaches it) and
      # before `MaybeGenerateTokenPreparation`'s (a refusal mints no
      # remember-me token): keep it exactly here.
      prepare KilnCMS.Accounts.Preparations.CheckBreachedPasswordAtSignIn

      # Mints the remember-me token when the box is ticked. On the LiveView path
      # it deliberately does nothing here: `sign_in_tokens_enabled?` is on, so
      # the form sets `skip_remember_me_token_generation` and forwards the flag
      # to `:sign_in_with_token` instead, which is where the token is actually
      # minted. Keeping it on both is what makes the direct (non-LiveView) POST
      # to `/auth/user/password/sign_in` work as well.
      prepare AshAuthentication.Strategy.RememberMe.MaybeGenerateTokenPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end

      metadata :remember_me, :map do
        description "The remember-me token, cookie name and lifetime, when requested."
        allow_nil? true
      end

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when an administrator's password is in a known breach and their site checks it at sign-in with a warning."
        allow_nil? true
      end
    end

    read :sign_in_with_token do
      # In the generated sign in components, we validate the
      # email and password directly in the LiveView
      # and generate a short-lived token that can be used to sign in over
      # a standard controller action, exchanging it for a standard token.
      # This action performs that exchange. If you do not use the generated
      # liveviews, you may remove this action, and set
      # `sign_in_tokens_enabled? false` in the password strategy.

      description "Attempt to sign in using a short-lived sign in token."
      get? true

      argument :token, :string do
        description "The short-lived sign in token."
        allow_nil? false
        sensitive? true
      end

      # The LiveView sign-in form carries the ticked checkbox across this
      # exchange as a query param rather than minting on the password action,
      # so this is where the remember-me token is actually issued (#699).
      argument :remember_me, :boolean do
        description "Whether to issue a long-lived remember-me token."
        allow_nil? true
      end

      # An account held after a restore since the password passed mints
      # nothing (`KilnCMS.Accounts.RestoreHold`).
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld

      # validates the provided sign in token and generates a token
      prepare AshAuthentication.Strategy.Password.SignInWithTokenPreparation
      prepare AshAuthentication.Strategy.RememberMe.MaybeGenerateTokenPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end

      metadata :remember_me, :map do
        description "The remember-me token, cookie name and lifetime, when requested."
        allow_nil? true
      end
    end

    # OIDC SSO sign-in/registration (#331): upsert by verified email. An
    # existing account (matched on :unique_email) signs in AS-IS — role,
    # audiences, and display name untouched (upsert_fields is just [:email]);
    # a new account lands as :viewer like password self-registration. The
    # change enforces verified-email-only and invite-only mode.
    create :register_with_sso do
      description "Register or sign in a user from an OIDC identity."

      argument :user_info, :map, allow_nil?: false
      argument :oauth_tokens, :map, allow_nil?: false, sensitive?: true

      upsert? true
      upsert_identity :unique_email
      upsert_fields [:email]

      change KilnCMS.Accounts.Changes.RegisterWithSso
      # Persist the provider's iss/sub link (UserIdentity) and mint the session
      # token — both required by the OAuth2/OIDC strategy machinery.
      change AshAuthentication.Strategy.OAuth2.IdentityChange
      change AshAuthentication.GenerateTokenChange
    end

    create :register_with_password do
      description "Register a new user with a email and password."

      # Bounded per client address (#724). The form submits over `/live`, so it
      # passes no router pipeline and no plug can reach it — one websocket
      # replaying `submit` was unlimited account creation.
      change KilnCMS.Accounts.Changes.ThrottleRegistration

      # A site that closed registration (`SiteRegistration`
      # `registration_closed`) refuses here, before a verification token, the
      # breach lookup, the hash or the address lookup below is spent, so a
      # known address and an unknown one are answered alike.
      change KilnCMS.Accounts.Changes.RefuseClosedRegistration

      # Human verification (#2249), per the operator's registration mode. After
      # the throttle for the same reason as the breached-password lookup below.
      change KilnCMS.Accounts.Changes.RequireRegistrationChallenge

      # Breached-password lookup (#2240). After the throttle, so a flood of
      # registrations is bounded before it can fan out to a third party.
      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :register}

      # Invite-only mode: reject self-registration when
      # `config :kiln_cms, :registration_enabled` is false.
      validate KilnCMS.Accounts.Validations.RegistrationEnabled

      # Postgres can't store U+0000 or invalid UTF-8; refused on the field
      # rather than by the address lookup or the insert.
      validate {KilnCMS.StorableText.Validation, fields: [:email]}

      argument :email, :ci_string do
        allow_nil? false
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      argument :challenge_token, :string do
        description "A human-verification token, when registration asks for one (#2249)."
        allow_nil? true
        sensitive? true
      end

      # Sets the email from the argument
      change set_attribute(:email, arg(:email))

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # No row for an address that already has an account, and its owner is
      # mailed (#2255). AFTER the hash, so a known address pays for bcrypt too.
      change KilnCMS.Accounts.Changes.RefuseExistingAddress

      # The membership on the site registered on, in this transaction (ADR
      # 0118): `:pending` when the site requires approval (#2251), a viewer
      # otherwise. The setting is read before the transaction and an unreadable
      # one refuses the registration.
      change KilnCMS.Accounts.Changes.QueueRegistration

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the password is in a known breach and the site's policy allows it with a warning."
      end
    end

    # First-run bootstrap (#1317): the ONE create that lands on `:admin`, so
    # the rule "self-registration always lands :viewer" stays true of
    # `register_with_password` unqualified. Policy-gated on
    # `Checks.NoAdminExists` — callable by anyone exactly while there is nobody
    # who could authorize it, and by no one afterwards — and serialized against
    # the racing twin by `KilnCMS.Accounts.Bootstrap` (advisory lock +
    # re-check), which is the only intended caller. Deliberately NOT throttled
    # (`ThrottleRegistration` guards the open registration surface; this one
    # succeeds at most once per install) and deliberately mints no token — the
    # operator signs in through the normal password flow afterwards.
    create :bootstrap_admin do
      description "First-run: create the instance's first admin account."
      accept [:name]

      argument :email, :ci_string do
        allow_nil? false
      end

      argument :password, :string do
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        allow_nil? false
        sensitive? true
      end

      change set_attribute(:email, arg(:email))
      change set_attribute(:role, :admin)
      # `strategy_name:` explicitly — the strategy is normally inferred from
      # the action name, and this action isn't the strategy's own.
      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      validate {AshAuthentication.Strategy.Password.PasswordConfirmationValidation,
                strategy_name: :password}

      validate {KilnCMS.StorableText.Validation, fields: [:email, :name]}

      # Breached-password verdict (#2240). `KilnCMS.Accounts.Bootstrap` takes
      # the lookup BEFORE its advisory-locked transaction and passes the verdict
      # in the changeset context; here the hook only applies it.
      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :bootstrap}

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the password is in a known breach and the site's policy allows it with a warning."
      end
    end

    # Written out rather than generated, so a per-address budget can go in front
    # of it (#724). `MagicLink.Transformer` builds this action only when the
    # resource does not already define it, and since AshAuthentication 5.0 what
    # it builds is a generic action with one argument, run by
    # `MagicLink.Request`, which looks the address up through `:get_by_email`.
    # Ours wraps that run.
    action :request_magic_link do
      description "Send a magic sign-in link to a user if they exist."

      argument :email, :ci_string do
        allow_nil? false
      end

      run KilnCMS.Accounts.ThrottledMagicLinkRequest
    end

    action :request_password_reset_token do
      description "Send password reset instructions to a user if they exist."

      argument :email, :ci_string do
        allow_nil? false
      end

      # Creates a reset token and invokes the relevant senders — behind a
      # per-address budget (#724), because this form submits over `/live` too.
      # A generic action has no `prepare`/`change` hook, so the charge wraps the
      # run rather than sitting beside it.
      run {KilnCMS.Accounts.ThrottledPasswordResetRequest, action: :get_unheld_by_email}
    end

    read :get_by_email do
      description "Looks up a user by their email"
      get_by :email
    end

    # What a known-device cookie is checked against
    # (`KilnCMS.Accounts.KnownDevice`): the columns its stamp is computed
    # from, and nothing else. Run only as the `:known_device` system actor, on
    # the sign-in page, before anyone has signed in; the policies below admit
    # nobody else.
    read :known_device_stamp do
      description "The columns a known-device stamp is computed from (system-only)."
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))

      prepare build(select: [:id, :email, :hashed_password, :totp_confirmed_at, :anonymized_at])
    end

    # The address lookup behind the two anonymous credential-mail requests
    # (`:request_password_reset_token`, `:request_magic_link`): an account held
    # after a restore (`KilnCMS.Accounts.RestoreHold`) is not found, so the
    # request ends exactly as it does for an address with no account, before
    # any token is minted. Minting one would be refused by
    # `Changes.RefuseRestoreHeldToken`, and the reset request logs that refusal
    # with the address it was asked about.
    read :get_unheld_by_email do
      description "Looks up a user by their email, unless the account is held after a restore"
      get_by :email
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
    end

    # The emailed link that lifts a sign-in pause (#2250). Both system-only:
    # only `KilnCMSWeb.SignInUnlockController` calls them (`authorize?: false`,
    # no actor), the policy below forbids every authorized caller, and
    # `SignInUnlockAction` refuses an actor-carrying call itself because the
    # admin bypass would pass that policy. The org they bind to comes from the
    # action context, never from an argument. See `KilnCMS.Accounts.SignInUnlock`.
    action :request_sign_in_unlock do
      description "Email an unlock link to a paused account, if there is one (system-only)."

      argument :email, :ci_string do
        allow_nil? false
      end

      run {KilnCMS.Accounts.SignInUnlockAction, step: :request}
    end

    action :redeem_sign_in_unlock do
      description "Lift the sign-in pause an emailed unlock link names (system-only)."

      argument :token, :string do
        allow_nil? false
        sensitive? true
      end

      run {KilnCMS.Accounts.SignInUnlockAction, step: :redeem}
    end

    # Passkey sign-in (#331): returns the verified account with its session
    # token minted (metadata), mirroring the built-in strategies. Performs NO
    # authentication itself — only KilnCMS.Accounts.WebAuthn.authenticate/2
    # calls it (authorize?: false), after Wax verified the WebAuthn assertion.
    read :sign_in_with_passkey do
      description "Completes a WebAuthn-verified sign-in (system-only)."
      argument :user_id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:user_id))
      # A held account mints no session (`KilnCMS.Accounts.RestoreHold`).
      # restore.sh deleted its passkeys too; this covers one registered since.
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
      prepare KilnCMS.Accounts.Preparations.PasskeySessionToken
    end

    # A site's own identity provider (#1561): the session-token read, and the
    # provisioning create for an address with no account yet. Both system-only,
    # like `:sign_in_with_passkey` above — only
    # `KilnCMS.Accounts.SiteSso.Admission` calls them (`authorize?: false`),
    # after the ID token verified AND the address passed the site's
    # verified-domain and cross-site isolation rules. Neither authenticates
    # anything itself.
    read :sign_in_with_site_sso do
      description "Completes a site single sign-on that SiteSso.Admission admitted (system-only)."
      argument :user_id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:user_id))
      # An identity provider a site chose is not a stronger proof than the
      # password the per-account budget protects, so unlike a passkey it does
      # not forgive that budget.
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
      prepare {KilnCMS.Accounts.Preparations.PasskeySessionToken, forgive_throttle?: false}
    end

    # The remember-me cookie's sign-in, declared here rather than generated
    # (`RememberMe.Transformer` builds it only when it is missing) so an account
    # held after a restore is refused before its session is minted. The
    # library loads the cookie's subject itself, not through
    # `:get_by_subject`. Otherwise as generated.
    read :sign_in_with_remember_me do
      description "Attempt to sign in using a remember me token."
      get? true

      argument :token, :string do
        description "The remember me token for authenticating"
        allow_nil? false
        sensitive? true
      end

      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
      prepare AshAuthentication.Strategy.RememberMe.SignInPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    create :register_with_site_sso do
      description "Provision an account a site's identity provider vouched for (system-only)."
      accept []

      argument :email, :ci_string, allow_nil?: false
      argument :name, :string, constraints: [max_length: KilnCMS.Limits.line()]

      # Set by `Admission` for an address holding a live invitation to the site
      # (#2450), which it honours in the same transaction: an invitation is how
      # accounts arrive on an invite-only site, as `:register_with_invitation`.
      argument :invited?, :boolean, default: false, allow_nil?: false

      # Invite-only mode applies here exactly as on every other registration,
      # unless the address was invited.
      validate KilnCMS.Accounts.Validations.RegistrationEnabled,
        where: [argument_equals(:invited?, false)]

      change set_attribute(:email, arg(:email))
      change KilnCMS.Accounts.Changes.RegisterWithSiteSso
    end

    # Accepting a site invitation (#2135) when the address has no account: the
    # invitee chooses a password and gets a confirmed account (`:viewer`, the
    # default) holding the invited tier on the invited site. System-only — only
    # `KilnCMSWeb.InviteLive` calls it (`authorize?: false`); the emailed token
    # is the credential and `AcceptInvitation` refuses an actor-carrying call.
    #
    # Deliberately NOT gated by `Validations.RegistrationEnabled`: an
    # invite-only site is exactly where invitations are how accounts arrive.
    # It mints no session token either: the invitee signs in through the normal
    # password flow afterwards, second factors and all (as `/setup` does).
    create :register_with_invitation do
      description "Create an account from a site invitation (system-only)."
      accept []

      argument :token, :string, allow_nil?: false, sensitive?: true
      argument :name, :string, constraints: [max_length: KilnCMS.Limits.line()]

      argument :password, :string do
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        allow_nil? false
        sensitive? true
      end

      # Bounded per client address like registration (#724): the form submits
      # over `/live`, where no router pipeline charges anything.
      change KilnCMS.Accounts.Changes.ThrottleRegistration

      # Sets `email` from the invitation row (never from input), and in the
      # transaction adds the membership and consumes the invitation.
      change KilnCMS.Accounts.Changes.AcceptInvitation

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      validate {AshAuthentication.Strategy.Password.PasswordConfirmationValidation,
                strategy_name: :password}

      # Breached-password lookup (#2240), against the invited site's policy for
      # the invited tier.
      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :invite}

      change set_attribute(:name, arg(:name))

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the password is in a known breach and the site's policy allows it with a warning."
      end
    end

    # Accepting a site invitation (#2135) when the address has an UNCONFIRMED
    # account. Anyone can register an unconfirmed account for any address, so
    # its password may be a stranger's: the invitee sets a new one, the account
    # is confirmed (the click proved the address), and every token it held is
    # revoked before the membership is added. System-only, like the create
    # above. A confirmed account accepts with one click instead
    # (`Invitation.:accept_existing`) and keeps its password.
    update :accept_invitation_with_password do
      description "Accept a site invitation over an unconfirmed account (system-only)."
      accept []
      require_atomic? false

      argument :token, :string, allow_nil?: false, sensitive?: true
      argument :name, :string, constraints: [max_length: KilnCMS.Limits.line()]

      argument :password, :string do
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        allow_nil? false
        sensitive? true
      end

      change KilnCMS.Accounts.Changes.ThrottleRegistration
      change KilnCMS.Accounts.Changes.AcceptInvitation
      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}

      validate {AshAuthentication.Strategy.Password.PasswordConfirmationValidation,
                strategy_name: :password}

      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :invite}

      # Whoever registered the address first may hold a session or a
      # remember-me cookie; the password they chose stops working with the
      # hash above, and this ends everything they already hold (#734).
      change KilnCMS.Accounts.Changes.RevokeAllTokens

      # ...and every other credential they may have set up on it (#2453): two-
      # step verification, passkeys, identity-provider links, push devices and
      # API keys, in this transaction, or the accept fails.
      change KilnCMS.Accounts.Changes.ForgetPriorCredentials

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :password_reset, after_commit?: true}

      # The display name is the invitee's too: whatever the account's first
      # registrant chose is cleared when no name is given, never kept — it
      # would be shown as the invitee's byline.
      change fn changeset, _context ->
        case Ash.Changeset.get_argument(changeset, :name) do
          name when is_binary(name) and name != "" ->
            Ash.Changeset.change_attribute(changeset, :name, name)

          _none ->
            Ash.Changeset.force_change_attribute(changeset, :name, nil)
        end
      end

      # Declared after the name is set, which the hook reads (#2765).
      change KilnCMS.Accounts.Changes.BustAuthorPayloads

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the new password is in a known breach and the site's policy allows it with a warning."
      end
    end

    # The confirmation add-on's action, declared here rather than generated
    # (#2594) so that it asks for the password chosen at sign-up as well as the
    # emailed token. Anyone can register an unconfirmed account for any
    # address, and the link reaches the address's owner whoever registered it:
    # confirming on the click alone would hand the owner an account whose
    # password, and whatever factors it set up, a stranger chose. With the
    # password too, the confirmer read the mail and chose the password, so the
    # account is theirs and keeps everything. Whoever cannot give it resets the
    # password instead, which confirms the address and forgets the earlier
    # registrant's credentials (`:reset_password_with_token` below).
    #
    # Every account that can reach this was registered with a password: the
    # SSO, site-SSO, invitation and bootstrap creates confirm on create.
    update :confirm_new_user do
      description "Confirm a new account's address: the emailed token and the sign-up password."
      # The add-on's verifier requires the monitored field to be accepted. An
      # `email` in the input is refused below; the address the token carries
      # is what the add-on writes.
      accept [:email]
      require_atomic? false

      argument :confirm, :string, allow_nil?: false, public?: true

      argument :password, :string do
        description "The password chosen when the account was registered."
        allow_nil? false
        sensitive? true
      end

      validate {AshAuthentication.Strategy.Password.PasswordValidation,
                strategy_name: :password, password_argument: :password}

      # The address is the token's to set, never the form's.
      validate attribute_equals(:email, nil) do
        where changing(:email)
        message "cannot be changed by a confirmation"
      end

      # An account that signed up on a site which has since closed
      # registration does not finish registering there. Read before the
      # transaction, after the validations above.
      change {KilnCMS.Accounts.Changes.RefuseClosedConfirmation, field: :confirm}

      change AshAuthentication.AddOn.Confirmation.ConfirmChange

      # `PasswordValidation` reads the struct the link loaded; a reset that took
      # the account over since then changed the password under it. The row,
      # locked, must still hold the password that was checked (#2453's guard).
      # After the token's own check, so a revoked token is refused as one.
      change {KilnCMS.Accounts.Changes.GuardAccountTakeover, user_id: :id, lock: :no_key_update}
      change AshAuthentication.GenerateTokenChange

      metadata :token, :string, allow_nil?: false
    end

    # The magic-link sign-in, declared here rather than generated (#2594) so
    # that `Preparations.ClaimUnconfirmedAccount` runs ahead of the library's
    # `SignInPreparation`: a link followed to an UNCONFIRMED account takes it
    # over for the address's owner before the session is minted. Otherwise as
    # generated: registration through a magic link is off, so this is a read.
    read :sign_in_with_magic_link do
      description "Sign in with a magic link."
      get? true

      argument :token, :string do
        description "The token from the magic link that was sent to the user."
        allow_nil? false
      end

      # A held account is not found (`KilnCMS.Accounts.RestoreHold`): the
      # library filters by the token's subject itself, not through
      # `:get_by_subject`, so this read needs its own refusal.
      prepare KilnCMS.Accounts.Preparations.RefuseRestoreHeld
      prepare KilnCMS.Accounts.Preparations.ClaimUnconfirmedAccount
      prepare AshAuthentication.Strategy.MagicLink.SignInPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    # A magic link followed to an UNCONFIRMED account (#2594): the link proves
    # the mailbox, not the password, so the address's owner takes the account
    # over as a reset or an invitation would. It is confirmed, its password
    # replaced with one nobody knows (the owner sets theirs with a reset), its
    # display name cleared, every token but the link itself revoked, and every
    # other credential the first registrant set up forgotten. System-only:
    # only the magic-link sign-in calls it (`authorize?: false`), and the
    # change refuses an actor-carrying call. See
    # `Changes.ClaimUnconfirmedAccount`.
    update :take_over_by_magic_link do
      description "Take over an unconfirmed account its address's owner signed in to by magic link (system-only)."
      accept []
      require_atomic? false

      argument :token, :string, allow_nil?: false, sensitive?: true

      # Not on a site that has closed registration since the account signed
      # up there: the takeover would confirm it. The sign-in fails with it.
      change KilnCMS.Accounts.Changes.RefuseClosedConfirmation

      change KilnCMS.Accounts.Changes.ClaimUnconfirmedAccount

      # Every session and remember-me cookie the first registrant held. The
      # magic link is spared: the sign-in revokes it single-use after this.
      change {KilnCMS.Accounts.Changes.RevokeAllTokens, spare: :token}

      change {KilnCMS.Accounts.Changes.ForgetPriorCredentials,
              via: :magic_link, unconfirmed_only?: true}

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :password_reset, after_commit?: true}
    end

    # The same takeover for an unconfirmed account its address's owner reaches
    # through the identity provider. The provider verified the address, not the
    # password an earlier registrant chose, so linking as-is would share the
    # account. System-only, as the magic-link one is: only
    # `Changes.RegisterWithSso` calls it (`authorize?: false`).
    update :take_over_by_sso do
      description "Take over an unconfirmed account its address's owner signed in to through the identity provider (system-only)."
      accept []
      require_atomic? false

      change KilnCMS.Accounts.Changes.ClaimUnconfirmedAccount
      change KilnCMS.Accounts.Changes.RevokeAllTokens

      change {KilnCMS.Accounts.Changes.ForgetPriorCredentials, via: :sso, unconfirmed_only?: true}

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :password_reset, after_commit?: true}
    end

    update :reset_password_with_token do
      # `ForgiveSignInThrottle` runs an `after_action` hook (it needs the saved
      # record's email), which an atomic update has no place to put.
      require_atomic? false

      argument :reset_token, :string do
        allow_nil? false
        sensitive? true
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # validates the provided reset token
      validate AshAuthentication.Strategy.Password.ResetTokenValidation

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      # A reset finished on an UNCONFIRMED account confirms it, so it is
      # refused while a site the account signed up on has closed
      # registration. Above the breach lookup: a refused reset never calls
      # out. A confirmed account's reset is untouched.
      change {KilnCMS.Accounts.Changes.RefuseClosedConfirmation, field: :password}

      # Breached-password lookup (#2240), after the token and confirmation
      # validations above so an invalid reset never calls out.
      change {KilnCMS.Accounts.Changes.CheckBreachedPassword, action: :reset}

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # Revokes every stored token the account holds, in this transaction, or
      # fails the reset (#734). A reset is the "someone else may have my
      # password" path, so it is the one that most needs it. MUST stay above
      # `GenerateTokenChange`: `after_action` hooks run in declaration order,
      # and the session this reset signs the user into is minted there — after
      # the sweep, so it survives it. `spare: :reset_token` leaves the reset
      # token itself to the strategy, which revokes it single-use after these
      # hooks (AshAuthentication 5.0; see the change's moduledoc).
      change {KilnCMS.Accounts.Changes.RevokeAllTokens, spare: :reset_token}

      # A reset finished on an UNCONFIRMED account is its address's owner
      # taking it over (#2594): whoever registered the address first may have
      # enrolled two-step verification, a passkey or a push device, or been
      # minted an API key, and each would outlive the new password. They are
      # all removed here, in this transaction, as an invitation's takeover
      # removes them (#2453). `unconfirmed_only?` decides on the row locked in
      # the transaction: a confirmed account's reset keeps every factor, or a
      # reset would be a way past two-step verification. Above
      # `GenerateTokenChange`, so the sign-in this reset completes sees the
      # cleared factor and is not sent to a code prompt only the stranger can
      # answer.
      change {KilnCMS.Accounts.Changes.ForgetPriorCredentials,
              via: :password_reset, unconfirmed_only?: true}

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # Drops every live socket the account has open (#1637): revoking the
      # tokens stops new connections, not the LiveViews already mounted.
      # `:change_password` has had this since #1652; the reset path — the one an
      # owner reaches for when an attacker is already in — did not.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :password_reset, after_commit?: true}

      # Holding the emailed reset token proves the account is yours, so it
      # releases the per-account sign-in budget (#478) — otherwise the remedy
      # the throttle's own alert mail recommends leaves the owner still locked.
      change KilnCMS.Accounts.Changes.ForgiveSignInThrottle

      metadata :password_breach, :map do
        description "Set to `%{status: :breached}` when the new password is in a known breach and the site's policy allows it with a warning."
      end
    end

    # --- Two-factor authentication (TOTP) self-service (issue #331) ---

    # Begin enrolment: mint a fresh secret into `totp_pending_secret`, entirely
    # separate from whatever `totp_secret`/`totp_confirmed_at` currently hold.
    # The caller (the user themselves) reads back `totp_pending_secret` to show
    # the authenticator QR/URI.
    #
    # #754: this used to write straight into `totp_secret` and null
    # `totp_confirmed_at` in the same call — one unauthenticated, unthrottled
    # request from any session on the account turned 2FA off. Staging into a
    # separate attribute means `:setup_totp` cannot weaken an already-confirmed
    # account by itself: nothing about the live factor changes until
    # `:confirm_totp` proves the *new* secret and promotes it. That is also
    # what makes re-enrolment self-service for someone who lost their device —
    # they hold a session (from a recovery-code sign-in) but no code to prove,
    # and this asks for none.
    update :setup_totp do
      description "Start 2FA enrolment by generating a new TOTP secret."
      accept []
      require_atomic? false
      validate KilnCMS.Accounts.Validations.NotDemoSharedAccount
      change set_attribute(:totp_pending_secret, &KilnCMS.Accounts.Totp.generate_secret/0)
      # The staged secret is now the encrypted one; a plaintext one left over
      # from before the encryption would otherwise win the read.
      change set_attribute(:legacy_totp_pending_secret, nil)

      # Not guarded against an invitation's takeover (#2453): a secret staged
      # from a stale session is enforced by nothing until `:confirm_totp`
      # promotes it, and that refuses a request from before the takeover; the
      # invitee's own enrolment stages a fresh secret over it.
    end

    # Finish enrolment by proving a code from the *pending* secret, then
    # promote it to `totp_secret` and stamp `totp_confirmed_at` — only then is
    # 2FA actually enforced at sign-in. Also mints the one-time recovery-code
    # set (#331 phase 2) — plaintext codes ride back once as `:recovery_codes`
    # metadata; only hashes are stored.
    update :confirm_totp do
      description "Confirm 2FA enrolment with a code from the authenticator app."
      accept []
      require_atomic? false

      argument :code, :string, allow_nil?: false, sensitive?: true

      # Proof of the OUTGOING factor, required only when promoting *over* an
      # already-confirmed secret and not from a recovery-code session (#786). A
      # first enrolment leaves both unset. `recovery_login?` is set by the caller
      # from server-side session provenance, never client input.
      argument :current_code, :string, allow_nil?: true, sensitive?: true
      argument :recovery_login?, :boolean, allow_nil?: false, default: false

      validate KilnCMS.Accounts.Validations.NotDemoSharedAccount

      # Past the site's deadline, a password-only session proves the account's
      # email first (#2247, decision 1b). Decided here, not only on the page.
      change KilnCMS.Accounts.Changes.RequireEnrolmentProof

      # Budgeted like the other two (#727). Not because a stolen-session
      # attacker can grind this into a bypass — they would have to have called
      # `:setup_totp` themselves first, in which case they already know the
      # code and have nothing to guess — but because a *legitimate* enrolment
      # in progress is itself something worth budgeting: while the real owner
      # holds an unconfirmed pending secret waiting to be typed in, a second,
      # attacker-held session on the same account could otherwise grind the
      # 6-digit space for that same pending secret and confirm it out from
      # under them. It also budgets grinding of `current_code` below.
      #
      # Every step from here to the code checks runs only on a changeset still
      # valid (GHSA-4854-24jg-q7j5): a refusal above spends no attempt, and a
      # spent budget compares neither code. Without that, both validations
      # still ran past the throttle's refusal and their errors told a right
      # code from a wrong one — an oracle with no budget at all.
      change KilnCMS.Accounts.Changes.ThrottleSecondFactor, only_when_valid?: true
      # Re-read the staged secret from the DB before the validation and the
      # promotion below both read it off `changeset.data` — a second settings
      # tab may have staged a newer one, leaving this caller's `current_user`
      # assign holding a superseded secret (#787). Must be declared above
      # `ValidTotpCode`: changes and validations run in declaration order at
      # build time.
      change KilnCMS.Accounts.Changes.ReloadPendingTotpSecret

      validate {KilnCMS.Accounts.Validations.ValidTotpCode, secret_field: :totp_pending_secret},
        only_when_valid?: true

      change KilnCMS.Accounts.Changes.PromotePendingTotpSecret
      change set_attribute(:totp_confirmed_at, &DateTime.utc_now/0)

      # Under the row lock, the secret promoted above must still be the one
      # staged, and the account must not have changed hands since the request
      # loaded it (#2453): a confirmation built before an invitation's takeover
      # waits for it, then finds the staged secret cleared and is refused.
      change {KilnCMS.Accounts.Changes.GuardAccountTakeover,
              user_id: :id, lock: :no_key_update, pending_secret?: true}

      # Replacing a live factor needs the outgoing code (or a recovery-code
      # session) — a bare setup_totp+confirm_totp can no longer swap the secret
      # silently out from under the owner (#786). Whether there IS a live factor
      # is read from the row, after the lock above, never from the struct the
      # caller passed in: a settings tab mounted before the account enrolled
      # elsewhere holds `totp_confirmed_at: nil` and would otherwise skip the
      # check (GHSA-5g35-j8qr-j475). Must stay a `before_action?` validation
      # declared below `GuardAccountTakeover`.
      validate KilnCMS.Accounts.Validations.RequireCurrentFactorForReplacement,
        before_action?: true

      change KilnCMS.Accounts.Changes.GenerateRecoveryCodes

      # Audit log (#2241), in the transaction: the factor and its event commit together.
      change {KilnCMS.Security.Changes.Record,
              type: :second_factor_enrolled,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, changeset ->
                KilnCMS.Accounts.Changes.RequireEnrolmentProof.metadata(changeset, %{
                  "kind" => "totp"
                })
              end}

      # Tell the owner (#2247, decision 1a), after the commit: a first
      # enrollment and a replacement alike.
      change {KilnCMS.Accounts.Changes.NotifyFactorAdded, kind: :totp}
    end

    # Reset another person's two-step sign-in (#2536): for someone who lost
    # their authenticator app and every recovery code and has no passkey left,
    # which once a site requires a second factor (#2247) is otherwise a lockout
    # with no way back. Clears the authenticator app and recovery codes,
    # destroys every passkey and ends every session, in one transaction. On the
    # next sign-in they set up a factor again under #2247's enrolment rules.
    #
    # A standing platform admin's alone (as `:approve_restore_hold`), who
    # proves their own second factor first (as removing someone's passkey
    # does), for a live member of the console's site, never their own account.
    # Not on `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`: it opens the
    # account to whoever next proves its password, so it waits for the console
    # to have an origin of its own (ADR 0093). See `Changes.ResetSecondFactor`.
    update :reset_second_factor do
      description "Reset another account's two-step sign-in (standing platform admin only)."
      accept []
      require_atomic? false

      # A current code from the ADMIN's authenticator app, when their session
      # has no fresh second-factor mark.
      argument :code, :string, allow_nil?: true, sensitive?: true

      # A temporary admin must not be able to strip anyone's second factor:
      # the grant would outlive itself in every account it opened.
      validate {KilnCMS.Accounts.Validations.StandingAdminOnly,
                field: :id,
                message:
                  "only a standing admin can reset someone's two-step sign-in — a temporary admin cannot"}

      # The admin's own second factor, now: a session that verified one in the
      # last 15 minutes, or `code`, charged to the admin's shared budget. A
      # stolen or unattended admin session alone can't strip someone's factor.
      change KilnCMS.CMS.Changes.SaverVerifiedSecondFactor

      # The locked row: not the admin's own, not erased, a member of this
      # site, something to reset. Then the columns, and the passkeys after.
      change KilnCMS.Accounts.Changes.ResetSecondFactor

      # Every session, remember-me cookie and held sign-in: whoever got past a
      # factor the person lost must not stay signed in either.
      change KilnCMS.Accounts.Changes.RevokeAllTokens

      # The site's log, in the transaction, raising its `two_factor_disabled`
      # alert, and the instance log, so the platform sees every reset in one
      # place. The admin is the actor; the person the target.
      change {KilnCMS.Security.Changes.Record,
              type: :second_factor_reset,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, changeset ->
                KilnCMS.Accounts.Changes.ResetSecondFactor.counts(changeset)
              end}

      change {KilnCMS.Security.Changes.Record,
              type: :second_factor_reset,
              scope: :instance,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, changeset ->
                KilnCMS.Accounts.Changes.ResetSecondFactor.counts(changeset)
              end}

      # After the commit, so a reconnect cannot beat the revocation.
      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :second_factor_reset, after_commit?: true}

      # One mail to the person, after the commit, naming the admin.
      change {KilnCMS.Accounts.Changes.NotifyFactorRemoved, kind: :reset}
    end

    # The same reset, done on the server (#3844): the operator at a shell on
    # the host, through `KilnCMS.Release.reset_second_factor/2` and
    # `bin/kiln_cms rpc`. The only way to reset a platform admin's two-step
    # sign-in (`:reset_second_factor` above refuses one), and the way back for
    # an installation whose only platform admin lost every factor.
    #
    # The `:release_second_factor_reset` system actor's alone, by a policy
    # declared above the platform-admin bypass, so no person, an admin
    # included, can run it. No step-up (there is no person to ask), no
    # own-account or membership rule (there is no admin account and no
    # console site). Recorded in the log of every site the account belongs
    # to and in the instance log, with `via: "release"` and no actor. Every platform admin is
    # told by a platform notice, written in the transaction, so a reset no
    # admin hears of does not happen.
    update :reset_second_factor_from_server do
      description "Reset an account's two-step sign-in from the server (KilnCMS.Release.reset_second_factor/2)."
      accept []
      require_atomic? false

      change {KilnCMS.Accounts.Changes.ResetSecondFactor, via: :release}

      change KilnCMS.Accounts.Changes.RevokeAllTokens

      # One event in the log of every site the account belongs to, never a
      # site it doesn't (see the change), and one in the instance log.
      change KilnCMS.Accounts.Changes.RecordServerResetOnSites

      change {KilnCMS.Security.Changes.Record,
              type: :second_factor_reset,
              scope: :instance,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, changeset ->
                changeset
                |> KilnCMS.Accounts.Changes.ResetSecondFactor.counts()
                |> Map.put("via", "release")
              end}

      change KilnCMS.Accounts.Changes.AnnounceServerReset

      change {KilnCMS.Accounts.Changes.EvictSessions,
              reason: :second_factor_reset, after_commit?: true}

      change {KilnCMS.Accounts.Changes.NotifyFactorRemoved, kind: :reset}
    end

    # Replace the recovery-code set — requires a current authenticator code, so
    # an attacker on a stolen session can't mint themselves backup codes without
    # guessing it, and gets five guesses per fifteen minutes to try (#727).
    # Unused codes from the previous set stop working immediately.
    update :regenerate_totp_recovery_codes do
      description "Mint a fresh 2FA recovery-code set (invalidates the old one)."
      accept []
      require_atomic? false

      argument :code, :string, allow_nil?: false, sensitive?: true

      # The code is checked against the stored secret, not the caller's
      # possibly-stale struct (GHSA-5g35-j8qr-j475). First, above every read.
      change KilnCMS.Accounts.Changes.ReloadTotpFactor

      validate KilnCMS.Accounts.Validations.NotDemoSharedAccount

      # Above the validation on purpose — see the change's moduledoc. A wrong
      # code is the only one worth charging, and by the time the validation has
      # rejected it there is no hook left to charge from. Both run only on a
      # changeset still valid, as on `:disable_totp`: a refusal spends no
      # attempt, and a spent budget compares no code (GHSA-4854-24jg-q7j5) —
      # otherwise the errors past the throttle told the account's CURRENT code
      # from a wrong one, and a stolen session could recover it and mint
      # itself recovery codes.
      change KilnCMS.Accounts.Changes.ThrottleSecondFactor, only_when_valid?: true
      validate KilnCMS.Accounts.Validations.ValidTotpCode, only_when_valid?: true

      # `ValidTotpCode` checks the code against the struct the request loaded,
      # which may hold a factor an invitation's takeover has since removed
      # (#2453): the stranger would write recovery codes they know onto the
      # invitee's account. Refused under the row lock instead.
      change {KilnCMS.Accounts.Changes.GuardAccountTakeover, user_id: :id, lock: :no_key_update}

      change KilnCMS.Accounts.Changes.GenerateRecoveryCodes
    end

    # Second-factor fallback at the sign-in gate (#331): validate-and-burn one
    # recovery code atomically. Called pre-authentication as a system action
    # (`authorize?: false` from `TwoFactorController`) — the user isn't signed
    # in until this succeeds.
    update :consume_totp_recovery_code do
      description "Use (and invalidate) one 2FA recovery code."
      accept []
      require_atomic? false

      argument :code, :string, allow_nil?: false, sensitive?: true

      change KilnCMS.Accounts.Changes.ConsumeRecoveryCode

      # Audit log (#2241), in the transaction: a burned code always has its event.
      # The person is the record itself (this runs pre-auth, with no actor).
      change {KilnCMS.Security.Changes.Record,
              type: :recovery_code_used,
              user: fn record, _changeset -> record end,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn record, _changeset ->
                %{"remaining" => length(record.totp_recovery_hashes || [])}
              end}
    end

    # Turn 2FA off — requires a current code, and that code is now budgeted, so
    # an attacker on a stolen session can't remove the second factor by grinding
    # six digits at socket speed either (#727). Five attempts per account per
    # fifteen minutes, shared with the sign-in prompt so the two can't be spent
    # independently. `:setup_totp` above no longer has a door of its own to
    # turn the factor off (#754) — it cannot touch `totp_confirmed_at` at all.
    #
    # Also drops any staged `totp_pending_secret`, so an abandoned re-enrolment
    # (started, never confirmed) doesn't outlive the factor it was replacing.
    update :disable_totp do
      description "Disable 2FA (requires a current code)."
      accept []
      require_atomic? false

      argument :code, :string, allow_nil?: false, sensitive?: true

      # The code is checked against the stored secret, and the columns below
      # are cleared from what is stored, not from the caller's possibly-stale
      # struct (GHSA-5g35-j8qr-j475). First, above every read.
      change KilnCMS.Accounts.Changes.ReloadTotpFactor

      validate KilnCMS.Accounts.Validations.NotDemoSharedAccount

      # Not the last factor while a site requires one (#2247). Ahead of the
      # budget, which (like the code check) runs only on a changeset still
      # valid here: a refusal spends no attempt and compares no code.
      validate KilnCMS.Accounts.Validations.KeepsRequiredSecondFactor
      change KilnCMS.Accounts.Changes.ThrottleSecondFactor, only_when_valid?: true
      validate KilnCMS.Accounts.Validations.ValidTotpCode, only_when_valid?: true

      # Not guarded against an invitation's takeover (#2453): from a stale
      # session it can only clear the factor columns, which the takeover has
      # already cleared; it signs no one in and grants nothing.
      change set_attribute(:totp_secret, nil)
      change set_attribute(:legacy_totp_secret, nil)
      change set_attribute(:totp_confirmed_at, nil)
      change set_attribute(:totp_recovery_hashes, [])
      change set_attribute(:totp_pending_secret, nil)
      change set_attribute(:legacy_totp_pending_secret, nil)

      # Audit log (#2241), in the transaction.
      change {KilnCMS.Security.Changes.Record,
              type: :second_factor_removed,
              target: fn record, _changeset -> {"user", record.id} end,
              metadata: fn _record, _changeset -> %{"kind" => "totp"} end}

      # Tell the owner, after the commit.
      change {KilnCMS.Accounts.Changes.NotifyFactorRemoved, kind: :totp}
    end
  end

  policies do
    # The reset done on the server (#3844): the `:release_second_factor_reset`
    # system actor's alone (`KilnCMS.Release.reset_second_factor/2`). First,
    # above every bypass, so a person, an admin included, fails this policy
    # and no bypass below can save them: policies are ANDed, and a bypass
    # only skips the ones after it.
    policy action(:reset_second_factor_from_server) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :release_second_factor_reset,
                    action: :reset_second_factor_from_server}
    end

    # Let AshAuthentication run its sign-in/registration/reset machinery.
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # The hourly `expire_role_grants` trigger runs with no actor. Unconditional,
    # like `KilnCMS.Accounts.Token`'s: AshOban's scheduler *reads* the rows it will
    # sweep through the primary read before any worker writes, and a grant scoped
    # to `action(:expire_role_grant)` never matched that read — with a nil actor the
    # self-only read policy below filtered it to zero rows, so the sweep (and the
    # session eviction it exists for) silently never ran. `AshObanInteraction` only
    # matches AshOban's own scheduler/worker context.
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # Admins manage all users — listing accounts and assigning roles (RBAC
    # promotion happens here, never via self-registration). `PlatformAdmin`
    # re-checks a temporary admin grant's expiry at authorization time; see
    # that module.
    bypass KilnCMS.Accounts.Checks.PlatformAdmin do
      authorize_if always()
    end

    # A signed-in user may read their own record and change their own password.
    # And the known-device check reads the stamp columns of the one account a
    # cookie names, before anyone has signed in (`KilnCMS.Accounts.KnownDevice`).
    policy action_type(:read) do
      authorize_if expr(id == ^actor(:id))

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :known_device, action: :known_device_stamp}
    end

    # That read is the known-device check's alone: a person's own row is
    # already theirs through `:read`.
    policy action(:known_device_stamp) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :known_device, action: :known_device_stamp}
    end

    policy action(:change_password) do
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:update_profile) do
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:update_notification_prefs) do
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:set_nav_preset) do
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:set_status_marks) do
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:set_content_list_columns) do
      authorize_if expr(id == ^actor(:id))
    end

    # 2FA is strictly self-service: a user manages the second factor on their own
    # account only (the admin bypass above still lets an operator intervene).
    # `:consume_totp_recovery_code` runs pre-auth as a system call
    # (`authorize?: false` from the 2FA gate), so it needs no anonymous grant here.
    policy action([
             :setup_totp,
             :confirm_totp,
             :disable_totp,
             :regenerate_totp_recovery_codes
           ]) do
      authorize_if expr(id == ^actor(:id))
    end

    # Erasure is an operator action — admins only (covered by the admin bypass
    # above; this makes the intent explicit and forbids everyone else). And
    # the erasure of an unconfirmed, rejected registration (#2514), from
    # `Changes.EraseRejectedAccount` inside the rejection: the deciding admin
    # may be a site admin, who may not erase accounts, so it runs as the
    # registrations system actor, held by `Changes.GuardRegistrationErasure`
    # to that one rejection's account.
    policy action(:anonymize) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :registrations, action: :anonymize}
    end

    # First-run bootstrap (#1317): anyone may create the first admin while no
    # admin exists — after that this check forbids every caller, actor or not.
    # The race between two "no admin yet" readers is closed by the advisory
    # lock in `KilnCMS.Accounts.Bootstrap`, not here.
    policy action(:bootstrap_admin) do
      authorize_if KilnCMS.Accounts.Checks.NoAdminExists
    end

    # The passkey sign-in completion mints a session token — system-only
    # (`authorize?: false` from WebAuthn.authenticate/2 after assertion
    # verification). This filter-forbids ordinary authorized callers; the
    # admin bypass above would still pass, so the PasskeySessionToken
    # preparation ALSO refuses any actor-carrying call — no authorized path
    # (admin included) can mint a token for another account.
    policy action(:sign_in_with_passkey) do
      forbid_if always()
    end

    # Same shape for a site's identity provider (#1561): forbidden to every
    # authorized caller, and — because the admin bypass above would still pass —
    # the token preparation and `Changes.RegisterWithSiteSso` refuse any
    # actor-carrying call themselves.
    policy action([:sign_in_with_site_sso, :register_with_site_sso]) do
      forbid_if always()
    end

    # A site invitation's accepts (#2135): the same shape. Forbidden to every
    # authorized caller; `Changes.AcceptInvitation` refuses an actor-carrying
    # call itself, since the admin bypass above would pass this. Only
    # `KilnCMSWeb.InviteLive` calls them (`authorize?: false`), and the emailed
    # token is the credential.
    policy action([:register_with_invitation, :accept_invitation_with_password]) do
      forbid_if always()
    end

    # A magic link's takeover of an unconfirmed account (#2594): the same shape.
    # `Changes.ClaimUnconfirmedAccount` refuses an actor-carrying call, since
    # the admin bypass above would pass this.
    policy action(:take_over_by_magic_link) do
      forbid_if always()
    end

    # The identity provider's takeover of an unconfirmed account: the same shape.
    policy action(:take_over_by_sso) do
      forbid_if always()
    end

    # The sign-in unlock link (#2250): the same shape again. Forbidden to every
    # authorized caller; `SignInUnlockAction` refuses an actor-carrying call,
    # since the admin bypass above would pass this. The link is the credential.
    policy action([:request_sign_in_unlock, :redeem_sign_in_unlock]) do
      forbid_if always()
    end

    # Assigning the editorial role and consumer audiences is an admin action —
    # never self-service (a user must not grant themselves access). Covered by
    # the admin bypass above; explicit here to forbid everyone else.
    #
    # `:grant_temporary_role` and `:send_password_reset` are the same kind of
    # operator lever and get the same grant. The two that confer a tier also carry
    # `Validations.StandingAdminOnly`, because a *temporary* admin passes this.
    # `:expire_role_grant` is reached by the sweep through the AshOban bypass at
    # the top, and by an admin through the `PlatformAdmin` bypass.
    #
    # `:approve_restore_hold` lets an account held after a restore back in, so it
    # is the same lever again, and carries `StandingAdminOnly` too.
    #
    # `:lift_sign_in_pause` (#2511) takes the per-account bound on password
    # guessing off an account, so its run (`AdminSignInUnlock`) refuses a
    # temporary admin the same way; a generic action has no validation hook.
    #
    # `:reset_second_factor` (#2536) strips an account's second factor, so it
    # carries `StandingAdminOnly` too.
    policy action([
             :manage_access,
             :grant_temporary_role,
             :revoke_temporary_role,
             :send_password_reset,
             :approve_restore_hold,
             :lift_sign_in_pause,
             :reset_second_factor
           ]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Billing entitlements are system-only: only `KilnCMS.Billing.Entitlements`
    # (running `authorize?: false`) may reach this. As with
    # `:sign_in_with_passkey`, the admin bypass above would still pass a
    # `forbid_if`, so the SyncBillingAudiences change ALSO refuses any
    # actor-carrying call — no authorized path grants an entitlement by hand.
    policy action(:sync_billing_audiences) do
      forbid_if always()
    end

    # An operator report over every account's access columns. The admin bypass
    # above admits a platform admin; the task runs it `authorize?: false`.
    policy action(:legacy_audience_accounts) do
      forbid_if always()
    end

    # The same operator report shape as `:legacy_audience_accounts`.
    policy action(:removed_audience_accounts) do
      forbid_if always()
    end

    # And again.
    policy action(:account_wide_audience_accounts) do
      forbid_if always()
    end

    # Accounts held after a restore: the admin bypass above admits a platform
    # admin, and no one else may list them.
    policy action(:restore_held_accounts) do
      forbid_if always()
    end
  end

  changes do
    # Registration approval (#2251): the update that confirms an applicant's
    # address tells the admins of every site where they wait. On every update
    # rather than on `:confirm_new_user` alone, because three actions confirm
    # an unconfirmed account (see the change).
    change KilnCMS.Accounts.Changes.AnnouncePendingRegistration, on: [:update]

    # The five updates that confirm an unconfirmed account take its row
    # first and refuse an erased one (#2514): an erasure of a rejected,
    # unconfirmed registration may have committed while one of them waited,
    # and a confirmation, a new password or a session must not land on the
    # tombstone. The erasure checks `confirmed_at` under the same lock, so
    # one that waits for a confirmation keeps the account.
    #
    # The two platform-tier writes refuse an erased account too (#3010): a
    # tier or audiences given to a tombstone would put it back on the
    # rosters erasure took it off. Here rather than in the actions, because
    # a resource-wide change runs after the action's own changes, so the
    # hook runs after `GuardLastAdmin`'s: the bootstrap lock, then the users
    # row, the order erasing an admin takes them in. Declared above
    # `GuardLastAdmin`, demoting an admin while that admin is erased
    # deadlocks.
    change {KilnCMS.Accounts.Changes.LockAccount, user_id: :id},
      on: [:update],
      where: [
        action_is([
          :confirm_new_user,
          :reset_password_with_token,
          :accept_invitation_with_password,
          :take_over_by_magic_link,
          :take_over_by_sso,
          :manage_access,
          :grant_temporary_role,
          :revoke_temporary_role,
          # An erased account is not approved after a restore: it never signs
          # in again (`Changes.ApproveRestoreHold` refuses it on the row too).
          :approve_restore_hold
        ])
      ]

    # Nothing but the approval and an erasure may write a new password onto an
    # account held after a restore: the hold IS its `hashed_password`, so any
    # other write would lift it unapproved. These are the updates that could;
    # the drift test in `test/kiln_cms/accounts/restore_hold_doors_test.exs`
    # fails when another one appears. After `LockAccount`, so an erased
    # account is refused as erased first. See `Changes.RefuseRestoreHeld`.
    change KilnCMS.Accounts.Changes.RefuseRestoreHeld,
      on: [:update],
      where: [
        action_is([
          :change_password,
          :reset_password_with_token,
          :accept_invitation_with_password,
          :take_over_by_magic_link,
          :take_over_by_sso,
          :confirm_new_user,
          :setup_totp,
          :confirm_totp
        ])
      ]
  end

  attributes do
    uuid_primary_key :id

    # Must stay `public?` — AshAuthentication requires the password identity field
    # to be public. It is kept off the public author byline by the field policy
    # below (#183), which restricts email reads to admins / the user themselves.
    attribute :email, :ci_string do
      allow_nil? false
      public? true
    end

    # Public display name — used as the JSON-LD author on content this user
    # authored. Optional; falls back to no author when blank.
    attribute :name, :string do
      constraints max_length: KilnCMS.Limits.line()
      public? true
    end

    attribute :hashed_password, :string do
      allow_nil? false
      sensitive? true
    end

    attribute :confirmed_at, :utc_datetime_usec

    # Set when the account has been scrubbed via the `:anonymize` erasure action
    # (#212). Non-nil marks a tombstoned account (email/name no longer personal).
    attribute :anonymized_at, :utc_datetime_usec do
      public? true
    end

    # RBAC role. Defaults to the least-privileged role so self-registration
    # can never grant elevated access; promote via a separate admin action.
    # `public?` for the API schema, but never leaked on the author byline: the
    # field policy below restricts role reads to admins / the user themselves
    # (#183), so anonymous and bearer-other API callers can't read it.
    #
    # A `KnownAtom` (#3508), as `granted_role` and `audiences` below are: a
    # value a newer release wrote loads, and grants nothing
    # (`KilnCMS.Accounts.RoleGrant.tier/1`, `Scoping.audiences/2`).
    attribute :role, KilnCMS.Types.KnownAtom do
      constraints one_of: [:admin, :editor, :viewer]
      default :viewer
      allow_nil? false
      public? true
    end

    # A time-boxed elevation above `role` — "admin until Friday". `role` above
    # stays the standing tier for the whole life of the grant, and every tier
    # decision asks `KilnCMS.Accounts.RoleGrant.effective_role/1`, so expiry needs
    # nothing scheduled to take effect. See that module for why it is modelled this way
    # round; `:grant_temporary_role` is the only action that writes it.
    #
    # Access-control config, so `public? false` like `audiences`: it reaches no
    # API surface, and the field policy above therefore cannot cover it (field
    # policies only apply to public fields). See the comment there.
    attribute :granted_role, KilnCMS.Types.KnownAtom do
      constraints one_of: [:admin, :editor, :viewer]
      public? false
    end

    attribute :granted_role_expires_at, :utc_datetime_usec do
      public? false
    end

    # INERT since 1.0 (#1543): no access decision reads this column. Audiences
    # are per org, on `OrgMembership.audiences` (`Scoping.audiences/2`); the
    # membership-less fallback that read this column was deprecated in 0.12 and
    # removed at 1.0. It is kept, not dropped, because dropping it would destroy
    # the only record of what a legacy account held — `LegacyAudiencesWorker`
    # copies it onto a membership after each deploy — and 2.0 may drop it.
    # Billing still writes the cross-org union here (`Entitlements`), and the
    # GDPR export reports it. Not `public?` — access-control data.
    attribute :audiences, {:array, KilnCMS.Types.KnownAtom} do
      constraints items: [one_of: KilnCMS.CMS.Audiences.all()]
      default []
      allow_nil? false
      public? false
    end

    # Granular authoring scope (#332): the content types this editor may
    # create/update. Empty (the default) means no restriction — author any type,
    # so existing editors are unchanged; a non-empty list scopes the editor to
    # those types (e.g. `["post"]`). Admins ignore it (they bypass the content
    # authoring policies). Access-control config, so `public? false` like
    # `audiences`; set by an admin via `:manage_access`.
    attribute :editable_types, {:array, :string} do
      default []
      allow_nil? false
      public? false
    end

    # Granular RBAC read axis (#332 phase 2): the content types where an editor
    # sees non-published content (drafts/in-review/archived). Empty (default) =
    # all types — editors are unchanged; non-empty restricts editorial
    # visibility to those types (published content stays readable like any
    # signed-in consumer). Same conventions as `editable_types` above; the
    # per-org override lives on `OrgMembership` (see KilnCMS.Accounts.Scoping).
    attribute :readable_types, {:array, :string} do
      default []
      allow_nil? false
      public? false
    end

    # Per-field write grants (#332 slice 3): content-type name → the attribute
    # names the editor may change on existing documents of that type
    # (`%{"post" => ["title", "blocks"]}`). No entry for a type = no per-field
    # restriction (the default). Enforced by
    # KilnCMS.CMS.Changes.EnforceFieldGrants; per-org override on
    # `OrgMembership` (see KilnCMS.Accounts.Scoping.field_grant/3).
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

    # Per-user workflow-notification preferences (issue #46). Opt-out model:
    # every notification defaults on, and a user can mute each event for their
    # own account via `:update_notification_prefs`. `KilnCMS.Notifications`
    # honours these before enqueuing mail.
    # Personal account settings — kept off the public author byline by the field
    # policy below (#183), which restricts these to admins / the user themselves.
    # Edited via the self-service `:update_notification_prefs` action.
    attribute :notify_on_review_request, :boolean do
      default true
      allow_nil? false
      public? true
    end

    attribute :notify_on_publish, :boolean do
      default true
      allow_nil? false
      public? true
    end

    attribute :notify_on_return_to_draft, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # Editorial comments (#801). One switch for the whole feature — a reply on
    # a thread you are in, a thread of yours being resolved, and being
    # @mentioned. Split per-event and the useful setting ("stop the chatter,
    # keep the mentions") would still need all three toggled together, which is
    # the setting nobody finds.
    attribute :notify_on_comment, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # Registration approval (#2251): mail me when someone is waiting for
    # approval on a site I administer. Mutes the email only — the bell row is
    # always written (`KilnCMS.Notifications.Registrations`), so a muted admin
    # still sees the queue is waiting. One flag for every site the account
    # administers.
    attribute :notify_on_registration, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # Security alerts (#2245): email me a site's security alerts. Mutes the
    # email of SITE alerts only — the bell row is always written, and the
    # platform's alerts and the `alerts_silenced` notices ignore it. One flag
    # for every site the account administers; only the account holder can
    # change it (`Validations.OwnSecurityAlertMute`).
    attribute :notify_on_security_alert, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # Webhook health: email me when a webhook on a site I administer stops
    # getting its deliveries through, or is switched off for it
    # (`KilnCMS.Webhooks.HealthNotice`), or when a page still showed an item
    # after it was withdrawn (`KilnCMS.Readback.StillShownNotice`, #3980). Mutes
    # the email only — the bell row is always written. One flag for every site
    # the account administers.
    attribute :notify_on_webhook_failure, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # Backup reports (#2229): which backup runs a platform admin is emailed
    # about. `:failures` (the default) mails failed runs and runs that reached
    # only some off-site destinations, `:every_run` every run, `:off` none.
    # Mutes the email only: the bell row of a failed or partly off-site run is
    # always written. Only a platform admin is ever mailed, whatever this
    # says, and only the account holder can change it
    # (`Validations.OwnSecurityAlertMute`). `KnownAtom`, so a value a newer
    # release adds loads as unknown, which `KilnCMS.Notifications.backup_mail?/2`
    # treats as `:failures`.
    attribute :notify_on_backup, KilnCMS.Types.KnownAtom do
      default :failures
      allow_nil? false
      constraints one_of: [:failures, :every_run, :off]
      public? true
    end

    # How much of the console the sidebar shows (`KilnCMSWeb.ConsoleNav.sidebar/3`):
    # the daily author screens, or every screen. Per user and server-side, so it
    # follows them across devices and the first paint is already right.
    #
    # `:essentials` for an account created from now on. Accounts that existed
    # before this column were backfilled to `:everything` by its migration, which
    # adds the column with that default and only then switches the default —
    # nobody who already knows where Menus is finds it gone after an upgrade.
    # Personal, so it is in the self-or-admin field policy above. A `KnownAtom`
    # (#3508): `ConsoleNav.preset/1` draws everything for one it doesn't know.
    attribute :nav_preset, KilnCMS.Types.KnownAtom do
      constraints one_of: [:essentials, :everything]
      default :essentials
      allow_nil? false
      public? true
    end

    # The content list's status marks (#1323): `:words` says "Missing
    # translations" beside the state badge; `:trigrams` is the opt-in I-Ching
    # glyph that packs published / translated / scheduled into three lines.
    # Words for everyone by default — the glyph is a theme for people who
    # already read it, not something a new editor should have to decode. A
    # `KnownAtom` (#3508): one this release doesn't know reads as `:words`.
    attribute :status_marks, KilnCMS.Types.KnownAtom do
      constraints one_of: [:words, :trigrams]
      default :words
      allow_nil? false
      public? true
    end

    # The content list's custom-field columns (`KilnCMS.CMS.ListFields`):
    # `%{org_id => %{content type => [field name]}}`. Written only by
    # `:set_content_list_columns`; nil until someone picks a column, which reads
    # as no columns. Nullable and without a default, so the migration is plainly
    # additive for the release that does not know it.
    attribute :content_list_columns, :map do
      public? true
    end

    # Two-factor (TOTP) secret and enrolment timestamp (issue #331).
    # `sensitive?` keeps the secret out of inspect/logs and `public? false`
    # keeps both off every API surface — they're read only internally (by the
    # sign-in gate and the owner's enrolment UI). 2FA is "enabled" iff
    # `totp_confirmed_at` is set.
    #
    # Stored as vault ciphertext in `totp_secret_encrypted`, so a dump or backup of the database without
    # `SECRET_KEY_BASE` carries no working authenticator seed. The struct holds
    # the plaintext (`Vault.EncryptedBinary`). Read it through
    # `KilnCMS.Accounts.TotpSecrets.live/1`, which falls back to the legacy
    # plaintext column below for a row the backfill has not reached.
    attribute :totp_secret, KilnCMS.Keys.Vault.EncryptedBinary do
      source :totp_secret_encrypted
      sensitive? true
      public? false
    end

    # The plaintext column the secret lived in before it was encrypted
    # at rest. Expand/contract: every write of this release
    # clears it, `KilnCMS.Accounts.TotpSecretBackfill` moves what is left into
    # `totp_secret_encrypted`, and a later release drops the column. Never set
    # it to anything but `nil`.
    attribute :legacy_totp_secret, :binary do
      source :totp_secret
      sensitive? true
      public? false
    end

    attribute :totp_confirmed_at, :utc_datetime_usec do
      public? false
    end

    # A staged secret from `:setup_totp`, not yet proven (#754). Lets
    # enrolment run without touching `totp_secret`/`totp_confirmed_at` until
    # `:confirm_totp` proves the caller holds it and promotes it — so
    # generating one can never by itself weaken or disable an existing,
    # confirmed factor. Encrypted like `totp_secret`; read it through
    # `KilnCMS.Accounts.TotpSecrets.pending/1`.
    attribute :totp_pending_secret, KilnCMS.Keys.Vault.EncryptedBinary do
      source :totp_pending_secret_encrypted
      sensitive? true
      public? false
    end

    # The plaintext column the staged secret lived in, as `legacy_totp_secret`.
    attribute :legacy_totp_pending_secret, :binary do
      source :totp_pending_secret
      sensitive? true
      public? false
    end

    # SHA-256 hashes of the unused one-time recovery codes (#331 phase 2);
    # plaintext is shown once at generation and never stored. Managed only by
    # the dedicated actions (generate / consume / disable).
    attribute :totp_recovery_hashes, {:array, :string} do
      allow_nil? false
      default []
      sensitive? true
      public? false
      writable? false
    end

    # When the account was created (#2247): where a required second factor's
    # grace period starts, at the earliest. Accounts that existed before this
    # column carry the time it was added, so none of them starts out overdue.
    create_timestamp :inserted_at do
      public? false
    end
  end

  relationships do
    has_many :authored_pages, KilnCMS.CMS.Page do
      destination_attribute :author_id
    end

    has_many :authored_posts, KilnCMS.CMS.Post do
      destination_attribute :author_id
    end

    # The `api_key` strategy trusts this relationship to be *valid* keys only, so
    # revoked/expired keys are filtered out here (not at sign-in time).
    #
    # An erased account's API key never signs in, revoked or not: an account
    # erased before erasure revoked keys can still hold live ones
    # (`ErasureBackfill` revokes them). Filtering here, rather
    # than on the sign-in read, makes such a key take the same path as a
    # revoked one, so the refusal cannot be told apart from any other.
    #
    # So does a key whose scope this release does not know (#2604): a scope a
    # newer release minted loads as an `UnknownAtom` and must authenticate as
    # nothing, since it may be narrower than read. This filter is the SOLE
    # gate: the content policies' drafts-only clamps match `:draft_write` and
    # do not refuse reads for an unknown scope. No log line: the key is simply
    # not found, and logging it would cost an extra read on the
    # unauthenticated path.
    #
    # Nor does the key of an account held after a restore
    # (`KilnCMS.Accounts.RestoreHold`): restore.sh revoked every key, and this
    # refuses one minted since, the same indistinguishable way.
    has_many :valid_api_keys, KilnCMS.Accounts.ApiKey do
      filter expr(
               is_nil(revoked_at) and expires_at > now() and is_nil(user.anonymized_at) and
                 not user.restore_held? and
                 access in ^KilnCMS.Accounts.ApiKey.Scope.known()
             )
    end

    # Org memberships (epic #336): which organizations this (global) user belongs
    # to, and their per-org role. The authoring policies still read `role` off the
    # user for now; a later PR moves the effective-role source onto the membership.
    has_many :org_memberships, KilnCMS.Accounts.OrgMembership do
      destination_attribute :user_id
    end
  end

  calculations do
    # Whether a site membership of this account was ever removed, going by the
    # security log (`role_revoked`, `change: removed`, from the membership's
    # `:destroy`). Every site's log is asked, through each one's
    # `(org_id, target_id)` index. Only the two operator reads above use it.
    calculate :removed_from_site?,
              :boolean,
              expr(
                fragment(
                  "EXISTS (SELECT 1 FROM organizations o JOIN security_events e ON e.org_id = o.id AND e.target_id = ? WHERE e.type = 'role_revoked' AND e.metadata->>'change' = 'removed')",
                  id
                )
              )

    # Held after a database restore, until a platform admin approves the
    # account (`KilnCMS.Accounts.RestoreHold`): restore.sh writes a sentinel
    # into `hashed_password`. Not public, like the hash itself.
    calculate :restore_held?,
              :boolean,
              expr(fragment("starts_with(?, ?)", hashed_password, ^@restore_held_prefix))
  end

  aggregates do
    count :authored_page_count, :authored_pages
    count :authored_post_count, :authored_posts
  end

  identities do
    identity :unique_email, [:email]
  end
end
