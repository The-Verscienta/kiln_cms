defmodule KilnCMS.CMS.Redirect do
  @moduledoc """
  A 301 redirect from a retired public path to the content record that used to
  live there (the pathauto companion — Drupal's Redirect module twin).

  Rows are written automatically by `Changes.RecordSlugRedirect` when a
  **published** record's slug changes: the old full path (`/blog/old-slug`)
  points at the record itself (`target_type` + `target_id`), not at a frozen
  destination path — delivery resolves the record's *current* URL at request
  time, so multiple renames never produce redirect chains. Upserting on
  `[:path, :locale]` means a path always redirects to whatever record vacated
  it most recently.

  Rows are managed from four places: `/editor/redirects` (admin, every row),
  the content editor, which lists the redirects standing under the record being
  edited and lets anyone who may write that record delete one
  (`Checks.WritesRedirectTarget`), and the JSON:API and GraphQL surfaces, which
  list them to anyone and let an admin create and delete them. Whatever the
  caller, `Changes.CheckRedirect` normalizes the path and checks the target.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshGraphql.Resource]

  graphql do
    type :redirect

    # The same surface as the JSON:API above.
    queries do
      get :redirect, :read
      # Priced by what it filters by as well as by its rows.
      list :redirects, :read,
        paginate_with: nil,
        complexity: {KilnCMSWeb.GraphqlLimits, :query_complexity}
    end

    mutations do
      create :create_redirect, :create
      destroy :destroy_redirect, :destroy
    end
  end

  json_api do
    type "redirect"

    routes do
      base "/redirects"

      # Static-site generators pull the table (filterable by `updated_at` for
      # incremental builds) to emit platform-native redirect maps (Netlify
      # `_redirects`, Next.js `redirects()`). Live fronts should prefer
      # `GET /api/resolve`.
      index :read
      get :read

      # Admin writes for migrations and automation. `POST` upserts on
      # `(path, locale)`, like every other writer of this table: a path
      # redirects to whatever was written to it last.
      post :create
      delete :destroy
    end
  end

  postgres do
    table "redirects"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read, :destroy]
    default_accept [:path, :locale, :target_type, :target_id]

    # Upsert: whoever vacated the path most recently owns the redirect.
    create :create do
      primary? true
      upsert? true
      upsert_identity :unique_path
      change KilnCMS.CMS.Changes.CheckRedirect
    end
  end

  policies do
    # API keys: a read-scoped (or draft-write) key never writes a redirect, and
    # no key deletes one: hard deletes stay forbidden to every key, whatever
    # its scope (`KilnCMS.Accounts.ApiKey`), as on taxonomy. A signed-in
    # admin's bearer token is not a key and may delete over the API. An
    # editor's may not: both APIs delete in bulk, authorized before any row is
    # loaded, so `Checks.WritesRedirectTarget` (which needs the row) never
    # matches there. That grant stays the content editor's.
    policy action_type([:create, :update]) do
      forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
      authorize_if always()
    end

    policy action_type(:destroy) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if always()
    end

    # Redirect rows are public information — delivery serves the same mapping
    # to anyone who hits the old URL — so the list is world-readable (D7, like
    # taxonomy) for headless/SSG consumers.
    policy action_type(:read) do
      authorize_if always()
    end

    # Writes are admin-only (per-org tier, like webhook config). The
    # slug-change hook (`Changes.RecordSlugRedirect`) runs as
    # `KilnCMS.CMS.Bookkeeping.system/0` (#1659), admitted to `:create` only:
    # it never edits a row.
    policy action_type([:create, :update]) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      forbid_unless action(:create)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :cms_bookkeeping}
    end

    # Deleting is admin work too — except for the rows the content editor
    # lists under a record's own address: whoever may write the record may
    # retire a redirect that points at it (`WritesRedirectTarget` re-asks the
    # target's `:update` policy), and nothing else.
    #
    # The system actor may destroy too (#1659): the same hook retires a
    # redirect squatting on the path a rename just made live again.
    policy action_type(:destroy) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :cms_bookkeeping}
      authorize_if KilnCMS.CMS.Checks.WritesRedirectTarget
    end
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336) — same contract as every per-site
    # resource: set from the tenant, never accepted from input.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # The retired public path, with the type prefix but no locale prefix
    # (`/blog/old-slug`, `/old-page`).
    attribute :path, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.url()]

    attribute :locale, :string,
      allow_nil?: false,
      default: "en",
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # The record that vacated the path: public type name + id, resolved to its
    # current URL at request time.
    attribute :target_type, :string, allow_nil?: false, public?: true
    attribute :target_id, :uuid, allow_nil?: false, public?: true

    # Public so SSG consumers can filter the JSON:API list by `updated_at`
    # (incremental redirect-map rebuilds).
    timestamps public?: true
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
    end
  end

  identities do
    identity :unique_path, [:path, :locale]
  end
end
