defmodule KilnCMS.CMS.TypeDefinition do
  @moduledoc """
  An **admin-defined (dynamic) content type** — a row, not a module (decision
  D17 in `docs/dynamic-content-types-plan.md`).

  Compiled content types (`use KilnCMS.CMS.Content`) stay the strongly-modeled
  tier; a TypeDefinition is the Directus-style tier: an admin names a type
  ("Recipe"), attaches `FieldDefinition` rows to it, and entries are stored in
  the shared generic entry table. Dynamic type names are **strings end-to-end**
  — nothing here creates atoms or modules at runtime.

  `name` is the permanent machine key (it keys entries, URLs, and fired
  artifacts), so it is create-only. Types are soft-deleted (AshArchival): an
  archived type stops resolving publicly but its entries remain editable and
  exportable, and a restore brings it back intact — which is also why `name`
  and `path_segment` stay unique (per site — epic #336) across archived rows.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshArchival.Resource, AshAdmin.Resource, AshJsonApi.Resource]

  # Read-only discovery for headless writers: `POST /api/json/entries` needs a
  # `type_definition_id`, and this is where a client finds it without going
  # through `/mcp`'s `read_type_definitions` (same `:read`, same fields, same
  # policies — editor-or-above of the request's org; viewers and anonymous
  # callers get nothing). Archived types are filtered out of `:read` by
  # AshArchival, so a client cannot create entries under a trashed type.
  #
  # No write routes: defining a type is an admin act in `/editor/types`, and
  # every write reshapes the delivery registry — not surface a key should reach.
  json_api do
    type "type_definition"

    # `?include=field_definitions` hands a client the `custom_fields` schema in
    # the same call (AshJsonApi 400s on any include not declared here), and
    # `field_definitions.group_fields` the sub-fields of each group among them.
    # A flexible field's item types (#2282) are `item_types`, and an item type's
    # sub-fields are its `group_fields`; a sub-field may itself be a flexible
    # field, so the path repeats down to `FieldDefinition.max_flexible_depth/0`
    # (3) flexible levels. Written out, not computed, because this DSL must not
    # call into another resource at compile time; a test pins the depth.
    includes field_definitions: [
               :group_fields,
               item_types: [
                 group_fields: [
                   item_types: [group_fields: [item_types: [:group_fields]]]
                 ]
               ]
             ]

    routes do
      base "/type-definitions"
      index :read
      # "doc" → id in one call, 404 on a miss (`filter[name]=` on the index
      # answers the same question as a list).
      get :by_name, route: "/by-name/:name"
      # `/:id` last so it can't shadow the static sub-path above.
      get :read
    end
  end

  admin do
    resource_group :content
    table_columns [:name, :label, :path_segment, :inserted_at]
    relationship_display_fields [:label]
    label_field :label
  end

  archive do
    exclude_read_actions([:archived, :get_by_id_including_archived])
  end

  postgres do
    table "type_definitions"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :name,
        :label,
        :plural_label,
        :path_segment,
        :slug_pattern,
        :alias_pattern,
        :title_template,
        :seo_title_pattern,
        :seo_description_pattern,
        :noindex_default,
        :nofollow_default,
        :has_excerpt,
        :has_published_feed,
        :icon,
        :description,
        :schema_org_type,
        :default_review_after_days
      ]

      change KilnCMS.CMS.Changes.DefaultPathSegment
      validate KilnCMS.CMS.Validations.SlugPatternTokens
      validate KilnCMS.CMS.Validations.TitleTemplate
      change KilnCMS.CMS.Changes.EnqueueTitleRegeneration
      validate KilnCMS.CMS.Validations.SeoPatternTokens
    end

    # `name` is deliberately not updatable — it keys entries, delivery URLs and
    # fired artifacts. Everything presentational is.
    update :update do
      primary? true
      require_atomic? false

      accept [
        :label,
        :plural_label,
        :path_segment,
        :slug_pattern,
        :alias_pattern,
        :title_template,
        :seo_title_pattern,
        :seo_description_pattern,
        :noindex_default,
        :nofollow_default,
        :has_excerpt,
        :has_published_feed,
        :icon,
        :description,
        :schema_org_type,
        :default_review_after_days
      ]

      validate KilnCMS.CMS.Validations.SlugPatternTokens
      validate KilnCMS.CMS.Validations.TitleTemplate
      change KilnCMS.CMS.Changes.EnqueueTitleRegeneration
      validate KilnCMS.CMS.Validations.SeoPatternTokens

      # A field rename rewrites these (`Changes.RenameFieldReferences`), so an
      # edit of one from a struct read before it is refused as stale (#4027).
      change {KilnCMS.CMS.Changes.AttributesUnchangedSinceRead,
              attributes: [
                :slug_pattern,
                :alias_pattern,
                :title_template,
                :seo_title_pattern,
                :seo_description_pattern
              ]}
    end

    # Soft-delete (AshArchival): the type disappears from the registry but its
    # entries and history survive; `:restore` undoes it. Non-atomic so the
    # registry cache-bust after_action can run.
    destroy :destroy do
      primary? true
      require_atomic? false
    end

    update :restore do
      accept []
      require_atomic? false
      # Only a row still archived (#3901), as `MediaItem`'s `:restore`: a held
      # struct whose row someone restored meanwhile, or one that was never
      # archived, is a `StaleRecord` rather than a restore that "succeeds".
      change filter(expr(not is_nil(^ref(:archived_at))))
      change set_attribute(:archived_at, nil)
    end

    # Archived ("trashed") type definitions — the only OTHER read that sees them.
    read :archived do
      filter expr(not is_nil(archived_at))
    end

    # `:read`'s `get_by: [:id]` (the registry's normal lookup) is filtered to
    # non-archived rows by AshArchival, so `KilnCMS.Firing.Engine.public_type/1`
    # — which needs the type a document was CREATED under regardless of
    # whether it has since been archived, so a published document's fired
    # "type" stays stable rather than degrading to the generic "entry" storage
    # key the moment an admin archives its type (#938) — cannot use it. Unlike
    # `:read`, this has no `not is_nil(archived_at)` filter either way: it
    # answers for a row whether or not it is archived.
    read :get_by_id_including_archived do
      get? true
      argument :id, :uuid, allow_nil?: false
      filter expr(id == ^arg(:id))
    end

    read :by_name do
      get? true
      argument :name, :string, allow_nil?: false
      filter expr(name == ^arg(:name))
    end
  end

  policies do
    # Admins own the schema — defining content types is an admin act, exactly
    # like defining custom fields.
    bypass KilnCMS.CMS.Checks.OrgAdmin do
      authorize_if always()
    end

    # Editors may read definitions so the editor UI can list dynamic types.
    #
    # The system actor reads them too (#1402): the fire path resolves a dynamic
    # document's public type name and its schema.org @type from its definition,
    # and delivery resolves the URL segment. Those ran `authorize?: false`,
    # which also skipped the admin bypass and this policy both; the grant is
    # the same, now written down. It is read-only — definitions are still
    # admin-only to write, through the bypass above.
    policy action_type(:read) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: [:cms_registry, :firing, :operator, :promotion]}

      authorize_if KilnCMS.CMS.Checks.OrgEditor
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  # Every write reshapes the public type registry — drop its cache (and the
  # sitemap's) so delivery picks the change up immediately.
  changes do
    change KilnCMS.CMS.Changes.BustTypeRegistry, on: [:create, :update, :destroy]
  end

  validations do
    # `name` is the machine key (map keys, artifact type, promotion module
    # name), same charset rule as FieldDefinition names.
    validate match(:name, ~r/\A[a-z][a-z0-9_]*\z/) do
      message "must be lowercase letters, digits and underscores, starting with a letter"
    end

    # `path_segment` becomes the first public URL segment (`/<segment>/<slug>`).
    validate match(:path_segment, ~r/\A[a-z][a-z0-9_-]*\z/) do
      where present(:path_segment)
      message "must be lowercase letters, digits, underscores and hyphens"
    end

    validate present(:label)

    # No collisions with compiled content types, reserved router segments, or
    # configured locales (dynamic-vs-dynamic uniqueness is the identities below).
    validate KilnCMS.CMS.Validations.AvailableTypeName

    # Allowlisted so fired @graph nodes only ever carry known page-level types.
    validate one_of(:schema_org_type, KilnCMS.Firing.SchemaOrg.types()) do
      message "must be a supported schema.org page type"
    end
  end

  # Multi-tenancy (epic #336): a dynamic content type belongs to one site, so its
  # name/path_segment are unique **per org** (two sites can each define "recipe").
  # `global?: true` keeps the tenant optional: tenant-less reads/writes (the
  # single-org rollout, seeds) land in the default org via the `org_id` default.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant on a scoped create,
    # else the default org; never accepted from input (`writable?: false`, absent
    # from `accept`) — the cross-site boundary.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # Permanent machine key, e.g. "recipe". Create-only (see `:update`).
    attribute :name, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Human names for the editor UI and admin nav.
    attribute :label, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    attribute :plural_label, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # First URL segment for public delivery. Defaults to `"#{name}s"` on create
    # (see `Changes.DefaultPathSegment`).
    attribute :path_segment, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # Optional pathauto slug pattern (#454): tokens compose this type's entry
    # slugs, e.g. "[yyyy]-[mm]-[title]" — see `KilnCMS.Slug.Pattern`. Nil =
    # default derivation (focus keyphrase → title).
    attribute :slug_pattern, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Optional pathauto alias pattern (#485): composes each entry's
    # multi-segment `path_alias`, e.g. "/products/shoes/size/[field:size]".
    # Nil = no auto alias (flat URLs; aliases stay manual).
    attribute :alias_pattern, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Optional computed-title template (#2287), in the computed-field language:
    # "{{ field.last_name }}, {{ field.first_name }}". When set, every entry's
    # `title` is derived from its fields on save — see `KilnCMS.CMS.Titles`.
    # Nil = titles are typed by hand.
    attribute :title_template, :string,
      public?: true,
      constraints: [max_length: KilnCMS.CMS.Titles.max_length()]

    # Optional default `<title>` / meta-description patterns (#805), e.g.
    # "[title] | [site-name]" — see `KilnCMS.Seo.Pattern`. Resolved at RENDER
    # time by `KilnCMS.Seo.Patterns` for records whose own SEO field is blank,
    # never written into the entry. Nil = the record's own fields, as before.
    attribute :seo_title_pattern, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    attribute :seo_description_pattern, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Robots defaults for NEW entries of this type (#2256): what `noindex` /
    # `nofollow` start as when the caller does not say. Not retroactive.
    attribute :noindex_default, :boolean, allow_nil?: false, default: false, public?: true
    attribute :nofollow_default, :boolean, allow_nil?: false, default: false, public?: true

    # `has_excerpt` mirrors the Content macro's `:excerpt?` option; `has_published_feed` is
    # informational (every type has the `:published` read).
    attribute :has_excerpt, :boolean, allow_nil?: false, default: false, public?: true
    attribute :has_published_feed, :boolean, allow_nil?: false, default: false, public?: true

    # Admin-nav niceties.
    attribute :icon, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    attribute :description, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.paragraph()]

    # The schema.org @type fired onto the :json_ld surface's main node (#357,
    # GEO) — lets a dynamic type declare itself e.g. an FAQPage. Compiled
    # types declare the same via the Content macro's `schema_org_type:` option.
    attribute :schema_org_type, :string,
      allow_nil?: false,
      default: "Article",
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # The freshness cadence entries of this type inherit when they set none of
    # their own (docs/content-lifecycles.md) — "every product guide is
    # re-read yearly" stated
    # once, on the type, instead of on each of four hundred entries.
    #
    # A default, not a floor: an entry that sets `review_after_days` overrides
    # this, and `nil` on both means the type simply has no review cadence. The
    # fallback is resolved in the entry's `effective_review_after_days`
    # calculation, so raising it here moves every inheriting entry's `due_at`
    # on the next read rather than needing a backfill.
    #
    # Same bounds as the entry-level field, for the same reasons.
    attribute :default_review_after_days, :integer do
      public? true
      constraints min: 1, max: 1095
    end

    timestamps()
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    # The dynamic type's schema: admin-defined fields, rendered by the editor
    # and enforced on write by `Changes.ApplyCustomFields`. Public so the
    # JSON:API `include=field_definitions` can reach it (FieldDefinition's own
    # read policy still applies to what comes back).
    has_many :field_definitions, KilnCMS.CMS.FieldDefinition do
      public? true
      destination_attribute :type_definition_id
      sort position: :asc, name: :asc
    end
  end

  identities do
    # Unique **per org** (Ash prepends `org_id`) — including archived rows, so
    # restoring a type can never collide with a later re-creation of the same
    # name within the same site.
    identity :unique_name, [:name]
    identity :unique_path_segment, [:path_segment]
  end
end
