# The injected `quote` is intentionally one long block — it mirrors a complete
# taxonomy-resource definition, which is most readable kept together rather than
# fragmented across helpers. Same reasoning as `KilnCMS.CMS.Content`.
# credo:disable-for-this-file Credo.Check.Refactor.LongQuoteBlocks
defmodule KilnCMS.CMS.Taxonomy do
  @moduledoc """
  The shape every taxonomy resource shares (#530).

  `Category`, `Tag` and `TagGroup` are three views of one idea: a lightweight,
  editor-managed, world-readable lookup table, per-site, addressed by slug, and
  exposed identically over REST and GraphQL. They had grown into three
  near-verbatim copies of that shape — the extension list, the whole RBAC policy
  stack, the multitenancy strategy, the `writable?: false` `org_id` boundary, the
  slug-index workaround, and the JSON:API/GraphQL route shape were byte-identical
  in all three.

  That is the dangerous kind of duplication: changing the
  `ApiKeyWithoutWriteAccess`-before-bypass ordering, flipping `global?`, or making
  `org_id` writable on an admin path was a 3× edit where a miss leaves a silently
  broken security boundary rather than a failing test. And it had already drifted
  — `TagGroup` was the only one without a `:search` action, so tag groups were
  unfindable in `/search`, the command palette and the search API.

  This macro emits the shared half. A resource keeps its own body for what
  genuinely differs — relationships, aggregates, validations, extra indexes — and
  Spark merges the two (repeating a DSL section appends to it).

  ## Options

    * `:type` (required) — the singular type atom, e.g. `:tag_group`. Names the
      GraphQL type and the JSON:API `type`.
    * `:plural` — defaults to `"\#{type}s"`. Names the GraphQL list query, the
      table, the slug-index prefix, and the JSON:API route base (underscores
      dashed — `"/tag-groups"`, the convention `media_item` set). `Category`
      needs it.
    * `:includes` — JSON:API `includes`. Defaults to `[]`.
    * `:admin_columns` — AshAdmin `table_columns`. Defaults to
      `[:name, :slug, :inserted_at]`.
    * `:description?` — whether the resource carries a `description` (and
      therefore searches it). Defaults to `true`; `Tag` has none.
    * `:accept` — extra attributes for `default_accept`, on top of `name`,
      `slug` and (when present) `description`.
    * `:atomic_update?` — defaults to `true`. Set `false` where a validation has
      to read another row, which cannot run inside an atomic UPDATE.
    * `:read_sort` — a sort for the primary read, e.g. `[position: :asc]`. When
      given, the read is declared explicitly (and the primary-read warning is
      waived, since the sort is the point).
  """

  @doc """
  The taxonomy resources, as `{search section key, resource}`, sorted by key.

  The registry behind `KilnCMS.Search.global/2`'s taxonomy leg, which was a
  literal two-element list — which is how `TagGroup` came to be unfindable in
  search without anything failing.

  **Discovered, not listed.** A hand-written list here would be the same bug one
  layer up: a fourth taxonomy resource would get the `:search` action from the
  macro, a REST and GraphQL surface, and still be absent from `/search`, the
  command palette and `/api/search`. Every resource built on this macro exports
  `__kiln_taxonomy_section__/0`, and this finds them the same way
  `KilnCMS.CMS.ContentTypes.all/0` finds content types.
  """
  @spec searchable() :: [{atom(), module()}]
  def searchable do
    KilnCMS.CMS
    |> Ash.Domain.Info.resources()
    |> Enum.filter(
      &(Code.ensure_loaded?(&1) and function_exported?(&1, :__kiln_taxonomy_section__, 0))
    )
    |> Enum.map(&{&1.__kiln_taxonomy_section__(), &1})
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc """
  The webhook event namespaces of the taxonomy resources (`"category"`,
  `"tag"`, `"tag_group"`), discovered like `searchable/0` (#1965). Content
  types may not take one of these names
  (`KilnCMS.CMS.Validations.AvailableTypeName`), so a `tag.updated` is never
  ambiguous.

  Memoized in `:persistent_term`: the resource set is fixed at compile time,
  and the webhook console asks once per selectable event on every render.
  """
  @spec event_types() :: [String.t()]
  def event_types do
    case :persistent_term.get({__MODULE__, :event_types}, nil) do
      nil ->
        types = Enum.map(searchable(), fn {_key, mod} -> mod.__kiln_taxonomy_type__() end)
        :persistent_term.put({__MODULE__, :event_types}, types)
        types

      types ->
        types
    end
  end

  defmacro __using__(opts) do
    type = Keyword.fetch!(opts, :type)
    plural = Keyword.get(opts, :plural, "#{type}s")
    table = plural
    route_base = "/" <> String.replace(plural, "_", "-")
    includes = Keyword.get(opts, :includes, [])
    admin_columns = Keyword.get(opts, :admin_columns, [:name, :slug, :inserted_at])
    description? = Keyword.get(opts, :description?, true)
    atomic_update? = Keyword.get(opts, :atomic_update?, true)
    read_sort = Keyword.get(opts, :read_sort)

    accept =
      [:name, :slug] ++
        if(description?, do: [:description], else: []) ++
        Keyword.get(opts, :accept, [])

    slug_index = "#{table}_slug_lookup_index"
    # The plural as an atom: the GraphQL list query's name, and the search
    # section key. Built here, at expansion, from a literal option — never at
    # runtime from anything a request supplies.
    plural_atom = :"#{plural}"
    by_slug_query = :"#{type}_by_slug"

    description_attribute =
      if description? do
        quote do
          attribute :description, :string,
            public?: true,
            constraints: [max_length: KilnCMS.Limits.paragraph()]
        end
      end

    # Name matched by substring or trigram word similarity (typo-tolerant, the
    # same operator as content autocomplete), description by substring where
    # there is one.
    search_filter =
      if description? do
        quote do
          filter expr(
                   fragment("? ILIKE '%' || ? || '%'", ^ref(:name), ^arg(:query)) or
                     fragment("? <% ?", ^arg(:query), ^ref(:name)) or
                     fragment("? ILIKE '%' || ? || '%'", ^ref(:description), ^arg(:query))
                 )
        end
      else
        quote do
          filter expr(
                   fragment("? ILIKE '%' || ? || '%'", ^ref(:name), ^arg(:query)) or
                     fragment("? <% ?", ^arg(:query), ^ref(:name))
                 )
        end
      end

    # A sorted primary read has to be declared rather than defaulted. The
    # warning it raises is about a primary read carrying behaviour; here the
    # sort IS the contract (every caller wants picker order), so it is waived.
    read_action =
      if read_sort do
        quote do
          read :read do
            primary? true
            prepare build(sort: unquote(read_sort))
          end
        end
      end

    defaults = if read_sort, do: [], else: [:read]

    # Every write dispatches its webhook (#1965). These three are the only write
    # actions a taxonomy resource has, so they are the whole surface. A rename
    # also drops the site's delivery payloads (#2765): an SEO pattern can put
    # the category's name in a page's `<title>`. A create or update made with
    # an API key is recorded in the security log, in the write's transaction
    # (`RecordApiKeyLiveWrite`): the row is public the moment it commits.
    update_action =
      if atomic_update? do
        quote do
          update :update do
            primary? true
            change {KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks, event: "updated"}
            change KilnCMS.CMS.Changes.BustTaxonomyPayloads
            change {KilnCMS.CMS.Changes.RecordApiKeyLiveWrite, event: "updated"}
          end
        end
      else
        quote do
          update :update do
            primary? true
            require_atomic? false
            change {KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks, event: "updated"}
            change KilnCMS.CMS.Changes.BustTaxonomyPayloads
            change {KilnCMS.CMS.Changes.RecordApiKeyLiveWrite, event: "updated"}
          end
        end
      end

    quote do
      use Ash.Resource,
        domain: KilnCMS.CMS,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [AshJsonApi.Resource, AshGraphql.Resource, AshAdmin.Resource],
        primary_read_warning?: unquote(is_nil(read_sort))

      graphql do
        type unquote(type)

        # A content item's `tags` is priced per row, not as one
        # (`KilnCMSWeb.GraphqlLimits.list_complexity/3`).
        complexity {KilnCMSWeb.GraphqlLimits, :list_complexity}

        # Taxonomy is world-readable (D7) — list them all and fetch one by slug,
        # so a headless frontend can build the same navigation, tag clouds and
        # filtered listings the console does.
        queries do
          # Priced by what it filters by as well as by its rows
          # (`KilnCMSWeb.GraphqlLimits.query_complexity/3`).
          list unquote(plural_atom), :read do
            paginate_with nil
            complexity {KilnCMSWeb.GraphqlLimits, :query_complexity}
          end

          get unquote(by_slug_query), :by_slug do
            identity false
          end
        end
      end

      json_api do
        # snake_case `type`, kebab-case route base — the convention media_item set.
        type unquote(to_string(type))
        includes unquote(includes)

        # JSON:API parity with the GraphQL taxonomy surface (#185).
        routes do
          base unquote(route_base)
          index :read
          get :by_slug, route: "/by-slug/:slug"
          # `/:id` last so it can't shadow the static sub-path above.
          get :read
        end
      end

      # AshAdmin: group taxonomy together and label by name (issue #25).
      admin do
        resource_group :taxonomy
        table_columns unquote(admin_columns)
        relationship_display_fields [:name]
        label_field :name
      end

      postgres do
        table unquote(table)
        repo KilnCMS.Repo

        # `:unique_slug` is the `org_id`-LEADING `(org_id, slug)` composite, which
        # Postgres can't seek for a tenant-less `by_slug` delivery read (reads set
        # no tenant under `global?: true`). This `all_tenants?: true` companion
        # keeps a plain `(slug)` index so those lookups still seek; redundant with
        # the composite once every taxonomy read threads the tenant (mirrors
        # content.ex).
        custom_indexes do
          index [:slug], name: unquote(slug_index), all_tenants?: true
        end
      end

      actions do
        defaults unquote(defaults)
        default_accept unquote(accept)

        create :create do
          primary? true
          change {KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks, event: "created"}
          change {KilnCMS.CMS.Changes.RecordApiKeyLiveWrite, event: "created"}
        end

        # Hard delete: taxonomy has no archival. Declared rather than defaulted
        # for the webhook (#1965).
        destroy :destroy do
          primary? true
          change {KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks, event: "deleted"}
        end

        unquote(update_action)
        unquote(read_action)

        # Public delivery: fetch one by its slug (taxonomy is public).
        read :by_slug do
          get? true
          argument :slug, :string, allow_nil?: false
          filter expr(^ref(:slug) == ^arg(:slug))
        end

        # Taxonomy leg of global search. Closest names first, capped — taxonomy
        # is a small lookup table, so no trigram index is needed.
        read :search do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()

          unquote(search_filter)

          prepare fn query, _context ->
                    q = Ash.Query.get_argument(query, :query)

                    query
                    |> Ash.Query.sort([{:name_similarity, {%{query: q}, :desc}}])
                    |> Ash.Query.limit(10)
                  end,
                  only_when_valid?: true
        end
      end

      validations do
        # A slug is a URL component by definition, and this one is used as one
        # in several places that each have to remember to encode it: the feed
        # cache key and advertised `<id>` (#1044 came out of a real collision
        # there — two different URLs folded onto one cache key and served each
        # other's document to anonymous readers for the TTL), the tag calendar
        # route, the delivery index's `?category=` filter, the taxonomy editor's
        # own links. Encoding at each site is the belt; this is the braces, and
        # it is the one that fails loudly.
        #
        # Same charset as `TypeDefinition.path_segment`, minus underscores: a
        # taxonomy slug is generated from a name and has always been
        # hyphen-separated in practice.
        validate match(:slug, ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/) do
          # Only when the slug is being written. Without this, `Match` reads the
          # attribute's *current* value on every update, so a row stored before
          # this rule existed could no longer be edited at all — renaming a
          # category, or moving a tag between groups, would fail on a slug field
          # nobody touched, and the only way out would be to change a live
          # public URL. Declining to migrate legacy rows and then freezing them
          # is the worst of both.
          where changing(:slug)
          message "must be lowercase letters, digits and single hyphens between them"
        end
      end

      preparations do
        # Content is reachable from here by a public relationship, and its
        # stored custom values include keys not every reader may learn about.
        prepare KilnCMS.CMS.Preparations.RefuseCustomFieldsProbe
      end

      policies do
        # Read-scoped API keys can never write taxonomy, and no key may
        # hard-delete it — BEFORE the admin bypass, so a key on an admin account
        # can't skip it (mirrors the content policy; see
        # Checks.ApiKeyWithoutWriteAccess).
        policy action_type([:create, :update]) do
          forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
          authorize_if always()
        end

        policy action_type(:destroy) do
          forbid_if AshAuthentication.Checks.UsingApiKey
          authorize_if always()
        end

        # A rename over `/mcp` is live at once (taxonomy has no draft), so it
        # takes a key minted with the live-writes capability, whoever owns
        # the key — above the `OrgAdmin` rule for the same reason as above. A
        # key without it is not offered `update_tag` / `update_category` at
        # all (`Checks.McpKeyWithoutLiveWrites`). Creating stays a plain
        # write, recorded but not gated: a new term changes no page that is
        # already published.
        policy action(:update) do
          forbid_if KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites
          authorize_if always()
        end

        # Admins may do anything.
        bypass KilnCMS.CMS.Checks.OrgAdmin do
          authorize_if always()
        end

        # Taxonomy is world-readable — it is referenced by published content and
        # served to public/headless frontends.
        policy action_type(:read) do
          authorize_if always()
        end

        # Managing taxonomy is reserved for editors (and admins via the bypass).
        policy action_type([:create, :update]) do
          authorize_if KilnCMS.CMS.Checks.OrgEditor
        end

        # Hard deletes are admin-only (allowed by the bypass; denied here for
        # every other role).
        policy action_type(:destroy) do
          forbid_if always()
        end
      end

      # Multi-tenancy (epic #336): taxonomy is per-site, partitioned by `org_id`
      # (Ash `:attribute` strategy — same axis as content). `global?: true` keeps
      # a tenant OPTIONAL: tenant-less reads/writes (editor, seeds, public
      # delivery) keep working and land in the default org (see the `org_id`
      # default below).
      multitenancy do
        strategy :attribute
        attribute :org_id
        global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
      end

      attributes do
        uuid_primary_key :id

        # The owning organization (epic #336). Set automatically from the tenant
        # on a scoped create, else defaults to the sole org; never accepted from
        # input (`writable?: false`, absent from `default_accept`) — the
        # cross-site boundary.
        attribute :org_id, :uuid do
          allow_nil? false
          default &KilnCMS.Accounts.default_org_id/0
          writable? false
          public? false
        end

        attribute :name, :string,
          allow_nil?: false,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.line()]

        attribute :slug, :string,
          allow_nil?: false,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.identifier()]

        unquote(description_attribute)

        timestamps()
      end

      relationships do
        # The owning organization — the tenant axis is the `org_id` attribute.
        belongs_to :organization, KilnCMS.Accounts.Organization do
          source_attribute :org_id
          define_attribute? false
          attribute_writable? false
          public? false
        end
      end

      calculations do
        # Trigram closeness (0–1) of a search query to the name — orders
        # `:search`. Internal (sorting only).
        calculate :name_similarity,
                  :float,
                  expr(fragment("word_similarity(?, ?)", ^arg(:query), ^ref(:name))) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end
      end

      identities do
        identity :unique_slug, [:slug]
      end

      # The marker `KilnCMS.CMS.Taxonomy.searchable/0` discovers this resource
      # by, and the search section key it contributes. Mirrors the
      # `__kiln_content_type__/0` marker `KilnCMS.CMS.Content` emits for
      # `ContentTypes.all/0`.
      @doc false
      def __kiln_taxonomy_section__, do: unquote(plural_atom)

      # The webhook event namespace (`"tag"` in `tag.created`, #1965), read by
      # `KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks` and discovered through
      # `KilnCMS.CMS.Taxonomy.event_types/0`.
      @doc false
      def __kiln_taxonomy_type__, do: unquote(to_string(type))
    end
  end
end
