defmodule Rankscore.Imports.Feed do
  @moduledoc """
  One row per site, written once its first sync has recorded the articles that
  already existed.

  A row of its own because "no articles recorded yet" can't stand for "first
  sync": on an empty RankScore project that would skip the first new article.
  """
  use Ash.Resource,
    domain: Rankscore.Imports,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  postgres do
    table "rankscore_feeds"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    create :start do
      accept []
    end

    update :record_sync do
      accept [:last_error]
      change set_attribute(:last_synced_at, &DateTime.utc_now/0)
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

    attribute :last_synced_at, :utc_datetime_usec, public?: true
    attribute :last_error, :string, public?: true

    timestamps()
  end

  identities do
    identity :one_per_site, [:org_id]
  end
end
