defmodule KilnCMS.Newsletter.Subscriber do
  @moduledoc """
  A newsletter subscriber — an external email address that has opted in to
  receive newsletters. Distinct from `KilnCMS.Accounts.User`: a subscriber has
  no login and no password, only an address, an opt-in status, and tokens for
  the public confirm/unsubscribe links.

  Double opt-in: a public `:subscribe` lands on `:pending` and mails a
  confirmation link (`KilnCMS.Newsletter.Changes.SendConfirmationEmail`);
  clicking it (`:confirm`) flips to `:confirmed`, and only confirmed subscribers
  are mailed. `:unsubscribe` is honoured indefinitely via a stored
  (non-expiring) token so links in old newsletters keep working.

  Admin-managed; the public subscribe/confirm/unsubscribe flows run
  `authorize?: false` behind token verification (mirroring
  `KilnCMS.Mail.SuppressedRecipient`).
  """
  use Ash.Resource,
    domain: KilnCMS.Newsletter,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  admin do
    resource_group :system
    table_columns [:email, :name, :status, :confirmed_at, :inserted_at]
  end

  postgres do
    table "newsletter_subscribers"
    repo KilnCMS.Repo

    custom_indexes do
      # The member link (#3009): `Newsletter.forget_member/2` (inside every
      # erasure's transaction, once per site) and `KilnCMS.Accounts.ErasureBackfill`
      # filter on `user_id`. `all_tenants?` keeps it the leading column, so the
      # backfill's tenant-less read seeks too and a site-scoped one still does.
      # CONCURRENTLY: a plain build blocks this table's writes.
      index [:user_id],
        name: "newsletter_subscribers_user_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end
  end

  actions do
    defaults [:read, :destroy]

    # Public opt-in. Upserts on email so a repeat sign-up refreshes the name
    # without resetting an existing subscriber's status or tokens (upsert_fields
    # is name-only) — a confirmed subscriber re-submitting the form stays
    # confirmed, and an unsubscribed one is not silently re-subscribed.
    create :subscribe do
      accept [:email, :name]
      upsert? true
      upsert_identity :unique_email
      upsert_fields [:name]

      # Postgres can't store U+0000 or invalid UTF-8. A display name with
      # either is cleaned rather than refused: it isn't worth turning a
      # sign-up away over. The address is refused (`EmailAddress` below tells
      # the visitor).
      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :name) do
          name when is_binary(name) ->
            Ash.Changeset.force_change_attribute(
              changeset,
              :name,
              KilnCMS.StorableText.strip(name)
            )

          _none ->
            changeset
        end
      end

      validate {KilnCMS.StorableText.Validation, fields: [:email]}
      validate KilnCMS.Newsletter.Validations.EmailAddress

      change set_attribute(:status, :pending)
      change set_attribute(:confirm_token, &KilnCMS.Newsletter.Subscriber.generate_token/0)
      change set_attribute(:unsubscribe_token, &KilnCMS.Newsletter.Subscriber.generate_token/0)

      # The half of double opt-in that was missing until #586: mail the link.
      # Only a `:pending` result is mailed, so the upsert above stays
      # non-resurrecting — see the change's moduledoc. Charged first against a
      # per-address cooldown (#2500), which withholds the mail, never the
      # sign-up.
      change KilnCMS.Newsletter.Changes.ThrottleConfirmation
      change KilnCMS.Newsletter.Changes.SendConfirmationEmail
    end

    # Link a paying member to their subscriber row (#337 Phase 2).
    #
    # `upsert_fields [:user_id]` applies the SAME non-resurrection rule as
    # `:subscribe` above: an existing row's `status` is never touched, so an
    # UNSUBSCRIBED person who buys a membership gets linked but stays
    # unsubscribed. That is the "opt out of email without cancelling your paid
    # subscription" requirement, enforced by the action rather than by callers
    # remembering.
    #
    # A brand-new row lands `:pending`, not `:confirmed`: paying for access is not
    # consent to marketing email, and this subscriber model is double opt-in
    # throughout. Change the `set_attribute(:status, …)` below to `:confirmed` if
    # your jurisdiction and policy treat purchase as the consent event.
    create :link_member do
      accept [:email, :name]
      upsert? true
      upsert_identity :unique_email
      upsert_fields [:user_id]

      argument :user_id, :uuid, allow_nil?: false

      change set_attribute(:user_id, arg(:user_id))
      change set_attribute(:status, :pending)
      change set_attribute(:confirm_token, &KilnCMS.Newsletter.Subscriber.generate_token/0)
      change set_attribute(:unsubscribe_token, &KilnCMS.Newsletter.Subscriber.generate_token/0)
    end

    # Self-service opt-in from `/account`. Consent given while signed in to a
    # verified account is the double-opt-in equivalent — the link-click exists to
    # prove the address belongs to the person, which the session already does.
    update :resubscribe do
      accept []
      change set_attribute(:status, :confirmed)
      change set_attribute(:confirmed_at, &DateTime.utc_now/0)
      change set_attribute(:unsubscribed_at, nil)
    end

    # Every subscriber row linked to one account, across organizations — the
    # member's own newsletter state on each site they belong to. Self-only
    # (#2991): see the blanket policy.
    read :for_user do
      multitenancy :bypass
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id))
    end

    # Erasure (#2991): delete the rows linked to an account being erased
    # (`KilnCMS.Newsletter.forget_member/1`, called from
    # `KilnCMS.Accounts.Changes.AnonymizeUser`). Deleted rather than detached:
    # the row is the person's address and consent, and a detached row would
    # keep mailing the address the erasure was asked to forget. Segment
    # memberships go with it (`on_delete: :delete` on the join table).
    # System-only; see the policy below.
    destroy :forget_member do
      description "Delete an erased account's linked subscriber rows (system-only)."
    end

    # Double opt-in: the subscriber clicked the confirmation link.
    #
    # Only a `:pending` row may be confirmed (#1690). A reader who unsubscribed
    # keeps their old confirmation link in their inbox; clicking it must not
    # quietly undo the unsubscribe — consent withdrawn is re-given by
    # subscribing again, which mails a fresh link. Declared before the change,
    # so it reads the row's current status, not the one being written.
    update :confirm do
      accept []

      validate attribute_equals(:status, :pending),
        message: "only a pending subscriber can be confirmed"

      change set_attribute(:status, :confirmed)
      change set_attribute(:confirmed_at, &DateTime.utc_now/0)
    end

    # Honoured indefinitely (stored token, no expiry). Consent, not deliverability
    # — deliberately distinct from bounce-suppression (`SuppressedRecipient`).
    update :unsubscribe do
      accept []
      change set_attribute(:status, :unsubscribed)
      change set_attribute(:unsubscribed_at, &DateTime.utc_now/0)
    end

    # Confirmed subscribers, optionally scoped to one segment. The single source
    # of truth for "who gets this newsletter" — used by the send fan-out.
    read :confirmed do
      argument :segment_id, :uuid, allow_nil?: true

      filter expr(
               status == :confirmed and
                 (is_nil(^arg(:segment_id)) or exists(segments, id == ^arg(:segment_id)))
             )
    end

    # The console's subscriber list (#3008): newest first, keyset-paged, and
    # narrowed to addresses containing `query` when one is given. `:ci_string`
    # on both sides makes the match case-insensitive. Admin-only: the blanket
    # policy admits `OrgAdmin`, and its `forbid_unless` refuses the newsletter
    # system actor (and everyone else) for any action it does not name, this
    # one included. The self bypass does not name it either.
    read :admin_list do
      argument :query, :ci_string do
        allow_nil? true
        constraints max_length: KilnCMS.Limits.identifier()
      end

      filter expr(is_nil(^arg(:query)) or contains(email, ^arg(:query)))

      prepare build(sort: [inserted_at: :desc, id: :desc])

      pagination keyset?: true,
                 offset?: false,
                 countable: false,
                 required?: false,
                 default_limit: 50
    end

    # Public token lookups (confirm/unsubscribe links). Non-identity fields, so
    # they're explicit filtered reads rather than `get_by`.
    #
    # DELIBERATE GLOBAL READS (#419): the org is unknown until the row is
    # found — the token itself is the secret, and the caller re-scopes the
    # follow-up write with the found row's `org_id`. `multitenancy :bypass` is
    # the sanctioned per-action exception under the strict `global?: false`
    # resource default.
    read :by_confirm_token do
      get? true
      multitenancy :bypass
      argument :token, :string, allow_nil?: false
      filter expr(confirm_token == ^arg(:token))
    end

    read :by_unsubscribe_token do
      get? true
      multitenancy :bypass
      argument :token, :string, allow_nil?: false
      filter expr(unsubscribe_token == ^arg(:token))
    end
  end

  policies do
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # Linking a member is driven by billing, never by a human (#337 Phase 2) —
    # it is the one write that may set `user_id`. Closed to everyone including
    # admins; `KilnCMS.Newsletter.TierSync` is named here (#1402) instead of
    # reaching around the block.
    policy action(:link_member) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :newsletter}
      forbid_if always()
    end

    # Erasure deletes a member's linked rows (#2991). Like `:link_member`, the
    # one other write keyed on `user_id`: closed to every person, admin
    # included, and open to the newsletter's own actor by name.
    policy action(:forget_member) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :newsletter}
      forbid_if always()
    end

    # A signed-in member manages their OWN newsletter consent from `/account`.
    # Scoped to their linked row, so this grants nothing over anyone else's.
    #
    # A BYPASS, not a `policy` (#586). Ash AND-combines every applicable policy,
    # so as a plain policy this was silently narrowed to nothing by the blanket
    # admin policy below — a member is not an admin, so `:resubscribe` came back
    # Forbidden and `:for_user` filtered to `[]`. That is the same trap the note
    # on the write policies warns about, one level up: repeating the admin grant
    # here doesn't help, because the *self* grant is the one being ANDed away.
    # A passing bypass short-circuits the rest; a failing one falls through, so
    # an admin still reaches `:resubscribe` and `:unsubscribe` via the blanket
    # policy. `:for_user` stops there (#2991, see below).
    #
    # `not is_nil(user_id)` is load-bearing: without it an actor-less caller
    # templates `^actor(:id)` to nil and the check reduces to `user_id == nil`,
    # which would match every unlinked subscriber row on the site.
    bypass action([:resubscribe, :unsubscribe, :for_user]) do
      authorize_if expr(not is_nil(user_id) and user_id == ^actor(:id))
    end

    # Admin-only management. Public subscribe/confirm/unsubscribe still run
    # `authorize?: false` behind token checks.
    policy always() do
      # `:for_user` is the member's own lookup and nobody else's (#2991). It is
      # `multitenancy :bypass`, so the tenant does not narrow it: an admin
      # admitted below would read the account's rows on EVERY site, not only
      # the one they administer. The self bypass above has already admitted
      # the member; everyone else stops here.
      forbid_if action(:for_user)

      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      # Ash ANDs policies, so the `:link_member` grant above is not enough on
      # its own — this blanket policy applies to that action too, and to the
      # read `TierSync` makes to find an existing subscriber before linking.
      # The send pipeline (`KilnCMS.Newsletter.system/0`, #1659) reads the
      # campaign's recipients (`:confirmed`) and re-reads each one before
      # delivery (`:read`). Erasure deletes a member's linked rows
      # (`:forget_member`, #2991). Narrowed to those rather than widened:
      # managing a subscriber list by hand, and every consent change, stays an
      # admin act (or the subscriber's own).
      forbid_unless action([:read, :confirmed, :link_member, :forget_member])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :newsletter}
    end
  end

  # Multi-tenancy (epic #336, strict since #419): a subscriber belongs to one
  # site, so the same email can subscribe to two sites independently. Every
  # action requires a tenant except the two token lookups above
  # (`multitenancy :bypass` — the token is the secret), whose follow-up
  # updates use the found row's own org.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant on subscribe, else
    # the default org; never accepted from input.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    attribute :email, :ci_string, allow_nil?: false, public?: true
    attribute :name, :string, public?: true, constraints: [max_length: KilnCMS.Limits.line()]

    attribute :status, :atom do
      constraints one_of: [:pending, :confirmed, :unsubscribed]
      default :pending
      allow_nil? false
      public? true
    end

    # Opaque random tokens for the public confirm/unsubscribe links. Not
    # accepted from input (set only by `:subscribe`); sensitive so they stay out
    # of inspect/logs.
    attribute :confirm_token, :string, sensitive?: true
    attribute :unsubscribe_token, :string, sensitive?: true

    attribute :confirmed_at, :utc_datetime_usec, public?: true

    # The account this subscriber belongs to, when it is a member (#337 Phase 2).
    # A real FK rather than matching on email: a person can change their address,
    # and email-matching would silently orphan the link when they do.
    attribute :user_id, :uuid do
      writable? false
      public? false
    end

    attribute :unsubscribed_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    many_to_many :segments, KilnCMS.Newsletter.Segment do
      through KilnCMS.Newsletter.SegmentMembership
      source_attribute_on_join_resource :subscriber_id
      destination_attribute_on_join_resource :segment_id
      public? true
    end
  end

  identities do
    identity :unique_email, [:email]
  end

  @doc false
  def generate_token, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
