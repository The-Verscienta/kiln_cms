defmodule KilnCMS.CMS.ReadbackCheck do
  @moduledoc """
  One **read-back check** (#3951): for one publish, live edit or withdrawal of a
  document and one approved target (`KilnCMS.CMS.ReadbackTarget`), what Kiln
  expected the consumer's page to show and what it showed.

  ## States

    * `:waiting` — the endpoint has not answered the webhook with a 2xx yet;
    * `:acknowledged` — it has, and no look at the page is finished;
    * `:verified` — the page showed the expected revision or a newer one, or
      met the agreed withdrawal condition;
    * `:stale` — it showed an older revision, or a withdrawn document;
    * `:unreachable` — no usable answer (name lookup, connection, timeout, a
      refused address, a 5xx, or a 4xx other than 404 and 410);
    * `:unsupported` — it answered, and Kiln cannot tell (no marker, a
      redirect, another document's marker, a 404 where this document was never
      seen);
    * `:not_delivered` — the webhook was given up on, so no look was made;
    * `:superseded` — a newer transition, or a changed target, took its place.

  `:stale`, `:unreachable` and `:unsupported` are provisional until
  `settled_at` is set. `acknowledged_at` stays on the row whatever follows.

  ## Elapsed time is a range

  The page became right at some moment between two looks, so the row keeps both
  ends: `last_stale_at` (the last look that showed it was not right yet; nil
  when none did, and then the range starts at `transitioned_at`) and
  `verified_at`.

  ## What outlives the retention

  `last_evidence` is what the page last told about its address: that this
  document was there (`:shown`) or was not (`:not_shown`). A later withdrawal's
  404 counts only after a `:shown` that nothing has contradicted since
  (`KilnCMS.Readback.proven?/1`), and the withdrawal may come years later. So
  the nightly prune, after `retention_days/0`, keeps per document and target:

    * the newest `:shown`, until a newer check has evidence of either sort;
    * after it, whatever speaks against it: a newer `:not_shown`, and the newest
      check at each address, since one at another address means it moved.

  Deleting any other row cannot change the answer, in whatever order a night's
  jobs run, and a `:shown` is never left without what contradicts it.

  ## Settled without an answer

  A check nobody looked after for too long (`KilnCMS.Readback.SweepWorker`) is
  settled in the state it was in, `:waiting` and `:acknowledged` included.

  Written by `KilnCMS.Readback` as the webhook pipeline's system actor only:
  no person, admin included, can write a result. Admin-only to read.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOban, AshAdmin.Resource]

  @retention_days Application.compile_env(:kiln_cms, [:readback, :retention_days], 90)

  @states [
    :waiting,
    :acknowledged,
    :verified,
    :stale,
    :unreachable,
    :unsupported,
    :not_delivered,
    :superseded
  ]

  @system_actions [
    :open,
    :acknowledge,
    :record_look,
    :supersede,
    :mark_not_delivered,
    :requeue,
    :expire
  ]

  @doc "Days a read-back check is kept before the nightly prune."
  @spec retention_days() :: pos_integer()
  def retention_days, do: @retention_days

  @doc "Every state a check can be in."
  @spec states() :: [atom()]
  def states, do: @states

  admin do
    resource_group :system
    table_columns [:kind, :event, :document_type, :state, :transitioned_at, :settled_at]
  end

  postgres do
    table "readback_checks"
    repo KilnCMS.Repo

    references do
      # A check outlives what it points at: the result is the record.
      reference :endpoint, on_delete: :nilify
      reference :target, on_delete: :nilify
      reference :propagation, on_delete: :nilify
      reference :delivery, on_delete: :nilify
    end

    custom_indexes do
      # Every check of one document: opening one, and the governance trail.
      index [:org_id, :document_id]
      # The summary over a window.
      index [:org_id, :kind, :transitioned_at]
      # Whether a document was verified at an address, and how many first looks
      # a target has waiting.
      index [:target_id, :document_id], all_tenants?: true
      # `delivery_id` finds the check a 2xx belongs to; both of these also
      # serve the nightly prunes of the rows they reference.
      index [:delivery_id], all_tenants?: true
      index [:propagation_id], all_tenants?: true
      # The sweep's scan: the few still unsettled among three months of checks.
      index [:org_id, :inserted_at], where: "settled_at IS NULL"
    end
  end

  oban do
    use_tenant_from_record? true

    triggers do
      trigger :prune_readback_checks do
        action :destroy
        queue :default
        scheduler_cron "40 3 * * *"
        list_tenants KilnCMS.Accounts.ListOrgIds

        # See "What outlives the retention". Without a target there is nothing
        # left to prove.
        where expr(
                transitioned_at <= ago(^@retention_days, :day) and
                  (is_nil(target_id) or exists(newer_evidence, true) or
                     (is_distinct_from(last_evidence, :shown) and
                        (not exists(older_sighting, true) or
                           (is_nil(last_evidence) and exists(newer_at_address, true)))))
              )

        worker_read_action :read
        worker_module_name KilnCMS.CMS.ReadbackCheck.Workers.PruneReadbackChecks
        scheduler_module_name KilnCMS.CMS.ReadbackCheck.Schedulers.PruneReadbackChecks
      end
    end
  end

  actions do
    defaults [:read, :destroy]

    create :open do
      primary? true

      accept [
        :endpoint_id,
        :target_id,
        :propagation_id,
        :delivery_id,
        :document_type,
        :document_id,
        :event,
        :kind,
        :url,
        :url_template,
        :expected_revision,
        :comparable,
        :withdrawal_condition,
        :transitioned_at
      ]

      # False for a transition that had already been overtaken when its check
      # was opened (a late dispatch): kept on the record, never looked at.
      argument :current, :boolean, default: true, allow_nil?: false

      change set_attribute(:state, :superseded), where: argument_equals(:current, false)

      change set_attribute(:settled_at, &DateTime.utc_now/0),
        where: argument_equals(:current, false)
    end

    # The endpoint answered 2xx. Once: the filter makes the second of the two
    # callers (the delivery worker, and `open` reading the delivery back) a
    # no-op. The job goes in with the write, so there is never one without the
    # other.
    update :acknowledge do
      require_atomic? false
      accept [:acknowledged_at, :next_look_at]
      require_attributes [:acknowledged_at, :next_look_at]
      change filter(expr(state == :waiting and is_nil(settled_at)))
      change set_attribute(:state, :acknowledged)

      change after_action(fn _changeset, check, _context ->
               {:ok, _job} = KilnCMS.Readback.CheckWorker.enqueue(check)
               {:ok, check}
             end)
    end

    # The sweep found it unsettled with no job left: a look is planned again.
    # The plan it read is part of the filter, so of two sweeps one is a no-op,
    # and moving it keeps a check whose worker always fails from being queued
    # again at every sweep.
    update :requeue do
      require_atomic? false
      accept [:next_look_at]
      require_attributes [:next_look_at]

      change fn changeset, _context ->
        planned = changeset.data.next_look_at

        Ash.Changeset.filter(
          changeset,
          expr(
            is_nil(settled_at) and state != :waiting and
              not is_distinct_from(next_look_at, ^planned)
          )
        )
      end

      change after_action(fn _changeset, check, _context ->
               {:ok, _job} = KilnCMS.Readback.CheckWorker.enqueue(check)
               {:ok, check}
             end)
    end

    # Too long ago for a look to mean anything. The state stays what it was:
    # nothing was seen that would change it. With the moment of the 2xx when
    # that was only found out now.
    update :expire do
      require_atomic? false
      accept [:acknowledged_at]

      change fn changeset, _context ->
        state = changeset.data.state
        Ash.Changeset.filter(changeset, expr(is_nil(settled_at) and state == ^state))
      end

      change set_attribute(:next_look_at, nil)
      change set_attribute(:settled_at, &DateTime.utc_now/0)

      # It may have expired on a page that still showed a withdrawn document.
      change after_action(fn _changeset, check, _context ->
               :ok = KilnCMS.Readback.StillShownWorker.enqueue_if_due(check)
               {:ok, check}
             end)
    end

    # One finished look. The filter is a compare-and-swap (ADR 0074): a check
    # superseded while the page was being fetched, or looked at by another
    # job, is left as it is and this answer is dropped.
    update :record_look do
      require_atomic? false
      accept [:next_look_at]
      argument :observation, KilnCMS.CMS.ReadbackObservation, allow_nil?: false
      # The last look there will be, whatever it showed.
      argument :final, :boolean, default: false, allow_nil?: false
      change KilnCMS.CMS.Changes.RecordReadbackLook

      # With the write, so a check that settles is never without its notice.
      change after_action(fn _changeset, check, _context ->
               :ok = KilnCMS.Readback.StillShownWorker.enqueue_if_due(check)
               {:ok, check}
             end)
    end

    update :supersede do
      accept []
      change filter(expr(is_nil(settled_at)))
      change set_attribute(:state, :superseded)
      change set_attribute(:next_look_at, nil)
      change set_attribute(:settled_at, &DateTime.utc_now/0)
    end

    update :mark_not_delivered do
      accept []
      change filter(expr(state == :waiting and is_nil(settled_at)))
      change set_attribute(:state, :not_delivered)
      change set_attribute(:settled_at, &DateTime.utc_now/0)
    end
  end

  policies do
    # The prune trigger runs as a system job.
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :webhooks, action: :read}
    end

    # No person writes a result, admins included: the row is evidence, and one
    # that could be edited would prove nothing. Deleting one is refused to
    # everyone but the prune.
    policy action_type([:create, :update, :destroy]) do
      forbid_unless action(@system_actions)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :webhooks}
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

    attribute :document_type, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.identifier()
    end

    attribute :document_id, :uuid, allow_nil?: false, public?: true

    # The event as dispatched (`page.unpublished`).
    attribute :event, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.identifier()
    end

    attribute :kind, KilnCMS.Types.KnownAtom do
      allow_nil? false
      public? true
      constraints one_of: [:publish, :update, :withdraw]
    end

    # The address as approved when the check opened, and the template it came
    # from. No address: the document's could not be told, so nothing is asked.
    attribute :url, :string do
      public? true
      constraints max_length: KilnCMS.Limits.url()
    end

    attribute :url_template, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.url()
    end

    # The document's `updated_at` as the transition wrote it. On a withdrawal
    # it only orders the record.
    attribute :expected_revision, :utc_datetime_usec, allow_nil?: false, public?: true

    # Whether that revision is strictly newer than every one recorded for the
    # document before it. When it is not (a clock stepped back), the page from
    # before would pass for the page from after, and the result is capped at
    # `:unsupported`.
    attribute :comparable, :boolean, allow_nil?: false, default: true, public?: true

    # What was agreed when the check opened. Withdrawals only.
    attribute :withdrawal_condition, KilnCMS.Types.KnownAtom do
      public? true
      constraints one_of: [:gone, :marker]
    end

    attribute :transitioned_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :acknowledged_at, :utc_datetime_usec, public?: true

    attribute :state, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :waiting
      writable? false
      public? true
      constraints one_of: @states
    end

    attribute :looks, :integer,
      allow_nil?: false,
      default: 0,
      writable?: false,
      public?: true

    attribute :observations, {:array, KilnCMS.CMS.ReadbackObservation} do
      allow_nil? false
      default []
      writable? false
      public? true
    end

    # The newest revision of this document any look has shown.
    attribute :seen_revision, :utc_datetime_usec, writable?: false, public?: true

    # What the page last told about its address ("What outlives the
    # retention"); nil while no look has heard from it.
    attribute :last_evidence, KilnCMS.Types.KnownAtom do
      writable? false
      public? true
      constraints one_of: [:shown, :not_shown]
    end

    # When the next look is planned; nil when there is none.
    attribute :next_look_at, :utc_datetime_usec, public?: true

    attribute :last_stale_at, :utc_datetime_usec, writable?: false, public?: true
    attribute :verified_at, :utc_datetime_usec, writable?: false, public?: true
    attribute :settled_at, :utc_datetime_usec, writable?: false, public?: true

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    # All nil once what they point at is gone (the references nilify).
    belongs_to :endpoint, KilnCMS.CMS.WebhookEndpoint, public?: true
    belongs_to :target, KilnCMS.CMS.ReadbackTarget, public?: true
    belongs_to :delivery, KilnCMS.CMS.WebhookDelivery, public?: true

    # Nil for an edit or a restore, which open no propagation record.
    belongs_to :propagation, KilnCMS.CMS.Propagation, public?: true

    # The three below compare a check with the others of the same document at
    # the same target. For the prune only. Evidence counts once its check is
    # settled: a withdrawal's first 404 must not take away the sighting its
    # second one is about to be measured against.
    has_many :newer_evidence, __MODULE__ do
      no_attributes? true
      public? false

      filter expr(
               target_id == parent(target_id) and document_id == parent(document_id) and
                 transitioned_at > parent(transitioned_at) and not is_nil(last_evidence) and
                 not is_nil(settled_at)
             )
    end

    has_many :older_sighting, __MODULE__ do
      no_attributes? true
      public? false

      filter expr(
               target_id == parent(target_id) and document_id == parent(document_id) and
                 transitioned_at <= parent(transitioned_at) and last_evidence == :shown
             )
    end

    # No address is an address here: of two checks that could not tell theirs,
    # the newer says all the older did.
    has_many :newer_at_address, __MODULE__ do
      no_attributes? true
      public? false

      filter expr(
               target_id == parent(target_id) and document_id == parent(document_id) and
                 transitioned_at > parent(transitioned_at) and
                 not is_distinct_from(url, parent(url))
             )
    end
  end

  calculations do
    # A job for this check that will run, or is running. As
    # `KilnCMS.Billing.WebhookEvent` asks it, for the same reasons.
    calculate :has_live_job?,
              :boolean,
              expr(
                fragment(
                  "EXISTS (SELECT 1 FROM oban_jobs AS j WHERE j.worker = 'KilnCMS.Readback.CheckWorker' AND j.args @> jsonb_build_object('check_id', (?)::text) AND j.state::text IN ('available', 'scheduled', 'retryable', 'executing', 'suspended'))",
                  id
                )
              ),
              public?: false
  end
end
