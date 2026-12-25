defmodule KilnCMS.History.DocumentEvent do
  @moduledoc """
  An append-only block-level event (Kiln v2 — decision D14).

  Document state is a fold over these events (`KilnCMS.History.replay/3`), giving
  per-block history, time-travel, and audit from one substrate. They **coexist
  with AshPaperTrail**: PaperTrail snapshots remain the publish/restore anchor;
  events power fine-grained history between snapshots.

  ## Who writes them

  Every write that changes a document's live `blocks` column records what
  changed, inside that write's transaction
  (`KilnCMS.CMS.Changes.RecordBlockEvents`), on every content tier: pages,
  posts, each generated type under its own `document_type`, and every entry
  of an admin-defined type under `:entry`. What is recorded is a `:snapshot`
  of the whole list, or one event per top-level block added, removed, updated
  or moved. The working copy of a published document is not recorded until it
  is published.
  `KilnCMS.Collab.apply_op/4` appends the same kinds, and nothing calls it yet.

  The last event of every recorded batch carries `"head"` in its payload, a
  digest of the block list as that batch left it (`KilnCMS.History.digest/1`).
  A write whose stored pre-image does not hash to the log's head starts over
  from a snapshot, so a column rewritten around the log (the block backfill)
  is caught at the next save.

  ## What they hold

  Block bodies, drafts included. Reads are therefore the organization's
  admins' and the History API's; an editor's reach over one content type
  (`KilnCMS.CMS.Checks.ReadableContentType`) is not consulted here, so editors
  read none. The content editor's Changes list goes through the History API
  (`KilnCMS.History.changes/3`) instead, for the one document the page has
  open and a reader whose scope covers its type. A document's events are
  deleted with it when it is purged.

  ## How long they are kept

  `KilnCMS.History.PruneWorker` deletes, daily, a document's events below its
  newest snapshot that is older than `KilnCMS.History.retention_days/0` (90 by
  default, `KILN_DOCUMENT_EVENT_RETENTION_DAYS`; `0` keeps everything). That
  snapshot and everything after it stay, so the current state and the last
  window of history always replay.
  """
  use Ash.Resource,
    domain: KilnCMS.History,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "document_events"
    repo KilnCMS.Repo

    custom_indexes do
      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:actor_id],
        name: "document_events_actor_id_account_ref_index",
        all_tenants?: true,
        concurrently: true

      # The retention prune's lookup (`:old_snapshots`): an org's snapshots
      # older than a cutoff. Partial, because one event in fifty or so is a
      # snapshot, and without it the lookup walks every event of every org
      # once per org. CONCURRENTLY, for the same reason as above.
      index [:inserted_at],
        name: "document_events_snapshot_inserted_at_index",
        where: "kind = 'snapshot'",
        concurrently: true
    end
  end

  actions do
    defaults [:read]

    create :append do
      accept [:document_type, :document_id, :seq, :kind, :payload, :actor_id]
    end

    read :for_document do
      argument :document_type, :atom, allow_nil?: false
      argument :document_id, :uuid, allow_nil?: false
      filter expr(document_type == ^arg(:document_type) and document_id == ^arg(:document_id))
      prepare build(sort: [seq: :asc])
    end

    # Every event one user produced, across documents: the rows the GDPR
    # erasure sweep (`KilnCMS.History.anonymize_actor/1`) redacts. A bulk
    # update authorizes its query as a read, so the sweep needs a read action
    # of its own for the system actor to be admitted to (#1659).
    read :by_actor do
      argument :actor_id, :uuid, allow_nil?: false
      filter expr(actor_id == ^arg(:actor_id))
    end

    # Privacy (#212/#219): null the actor on a user's events when that user is
    # erased, while keeping the content-history rows themselves for audit. Run as
    # `KilnCMS.History.system/0` from `KilnCMS.History.anonymize_actor/1`.
    update :anonymize_actor do
      description "Clear actor_id (user erasure) while retaining the event."
      accept []
      change set_attribute(:actor_id, nil)
    end

    # A purged document takes its events with it: no foreign key reaches the
    # content tables from here, and the events hold its block bodies. Run as
    # `KilnCMS.History.system/0` from `KilnCMS.History.purge_document/3`,
    # inside the purge's transaction.
    destroy :purge do
      description "Delete an event of a document that is being hard-deleted."
    end

    # Retention (`KilnCMS.History.prune/1`). The snapshots old enough to prune
    # behind, across the org's documents: the prune keeps the newest of each
    # document's. `seq > 1`, because nothing is below a first event.
    read :old_snapshots do
      argument :before, :utc_datetime_usec, allow_nil?: false
      pagination keyset?: true, required?: false
      filter expr(kind == :snapshot and seq > 1 and inserted_at < ^arg(:before))
    end

    # One document's events below a sequence number: what the prune deletes
    # once it has found the snapshot to keep. Oldest first, so a prune that
    # stops halfway leaves a log whose remaining numbers are contiguous.
    #
    # The type is its stored name, a string, compared as text: the prune must
    # also reach the events of a content type the project no longer compiles,
    # whose name is no atom in this VM and could be neither loaded nor cast.
    read :below_seq do
      argument :document_type, :string, allow_nil?: false
      argument :document_id, :uuid, allow_nil?: false
      argument :seq, :integer, allow_nil?: false

      filter expr(
               document_type_name == ^arg(:document_type) and
                 document_id == ^arg(:document_id) and seq < ^arg(:seq)
             )

      prepare build(sort: [seq: :asc])
    end

    # The retention prune's delete, run by `KilnCMS.History.prune/1` as
    # `KilnCMS.History.system/0` over rows `:below_seq` selected.
    destroy :prune do
      description "Delete an event that an old enough later snapshot supersedes."
    end
  end

  policies do
    # History is internal, and its payloads are block bodies, drafts
    # included: reads are the organization's admins'. An editor gets nothing,
    # because an editor's reach can be narrowed to some content types
    # (`ReadableContentType`, which content versions require) and this log is
    # not divided that way. The History API reads as
    # `KilnCMS.History.system/0` (#1659): one document's events
    # (`for_document`) and one erased user's (`by_actor`), narrowed inside
    # this policy rather than granted by a bypass. The retention prune adds
    # two: the snapshots old enough to prune behind (`old_snapshots`) and one
    # document's events below a sequence number (`below_seq`). The plain
    # `read` is not admitted: nothing in the History API lists the whole log.
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      forbid_unless action([:for_document, :by_actor, :old_snapshots, :below_seq])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :history}
    end

    # Writes (the append, and actor anonymization) only ever run through the
    # History API as `KilnCMS.History.system/0`, each admitted by name. No
    # person, admin included, may write to or rewrite the event log.
    policy action_type(:create) do
      forbid_unless action(:append)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :history}
    end

    policy action_type(:update) do
      forbid_unless action(:anonymize_actor)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :history}
    end

    # Deleted with the document, by the purge that hard-deletes it (`purge`),
    # or by the retention prune once a later snapshot is old enough to stand
    # in for it (`prune`). Neither is a person's.
    policy action_type(:destroy) do
      forbid_unless action([:purge, :prune])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :history}
    end
  end

  validations do
    # `:entry` or a compiled content type. `:media` is not a document and is
    # refused: no `only_target` is given.
    validate {KilnCMS.Firing.Validations.KnownDocumentType, attributes: [:document_type]},
      on: [:create]
  end

  # Multi-tenancy (epic #336): an event belongs to the same site as the document
  # it records. `global?: true` keeps the tenant optional; the append/read system
  # jobs (`KilnCMS.History.system/0`) carry the document's org. The `:doc_seq` identity
  # keeps its name (only its columns gain `org_id`), so the
  # `document_events_doc_seq_index` reference in `KilnCMS.History` stays valid.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant (the document's
    # org) on append, else the default org.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # Which content tier the document is in: a compiled type's atom, or
    # `:entry`. Checked against the registry when an event is appended (see
    # `validations`), not by a `one_of` here: a compile-time list leaves out
    # every generated type, and reading the registry at compile time would
    # make this resource and the CMS domain wait on each other.
    #
    # A `KnownAtom` (#2605): the events of a type the project has since
    # removed, or that a newer release added before a rollback, name no atom
    # here. They load as `KilnCMS.Types.UnknownAtom` instead of failing every
    # read that meets one.
    attribute :document_type, KilnCMS.Types.KnownAtom, allow_nil?: false, public?: true

    attribute :document_id, :uuid, allow_nil?: false, public?: true
    attribute :seq, :integer, allow_nil?: false, public?: true

    attribute :kind, :atom do
      allow_nil? false

      constraints one_of: [
                    :snapshot,
                    :block_added,
                    :block_removed,
                    :block_updated,
                    :blocks_reordered
                  ]

      public? true
    end

    attribute :payload, :map, allow_nil?: false, default: %{}, public?: true
    attribute :actor_id, :uuid, public?: true

    create_timestamp :inserted_at
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end

  calculations do
    # The digest a batch's last event carries, read without its payload: a
    # snapshot's payload is the whole document, and every save asks for this.
    calculate :head, :string, expr(fragment("(? ->> 'head')", payload))

    # `document_type` as stored. The attribute loads as an atom, and a row
    # whose content type has since been removed from the project names no
    # existing atom, so it fails to load; the retention prune reads this.
    calculate :document_type_name, :string, expr(fragment("(?)::text", document_type))
  end

  identities do
    identity :doc_seq, [:document_type, :document_id, :seq]
  end
end
