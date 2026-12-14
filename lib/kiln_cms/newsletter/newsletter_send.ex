defmodule KilnCMS.Newsletter.NewsletterSend do
  @moduledoc """
  The **campaign ledger** for newsletters: one row per "send this post to
  segment X" dispatch, updated as delivery progresses so admins can see what
  went out, to how many recipients, and how many succeeded/failed.

  Lifecycle: created `:pending` by `KilnCMS.Newsletter.send_as_newsletter/2`;
  the fan-out worker sets `:sending` (stamping `total_recipients`) and, once
  every per-recipient job is enqueued, `:sent` (i.e. fully dispatched — actual
  delivery outcomes accrue in `sent_count`/`failed_count` as the mail jobs run).
  A recipient who unsubscribed, was erased, or was suppressed between fan-out
  and delivery is neither: it accrues in `skipped_count` (#3366). Once every
  mail job has run, the three add up to `total_recipients`, which `:mark_sent`
  stamps from the per-recipient jobs the campaign holds, so a retried fan-out
  still reconciles (#3685).

  A campaign that targets a segment records the segment's name at create
  (`segment_name`), so the campaign still knows it was aimed at a segment if
  that segment is later deleted and the foreign key is nilified (#3586). The
  fan-out reads `segment_id: nil` with a `segment_name` as "its segment is
  gone" and fails the campaign (`:mark_segment_gone`) rather than resolving
  `nil` as every confirmed subscriber.

  Created under the sender's own authorization — an admin of the document's
  org, or the automation system actor (#1655); the fan-out bookkeeping is
  written by the send pipeline as the system. Admin-only to read.
  """
  use Ash.Resource,
    domain: KilnCMS.Newsletter,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  admin do
    resource_group :system

    table_columns [
      :subject,
      :content_type,
      :status,
      :sent_count,
      :failed_count,
      :skipped_count,
      :inserted_at
    ]
  end

  postgres do
    table "newsletter_sends"
    repo KilnCMS.Repo

    references do
      # Keep the campaign row if its segment is later deleted.
      reference :segment, on_delete: :nilify
    end

    custom_indexes do
      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:sent_by_id],
        name: "newsletter_sends_sent_by_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :content_type,
        :content_id,
        :subject,
        :segment_id,
        :segment_name,
        :sent_by_id,
        :automation_rule_id,
        :content_published_at
      ]

      # The name is the marker that this campaign targeted a segment (#3586):
      # once the segment is deleted its id is nilified, and without the name
      # the fan-out could not tell the campaign from one sent to everyone.
      validate present(:segment_name), where: present(:segment_id)
    end

    # Fan-out started: record how many recipients resolved. Provisional:
    # `:mark_sent` stamps the reconciled count (#3685).
    update :mark_sending do
      accept [:total_recipients]
      change set_attribute(:status, :sending)
    end

    # Every per-recipient job has been enqueued. The fan-out stamps the final
    # `total_recipients` here, counted from the jobs it holds (#3685).
    update :mark_sent do
      accept [:total_recipients]
      change set_attribute(:status, :sent)
      change set_attribute(:sent_at, &DateTime.utc_now/0)
    end

    update :mark_failed do
      accept []
      change set_attribute(:status, :failed)
    end

    # The fan-out found the campaign's segment deleted (#3586): fail it rather
    # than resolve `nil` as every confirmed subscriber. A compare-and-swap on
    # the from-states (ADR 0074), so it never rewrites a campaign that went out
    # or was already failed. A `:sending` campaign was retried after part of
    # its fan-out had already been queued, so it records that some of its
    # segment may have been mailed.
    update :mark_segment_gone do
      accept []
      require_atomic? true
      change filter(expr(status in [:pending, :sending]))

      change atomic_update(
               :failure_reason,
               expr(
                 if status == :sending do
                   "segment_deleted_partway"
                 else
                   "segment_deleted"
                 end
               )
             )

      change set_attribute(:status, :failed)
    end

    # Per-recipient delivery outcomes. Atomic so concurrent mail workers can't
    # lose increments to a read-modify-write race.
    update :record_sent do
      change atomic_update(:sent_count, expr(sent_count + 1))
    end

    update :record_failed do
      change atomic_update(:failed_count, expr(failed_count + 1))
    end

    # A recipient who left (unsubscribed or erased) or was suppressed between
    # fan-out and delivery (#3366): not mailed, and not a failure either.
    update :record_skipped do
      change atomic_update(:skipped_count, expr(skipped_count + 1))
    end

    read :recent do
      prepare build(sort: [inserted_at: :desc], limit: 25)
    end
  end

  policies do
    policy always() do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      # "On publish → send the newsletter" automation (#376) creates the
      # campaign as `%KilnCMS.SystemActor{subsystem: :automation}` (#1655) —
      # `:create` only for automation, narrowed inside the admin policy rather
      # than a bypass (#1402).
      #
      # The send pipeline (`SendWorker`, `MailWorker`) runs as
      # `KilnCMS.Newsletter.system/0` (`:newsletter`, #1659): it re-reads the
      # campaign it was enqueued for and keeps its bookkeeping (`mark_sending`,
      # `mark_sent`, and the per-recipient `record_sent` / `record_failed` /
      # `record_skipped` counters), and fails a campaign whose segment was deleted before it
      # went out (`mark_segment_gone`, #3586). Each subsystem gets only its own
      # actions (#1747): the automation cannot read or rewrite the ledger, and
      # the send pipeline cannot open a campaign. Neither may `destroy` a campaign (the record of
      # what went out, and the automation dedupe key) nor `mark_failed` one
      # for any other reason; those stay admin acts.
      forbid_unless action([
                      :create,
                      :read,
                      :mark_sending,
                      :mark_sent,
                      :mark_segment_gone,
                      :record_sent,
                      :record_failed,
                      :record_skipped
                    ])

      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :automation, action: :create}

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :newsletter,
                    action: [
                      :read,
                      :mark_sending,
                      :mark_sent,
                      :mark_segment_gone,
                      :record_sent,
                      :record_failed,
                      :record_skipped
                    ]}
    end
  end

  # Multi-tenancy (epic #336): a campaign belongs to the site whose content it
  # sends. `global?: true` keeps the tenant optional; `create_send` carries the
  # document's org, and the send/mail workers scope their reads to `send.org_id`
  # (retiring the default-org fallback the rollout left in `KilnCMS.Newsletter`).
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant (the document's
    # org) on create, else the default org.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # The published document this campaign rendered (`"post"` / `"page"` /
    # `"entry"`) + its id. A soft polymorphic reference (matching how the firing
    # engine keys artifacts), not an FK.
    attribute :content_type, :string, allow_nil?: false, public?: true
    attribute :content_id, :uuid, allow_nil?: false, public?: true

    attribute :subject, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    attribute :status, :atom do
      constraints one_of: [:pending, :sending, :sent, :failed]
      default :pending
      allow_nil? false
      public? true
    end

    attribute :total_recipients, :integer, allow_nil?: false, default: 0, public?: true
    attribute :sent_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :failed_count, :integer, allow_nil?: false, default: 0, public?: true
    # Recipients not mailed because they left or were suppressed after fan-out
    # (#3366).
    attribute :skipped_count, :integer, allow_nil?: false, default: 0, public?: true

    # The admin who triggered the send (plain reference, no FK across domains).
    attribute :sent_by_id, :uuid, public?: true

    attribute :sent_at, :utc_datetime_usec, public?: true

    # The targeted segment's name, stamped at create by `send_as_newsletter/2`
    # (#3586). Outlives the segment, so the history can still name it and the
    # fan-out can tell "segment deleted" from "every subscriber". Nil for a
    # campaign to everyone, and for campaigns created before this column.
    attribute :segment_name, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Why a `:failed` campaign failed, as a stable code the console renders:
    # `"segment_deleted"` (nobody was mailed) or `"segment_deleted_partway"`
    # (a retried fan-out had already queued part of the segment). Nil
    # otherwise.
    attribute :failure_reason, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # Automation provenance + double-send guard (#376): when a campaign is
    # fired by an automation rule, it records the rule and the exact publish
    # revision (`published_at`) it reacted to. The `:automation_dedupe`
    # identity then makes {rule, content, publish revision} unique, so a
    # re-fired event or a re-delivered job can never send the same campaign
    # twice — while a genuinely new publish (fresh `published_at`) sends
    # again. Manual sends leave both nil (NULLs never collide).
    attribute :automation_rule_id, :uuid, public?: true
    attribute :content_published_at, :utc_datetime_usec, public?: true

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

    belongs_to :segment, KilnCMS.Newsletter.Segment do
      public? true
    end
  end

  identities do
    identity :automation_dedupe, [:automation_rule_id, :content_id, :content_published_at]
  end
end
