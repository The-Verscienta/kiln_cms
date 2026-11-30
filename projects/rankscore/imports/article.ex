defmodule Rankscore.Imports.Article do
  @moduledoc """
  One RankScore article on one site, and what became of it.

  `post_id` is a plain id, not a foreign key: the row has to outlive the post,
  or purging a post would import its article again.

  ## Status

    * `:skipped` - it existed before the first sync.
    * `:pending` - found, not imported yet.
    * `:failed` - the import failed, and will be retried. `note` says why.
    * `:publishing` - the draft exists and is about to be published.
    * `:drafted` - imported as a draft. `note` says why if it was meant to be
      published.
    * `:published` - imported and published.

  `:drafted` and `:published` are final: the plugin never touches the post
  again.
  """
  use Ash.Resource,
    domain: Rankscore.Imports,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  @batch 20

  admin do
    table_columns [:title, :status, :note, :post_id, :updated_at]
  end

  postgres do
    table "rankscore_articles"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    # Small batches, so one run stays under RankScore's 60 requests a minute.
    read :due do
      argument :retry_before, :utc_datetime_usec, allow_nil?: false
      argument :include_skipped?, :boolean, allow_nil?: false

      filter expr(
               status == :pending or
                 (status == :failed and updated_at < ^arg(:retry_before)) or
                 (status == :skipped and ^arg(:include_skipped?))
             )

      prepare build(sort: [inserted_at: :asc, id: :asc], limit: @batch)
    end

    read :interrupted do
      filter expr(status == :publishing)
    end

    create :track do
      accept [:article_id, :title, :status]
    end

    update :record_hero do
      accept [:hero_media_id]
    end

    # Creates the post in this action's transaction, with the row locked, so
    # the post and the record of it are saved together or not at all.
    update :create_draft do
      accept [:note]
      require_atomic? false
      argument :post, :map, allow_nil?: false
      argument :publish?, :boolean, allow_nil?: false
      change get_and_lock_for_update()
      change Rankscore.Imports.Changes.CreateDraft
    end

    update :record_published do
      accept []
      change set_attribute(:status, :published)
    end

    update :record_unpublished do
      accept [:note]
      change set_attribute(:status, :drafted)
    end

    # Never moves a row that already has its post back to being imported.
    update :record_failure do
      accept [:note]
      change filter(expr(is_nil(post_id)))
      change set_attribute(:status, :failed)
      # Written even when nothing else changed: `updated_at` times the retry.
      change set_attribute(:updated_at, &DateTime.utc_now/0)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :rankscore}
    end

    policy action_type([:create, :update]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :rankscore}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
  end

  attributes do
    uuid_primary_key :id

    attribute :org_id, :uuid do
      allow_nil? false
      writable? false
    end

    attribute :article_id, :uuid, allow_nil?: false, public?: true
    attribute :title, :string, public?: true

    attribute :status, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :pending
      constraints one_of: [:skipped, :pending, :failed, :publishing, :drafted, :published]
      public? true
    end

    attribute :post_id, :uuid, public?: true
    attribute :hero_media_id, :uuid, public?: true
    attribute :note, :string, public?: true

    timestamps()
  end

  identities do
    identity :unique_article, [:article_id]
  end
end
