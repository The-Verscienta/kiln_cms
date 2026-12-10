defmodule KilnCMS.Accounts.Organization do
  @moduledoc """
  A tenant — one isolated site/space in a multi-tenant KilnCMS install
  (epic #336).

  Organizations are the **tenant registry**, so this resource is itself *not*
  multitenant: it is the list of tenants every other tenant-scoped resource is
  partitioned by (via an `org_id` attribute — Ash `:attribute` multitenancy).
  A `slug` is the subdomain — a lowercase DNS label, see
  `KilnCMS.Accounts.OrgSlug` — and a `custom_domain` the vanity host; a
  request's tenant is resolved from one of them by `KilnCMSWeb.Tenant`.

  ## The default org (non-breaking rollout)

  Multi-tenancy is introduced in non-strict mode (`global?: true` on the scoped
  resources), so existing single-tenant data and every tenant-less code path
  keep working. All pre-existing rows are backfilled to one well-known
  **default organization** whose id is the fixed sentinel `default_id/0`; that
  same id is the `org_id` attribute default stamped whenever a create runs
  without a tenant. Until the delivery path threads a real tenant (PR 2), this
  is the only org that should exist.

  Implements `Ash.ToTenant` so callers can pass an `%Organization{}` (or a bare
  id) as `tenant:`; for the `:attribute` strategy the tenant value is just the
  `org_id`.
  """
  use Ash.Resource,
    otp_app: :kiln_cms,
    domain: KilnCMS.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  # The fixed id of the default org every existing/tenant-less row belongs to.
  # Seeded by the backfill migration and returned as the `org_id` default on
  # tenant-less creates — a constant (not a DB lookup) so it's free per write.
  @default_id "00000000-0000-0000-0000-000000000001"

  # Hostname-shaped: dot-separated labels of alphanumerics/hyphens (no leading/
  # trailing hyphen per label). Rejects `/`, `:`, whitespace/newlines, and
  # bracket characters — `custom_domain` gets spliced unescaped into every
  # public URL/output surface the org's site emits (#557: canonical tags,
  # sitemap `<loc>`, robots.txt, llms.txt), so those characters would corrupt
  # the URL or inject content (e.g. a crawler directive) into that output.
  @custom_domain_regex ~r/^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/

  @doc "The sentinel id of the default organization (see the module doc)."
  @spec default_id() :: Ash.UUID.t()
  def default_id, do: @default_id

  postgres do
    table "organizations"
    repo KilnCMS.Repo

    # SQL for the partial `:unique_custom_domain` identity (only rows with a
    # vanity host are constrained), so the generated unique index is partial.
    identity_wheres_to_sql unique_custom_domain: "custom_domain IS NOT NULL"
  end

  actions do
    # No `:destroy` — organizations are deliberately NOT deletable in this PR.
    # Content org_id FKs are RESTRICT, but the paper-trail `*_versions` tables
    # carry `org_id` as an FK-less audit column (versions outlive their source by
    # design), so deleting an org whose content was purged would strand version
    # rows pointing at a nonexistent org. Org teardown (which must also reconcile
    # those audit rows) is a later feature; until then an org is permanent.
    defaults [:read]
    default_accept [:name, :slug, :custom_domain, :status]

    create :create do
      primary? true

      # A slug is a DNS label, because it is one (#1710): `Acme` is stored as
      # the `acme` a browser's host resolves to, and anything that can't be a
      # host at all is refused. Normalize first, so the check sees what is
      # stored.
      change KilnCMS.Accounts.Changes.NormalizeOrgSlug
      validate KilnCMS.Accounts.Validations.OrgSlugIsHostLabel

      # A custom domain is stored the way a request names it (#3281):
      # downcased, no trailing dot. Tenant resolution matches it exactly
      # against the normalized request host.
      change KilnCMS.Accounts.Changes.NormalizeCustomDomain

      # Enforce the staged-rollout invariant: no second org until the delivery
      # path threads a tenant (epic #336). The seeded default org is created by
      # the backfill migration, which bypasses this action.
      validate KilnCMS.Accounts.Validations.MultitenancyEnabled

      # A second org turns strict host matching on — unset TENANT_STRICT_HOST
      # (#1547) and an explicit `false` (#1662) alike — on every node, with no
      # restart. Before the changes below, which read the verdict this moves.
      change KilnCMS.Accounts.Changes.RecordOrgCount

      # Creating the org that makes this deployment multi-tenant while
      # TENANT_STRICT_HOST=false is the moment Kiln stops honouring that
      # setting. Boot checks the same thing, but boot already happened — see
      # the change's moduledoc (#660, #1662).
      change KilnCMS.Accounts.Changes.WarnStrictHostFalseIgnored

      # ...and, with KILN_CONSOLE_HOST unset, the moment an org admin's code
      # injection becomes same-origin with another tenant's editors (#1661).
      change KilnCMS.Accounts.Changes.WarnConsoleSharesOrigin

      # The same verdict caps form framing at EMBED_ORIGINS when
      # EMBED_ORIGINS_LOCKED is unset (#1618); say so if stored allowlists are
      # now being cut down. After RecordOrgCount, whose verdict it reads.
      change KilnCMS.Accounts.Changes.WarnEmbedOverreach
    end

    update :update do
      primary? true
      # The slug change and check are plain Elixir over the changeset.
      require_atomic? false

      # As on create — but only when the slug is being set, so an org stored
      # before the rule (#1710) can still be renamed or suspended without also
      # moving its host. `mix kiln.org_slugs` lists and fixes those rows.
      change KilnCMS.Accounts.Changes.NormalizeOrgSlug
      validate KilnCMS.Accounts.Validations.OrgSlugIsHostLabel, where: [changing(:slug)]

      # As on create, when the domain is being set (#3281). `mix
      # kiln.org_domains` lists and fixes rows stored before.
      change KilnCMS.Accounts.Changes.NormalizeCustomDomain

      # A new slug or custom domain moves every absolute URL a page renders
      # (#3194): its ETag, and the cached sitemap, feeds and llms.txt.
      change KilnCMS.Accounts.Changes.BustSiteUrls
    end

    # Tenant resolution: fetch an org by its subdomain slug (used by the routing
    # plug in a later PR). Present now so the registry is queryable by key.
    read :by_slug do
      get? true
      argument :slug, :string, allow_nil?: false
      filter expr(slug == ^arg(:slug))
    end

    # Tenant resolution by vanity host.
    read :by_custom_domain do
      get? true
      argument :custom_domain, :string, allow_nil?: false
      filter expr(custom_domain == ^arg(:custom_domain))
    end
  end

  policies do
    # Provisioning and managing tenants is a platform-operator task — admins
    # only. (A per-org RBAC model, where an org admin manages their own org,
    # arrives with the admin-UI phase; for now `role` is the platform role.)
    bypass KilnCMS.Accounts.Checks.PlatformAdmin do
      authorize_if always()
    end

    # A signed-in user may read the orgs they belong to (backs the org switcher
    # in a later PR). Anonymous callers resolve the tenant by host, not by
    # reading this table, so no public read is exposed.
    #
    # The system actor (#1659) may use the plain `read` and nothing else: the
    # tenant list behind every all-orgs sweep (`Accounts.list_org_ids/0`) and
    # the default-org fallback (`Accounts.default_org/0`). The member grant is
    # unaffected — `^actor(:id)` templates to nil for an actor with no `:id`.
    # `by_slug` / `by_custom_domain` are the request path's tenant resolution
    # and are not admitted.
    policy action_type(:read) do
      authorize_if expr(exists(memberships, user_id == ^actor(:id)))
      forbid_unless action(:read)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :accounts}
    end

    # Provisioning/managing tenants is admin-only (covered by the bypass; explicit
    # deny here). Scoped to write actions ONLY — a bare `policy always()` would
    # also match `:read` and, since Ash AND-combines every applicable policy,
    # would nullify the member-read grant above (a hard forbid, not a filter).
    policy action_type([:create, :update]) do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # The subdomain label (`acme` → `acme.example.com`) — the primary tenant
    # key. Unique across the install. A DNS label, downcased on write (#1710):
    # see `KilnCMS.Accounts.OrgSlug`.
    attribute :slug, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # Optional vanity host (`www.acme.com`). Unique when set; nil for orgs
    # served only on their subdomain. Downcased on write (#3281): see
    # `KilnCMS.Accounts.Changes.NormalizeCustomDomain`.
    attribute :custom_domain, :string do
      public? true
      constraints match: @custom_domain_regex, max_length: KilnCMS.Limits.identifier()
    end

    attribute :status, :atom do
      constraints one_of: [:active, :suspended]
      default :active
      allow_nil? false
      public? true
    end

    timestamps()
  end

  relationships do
    has_many :memberships, KilnCMS.Accounts.OrgMembership do
      destination_attribute :organization_id
    end
  end

  identities do
    identity :unique_slug, [:slug]
    # Partial: only enforce uniqueness on rows that actually set a custom domain,
    # so multiple orgs may share the "no vanity host" (nil) state.
    identity :unique_custom_domain, [:custom_domain], where: expr(not is_nil(custom_domain))
  end
end

defimpl Ash.ToTenant, for: KilnCMS.Accounts.Organization do
  # Every tenant-scoped resource in KilnCMS uses the `:attribute` strategy, so
  # the tenant value is simply the org id.
  def to_tenant(%{id: id}, _resource), do: id
end
