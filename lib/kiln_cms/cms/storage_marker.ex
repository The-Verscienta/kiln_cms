defmodule KilnCMS.CMS.StorageMarker do
  @moduledoc """
  The marker Kiln expects in a media store (#4021, #4024): the random id in a
  volume's `.kiln-volume` file (`KilnCMS.Storage.LocalVolume`) or in a private
  bucket's marker object (`KilnCMS.Storage.BucketMarker`). One row per store
  and copy.

  Kept in the database because the store can't say it on its own: without the
  row, a store that was never marked and one whose marker is away look the
  same.

  Installation-wide, with no `multitenancy` block: every site's files share the
  operator's store. `store` is the operator's adapter (its module name) or
  `profile:<id>` for a site's own (`KilnCMS.CMS.StorageProfile`). It never
  holds a path, a bucket or a credential, and the marker means nothing
  anywhere else.

  Read and written by the media pipeline (`KilnCMS.Media.system/0`) alone. The
  staging scrub deletes the rows: a clone has stores of its own.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "storage_markers"
    repo KilnCMS.Repo
  end

  actions do
    # An operator's `KilnCMS.Release.trust_media_storage/1`: no marker is
    # expected in the store any more.
    destroy :forget

    read :for_store do
      get? true
      argument :store, :string, allow_nil?: false
      argument :copy, :atom, allow_nil?: false, constraints: [one_of: [:public, :private]]
      filter expr(store == ^arg(:store) and copy == ^arg(:copy))
    end

    # A bucket's: the first one stays (`:unique_store_copy` refuses a second).
    create :establish do
      accept [:store, :copy, :marker]
    end

    # A volume's: the row follows the directory whose files prove it, and
    # `updated_at` says since when.
    create :record do
      accept [:store, :copy, :marker]
      upsert? true
      upsert_identity :unique_store_copy
      upsert_fields [:marker, :updated_at]
    end
  end

  policies do
    # Closed to every person, platform admin included.
    policy always() do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :store, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.identifier()
    end

    attribute :copy, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:public, :private]
    end

    attribute :marker, :uuid do
      allow_nil? false
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_store_copy, [:store, :copy]
  end
end
