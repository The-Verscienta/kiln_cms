defmodule KilnCMS.Billing.Membership do
  @moduledoc """
  One reader's subscription to one `KilnCMS.Billing.MembershipTier`.

  An active membership is what grants its tier's audience to the user, via
  `KilnCMS.Billing.Entitlements.recompute/1`. The row is the local mirror of a
  subscription the payment provider owns: the provider is the source of truth for
  status, and every transition here is driven by a signature-verified webhook.

  ## Not to be confused with `KilnCMS.Accounts.OrgMembership`

  Two different "membership" concepts live in this codebase. `OrgMembership` is
  *editorial*: which organizations a user belongs to and their RBAC tier there.
  This resource is *commercial*: what a reader pays for. They meet in exactly one
  place — the entitlement recompute writes the resolved audiences onto both the
  user and their `OrgMembership` — and nowhere else. Human-facing copy says
  "membership" for this and "team member" for that, matching `/editor/team`.

  ## Statuses

    * `:incomplete` — created before redirecting to checkout, so the provider
      session can carry a stable membership id. Grants nothing.
    * `:active` — paid and current. Grants.
    * `:past_due` — a payment failed and the provider is retrying (dunning).
      **Still grants**: the provider keeps the subscription alive through its
      retry schedule, and locking a member out mid-dunning would punish them for
      an expiring card. Revocation waits for the provider to give up.
    * `:canceled` — terminal. Grants nothing.
    * `:comped` — granted by an admin with no provider subscription behind it.
      Grants. This exists so a complimentary membership reads coherently in the
      member UI *and* survives the recompute, which treats any tier-claimed
      audience as billing-owned (see `KilnCMS.Billing.Entitlements`).

  Provider state is applied **only** by the webhook worker and the reconcile
  sweep; `:apply_provider_state` is `forbid_if always()` so no human — admin
  included — can hand-edit it into disagreement with the provider. Comping is the
  sanctioned admin lever, and it is refused over a row the provider may still
  bill (`KilnCMS.Billing.Errors.StillBilled`, #3156): a comped row ignores every
  provider event, so the operator cancels the subscription at the provider
  first and comps once the cancellation has arrived.
  """
  use Ash.Resource,
    domain: KilnCMS.Billing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @statuses [:incomplete, :active, :past_due, :canceled, :comped]

  # The statuses that grant their tier's audience. `:past_due` is deliberately
  # here; see the moduledoc.
  @entitling [:active, :past_due, :comped]

  @statuses_sql Enum.map_join(@statuses, ", ", &"'#{&1}'")

  postgres do
    table "billing_memberships"
    repo KilnCMS.Repo

    references do
      reference :tier, on_delete: :restrict
    end

    custom_indexes do
      # The webhook resolution path probes both provider ids; Postgres does not
      # index them for us.
      index [:provider_subscription_id]
      index [:provider_customer_id]
      index [:user_id]

      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:user_id],
        name: "billing_memberships_user_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end

    # Same reasoning as `KilnCMS.Billing.Settings`: Ash casts this column to an
    # atom on read, and this one sits directly on the entitlement path.
    check_constraints do
      check_constraint :status, "billing_memberships_status_must_be_known",
        check: "status IN (#{@statuses_sql})"
    end
  end

  actions do
    defaults [:read]

    # Created before redirecting to checkout so the provider session metadata can
    # carry a stable membership id. Upserts, so re-clicking "join" reuses an
    # abandoned or ended row rather than violating the identity.
    #
    # A restart over a `:canceled` row drops the old subscription (#3157):
    # its id, period end and cancel flag describe a subscription that is over.
    # The old subscription's late events still resolve to the row (by the
    # membership id in their metadata); what changes is
    # `KilnCMS.Billing.EventGuard`'s verdict on them. With no stored id it
    # ignores a terminal one as `:other_subscription` and an older one as
    # `:out_of_order` (the stamp is kept). A non-terminal one created in the
    # same second as the stamp still applies: the guard's equal-stamp rule
    # protects only a `:canceled` row, and the row is now `:incomplete`.
    #
    # A restart over an `:incomplete` row keeps them: that subscription is
    # the checkout still in progress (say, mid payment challenge), and
    # dropping its id would let a comp through `:comp`'s guard while it can
    # still be paid (#3156). A new checkout replaces it under the guard's
    # rules for an `:incomplete` row. The provider customer is kept either
    # way: checkout reuses it so the member is not duplicated at the
    # provider, and the billing portal needs it.
    create :start do
      accept [:user_id, :tier_id]
      upsert? true
      upsert_identity :one_per_user_and_tier

      upsert_fields [
        :status,
        :provider_subscription_id,
        :current_period_end,
        :cancel_at_period_end
      ]

      # Only an abandoned or ended row restarts. A re-click on a live one
      # (`:active`, `:past_due`, `:comped`) must not demote it to `:incomplete`:
      # that drops its audience and bypasses the audit trail (#2747). The
      # condition is in the `ON CONFLICT ... DO UPDATE ... WHERE`, so it holds
      # against a second tab racing the first, not just against a stale read.
      # A refused upsert hands back the existing row (flagged
      # `upsert_skipped`) rather than a StaleRecord error, so the caller
      # branches on the row's status instead of matching error classes.
      upsert_condition expr(status not in ^@entitling)
      return_skipped_upsert? true

      # The account's row first, refusing an erased one (#2514): `user_id` has
      # no foreign key, so nothing else would make an erasure of a rejected
      # registration wait for this row, or this row for it.
      change KilnCMS.Accounts.Changes.LockAccount

      # A fresh row starts with no subscription. On conflict the three fields
      # are computed from the existing row (an atomic in an upsert evaluates
      # against it, not against the inserted values): cleared on a
      # `:canceled` row, kept on an `:incomplete` one (see above).
      change set_attribute(:status, :incomplete)
      change set_attribute(:provider_subscription_id, nil)
      change set_attribute(:current_period_end, nil)
      change set_attribute(:cancel_at_period_end, false)

      change atomic_update(
               :provider_subscription_id,
               expr(if status == :canceled, do: nil, else: provider_subscription_id)
             )

      change atomic_update(
               :current_period_end,
               expr(if status == :canceled, do: nil, else: current_period_end)
             )

      change atomic_update(
               :cancel_at_period_end,
               expr(if status == :canceled, do: false, else: cancel_at_period_end)
             )

      # Nothing to sell to an account whose registration here awaits approval
      # or was rejected (#2251): its membership row grants nothing.
      validate KilnCMS.Billing.Validations.RegistrationApproved
    end

    # The single write path for provider-driven state. Recomputes entitlements and
    # records an audit event in the same transaction, so status, audiences and the
    # trail can never disagree.
    update :apply_provider_state do
      accept [
        :status,
        :provider_customer_id,
        :provider_subscription_id,
        :current_period_end,
        :cancel_at_period_end,
        :last_provider_event_at
      ]

      require_atomic? false

      # Threaded into the audit row so a replay investigation can trace which
      # provider event caused which grant.
      argument :provider_event_id, :string

      # What the event says about itself, for `Changes.GuardProviderEvent`
      # (#2749). All optional: a caller that passes no `event_kind` is not
      # guarded, which is what an operator-driven reconcile wants.
      #
      #   * `event_kind` — `:event` for a delivered webhook, `:live` for a state
      #     retrieved from the provider on the spot (checkout completion), which
      #     is newer than any event and so exempt from the stale check;
      #   * `event_subscription_id` — the subscription the event is about;
      #   * `event_created_at` — the provider's `created` stamp for the event.
      argument :event_kind, :atom, constraints: [one_of: [:event, :live]]
      argument :event_subscription_id, :string
      argument :event_created_at, :utc_datetime_usec

      # What caused a transition no provider event did, for the trail row's
      # `metadata` (`"source"`): `:reconcile` for the reconcile sweep (#3304),
      # whose `provider_event_id` is nil. Unset for a delivered event.
      argument :source, :atom, constraints: [one_of: [:reconcile]]

      # The account's row before this one (`KilnCMS.Accounts.AccountLock`'s
      # lock order). The recompute in `RecordTransition` takes it anyway, but
      # only after this row's UPDATE: an erasure holding the account and
      # cancelling this membership then deadlocked with it. For an erased
      # account the transition is a successful no-op (#2774): a renewal
      # webhook must not revive the membership erasure cancelled, and must
      # settle rather than retry. See the change.
      change KilnCMS.Billing.Changes.SettleErasedAccount

      # Re-checks the event's ordering and subscription identity under the
      # row lock, after the account's (lock order), and settles a superseded
      # event as a no-op (#2749).
      change KilnCMS.Billing.Changes.GuardProviderEvent

      change KilnCMS.Billing.Changes.RecordTransition
    end

    # A complimentary membership: no provider subscription, still entitling.
    create :comp do
      accept [:user_id, :tier_id, :note]
      upsert? true
      upsert_identity :one_per_user_and_tier

      # Like `:start`, the old subscription's id, period end and cancel flag
      # go (a comped row would otherwise show a stale "Renews on" date); the
      # provider customer stays.
      # `:activated_at` is stamped by `RecordTransition`, which keeps a stored
      # first activation on conflict (#3704).
      upsert_fields [
        :status,
        :note,
        :activated_at,
        :provider_subscription_id,
        :current_period_end,
        :cancel_at_period_end
      ]

      # Never over a row the provider may still bill (#3156): a comped row
      # ignores every provider event, so the provider would go on charging a
      # member whose cancellation or failed payment never reached the row.
      # `:incomplete` with a subscription id counts, since a checkout in the
      # middle of a payment challenge can still be paid. The condition is in
      # the `ON CONFLICT ... DO UPDATE ... WHERE`, so it holds against a
      # provider event committing at the same moment; a refused upsert hands
      # the row back flagged `upsert_skipped`, which `RefuseBilledComp` turns
      # into `Errors.StillBilled`.
      upsert_condition expr(
                         not (status in [:active, :past_due, :incomplete] and
                                not is_nil(provider_subscription_id))
                       )

      return_skipped_upsert? true

      # As `:start`: the account's row first, refusing an erased one (#2514).
      change KilnCMS.Accounts.Changes.LockAccount

      change set_attribute(:status, :comped)
      change set_attribute(:provider_subscription_id, nil)
      change set_attribute(:current_period_end, nil)
      change set_attribute(:cancel_at_period_end, false)

      # Before `RecordTransition`, so a refusal appends no trail row,
      # recomputes nothing and announces nothing.
      change KilnCMS.Billing.Changes.RefuseBilledComp
      change KilnCMS.Billing.Changes.RecordTransition
    end

    update :uncomp do
      accept []
      require_atomic? false
      # As `:apply_provider_state`: the account's row first, a no-op for an
      # erased account.
      change KilnCMS.Billing.Changes.SettleErasedAccount
      change set_attribute(:status, :canceled)
      # `RecordTransition` stamps `canceled_at` on the way into `:canceled`,
      # and leaves it alone on a row that is already canceled (#3301).
      change KilnCMS.Billing.Changes.RecordTransition
    end

    # The reconcile sweep's bookkeeping (#3878): when it last asked the provider
    # about this row, what the answer was, and when it last warned about it.
    # `KilnCMS.Billing.ReconcileWorker` sorts by the first, which is what keeps
    # rows nobody can repair from starving the rest.
    #
    # One UPDATE of these columns and nothing else: not a transition, so no
    # account lock, no trail row and no recompute, and `updated_at` stays
    # (`:stale` reads it as the age of a row no event has stamped). Writes only
    # columns no other action does, so it cannot undo a webhook's write.
    # System-only, like `:apply_provider_state`.
    update :record_reconcile_check do
      accept [:reconcile_checked_at, :reconcile_outcome, :reconcile_warned_at]

      # An attribute the changeset already changes gets no update default.
      change atomic_update(:updated_at, expr(updated_at))
    end

    # GDPR erasure (#212 × #337 Phase 2): terminate the membership locally and
    # drop the provider identifiers, while KEEPING the row so the entitlement
    # audit trail stays referentially intact.
    #
    # System-only, like `:apply_provider_state`: this must not be a lever a human
    # can pull to sever billing state by hand.
    update :anonymize do
      accept []
      require_atomic? false

      # Before the status change, which it asks about: a membership already
      # canceled keeps the date it ended, as `RecordTransition` keeps it.
      change set_attribute(:canceled_at, &DateTime.utc_now/0),
        where: [attribute_does_not_equal(:status, :canceled)]

      change set_attribute(:status, :canceled)
      change set_attribute(:provider_customer_id, nil)
      change set_attribute(:provider_subscription_id, nil)
      change set_attribute(:note, nil)
    end

    read :for_user do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id))
      prepare build(load: [:tier], sort: [inserted_at: :desc])
    end

    # Entitlement input: every membership that should grant, for one user, across
    # ALL organizations.
    #
    # `multitenancy :bypass` because the answer is inherently cross-org —
    # `User.audiences` is a single global column, so the recompute must see the
    # user's whole commercial picture, not one site's slice. The per-org values it
    # writes are derived from `org_id` on each row it finds.
    # Deliberately does NOT load `:tier`: a `belongs_to` load off a bypassed read
    # raises `Ash.Error.Invalid.TenantRequired` under strict tenancy, because the
    # tier is tenant-scoped and this query has no tenant. The caller
    # (`KilnCMS.Billing.Entitlements`) resolves tier audiences with its own
    # bypassed read and joins them in memory.
    read :entitling_for_user do
      multitenancy :bypass
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id) and status in ^@entitling)
      prepare build(select: [:id, :org_id, :user_id, :tier_id, :status])
    end

    # Every membership a person holds, across ALL organizations, in any status.
    #
    # `multitenancy :bypass` because both callers are inherently cross-org: a GDPR
    # export answers "what do you hold about me" for the whole instance, and
    # erasure must reach every row regardless of which host the request arrived
    # on. Callers re-scope any follow-up WRITE with each row's own `org_id`.
    read :all_for_user do
      multitenancy :bypass
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id))
      prepare build(sort: [inserted_at: :desc])
    end

    # Webhook resolution. `multitenancy :bypass` per the sanctioned exception
    # (`KilnCMS.Newsletter.Subscriber.by_unsubscribe_token`): the org is unknown
    # until the row is found, and the caller re-scopes every follow-up write with
    # the found row's own `org_id`.
    read :by_subscription do
      get? true
      multitenancy :bypass
      argument :provider_subscription_id, :string, allow_nil?: false
      filter expr(provider_subscription_id == ^arg(:provider_subscription_id))
      prepare build(load: [:tier])
    end

    read :by_customer do
      multitenancy :bypass
      argument :provider_customer_id, :string, allow_nil?: false
      filter expr(provider_customer_id == ^arg(:provider_customer_id))
      # Does NOT load `:tier`: a `belongs_to` load off a bypassed read raises
      # `Ash.Error.Invalid.TenantRequired` under strict tenancy (see
      # `:entitling_for_user`). `KilnCMS.Billing.Webhooks` reads the tier itself,
      # tenanted by each row's own `org_id`.
    end

    # Memberships whose provider events we probably missed. Backs the reconcile
    # sweep. All hold a provider subscription, the thing to ask about, and:
    #
    #   * a paying row's period ended before the cutoff; or
    #   * a paying row has no stored period end (#3878), so only its age says
    #     anything; or
    #   * the row is still `:incomplete` (#3878): the member may have paid, and
    #     the event that said so was lost.
    #
    # An `:incomplete` row with NO subscription id is never here, and the sweep
    # cannot reach it: there is nothing to ask the provider about. A member who
    # paid while its `checkout.session.completed` was lost stays `:incomplete`
    # until an operator resends that event.
    #
    # The age of the last two is that of the last provider event applied, or of
    # the row's last write when none was (`:record_reconcile_check` does not
    # count as one).
    read :stale do
      argument :before, :utc_datetime_usec, allow_nil?: false

      filter expr(
               not is_nil(provider_subscription_id) and
                 ((status in [:active, :past_due] and current_period_end < ^arg(:before)) or
                    ((status == :incomplete or
                        (status in [:active, :past_due] and is_nil(current_period_end))) and
                       (last_provider_event_at < ^arg(:before) or
                          (is_nil(last_provider_event_at) and updated_at < ^arg(:before)))))
             )
    end
  end

  policies do
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # A member reads their own memberships (`/account`); an org admin reads the
    # site's.
    #
    # The system actor is admitted alongside them (#1402): a paid membership is
    # what grants an audience and a newsletter tier segment, so
    # `KilnCMS.Newsletter.TierSync` has to see the memberships it is syncing.
    # The self grant is unaffected — `^actor(:id)` templates to nil for an
    # actor with no `:id`, and `user_id` is `allow_nil? false`, so that clause
    # matches no row for a system actor.
    policy action_type(:read) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: [:accounts, :billing, :newsletter]}
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if expr(user_id == ^actor(:id))
    end

    # Starting checkout is self-service, for yourself only.
    policy action(:start) do
      authorize_if expr(user_id == ^actor(:id))
    end

    # Comping is a per-site product decision.
    policy action([:comp, :uncomp]) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
    end

    # Provider state is applied only by the verified webhook worker and the
    # reconcile sweep, whose bookkeeping is its own; `:anonymize` only by GDPR erasure. Unlike
    # `KilnCMS.Accounts.User`, this resource has NO admin bypass, so
    # `forbid_if always()` genuinely closes these actions to every person —
    # admin included — and the system actor is now named here (#1402) instead
    # of reaching around the block with `authorize?: false`.
    policy action([:apply_provider_state, :record_reconcile_check, :anonymize]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :billing}
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    attribute :user_id, :uuid do
      allow_nil? false
      public? false
    end

    attribute :status, :atom do
      allow_nil? false
      default :incomplete
      constraints one_of: @statuses
      public? true
    end

    # Provider identifiers. Not public: they are pseudonymous references to a
    # subprocessor's records and have no business on an API surface.
    attribute :provider_customer_id, :string, public?: false
    attribute :provider_subscription_id, :string, public?: false

    # Display only ("renews on…"). Revocation follows the provider's status, not
    # a local timer — see `KilnCMS.Billing.Subscriptions`.
    attribute :current_period_end, :utc_datetime_usec, public?: true

    attribute :cancel_at_period_end, :boolean do
      allow_nil? false
      default false
      public? true
    end

    # The provider's `created` stamp of the last event applied to this row, so a
    # late or retried event that predates it is not applied over newer state
    # (#2749). Seconds resolution. Null until the first guarded event; a null
    # accepts anything. Not public: it is bookkeeping, not a field of the
    # membership.
    attribute :last_provider_event_at, :utc_datetime_usec, public?: false

    # The reconcile sweep's bookkeeping (#3878), written only by
    # `:record_reconcile_check`: when the provider was last asked about this
    # row, the answer (`"changed"`, `"unchanged"`, `"failed"` or why it was
    # ignored), and when that was last logged as a warning. Null until the
    # first check. Not public, like the stamp above.
    attribute :reconcile_checked_at, :utc_datetime_usec, public?: false
    attribute :reconcile_outcome, :string, public?: false
    attribute :reconcile_warned_at, :utc_datetime_usec, public?: false

    attribute :activated_at, :utc_datetime_usec, public?: true
    attribute :canceled_at, :utc_datetime_usec, public?: true

    # Why a membership was comped. Operator-facing, never shown to the member.
    attribute :note, :string, public?: false

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
    end

    belongs_to :tier, KilnCMS.Billing.MembershipTier do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    # `org_id`-scoped per the #336 convention for tenant-scoped resources.
    identity :one_per_user_and_tier, [:org_id, :user_id, :tier_id]
  end

  @doc "Every valid status."
  def statuses, do: @statuses

  @doc "The statuses that grant their tier's audience."
  def entitling_statuses, do: @entitling

  @doc "Whether `status` grants its tier's audience."
  def entitling?(status), do: status in @entitling
end
