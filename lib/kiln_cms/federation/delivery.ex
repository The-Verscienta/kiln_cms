defmodule KilnCMS.Federation.Delivery do
  @moduledoc """
  One attempted delivery of one activity to one inbox (#491).

  One row per **distinct inbox** a fan-out reaches, not per follower (#2753):
  every follower on an instance with a `sharedInbox` is reached by one POST
  there. `follower_id` names whose bookkeeping the outcome lands on — set, it
  is exactly that follower (an inbox with one follower, and every `Accept`);
  `nil`, it is everyone whose deliveries go to `inbox_uri` when the delivery
  settles. See `KilnCMS.Federation.deliver_to_followers/5`.

  The same ledger shape `KilnCMS.CMS.WebhookDelivery` uses, and for the same
  reason: an outbound POST to somebody else's server either happened or it did
  not, and "did it go out?" is the first question anyone asks. The activity is
  stored alongside so a delivery can be inspected — and, later, replayed —
  without reconstructing what the document looked like at the time.

  Pruned on a schedule (`@retention_days`), staggered off
  the webhook ledger's 3:20 sweep so the two do not contend.
  """
  use Ash.Resource,
    domain: KilnCMS.Federation,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOban]

  # A literal, not `KilnCMS.Federation.retention_days()`: the trigger's `where`
  # is compiled into the DSL, so reading it from the domain module would be a
  # compile-time dependency on the very domain this resource belongs to.
  @retention_days 30

  postgres do
    table "federation_deliveries"
    repo KilnCMS.Repo
  end

  oban do
    use_tenant_from_record? true

    triggers do
      trigger :prune_deliveries do
        action :destroy
        queue :default
        scheduler_cron "40 3 * * *"
        list_tenants KilnCMS.Accounts.ListOrgIds
        where expr(inserted_at <= ago(^@retention_days, :day))
        worker_read_action :read
        # One job per row on the shared `:default` queue. Last in line there, so
        # a large backlog (the first prune that ever ran, #4057) holds up
        # nothing else, security alerts included.
        worker_priority 9
        worker_module_name KilnCMS.Federation.Delivery.Workers.PruneDeliveries
        scheduler_module_name KilnCMS.Federation.Delivery.Schedulers.PruneDeliveries
      end
    end
  end

  actions do
    defaults [:read, :destroy]

    default_accept [:follower_id, :inbox_uri, :activity_type, :activity, :document_id]

    create :create do
      primary? true
    end

    update :settle do
      require_atomic? false
      accept [:state, :attempts, :last_status, :last_error]
    end
  end

  # The fan-out writes a ledger row per distinct inbox and the delivery worker
  # re-reads and settles it (#1659), as `KilnCMS.SystemActor`. Narrowed to
  # those: pruning the ledger is the scheduled trigger's job, and a system
  # actor cannot delete a row that records whether a POST went out.
  policies do
    # The prune trigger runs as a system job. Above the policies it has to skip.
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :federation}
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      forbid_unless action([:create, :settle])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :federation}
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

    # Set: the one follower this delivery's outcome is recorded against. Nil:
    # several followers shared `inbox_uri`, and the outcome is all of theirs
    # (#2753; `KilnCMS.Federation.DeliveryWorker`).
    attribute :follower_id, :uuid, public?: true

    # Denormalized: the follower row may be dropped (a dead instance) while the
    # ledger row survives its retention window, and "delivered to whom" should
    # not become unanswerable because of that.
    attribute :inbox_uri, :string do
      constraints max_length: KilnCMS.Limits.url()
      allow_nil? false
      public? true
    end

    # `Accept` is in the set because a Follow is only honoured once accepted, and
    # that Accept goes out through this same signed, retried, ledgered path.
    # A `KnownAtom`, like `state` below (#3508): the type is a label here, and
    # what is sent is `activity`, so a type a newer release added is delivered.
    attribute :activity_type, KilnCMS.Types.KnownAtom do
      allow_nil? false
      public? true
      constraints one_of: [:create, :update, :delete, :accept]
    end

    attribute :activity, :map do
      allow_nil? false
      public? true
    end

    # The Kiln document this activity is about, for grouping a publish's fan-out.
    attribute :document_id, :uuid, public?: true

    # A row in a state this release doesn't know is not sent
    # (`KilnCMS.Federation.DeliveryWorker`).
    attribute :state, KilnCMS.Types.KnownAtom do
      constraints one_of: [:pending, :delivered, :failed]
      default :pending
      allow_nil? false
      public? true
    end

    attribute :attempts, :integer, default: 0, allow_nil?: false, public?: true
    attribute :last_status, :integer, public?: true
    attribute :last_error, :string, public?: true

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end
end
