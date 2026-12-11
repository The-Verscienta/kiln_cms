defmodule KilnCMS.CMS.IndexNowPending do
  @moduledoc """
  A URL waiting to be submitted to IndexNow (#2257), one row per site and URL.

  `KilnCMS.IndexNow.handle_event/4` upserts a row when a public document is
  published, edited, unpublished or trashed; the upsert on `[:org_id, :url]` is
  the per-URL debounce (ten saves of one page are one row).
  `KilnCMS.IndexNow.FlushWorker` sends a site's rows in one request and deletes
  the ones the engine accepted.

  Only the `:index_now` system actor writes rows. A site's admins may read them
  (the settings page shows how many are waiting); nobody else may.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "index_now_pending"
    repo KilnCMS.Repo

    references do
      # A deleted site's queue goes with it.
      reference :organization, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :enqueue do
      accept [:url]
      upsert? true
      upsert_identity :one_per_url
      upsert_fields [:queued_at]
      change set_attribute(:queued_at, &DateTime.utc_now/0)
    end

    # The sweeper's scan (`KilnCMS.IndexNow.SweepWorker`): one row per site
    # with anything waiting, across every site.
    read :orgs_with_pending do
      multitenancy :bypass
      prepare build(distinct: [:org_id], select: [:org_id])
    end
  end

  policies do
    policy action(:orgs_with_pending) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :index_now}
    end

    policy action(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :index_now}
    end

    policy action_type([:create, :destroy]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :index_now}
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
      writable? false
      public? false
    end

    attribute :url, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.url()
    end

    attribute :queued_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      default &DateTime.utc_now/0
    end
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
    identity :one_per_url, [:org_id, :url]
  end
end
