defmodule Rankscore.Imports do
  @moduledoc """
  What the plugin has seen and imported, per site.

  Dormant in a core build, like `Example.Catalog`: a site registers it in
  `:ash_domains` and `:content_domains` (`projects/rankscore/project.exs`).
  Nothing here is on a public API: no resource has JSON:API or GraphQL types.
  """
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource Rankscore.Imports.Feed do
      define :list_feeds, action: :read
      define :start_feed, action: :start
      define :record_sync, action: :record_sync
    end

    resource Rankscore.Imports.Article do
      define :list_articles, action: :read
      define :get_article, action: :read, get_by: [:id]
      define :due_articles, action: :due, args: [:retry_before, :include_skipped?]
      define :interrupted_articles, action: :interrupted
      define :track_article, action: :track
      define :record_hero, action: :record_hero
      define :create_draft, action: :create_draft, args: [:post, :publish?]
      define :record_published, action: :record_published
      define :record_unpublished, action: :record_unpublished
      define :record_failure, action: :record_failure
    end
  end

  @doc "The actor the sync keeps its own records as. Posts are never written as it."
  @spec system() :: KilnCMS.SystemActor.t()
  def system, do: KilnCMS.SystemActor.new(:rankscore)
end
