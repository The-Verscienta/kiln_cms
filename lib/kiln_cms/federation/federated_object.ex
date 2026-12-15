defmodule KilnCMS.Federation.FederatedObject do
  @moduledoc """
  Which AS2 object id a document federates under, once that is no longer the
  bare one (#3712).

  A document's object id is `<origin>/ap/object/<document id>`
  (`KilnCMS.Federation.Activity.object_id/3`) until a `Delete` of it has been
  federated. Mastodon then records a tombstone for that URI and refuses every
  later `Create` of it, so a document published, unpublished and published
  again never reached its Mastodon followers a second time. After a `Delete`,
  the next `Create` mints a suffix and the object becomes
  `<origin>/ap/object/<document id>/<suffix>`: a URI the receiver has never
  tombstoned.

  ## Why a row, and only after a Delete

  The bare id is kept for every document that was never withdrawn, so nothing
  that has already federated changes and an `Update` of an existing post still
  names the object its followers have. Only a withdrawal moves the id, and
  only the next publish after it.

  This table is the durable memory of that. `KilnCMS.Federation.Delivery`
  cannot serve: it is pruned after 30 days, and a document unpublished a year
  ago is just as tombstoned on Mastodon today. So rows here are **never
  pruned**; there is one per withdrawn document per site.

  ## The two writes

    * `:tombstone` — the `Delete` job, once its gates pass, records that the
      current object id has been withdrawn. An upsert: it leaves
      `object_suffix` as it was, so the `Delete`'s `Tombstone` and any retry of
      it name the id being withdrawn.
    * `:mint` — the next `Create` stores a new `object_suffix` and clears
      `tombstoned_at`. The suffix is that publish's `published_at` in unix
      microseconds, **stored** rather than re-derived later:
      `backdate_published_at` can rewrite `published_at`, and the outbox and
      the object route must keep naming the id that was delivered.

  Both run as `KilnCMS.Federation.system/0` from
  `KilnCMS.Federation.AnnounceWorker`; no person writes here.
  """
  use Ash.Resource,
    domain: KilnCMS.Federation,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "federation_objects"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    # The outbox reads one page of documents' rows in one query.
    read :for_documents do
      description "The federated-object rows of the given documents."
      argument :document_ids, {:array, :uuid}, allow_nil?: false
      filter expr(document_id in ^arg(:document_ids))
    end

    create :tombstone do
      description "Record that a document's current object id has been withdrawn with a Delete."
      accept [:document_id]
      upsert? true
      upsert_identity :one_per_document
      # Not `object_suffix`: a second `Delete` (a retry, or a hard-delete after
      # an unpublish) withdraws the same id, and must keep naming it.
      upsert_fields [:tombstoned_at, :updated_at]

      change set_attribute(:tombstoned_at, &DateTime.utc_now/0)
    end

    update :mint do
      description "Give a withdrawn document a new object id for its next Create."
      accept [:object_suffix]

      validate present(:object_suffix)
      change set_attribute(:tombstoned_at, nil)
      # Only a row still withdrawn: a second guard behind `AnnounceWorker`'s
      # `FOR UPDATE` read, so a mint can never move an id that is live. A miss
      # is a stale-record error, and the job rolls back and retries.
      change filter(expr(not is_nil(tombstoned_at)))
    end
  end

  # Written only by the announce worker, as the system (#1659 pattern). Not
  # even an admin writes here: a row records what remote servers were told, and
  # editing it would make the site name an object id those servers have
  # tombstoned, or one they never saw. Nothing destroys a row (see moduledoc).
  policies do
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :federation}
    end

    policy action_type([:create, :update]) do
      forbid_unless action([:tombstone, :mint])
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

    # The Kiln document, of whatever syndicated type. Not a foreign key: a
    # `Delete` of a hard-deleted record still records here, and the row must
    # outlive the document it names.
    attribute :document_id, :uuid do
      allow_nil? false
      public? true
    end

    # `nil`: the object id is the bare `<origin>/ap/object/<document id>`.
    # Otherwise the suffix of the current object id, in unix microseconds.
    attribute :object_suffix, :integer do
      public? true
      constraints min: 0
    end

    # Set: the current object id has been withdrawn with a `Delete`, and the
    # next `Create` must mint a new one.
    attribute :tombstoned_at, :utc_datetime_usec, public?: true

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

  identities do
    identity :one_per_document, [:org_id, :document_id]
  end
end
