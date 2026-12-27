defmodule KilnCMS.CMS.Slugs do
  @moduledoc """
  Pathauto-style URL helpers for content records.

  `public_path/2` assembles the full public path for a record — the type's
  delivery prefix plus the slug (`/blog/guide-kiln` for a post, `/about` for a
  root-served page) — from `ContentTypes.public_prefix/1`, the same authority
  the delivery routes use.

  `ensure_unique/2` returns the first collision-free variant of a derived slug
  (`base`, then `base-2`, `base-3`, …), scoped exactly like the `unique_slug`
  identity (locale, org, and `type_definition_id` on the dynamic entry tier).
  Root-served types additionally treat router-owned first segments and every
  other content type's URL prefix as taken (`taken_root_segments/1`), so a
  derived slug can never mint an unreachable URL — a page slugged "blog"
  would be permanently shadowed by the `/blog` section by route order.
  """

  require Ash.Query

  # The ancestor walk's bound, one deeper than a legal tree so a cycle is
  # detectable rather than infinite. See `changeset_ancestor_slugs/2`.
  @ancestor_limit KilnCMS.CMS.ContentTree.max_depth()

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.PrivateFields

  @doc "Full public path for a type descriptor + slug (`/blog/guide-kiln`, `/about`)."
  @spec public_path(ContentTypes.t(), String.t() | nil) :: String.t()
  def public_path(ct, slug), do: ContentTypes.public_prefix(ct) <> "/" <> to_string(slug || "")

  @doc """
  A record's **canonical** public path: its multi-segment `path_alias` (#485)
  when set, else the flat type prefix + slug.
  """
  @spec public_path_for(ContentTypes.t(), struct()) :: String.t()
  def public_path_for(ct, record),
    do: Map.get(record, :path_alias) || public_path(ct, record.slug)

  # The storage tables aliases live on: every compiled content resource plus
  # the shared dynamic entry tier.
  defp alias_resources do
    Enum.uniq(Enum.map(ContentTypes.all(), & &1.resource) ++ [KilnCMS.CMS.Entry])
  end

  @doc "Whether another record (any type/state) already holds `alias_path` in `locale`."
  @spec alias_taken?(String.t(), String.t() | nil, term(), Ash.UUID.t() | nil) :: boolean()
  def alias_taken?(alias_path, locale, tenant, exclude_id) do
    Enum.any?(alias_resources(), fn resource ->
      resource
      |> Ash.Query.select([:id])
      |> Ash.Query.filter(path_alias == ^alias_path)
      |> maybe_filter(:locale, locale)
      |> exclude_record(exclude_id)
      |> Ash.Query.limit(1)
      # authorize?: false — an existence probe that must see EVERY row holding
      # the alias: drafts, other content types, rows the caller's type scope
      # hides. A filtered read would report a taken alias as free, and the
      # unique index would then refuse the write (or, for a derived alias,
      # mint a clash). Only `[:id]` is selected and only a boolean leaves; the
      # system actor holds no content read by design (#1402), so there is no
      # narrower actor to run it as.
      |> Ash.read!(authorize?: false, tenant: tenant)
      |> Kernel.!=([])
    end)
  end

  @doc """
  The published record canonically served at `alias_path` (#485), as
  `{descriptor, record}` — the delivery fallback's alias lookup. Mirrors the
  `:public_by_slug` boundary, including its `:audiences` widening (#337 Phase 2):
  `audiences` defaults to `[]`, so a caller that passes none sees `:public` rows
  only, exactly as before.
  """
  @spec find_published_by_alias(String.t(), String.t(), Ash.UUID.t(), [atom()], [String.t()]) ::
          {ContentTypes.t(), struct()} | nil
  def find_published_by_alias(alias_path, locale, org_id, audiences \\ [], unlocks \\ []) do
    Enum.find_value(alias_resources(), fn resource ->
      resource
      |> Ash.Query.filter(
        path_alias == ^alias_path and locale == ^locale and state == :published and
          (audience == :public or audience in ^audiences) and
          (is_nil(access_password_hash) or password_fingerprint in ^unlocks)
      )
      |> Ash.Query.load([:author, :category])
      |> first_with_descriptor(org_id)
    end)
  end

  @doc """
  The LOCKED published record at `alias_path`, for a passphrase form (#496).

  Sibling of `find_teaser_by_alias/3` and shaped the same way: it *requires* a
  passphrase to be set, so it can never stand in for the entitled lookup, and it
  selects only lock-page-safe columns — never the block tree. Takes `audiences`
  because the lock is ANDed with the audience axis (see the delivery funnel).
  """
  @spec find_locked_by_alias(String.t(), String.t(), Ash.UUID.t(), [atom()]) ::
          {ContentTypes.t(), struct()} | nil
  def find_locked_by_alias(alias_path, locale, org_id, audiences \\ []) do
    Enum.find_value(alias_resources(), fn resource ->
      resource
      |> Ash.Query.filter(
        path_alias == ^alias_path and locale == ^locale and state == :published and
          (audience == :public or audience in ^audiences) and
          not is_nil(access_password_hash)
      )
      |> Ash.Query.select(lock_columns(resource))
      |> first_with_descriptor(org_id)
    end)
  end

  @doc """
  The GATED published record at `alias_path`, for a paywall teaser (#337 Phase 2).

  A sibling rather than a mode flag on `find_published_by_alias/4`, mirroring the
  two separate content actions: it *requires* a non-public audience, so it can
  never stand in for the entitled lookup, and it selects only paywall-safe
  columns — never the block tree.
  """
  @spec find_teaser_by_alias(String.t(), String.t(), Ash.UUID.t()) ::
          {ContentTypes.t(), struct()} | nil
  def find_teaser_by_alias(alias_path, locale, org_id) do
    Enum.find_value(alias_resources(), fn resource ->
      resource
      |> Ash.Query.filter(
        path_alias == ^alias_path and locale == ^locale and state == :published and
          audience in ^KilnCMS.CMS.Audiences.gated()
      )
      |> Ash.Query.select(teaser_columns(resource))
      |> first_with_descriptor(org_id)
    end)
  end

  # The lock-page column set: the teaser's, plus the stored hash the unlock
  # endpoint verifies against and the fingerprint it mints a grant from. Mirrors
  # the `:locked_by_slug` action's select — still without the block tree.
  defp lock_columns(resource),
    do: teaser_columns(resource) ++ [:access_password_hash, :password_fingerprint]

  # The paywall-safe column set for a resource — `:excerpt` only where the type
  # opted into it. Mirrors the `:teaser_by_slug` action's select.
  defp teaser_columns(resource) do
    base = [
      :id,
      :org_id,
      :title,
      :slug,
      :locale,
      :audience,
      :state,
      :seo_title,
      :seo_description,
      :seo_image,
      :canonical_url,
      :noindex,
      :nofollow,
      :path_alias,
      :published_at,
      :updated_at
    ]

    Enum.filter(base ++ [:excerpt, :type_definition_id], fn field ->
      not is_nil(Ash.Resource.Info.attribute(resource, field))
    end)
  end

  defp first_with_descriptor(query, org_id) do
    record =
      query
      |> Ash.Query.limit(1)
      # authorize?: false — a public delivery read: every caller above
      # (`find_published_by_alias/5`, `find_locked_by_alias/4`,
      # `find_teaser_by_alias/3`) filters to `:published` and its audience or
      # lock axis itself, and selects the column set that axis allows. The
      # filter is the boundary, exactly as for `Content`'s delivery actions.
      |> Ash.read!(authorize?: false, tenant: org_id)
      |> List.first()

    with %{} = record <- record,
         ct when not is_nil(ct) <- descriptor_for_record(record) do
      {ct, record}
    else
      _ -> nil
    end
  end

  # The default derivation as a pattern: the focus keyphrase, which itself
  # falls back to the title (see Pattern.token_value/2).
  @default_pattern "[focus-keyphrase]"

  @doc """
  The derivation base for a record: its type's slug pattern (#454) when one is
  set, else the default chain (focus keyphrase → title). The **single** entry
  point for both `Changes.DeriveSlug` and the editor's live sync, so the slug
  previewed live is always the slug that saves.

  Two guard rails:

    * no usable author text (title/keyphrase slugify to `""`) → `""`, so a
      date-token pattern can't mint meaningless slugs like `2026-07` from an
      unsluggable title — the caller leaves the slug blank and the required
      validation speaks;
    * a pattern that expands to `""` for this record (e.g. `[category]` on an
      uncategorized entry) falls back to the default chain instead of failing
      the write.
  """
  @spec derive_base(String.t() | nil, KilnCMS.Slug.Pattern.context(), [Kiln.Tokens.definition()]) ::
          String.t()
  def derive_base(pattern, context, extra \\ []) do
    # The default chain is built-ins only by construction — it is this module's
    # own literal — so it never needs a type's extra tokens.
    default = KilnCMS.Slug.Pattern.expand(@default_pattern, context)

    cond do
      default == "" ->
        ""

      is_nil(pattern) ->
        default

      true ->
        case KilnCMS.Slug.Pattern.expand(pattern, context, extra) do
          "" -> default
          base -> base
        end
    end
  end

  @doc "The storage resource behind a registry descriptor (dynamic types → the entry tier)."
  @spec storage_resource(ContentTypes.t()) :: module()
  def storage_resource(%{source: :dynamic}), do: KilnCMS.CMS.Entry
  def storage_resource(%{resource: resource}), do: resource

  @doc """
  The registry descriptor for a **stored** content record: dynamic entries
  resolve through their `type_definition_id`, compiled records through their
  resource's type marker. `nil` when the type is no longer registered.
  """
  @spec descriptor_for_record(struct()) :: ContentTypes.t() | nil
  def descriptor_for_record(record) do
    org_id = Map.get(record, :org_id) || KilnCMS.Accounts.default_org_id()

    case record do
      %{type_definition_id: definition_id} when not is_nil(definition_id) ->
        Enum.find(
          ContentTypes.dynamic_all(org_id),
          &(&1.definition && &1.definition.id == definition_id)
        )

      %struct{} ->
        case ContentTypes.type_name(struct) do
          nil -> nil
          type -> ContentTypes.get(type, org_id)
        end
    end
  end

  @doc """
  The registry descriptors for a list of stored records, one registry lookup
  per distinct type rather than per record (#1138).

  `descriptor_for_record/1` fetches the org's dynamic type list and scans it.
  A headless list loading `path` (or effective SEO) is typically dozens of rows
  of one or two types, so memoizing on
  `{struct, org_id, type_definition_id}` is the difference between one scan and
  one per row. `KilnCMS.CMS.Calculations.EffectiveSeo` and
  `KilnCMS.CMS.Calculations.PublicPath` both go through here.
  """
  @spec descriptors_for_records([struct()]) :: [ContentTypes.t() | nil]
  def descriptors_for_records(records) when is_list(records) do
    {descriptors, _seen} =
      Enum.map_reduce(records, %{}, fn record, seen ->
        key = {record.__struct__, Map.get(record, :org_id), Map.get(record, :type_definition_id)}

        case seen do
          %{^key => ct} ->
            {ct, seen}

          _miss ->
            ct = descriptor_for_record(record)
            {ct, Map.put(seen, key, ct)}
        end
      end)

    descriptors
  end

  @doc """
  Attributes `PublicPath` / effective-SEO calculations need loaded so a pinned
  `select:` still resolves prefixes and patterns correctly.
  """
  @spec path_calculation_loads(Ash.Query.t() | module()) :: [atom()]
  def path_calculation_loads(%Ash.Query{resource: resource}), do: path_calculation_loads(resource)

  def path_calculation_loads(resource) when is_atom(resource) do
    if Ash.Resource.Info.attribute(resource, :type_definition_id),
      do: [:slug, :path_alias, :type_definition_id],
      else: [:slug, :path_alias]
  end

  @doc """
  Pattern-expansion context (`Pattern.context/0`) from a **stored** record
  (category loaded or absent). The date anchor is the same chain everywhere:
  publish date, else scheduled date, else the record's creation date.

  `definitions` are the type's custom fields, read for this run
  (`pattern_definitions/3`): what the pattern expands to is stored in a public
  column. Only a field they declare, and do not mark private, is offered.
  """
  @spec record_context(struct(), [struct()], [String.t()] | nil) ::
          KilnCMS.Slug.Pattern.context()
  def record_context(record, definitions, ancestor_slugs \\ nil) do
    %{
      title: record.title,
      seo_keywords: Map.get(record, :seo_keywords),
      category_slug: record_category_slug(record),
      slug: record.slug,
      # Without its private fields (#2044): a slug or alias is public.
      custom_fields:
        PrivateFields.keep(
          Map.get(record, :custom_fields),
          PrivateFields.public_names(definitions)
        ),
      # Supplied by the caller rather than walked here (#1597): a bulk alias
      # regeneration over a subtree can build every chain from ONE read of the
      # type's `(id, parent_id, slug)` rows, where walking per record would cost
      # N × depth reads. `nil` when the pattern has no `[ancestors]` token, and
      # for every caller that is not deriving an alias.
      ancestor_slugs: ancestor_slugs,
      date: record.published_at || record.scheduled_at || Map.get(record, :inserted_at)
    }
  end

  defp record_category_slug(%{category: %{slug: slug}}), do: slug
  defp record_category_slug(_record), do: nil

  @doc """
  Pattern-expansion context from a **changeset being written** — the same
  keys and date-anchor chain as `record_context/1`, shared by `DeriveSlug`
  and `DeriveAlias`. The category read runs only when the pattern actually
  mentions `[category]`.
  """
  @spec changeset_context(Ash.Changeset.t(), String.t() | nil) :: KilnCMS.Slug.Pattern.context()
  def changeset_context(changeset, pattern) do
    %{
      title: Ash.Changeset.get_attribute(changeset, :title),
      seo_keywords: changeset_attribute(changeset, :seo_keywords),
      category_slug: changeset_category_slug(changeset, pattern),
      ancestor_slugs: changeset_ancestor_slugs(changeset, pattern),
      slug: Ash.Changeset.get_attribute(changeset, :slug),
      custom_fields: changeset_custom_fields(changeset, pattern),
      # Stable date anchor: publish date when set, else the scheduled date,
      # else the record's creation date (nil on create → today, which then IS
      # the creation date). Never re-read from the wall clock afterwards.
      date:
        Ash.Changeset.get_attribute(changeset, :published_at) ||
          Ash.Changeset.get_attribute(changeset, :scheduled_at) ||
          Map.get(changeset.data, :inserted_at)
    }
  end

  @doc "get_attribute/2, but nil when the resource lacks the attribute."
  @spec changeset_attribute(Ash.Changeset.t(), atom()) :: term()
  def changeset_attribute(changeset, name) do
    if Ash.Resource.Info.attribute(changeset.resource, name),
      do: Ash.Changeset.get_attribute(changeset, name)
  end

  @doc """
  The type's slug or alias pattern for a changeset: compiled types carry
  theirs as compile-time markers; dynamic entries resolve theirs with one
  keyed read of their TypeDefinition row (the row id is globally unique, so
  this is tenant-correct even though the org_id attribute isn't materialized
  until after action changes run).
  """
  @spec pattern_for(Ash.Changeset.t(), :slug | :alias) :: String.t() | nil
  def pattern_for(changeset, kind) do
    resource = changeset.resource
    marker = marker_for(kind)

    if Code.ensure_loaded?(resource) and function_exported?(resource, marker, 0) do
      apply(resource, marker, [])
    else
      dynamic_pattern(changeset, kind)
    end
  end

  defp marker_for(:slug), do: :__kiln_content_slug_pattern__
  defp marker_for(:alias), do: :__kiln_content_alias_pattern__

  defp dynamic_pattern(changeset, kind) do
    with definition_id when not is_nil(definition_id) <-
           changeset_attribute(changeset, :type_definition_id),
         {:ok, definition} <-
           cached_or_read_definition(changeset, definition_id) do
      case kind do
        :slug -> definition.slug_pattern
        :alias -> definition.alias_pattern
      end
    else
      _ -> nil
    end
  end

  # `Changes.DeriveTitle` reads the definition first and stashes it in the
  # changeset context (#2287); one write then reads it once, not once per change.
  defp cached_or_read_definition(changeset, definition_id) do
    case changeset.context do
      %{kiln_type_definition: %{id: ^definition_id} = definition} ->
        {:ok, definition}

      _ ->
        definition_id
        |> KilnCMS.CMS.get_type_definition(registry_opts(changeset.tenant))
        |> raise_if_forbidden()
    end
  end

  # Registry reads (`TypeDefinition`, `FieldDefinition`) run as the system: the
  # write deriving the slug may be anonymous-adjacent (a form, the scheduler),
  # and the registry is the site's schema, not content. `authorize_with: :error`
  # so a refusal raises instead of reading as "no pattern" / "no fields" — which
  # would derive a different slug than the editor previewed.
  defp registry_opts(tenant) do
    [
      actor: KilnCMS.CMS.Housekeeping.system(:cms_registry),
      authorize_with: :error,
      tenant: tenant
    ]
  end

  # A missing definition is a miss (`nil` pattern); a refused read is not.
  defp raise_if_forbidden({:error, %Ash.Error.Forbidden{} = error}), do: raise(error)
  defp raise_if_forbidden(result), do: result

  defp changeset_category_slug(changeset, pattern) do
    with true <- KilnCMS.Slug.Pattern.uses?(pattern, "category"),
         category_id when not is_nil(category_id) <-
           changeset_attribute(changeset, :category_id),
         # World-readable taxonomy (`policy action_type(:read) → always()`),
         # so no actor is needed; `authorize_with: :error` keeps a future
         # narrower policy from reading as "no category".
         {:ok, category} <-
           category_id
           |> KilnCMS.CMS.get_category(authorize_with: :error, tenant: changeset.tenant)
           |> raise_if_forbidden() do
      category.slug
    else
      _ -> nil
    end
  end

  # The slugs of this document's ancestors, root first, for `[ancestors]`
  # (#1597). Gated on the pattern naming the token, like the category lookup —
  # an ordinary pattern pays no walk.
  #
  # Reads the chain from `parent_id` upward, which on a `:move` is the NEW
  # parent (`get_attribute/2` sees the change) — the point of deriving here at
  # all. Bounded by `ContentTree.max_depth/0` plus one: a longer chain means a
  # cycle `Validations.ContentPlacement` exists to refuse, and an alias
  # derivation is not where that should be discovered, so it stops and returns
  # what it has rather than spinning.
  #
  # Reads as the system, like the other registry-shaped lookups here: an
  # ancestor may be a draft the writer cannot read, and a derivation that
  # silently skipped it would produce a DIFFERENT path than the same document
  # gets once that ancestor is published — a URL that moves on someone else's
  # workflow. `authorize_with: :error` so a refusal raises rather than reading
  # as "no ancestors" and flattening the path.
  defp changeset_ancestor_slugs(changeset, pattern) do
    if KilnCMS.Slug.Pattern.uses?(pattern, "ancestors") do
      climb(changeset, changeset_attribute(changeset, :parent_id), [])
    else
      nil
    end
  end

  defp climb(_changeset, nil, acc), do: acc

  defp climb(changeset, id, acc)
       when length(acc) <= @ancestor_limit do
    case ancestor(changeset, id) do
      nil -> acc
      row -> climb(changeset, row.parent_id, [row.slug | acc])
    end
  end

  defp climb(_changeset, _id, acc), do: acc

  # A trashed ancestor keeps its segment (#3378), as it does in
  # `ContentTree.chain/3`, which derives the same document's descendants' paths
  # on a move: the two must agree, and trash is a soft delete that restores
  # losslessly. The system actor holds no `:trashed` grant, so that row is read
  # through `ContentTree.trashed_row/3` (unauthorized, org- and type-scoped,
  # ids and slug only).
  #
  # Both reads name the same org, so a tenant-less changeset cannot read the
  # live chain globally and the trashed one under the default org.
  #
  # The live read is NOT scoped to the entry's type, though a placement is
  # (`Validations.ContentPlacement`, #3891): `ContentTree.chain/3` is not either,
  # and an entry can still sit under another type, from before #4028.
  # Scoping one of the two would give it a different path than its children get.
  # They do differ once such a parent is TRASHED: the unauthorized trash read
  # stays within the entry's type, and `chain/3` keeps that segment.
  defp ancestor(changeset, id) do
    org_id = KilnCMS.Accounts.org_id(changeset.to_tenant || changeset.tenant)

    opts =
      Keyword.put(registry_opts(org_id), :query,
        filter: [id: id],
        select: [:id, :parent_id, :slug]
      )

    case ContentTypes.list_stored!(changeset.resource, opts) do
      [] ->
        KilnCMS.CMS.ContentTree.trashed_row(changeset.resource, id,
          org_id: org_id,
          select: [:slug],
          type_definition_id: KilnCMS.CMS.ContentTree.type_definition_id(changeset)
        )

      [row] ->
        row
    end
  end

  # The custom-field values a `[field:<name>]` token resolves against.
  #
  # For an editable field the raw payload carries the value, so it is read
  # straight off the changeset. A `:computed` field (#601) has none — the write
  # pass derives it in `Changes.ApplyCustomFields`, which runs AFTER slug/alias
  # derivation, so the token would otherwise read an empty value on create and a
  # one-save-stale value on update (#616). Derive the computed fields here,
  # fresh, through the same `Computed.derive/3` the write pass uses — every
  # one, in the same dependency order, since a referenced formula may read
  # another computed field.
  #
  # Value parity with the write pass holds for a formula over the document (the
  # common `{{ slugify(title) }}` case); a formula referencing a *sibling*
  # editable field sees that field pre-coercion here (raw payload) versus
  # post-coercion at write time, so a number posted as a string can slugify
  # differently. That is the known tradeoff of resolving on demand rather than
  # reordering the whole write pass.
  #
  # Bounded: the definitions read and evaluation happen only when the pattern
  # actually carries a `[field:…]` token — a plain `[title]` slug pays nothing,
  # and is given no custom field.
  defp changeset_custom_fields(changeset, pattern) do
    if reads_fields?(pattern) do
      definitions = field_definitions(changeset, FieldDefinition.all_types_context())
      values = changeset_attribute(changeset, :custom_fields)
      merge_computed_fields(changeset, public_values(values, definitions), definitions)
    else
      %{}
    end
  end

  # A `[field:…]` token, or one only a field type (`c:Kiln.FieldType.tokens/1`)
  # can know.
  defp reads_fields?(pattern) do
    KilnCMS.Slug.Pattern.field_names(pattern) != [] or
      KilnCMS.Slug.Pattern.unknown_tokens(pattern, :alias) != []
  end

  # The values without the type's private fields (#2044), before a computed
  # field can read them: what is derived from them is stored in a public column.
  # The names come from definitions read with the write, never from the cached
  # ones a reader's mask uses (`PrivateFields.public_names/1`).
  defp public_values(values, definitions),
    do: PrivateFields.keep(values, PrivateFields.public_names(definitions))

  @doc """
  The custom-field values a write is about to store, as a formula over the
  record should see them before `Changes.ApplyCustomFields` has run (#2287):
  the stored map with the payload merged over it (a partial update keeps the
  keys it does not mention; a blank payload value clears one), minus the
  type's private fields, plus every computed field derived fresh when
  `computed?` is true.

  Values are the raw payload, not yet coerced — the same trade
  `changeset_custom_fields/2` makes for `[field:…]` slug tokens.
  """
  @spec effective_custom_fields(Ash.Changeset.t(), boolean()) :: map()
  def effective_custom_fields(changeset, computed? \\ true),
    do: public_custom_fields(changeset, payload_over_stored(changeset), computed?)

  @doc """
  `effective_custom_fields/2` over a map the caller already holds (the working
  copy's held `custom_fields`): private fields dropped, computed ones derived.
  """
  @spec public_custom_fields(Ash.Changeset.t(), map() | nil, boolean()) :: map()
  def public_custom_fields(changeset, values, computed? \\ true) do
    case stringify_keys(values) do
      # Nothing to drop and nothing to derive: no definitions read.
      raw when raw == %{} and not computed? ->
        raw

      raw ->
        definitions = field_definitions(changeset, FieldDefinition.all_types_context())
        raw = public_values(raw, definitions)
        if computed?, do: merge_computed_fields(changeset, raw, definitions), else: raw
    end
  end

  defp payload_over_stored(changeset) do
    payload = stringify_keys(changeset_attribute(changeset, :custom_fields))

    if changeset.action_type == :create or
         not Ash.Changeset.changing_attribute?(changeset, :custom_fields) do
      payload
    else
      blank = for {key, value} <- payload, value in [nil, ""], do: key

      changeset.data
      |> Map.get(:custom_fields)
      |> stringify_keys()
      |> Map.merge(payload)
      |> Map.drop(blank)
    end
  end

  defp merge_computed_fields(changeset, raw, definitions) do
    # String keys, matching what the write pass evaluates against and what the
    # `[field:<name>]` token itself looks up — an atom-keyed payload from an
    # Elixir/MCP caller would otherwise miss its own sibling fields.
    base = stringify_keys(raw)

    # Every computed field, not only the referenced ones: a referenced formula
    # may read another computed field, which must be derived first.
    computed = Enum.filter(definitions, &(&1.field_type == :computed))

    case computed do
      [] ->
        base

      defs ->
        # Drop the computed keys before deriving, so a formula that now
        # evaluates blank reads as ABSENT (the token expands to "") rather than
        # as the stale stored value `raw` still carries on an update — the write
        # pass builds its map from scratch and so never leaks a stale value.
        cleared = Map.drop(base, Enum.map(defs, & &1.name))
        context = KilnCMS.CMS.Computed.Context.from_changeset(changeset, cleared)
        KilnCMS.CMS.Computed.derive(defs, context, cleared)
    end
  end

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp stringify_keys(_not_a_map), do: %{}

  # The FieldDefinition rows for the changeset's content type — compiled types by
  # their content-type marker, dynamic entries by their TypeDefinition id. Mirror
  # of `ApplyCustomFields`'s own lookup; kept private since only the computed-slug
  # path here needs it.
  @doc """
  The extra `Kiln.Tokens` definitions the custom field types attached to
  `field_definitions` contribute (#804).

  `[field:<name>]` already slugifies any scalar custom-field value for free, and
  expands a map or list one to `""`. That is the honest answer for most types
  and the wrong one for a **composite**: a coordinate pair or a
  price-and-currency wants to expose its own named parts
  (`[field:location.lat]`) rather than go blank. `c:Kiln.FieldType.tokens/1` is
  where a type says so; this is what asks it.

  Core field types have no module (the host coerces them) and contribute
  nothing. A plugin type that hand-rolls `@behaviour Kiln.FieldType` without
  the callback contributes nothing either — `tokens/1` is an optional callback,
  so it is probed rather than assumed.
  """
  @spec type_token_definitions([struct()]) :: [Kiln.Tokens.definition()]
  def type_token_definitions(field_definitions) do
    Enum.flat_map(field_definitions, fn definition ->
      case KilnCMS.CMS.FieldTypes.get(definition.field_type) do
        nil -> []
        module -> type_tokens(module, definition)
      end
    end)
  end

  # `Code.ensure_loaded?/1` is load-bearing, not decoration. `FieldTypes.get/1`
  # returns a module atom out of a compile-baked map and never loads it, so
  # under interactive code loading (dev, test, any release not in `:embedded`
  # mode) `function_exported?/3` answers **false** for a plugin type nobody has
  # touched yet — and `DeriveSlug` runs before `ApplyCustomFields`, which is
  # what would otherwise have loaded it. The result was a silently wrong slug
  # PERSISTED on the first write after boot, and the right one on the second.
  # `KilnCMS.SchemaExport` guards the identical probe for the identical reason.
  defp type_tokens(module, definition) do
    if Code.ensure_loaded?(module) and function_exported?(module, :tokens, 1) do
      module.tokens(definition)
    else
      []
    end
  rescue
    # A plugin's token list must not be able to fail a save. A slug derivation
    # that raised here would take down the write it was decorating, and the
    # token simply expanding empty is the same outcome the generic
    # `[field:<name>]` path already gives a value it cannot render.
    _error -> []
  end

  @doc """
  Extra token definitions for a pattern being expanded on `changeset`, or `[]`.

  Gated on the pattern actually mentioning a token the built-in vocabulary does
  not cover, which is almost never — so the field-definition read this needs is
  not paid for by the overwhelming majority of slug derivations.
  """
  @spec changeset_token_definitions(Ash.Changeset.t(), String.t() | nil, atom()) ::
          [Kiln.Tokens.definition()]
  def changeset_token_definitions(changeset, pattern, usage) do
    case KilnCMS.Slug.Pattern.unknown_tokens(pattern, usage) do
      [] -> []
      _unknown -> changeset |> field_definitions() |> type_token_definitions()
    end
  end

  @doc """
  Extra token definitions for a **type descriptor**'s pattern, or `[]`.

  The `changeset_token_definitions/3` twin for the two callers that hold a
  descriptor rather than a changeset — the content editor's live slug preview
  and the bulk regenerator. Both must derive exactly what the write path
  derives: the editor because `slug_customized?/1` decides "did the author pin
  this?" by comparing the stored slug against a fresh derivation, and the
  regenerator because it decides the same thing and then rewrites live URLs.

  Without it, a type using a `c:Kiln.FieldType.tokens/1` token derived
  `guide-kiln` in the editor while the save wrote `guide-kiln-three`, so every
  draft of that type read as author-pinned and stopped tracking its title —
  and `mix kiln.slugs.regenerate --include-pinned`, the workflow recommended
  after a pattern change, rewrote each of those URLs to the token-less form.

  Gated on the pattern naming something the built-ins don't cover, so an
  ordinary pattern pays no field-definition read.
  """
  @spec descriptor_token_definitions(map(), String.t() | nil, atom(), term()) ::
          [Kiln.Tokens.definition()]
  def descriptor_token_definitions(ct, pattern, usage, tenant) do
    case KilnCMS.Slug.Pattern.unknown_tokens(pattern, usage) do
      [] -> []
      _unknown -> ct |> descriptor_field_definitions(tenant) |> type_token_definitions()
    end
  rescue
    # A REFUSED read is not an outage: it is a missing grant, and degrading
    # would let a regeneration run rewrite live URLs to the token-less form
    # (the bug this function exists to prevent). Let it raise.
    error in Ash.Error.Forbidden ->
      reraise error, __STACKTRACE__

    # An unreadable definition set must not crash the editor's mount or abort a
    # regeneration run; degrade to the built-ins, as the save-time validation
    # does. The cost is that the preview can disagree with the save again — but
    # only while the read is failing, which is an outage, not a steady state.
    _error ->
      []
  end

  @doc """
  The definitions `record_context/3` takes for expanding `pattern` on records
  of the type `ct`: all of them when it reads a custom field, else none (and no
  read).
  """
  @spec pattern_definitions(map(), String.t() | nil, term()) :: [struct()]
  def pattern_definitions(ct, pattern, tenant),
    do: if(reads_fields?(pattern), do: all_definitions(ct, tenant), else: [])

  @doc "Every custom field of the type `ct`, one of a field type this release does not know included."
  @spec all_definitions(map(), term()) :: [struct()]
  def all_definitions(ct, tenant),
    do: descriptor_field_definitions(ct, tenant, FieldDefinition.all_types_context())

  defp descriptor_field_definitions(ct, tenant, context \\ %{})

  defp descriptor_field_definitions(%{source: :dynamic, definition: %{id: id}}, tenant, context),
    do: KilnCMS.CMS.field_definitions_for_definition!(id, definition_opts(tenant, context))

  defp descriptor_field_definitions(%{type: type}, tenant, context) when not is_nil(type),
    do: KilnCMS.CMS.field_definitions_for!(type, definition_opts(tenant, context))

  defp descriptor_field_definitions(_ct, _tenant, _context), do: []

  defp definition_opts(tenant, context),
    do: tenant |> registry_opts() |> Keyword.put(:context, context)

  defp field_definitions(%{resource: resource} = changeset, context \\ %{}) do
    opts = definition_opts(changeset.to_tenant, context)

    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      case changeset_attribute(changeset, :type_definition_id) do
        nil -> []
        id -> KilnCMS.CMS.field_definitions_for_definition!(id, opts)
      end
    else
      KilnCMS.CMS.field_definitions_for!(resource.__kiln_content_type__(), opts)
    end
  end

  @doc """
  Whether `slug` is still auto-derived relative to `derived` (the current
  `derive_base/2` output): an `untitled-…` scaffold, an exact match, or a
  dedupe variant. `ensure_unique/2` never mints `-1`, so a `-1` suffix (or any
  non-matching base) means the author chose the slug; `base-N` with N >= 2
  stays ambiguous by construction and we side with "still derived".
  """
  @spec underived?(String.t() | nil, String.t()) :: boolean()
  def underived?(slug, derived) do
    slug = slug || ""

    scaffold?(slug) or (derived != "" and slug == derived) or
      dedupe_variant?(slug, derived)
  end

  # Both scaffold shapes, because both exist in the wild. `untitled-<digits>` is
  # what every draft created before #834 carries and those rows do not migrate;
  # `untitled-<random_suffix>` is what new ones get. Recognising only the new
  # one would strand every existing draft with a slug a title edit can no longer
  # replace — the same bug as recognising only the old one, aimed backwards.
  defp scaffold?("untitled-" <> rest),
    do: Regex.match?(~r/\A\d+\z/, rest) or KilnCMS.Slug.random_suffix?(rest)

  defp scaffold?(_slug), do: false

  defp dedupe_variant?(_slug, ""), do: false

  defp dedupe_variant?(slug, derived) do
    case Regex.run(~r/\A#{Regex.escape(derived)}-(\d+)\z/, slug, capture: :all_but_first) do
      [n] -> String.to_integer(n) >= 2
      _ -> false
    end
  end

  @doc "`ensure_unique/2` options for a stored record of type `ct`."
  @spec unique_scope(ContentTypes.t(), struct(), term()) :: keyword()
  def unique_scope(ct, record, tenant) do
    [
      resource: storage_resource(ct),
      root?: is_nil(ct.path_segment),
      type_definition_id: ct.definition && ct.definition.id,
      locale: record.locale,
      org_id: Map.get(record, :org_id),
      tenant: tenant,
      exclude_id: record.id
    ]
  end

  @doc """
  First URL segments a **root-served** slug may not use: segments the router
  owns plus every content type's public prefix (compiled + the org's dynamic
  types) — a root `/<slug>` equal to any of these is unreachable.
  """
  @spec taken_root_segments(Ash.UUID.t()) :: [String.t()]
  def taken_root_segments(org_id) do
    compiled = Enum.map(ContentTypes.all(), & &1.path_segment)
    dynamic = Enum.map(ContentTypes.dynamic_all(org_id), & &1.path_segment)

    Enum.reject(ContentTypes.reserved_path_segments() ++ compiled ++ dynamic, &is_nil/1)
  end

  @doc """
  The first variant of `base` whose URL is free: `base`, then `base-2`,
  `base-3`, … (pathauto-style dedupe).

  Options:

    * `:resource` (required) — the storage resource to check against
    * `:locale`, `:org_id`, `:type_definition_id` — uniqueness scope; `nil`
      values are skipped (matching the `unique_slug` identity fields present
      on the resource)
    * `:exclude_id` — the record being edited, so its own saved slug doesn't
      count as a collision
    * `:tenant` — passed through to the read (strict tenancy)
    * `:root?` — also avoid `taken_root_segments/1` (root-served types)
  """
  @spec ensure_unique(String.t(), keyword()) :: String.t()
  def ensure_unique(base, opts) when is_binary(base) and base != "" do
    root =
      if Keyword.get(opts, :root?, false),
        do: taken_root_segments(opts[:org_id] || KilnCMS.Accounts.default_org_id()),
        else: []

    taken = MapSet.new(existing_variants(base, opts) ++ root)

    [base]
    |> Stream.concat(Stream.map(2..1_000, &"#{base}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
    # Past a thousand variants, give up on a tidy number and take a random one.
    # `System.unique_integer/1` was wrong here for the reason #834 documents —
    # it resets on VM restart while the rows do not — and wrong in the worst
    # place: this branch is reached only when the low numbers are already taken,
    # which is exactly the range a restarted counter hands back out.
    |> Kernel.||("#{base}-#{KilnCMS.Slug.random_suffix()}")
  end

  # Every existing slug that could collide with `base` or its numbered
  # variants, in one indexed read per tier (rather than an exists?-query per
  # candidate). Trashed rows count as taken too: the `unique_slug` index spans
  # them, so a slug held by a soft-deleted record would fail the write even
  # though the default read can't see it.
  defp existing_variants(base, opts) do
    resource = Keyword.fetch!(opts, :resource)

    live = read_variants(Ash.Query.new(resource), base, opts)

    trashed =
      case Ash.Resource.Info.action(resource, :trashed) do
        nil -> []
        _action -> read_variants(Ash.Query.for_read(resource, :trashed), base, opts)
      end

    live ++ trashed
  end

  defp read_variants(query, base, opts) do
    query
    |> Ash.Query.select([:slug])
    |> Ash.Query.filter(like(slug, ^(base <> "%")))
    |> maybe_filter(:locale, opts[:locale])
    |> maybe_filter(:org_id, opts[:org_id])
    |> maybe_filter(:type_definition_id, opts[:type_definition_id])
    |> exclude_record(opts[:exclude_id])
    # authorize?: false — the uniqueness read. It must see every row the
    # `unique_slug` index spans (drafts, trashed rows, types the caller's scope
    # hides), because a slug it cannot see is a slug it reports as FREE. Only
    # `:slug` is selected and nothing but the chosen variant leaves; the system
    # actor holds no content read by design (#1402).
    |> Ash.read!(authorize?: false, tenant: opts[:tenant])
    |> Enum.map(& &1.slug)
  end

  defp maybe_filter(query, _field, nil), do: query

  defp maybe_filter(query, field, value),
    do: Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)

  defp exclude_record(query, nil), do: query
  defp exclude_record(query, id), do: Ash.Query.filter(query, id != ^id)
end
