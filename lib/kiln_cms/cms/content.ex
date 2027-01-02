# The injected `quote` is intentionally one long block — it mirrors a complete
# content-resource definition, which is most readable kept together rather than
# fragmented across helpers.
# credo:disable-for-this-file Credo.Check.Refactor.LongQuoteBlocks
defmodule KilnCMS.CMS.Content do
  @moduledoc """
  Shared scaffolding for editorial content types (decision D4 — content types
  are compile-time Ash resources, not a runtime meta-model).

  `use KilnCMS.CMS.Content, type: :page` gives a resource the full content
  behaviour — embedded block tree, version history (AshPaperTrail), the
  draft → in_review → published → archived workflow (AshStateMachine), scheduled
  publishing + nightly trash purge (AshOban), soft-delete (AshArchival),
  full-text search, the standard SEO/scheduling fields, the role-based policies,
  and the standard relationships (author, category, featured image, tags,
  related-self) — so a new content type only has to declare what's unique to it.

  ## Options

    * `:type` (required) — the singular content type atom, e.g. `:page`. Drives
      the GraphQL/JSON:API type names and, by convention, the join resources
      (`PageTag`, `RelatedPage`) and the table (`"pages"`).
    * `:plural` — the plural for interface names and the delivery URL segment;
      defaults to `"\#{type}s"`. Set it for irregular nouns (e.g. `:modality` →
      `"modalities"`) so discovery and dispatch match the generated interfaces.
    * `:table` — the Postgres table; defaults to `"\#{type}s"`.
    * `:domain` — the Ash domain the resource is registered on. Defaults to
      `KilnCMS.CMS` (the core CMS). Project-specific content types pass their own
      domain (e.g. `MyApp.Catalog`) so the reusable core stays
      project-agnostic; list that domain in `:content_domains` (see
      `KilnCMS.CMS.ContentTypes`) so it is discovered everywhere.
    * `:excerpt?` — include an `excerpt` attribute (listings/feeds). Default `false`.
    * `:dynamic?` — this resource is the shared **generic entry** tier backing
      admin-defined content types (decision D17, used only by
      `KilnCMS.CMS.Entry`). Adds a required `type_definition` relationship,
      scopes the slug identity and the public reads by `type_definition_id`,
      and **omits** the per-type JSON:API/GraphQL surface and the
      `__kiln_content_type__` discovery hook (dynamic types are discovered
      from `TypeDefinition` rows, not modules). Default `false`.
    * `:localization` — field-level localization of record attributes
      (#1327), as `[shared: [...], fallback: [...]]`. A `shared:` attribute
      has one value for the document, owned by the default-locale variant and
      copied into its siblings when it publishes; a `fallback:` attribute left
      empty on a variant is filled along the site's locale fallback chain at
      delivery. See `KilnCMS.I18n.FieldLocalization` for the attributes each
      list may name. Default: nothing shared, nothing inherited.

  Per-type extras (custom attributes, extra actions) are declared in the using
  module as usual — Spark merges them with what this macro injects.
  """
  # For `semantic_floor/2` below — `Ash.Query.filter/2` is a macro. Scoped to
  # this module; the injected resource `quote` brings its own imports.
  require Ash.Expr
  require Ash.Query

  # Every option `__using__/1` reads — kept beside it by hand, and pinned by
  # `KilnCMS.DeprecationsTest`. Anything else warns at the caller's `use` line:
  # an ignored key today (a typo, or one an overlay made up) would silently
  # start meaning something the day a release adds an option by that name.
  @use_options [
    :type,
    :plural,
    :table,
    :domain,
    :excerpt?,
    :dynamic?,
    :schema_org_type,
    :slug_pattern,
    :alias_pattern,
    :title_template,
    :seo_title_pattern,
    :seo_description_pattern,
    :noindex_default,
    :nofollow_default,
    :localization
  ]

  @doc false
  def use_options, do: @use_options

  # Exactly the states the transitions below name: `AshStateMachine` refuses
  # to compile a declared `state` attribute whose `one_of` is anything else.
  @states [:draft, :in_review, :published, :archived]

  @doc """
  Every workflow state of a content record that this release knows. A row in
  any other (a newer release wrote it, #3508) loads its `state` as a
  `KilnCMS.Types.UnknownAtom`: it is never public, no transition leaves it, and
  the authoring writes refuse it.
  """
  @spec states() :: [atom()]
  def states, do: @states

  @unknown_state_writes [
    :clear_reference_target,
    :convert_custom_field,
    :refresh_computed,
    :reindex_search_text,
    :resnapshot_media,
    :set_embedding,
    :set_published_version_id,
    :sync_shared_fields,
    :set_next_occurrence,
    :set_oembed_metadata,
    :purge_expired,
    :sweep_untitled
  ]

  @doc """
  The writes that still run on a record whose `state` this release does not
  know (#3508): the system's own bookkeeping (search text, embeddings, a
  cleared reference, computed and shared fields, a recurrence's next date,
  oEmbed metadata), none of which reads the state or has a person as its
  caller, and the two deletes that go by date alone. Every other update and
  destroy is refused, so a new action is refused until it is added here.
  """
  @spec unknown_state_writes() :: [atom()]
  def unknown_state_writes, do: @unknown_state_writes

  # A `noindex_default:` / `nofollow_default:` option: a boolean, or absent
  # (false). Anything else fails the build at the caller's `use` line.
  defp robots_default!(value, _key) when is_boolean(value), do: value

  defp robots_default!(other, key),
    do: raise(ArgumentError, "#{inspect(key)} must be true or false, got: #{inspect(other)}")

  # Days trashed content is retained before the nightly auto-purge.
  @trash_retention_days Application.compile_env(:kiln_cms, [:trash, :retention_days], 30)

  # Days before an abandoned "Untitled …" scaffold draft (never given content)
  # is swept to the trash.
  @untitled_sweep_days Application.compile_env(:kiln_cms, [:drafts, :untitled_sweep_days], 7)

  # The window on either side of a review deadline (docs/content-lifecycles.md).
  # One constant, used
  # twice and symmetrically: content falling due inside it reads `:due_soon`,
  # content past due but still inside it reads `:due`, and past that it is
  # `:overdue`. A second, differently-sized constant for the escalation would be
  # two arbitrary numbers where the calendar's own week is already one.
  @review_grace_days 7

  @doc false
  # Safety net for reads exposed on the public API: when neither the caller
  # (Ash.Query.limit) nor the paginator bounded the query, cap it so a broad
  # search can't return every matching row — and so the semantic search's
  # distance sort keeps a LIMIT the HNSW index can serve.
  def cap_unbounded(query, default \\ 50) do
    if query.limit || query.page, do: query, else: Ash.Query.limit(query, default)
  end

  @doc false
  # The `:search_alias` prepare: the title leg's phrase match — the field's
  # value, as a phrase, occurs in the query's tsvector under the locale's
  # text-search config — OR-ed over every field `KilnCMS.CMS.NameFields`
  # says names this type's records on this site. Nothing flagged, nothing
  # read. On the shared entry tier the fields are those of the row's own
  # type (`NameFields.row_names/2`): a name one dynamic type flags is not
  # matched on another's rows, where a field of that name may be private.
  # Newest first among the named, the way the title leg is longest
  # first: there is no length to prefer across fields.
  #
  # A field holding a list (a multiple `:string` of synonyms) names the record
  # by each item, so the match runs per element: a scalar is read as a
  # one-item list. Without that, `->>` hands the phrase match the list's JSON
  # text, which no query ever matches.
  #
  # A Han query also names the record whose field's Han text is exactly the
  # query's (`han_named/1`): `黄连` names a field holding `黄连` or
  # `黄连 (huáng lián)`, and not one holding `黄连解毒汤`, which the phrase
  # match would not name either but the keyword leg ranks alongside it.
  def alias_filter(query) do
    case KilnCMS.CMS.NameFields.row_names(query.resource, query.tenant) do
      nil ->
        Ash.Query.limit(query, 0)

      names ->
        locale = Ash.Query.get_argument(query, :locale)
        text = Ash.Query.get_argument(query, :query)

        match = name_match(names, locale, text, KilnCMS.Search.HanGrams.han?(text))

        query
        |> Ash.Query.do_filter(guard_first(names_guard(locale, text), match))
        |> Ash.Query.sort([{:inserted_at, :desc}])
        |> cap_unbounded()
    end
  end

  # `guard AND match`, in that order in the SQL. Postgres evaluates a
  # boolean expression's operands as written, so the cheap name-lexeme guard
  # must come first to spare the names' `EXISTS`, which unpacks
  # `custom_fields`. `Ash.Expr.expr(^guard and ^match)` does not promise that
  # order: when `match` is itself an `or`, Ash's
  # `BooleanExpression.optimized_new/3` swaps the operands, and while the match
  # was one `EXISTS` per flagged field, the guard ran after all of them (#3760:
  # `loops=2061` on each, the guard's InitPlan "never executed"). A fragment is
  # rendered as written.
  defp guard_first(guard, match) do
    Ash.Expr.expr(fragment("(? AND ?)", ^guard, ^match))
  end

  # The alias leg's prefilter, what the title leg's lexeme overlap is to it:
  # a field's value names the record only if every lexeme of it is in the
  # query, so the record's names share at least one lexeme with the query;
  # a Han query's exact name (`han_named/1`) shares its runs of Han instead.
  # `name_lexemes` holds both, generated from the names already stored
  # beside the title in `search_weighted`'s `A` bucket (see the column in
  # the `postgres` block), so the phrase match below, which unpacks
  # `custom_fields` and builds a tsquery per name, runs only on the rows
  # that pass a short array overlap — 15 ms to 0.3 ms over 2,000 rows with
  # three name fields, measured on a synthetic catalogue shaped like the
  # Verscienta report's herbs.
  #
  # A row whose `search_weighted` is `nil` (written before it, or by a
  # writer that does not keep it, which the trigger nils) has no stored
  # names, so it skips the guard and takes the full match. A field flagged
  # `names_record` after a row was written is not in that row's bucket until
  # the row is indexed again: `BustTypeRegistry` re-fires the type's
  # published documents on the flip, and a draft catches up on its next
  # save.
  defp names_guard(query_locale, text) do
    Ash.Expr.expr(
      fragment(
        "(name_lexemes IS NULL OR name_lexemes && (SELECT tsvector_to_array(to_tsvector(kiln_regconfig(?), ?)) || kiln_han_runs(?)))",
        ^query_locale,
        ^text,
        ^text
      )
    )
  end

  # The same prefilter for the compound leg's alias half, tighter than the
  # alias leg's: a name the compound leg matches holds a span as a phrase, so
  # it holds every lexeme of that span, and `name_lexemes`, the union over
  # the row's names, holds them too. The guard asks for that — all of one
  # span's lexemes, for some span — rather than any one lexeme of any span,
  # which on a catalog whose names share pinyin syllables let through every
  # row with a `qi` in it for `huangqi` (#3760).
  #
  # The test is `array_to_tsvector(name_lexemes) @@ <tsquery>`, the tsquery
  # being each span's lexemes AND-ed (`plainto_tsquery`) and the spans OR-ed.
  # It is built in a scalar subselect that names nothing of the row, so it
  # runs once per statement as an InitPlan, never per row per span (#2367).
  # A span of stop words alone has no lexemes and drops out: it can match no
  # name. If every span does, the subselect is `NULL` rather than an empty
  # tsquery, so `@@` is `NULL` (the row is not passed, as the old overlap with
  # `{}` did not pass it) and no empty tsquery reaches `@@`, which would
  # raise a notice per row (#2205); building the span's tsquery raises its
  # one notice per statement, as the match's own `phraseto_tsquery` does.
  # Which spans are all stop words depends on the locale's text-search
  # config, which only the database knows, so this is decided there.
  #
  # The alias leg's own guard (`names_guard/2`) stays an overlap: there the
  # query holds the name, not the name the query, and a union over several
  # names neither contains nor is contained by any one of them.
  #
  # Accepted narrowing: `name_lexemes` is `search_weighted`'s `A` bucket,
  # which `KilnCMS.CMS.Changes.SetSearchText` dedups. A name field that is
  # also `searchable` and equal to the record's `seo_title`,
  # `seo_description`, `seo_keywords`, `excerpt` or one of its blocks' text,
  # or to an earlier `searchable` field that is not a name (a `common_name`
  # that repeats the `pinyin`: the dedup keeps the first by position, as a
  # field), one a `SearchableFields` extractor rewrites, or (an Entry) a
  # same-named field left unflagged on the row's own type, is not in the
  # bucket. The overlap still let such a row through when another of its
  # names shared a lexeme with a span; this guard does not. The title half
  # has no such gap: it reads the title itself.
  defp names_span_guard(query_locale, spans) do
    Ash.Expr.expr(
      fragment(
        "(name_lexemes IS NULL OR array_to_tsvector(name_lexemes) @@ (SELECT string_agg('(' || span_query.q::text || ')', ' | ')::tsquery FROM unnest(?::text[]) AS compound(span), plainto_tsquery(kiln_regconfig(?), compound.span) AS span_query(q) WHERE numnode(span_query.q) > 0))",
        ^spans,
        ^query_locale
      )
    )
  end

  # The flagged fields' match: some value of some field in `names` names the
  # record. One `EXISTS` for all the fields, over one `jsonb_each` of
  # `custom_fields`, rather than one per field: a large map is stored out of
  # line, and each per-field read of it fetched and decompressed the whole of it
  # again (#3760). `field.name = ANY(names)` is what keeps every other field
  # out: a value is expanded and compared only after its field's name has
  # passed. `names` is `NameFields.row_names/2`: a list, or for the shared
  # entry tier an expression over the row, the names its own type flags.
  #
  # A stored map that is not an object has no fields, where `jsonb_each` alone
  # would raise and take the search down. A field that is a list is matched item
  # by item, any other value as a one-item list; `null` names nothing.
  #
  # A Han query adds the Han exactness (`han_named/1`).
  defp name_match(names, locale, text, true = _han?) do
    Ash.Expr.expr(
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each(CASE WHEN jsonb_typeof(?) = 'object' THEN ? ELSE '{}'::jsonb END) AS field(name, held), jsonb_array_elements_text(CASE WHEN jsonb_typeof(field.held) = 'array' THEN field.held ELSE jsonb_build_array(field.held) END) AS name_alias(value) WHERE field.name = ANY(?::text[]) AND name_alias.value <> '' AND ((SELECT to_tsvector(kiln_regconfig(?), ?)) @@ phraseto_tsquery(kiln_regconfig(?), name_alias.value) OR kiln_han_runs(name_alias.value) = (SELECT kiln_han_runs(?))))",
        custom_fields,
        custom_fields,
        ^names,
        ^locale,
        ^text,
        ^locale,
        ^text
      )
    )
  end

  defp name_match(names, locale, text, false = _han?) do
    Ash.Expr.expr(
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each(CASE WHEN jsonb_typeof(?) = 'object' THEN ? ELSE '{}'::jsonb END) AS field(name, held), jsonb_array_elements_text(CASE WHEN jsonb_typeof(field.held) = 'array' THEN field.held ELSE jsonb_build_array(field.held) END) AS name_alias(value) WHERE field.name = ANY(?::text[]) AND name_alias.value <> '' AND (SELECT to_tsvector(kiln_regconfig(?), ?)) @@ phraseto_tsquery(kiln_regconfig(?), name_alias.value))",
        custom_fields,
        custom_fields,
        ^names,
        ^locale,
        ^text,
        ^locale
      )
    )
  end

  @doc false
  # The `:search_title` prepare's match: the title, as a phrase, occurs in
  # the query (see the action), guarded by the title-lexeme overlap the
  # `<table>_title_lexemes_index` answers. Built here rather than declared on
  # the action because a Han query has a second way to name a record
  # (`han_named/1`), and a query without Han keeps exactly the filter it had.
  def title_filter(query) do
    # Values, pinned; the bare `locale` and `title` below are the row's
    # columns — the index expression's left side is the row's own `locale`.
    query_locale = Ash.Query.get_argument(query, :locale)
    text = Ash.Query.get_argument(query, :query)

    overlap =
      Ash.Expr.expr(
        fragment(
          "tsvector_to_array(to_tsvector(kiln_regconfig(?), ?)) && (SELECT tsvector_to_array(to_tsvector(kiln_regconfig(?), ?)))",
          locale,
          title,
          ^query_locale,
          ^text
        )
      )

    phrase =
      Ash.Expr.expr(
        fragment(
          "(SELECT to_tsvector(kiln_regconfig(?), ?)) @@ phraseto_tsquery(kiln_regconfig(?), ?)",
          ^query_locale,
          ^text,
          ^query_locale,
          title
        )
      )

    if KilnCMS.Search.HanGrams.han?(text) do
      Ash.Query.do_filter(query, Ash.Expr.expr(^overlap and (^phrase or ^han_named(text))))
    else
      Ash.Query.do_filter(query, Ash.Expr.expr(^overlap and ^phrase))
    end
  end

  # A Han query names a record whose title's Han text is exactly the query's:
  # the same runs of ideographs, in the same order (`kiln_han_runs/1`,
  # `KilnCMS.Search.HanGrams`). `黄连` names "Huang Lian 黄连" as well as
  # "黄连", and not "黄连解毒汤", whose run merely contains it — the
  # exactness `ts_rank` does not give, since all three hold the query's
  # lexeme. The phrase match already names "黄连"; what this adds is a title
  # with other words around its Han name, which the query does not contain.
  #
  # It sits under the same index-served overlap as the phrase match: the
  # parser reads a run of ideographs as one word, so a title whose runs are
  # the query's shares those lexemes with the query.
  defp han_named(text) do
    Ash.Expr.expr(fragment("kiln_han_runs(?) = (SELECT kiln_han_runs(?))", title, ^text))
  end

  # The compound leg builds its variants as rows of `(qv, sq)` — each rewrite's
  # tsvector and each span's phrase tsquery — in two scalar subselects that
  # name nothing of the row, so Postgres runs each once per statement as an
  # InitPlan. Written inline, `to_tsvector(variant)` and `phraseto_tsquery(span)`
  # were rebuilt for every candidate name × variant (Verscienta's 1.6–4.0 s
  # compound leg); a name's own tsvector and tsquery are now built once, in a
  # `LATERAL ... OFFSET 0` that stops the planner pulling them back into the
  # join. `WITH ORDINALITY` keeps the two arrays paired. The same text is in
  # both fragments below because a fragment must be a literal string.

  @doc false
  # The `:search_compound` prepare: the title and alias legs' phrase match,
  # run against each rewrite of the query `KilnCMS.Search.NameTerms` made
  # (a name written spaced or joined — `huangqi`, `xiao yao san`) instead of
  # the query itself, with one more condition: the rewritten span occurs in
  # the name. A split is a guess about where a word breaks, and only a name
  # that holds the whole guess confirms it — `carpet` → `car pet` must not
  # name a record called "Car".
  #
  # The title half keeps the title leg's GIN prefilter: the title's lexemes
  # overlap the spans' — implied, since a title that contains a span carries
  # its lexemes — so with no name field flagged the leg is index-served.
  # Behind it, a recheck the index cannot answer but a row reads cheaply:
  # the title holds every lexeme of some span, the containment
  # `names_span_guard/2` asks of the names, with its tsquery built once per
  # statement the same way. It runs before the per-row phrase `EXISTS` and
  # turns away a title sharing only one syllable of a span.
  # The alias half takes the compound prefilter (`names_span_guard/2`).
  def compound_filter(query) do
    locale = Ash.Query.get_argument(query, :locale)
    variants = Ash.Query.get_argument(query, :variants) || []
    spans = Ash.Query.get_argument(query, :spans) || []

    title =
      Ash.Expr.expr(
        fragment(
          "tsvector_to_array(to_tsvector(kiln_regconfig(?), ?)) && (SELECT coalesce(array_agg(lexeme), '{}') FROM unnest(?::text[]) AS compound(span), unnest(tsvector_to_array(to_tsvector(kiln_regconfig(?), compound.span))) AS lexeme)",
          locale,
          title,
          ^spans,
          ^locale
        ) and
          fragment(
            "to_tsvector(kiln_regconfig(?), ?) @@ (SELECT string_agg('(' || span_query.q::text || ')', ' | ')::tsquery FROM unnest(?::text[]) AS compound(span), plainto_tsquery(kiln_regconfig(?), compound.span) AS span_query(q) WHERE numnode(span_query.q) > 0)",
            locale,
            title,
            ^spans,
            ^locale
          ) and
          fragment(
            "EXISTS (SELECT 1 FROM (SELECT to_tsvector(kiln_regconfig(?), ?) AS tv, phraseto_tsquery(kiln_regconfig(?), ?) AS tq OFFSET 0) AS t, unnest((SELECT array_agg(to_tsvector(kiln_regconfig(?), u.q) ORDER BY u.n) FROM unnest(?::text[]) WITH ORDINALITY AS u(q, n)), (SELECT array_agg(phraseto_tsquery(kiln_regconfig(?), u.s) ORDER BY u.n) FROM unnest(?::text[]) WITH ORDINALITY AS u(s, n))) AS compound(qv, sq) WHERE compound.qv @@ t.tq AND t.tv @@ compound.sq)",
            ^locale,
            title,
            ^locale,
            title,
            ^locale,
            ^variants,
            ^locale,
            ^spans
          )
      )

    query.resource
    |> KilnCMS.CMS.NameFields.row_names(query.tenant)
    |> compound_names(locale, variants, spans)
    |> Enum.reduce(title, &Ash.Expr.expr(^&2 or ^&1))
    |> then(&Ash.Query.do_filter(query, &1))
    |> Ash.Query.sort([{:title_length, :desc}, {:inserted_at, :desc}])
    |> cap_unbounded()
  end

  # The compound leg's alias half: one match over every flagged field, unpacked
  # as `name_match/4` does, under the name-lexeme prefilter
  # (`names_span_guard/2`) — none when no field is flagged.
  defp compound_names(nil, _locale, _variants, _spans), do: []

  defp compound_names(names, locale, variants, spans) do
    match =
      Ash.Expr.expr(
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each(CASE WHEN jsonb_typeof(?) = 'object' THEN ? ELSE '{}'::jsonb END) AS field(name, held), jsonb_array_elements_text(CASE WHEN jsonb_typeof(field.held) = 'array' THEN field.held ELSE jsonb_build_array(field.held) END) AS name_alias(value), LATERAL (SELECT to_tsvector(kiln_regconfig(?), name_alias.value) AS nv, phraseto_tsquery(kiln_regconfig(?), name_alias.value) AS nq WHERE name_alias.value <> '' OFFSET 0) AS n, unnest((SELECT array_agg(to_tsvector(kiln_regconfig(?), u.q) ORDER BY u.n) FROM unnest(?::text[]) WITH ORDINALITY AS u(q, n)), (SELECT array_agg(phraseto_tsquery(kiln_regconfig(?), u.s) ORDER BY u.n) FROM unnest(?::text[]) WITH ORDINALITY AS u(s, n))) AS compound(qv, sq) WHERE field.name = ANY(?::text[]) AND compound.qv @@ n.nq AND n.nv @@ compound.sq)",
          custom_fields,
          custom_fields,
          ^locale,
          ^locale,
          ^locale,
          ^variants,
          ^locale,
          ^spans,
          ^names
        )
      )

    [guard_first(names_span_guard(locale, spans), match)]
  end

  @doc false
  # Shared by the `:search_semantic` / `:search_semantic_published` prepares:
  # embed the query and order by cosine distance (nearest first). Returns
  # nothing when semantic search is disabled or the query can't be embedded.
  def semantic_sort(query) do
    with true <- KilnCMS.Search.semantic?(),
         {:ok, vector} <- query_vector(query) do
      query
      |> rank_and_floor(vector)
      |> cap_unbounded()
    else
      # Disabled, or the query couldn't be embedded — no semantic results.
      _ -> Ash.Query.limit(query, 0)
    end
  end

  # Drop neighbours that are merely the *nearest* rather than actually related
  # (see `KilnCMS.Search.semantic_max_distance/0`). Off unless configured, so
  # this is inert for anyone who hasn't measured a cutoff for their model.
  #
  # `WHERE distance <= t ORDER BY distance LIMIT n` is pgvector's documented
  # thresholding shape: the ORDER BY still drives the HNSW index scan and the
  # bound is applied to the rows it walks, so this does not fall back to the
  # exact-scan behaviour `cap_unbounded/2` exists to prevent. It can return
  # fewer than `limit` rows — that is the entire point.
  #
  # A caller that fuses this leg with others (`KilnCMS.Search.hybrid/3`, and
  # `semantic_neighbors/3` measuring for it) asks for the floor to be left
  # to it — `semantic_floor: :caller` in the query context — and gets every
  # row by distance, with the distance loaded, instead. Why the floor belongs
  # after fusion is on `KilnCMS.Search.semantic_max_distance/0`.
  #
  # The per-type semantic actions — the `semantic-search` JSON:API routes,
  # the GraphQL lists, `CMS.semantic_search_*` — have no fusion to do this
  # for them, so they take two things from the title and alias legs
  # (`:search_title`, `:search_alias`) here: the rows the query names — by
  # title, or by a field flagged as a name — rank FIRST, nearest first among
  # themselves, and are kept whatever their distance when the floor is on.
  # A row vouched only by the keyword, any-term or fuzzy legs is ranked and
  # floored by distance alone; those legs are fusion's, not this action's.
  #
  # Ranking them first is hybrid's title-leg rule ("a query that contains a
  # record's title verbatim should surface that record, full stop"), which
  # this action was missing: exempting a named row from the floor but leaving
  # it at its distance rank still lost it. A record's one vector is embedded
  # from its whole `search_text`, so on a long record the name is a few
  # tokens among hundreds, and a bare-name query sits nearer every short
  # record whose name merely sounds alike. Verscienta measured it on 602
  # acupuncture points (2026-09-28): 14 missed the top 10 for their own name,
  # and they were the best-documented, most-searched points.
  #
  # The named ids are OR-ed into the floor and put in front of the sort in
  # the same query, so the action stays a plain paginated, countable read —
  # a fused list would have neither a keyset nor a count.
  #
  # The cost: with a named row in front, `ORDER BY` no longer starts with the
  # distance, so the HNSW index cannot serve it and Postgres computes the
  # distance for every row the filters admit. Only when the query names
  # something — a query that names nothing keeps the index-served plan. The
  # keyset shape follows: a cursor from a page that named something only
  # fits the next page while the query still names the same set of rows.
  #
  # The title and alias reads run HERE, when the query is built, not in a
  # `before_action`: the sort has to be final by then. Ash picks the
  # calculations it selects for keyset cursors from the sort as it stands
  # before any hook runs, so a sort key added in a hook orders the rows but
  # never reaches the cursor, and the next page is refused. Both legs are
  # answered from the title-lexemes GIN index (#1712), and this prepare
  # already embeds the query at build time, which costs far more.
  defp rank_and_floor(%{context: %{semantic_floor: :caller}} = query, vector) do
    query
    |> Ash.Query.sort([{:semantic_distance, {%{query_vector: vector}, :asc}}])
    |> Ash.Query.load(semantic_distance: %{query_vector: vector})
  end

  defp rank_and_floor(query, vector) do
    named = named_ids(query)

    query
    |> Ash.Query.sort(
      named_first(named) ++ [{:semantic_distance, {%{query_vector: vector}, :asc}}]
    )
    |> semantic_floor(vector, named, KilnCMS.Search.semantic_max_distance())
  end

  defp named_first([]), do: []
  defp named_first(named), do: [{:named_by_query, {%{ids: named}, :desc}}]

  defp semantic_floor(query, _vector, _named, nil), do: query

  defp semantic_floor(query, vector, [], max_distance) do
    Ash.Query.filter(query, semantic_distance(query_vector: ^vector) <= ^max_distance)
  end

  defp semantic_floor(query, vector, named, max_distance) do
    Ash.Query.filter(
      query,
      semantic_distance(query_vector: ^vector) <= ^max_distance or id in ^named
    )
  end

  # The ids the title leg and the alias leg return for this query — the
  # records the query names, by title or by a flagged name field — under this
  # tenant and these facets: the same arguments the semantic action was
  # given, restricted to the ones each leg takes. Read as the system: the ids
  # only widen an exemption and reorder rows, and every row the semantic
  # action returns still passes its own read policy, so nothing an actor
  # may not see is reachable through them. Both legs are bounded (`cap_unbounded/2`), so this is at
  # most 100 ids.
  #
  # A query built without its tenant, on a resource that requires one, names
  # nothing rather than raising at build time: the read itself decides
  # whether a tenant arrives in time. Every per-type caller — the JSON:API
  # and GraphQL routes, the code interface — sets it before `for_read`.
  defp named_ids(%{resource: resource, tenant: nil} = query) do
    if Ash.Resource.Info.multitenancy_global?(resource), do: read_named_ids(query), else: []
  end

  defp named_ids(query), do: read_named_ids(query)

  defp read_named_ids(%{resource: resource} = query) do
    Enum.flat_map([:search_title, :search_alias], fn action ->
      arg_names =
        resource
        |> Ash.Resource.Info.action(action)
        |> Map.fetch!(:arguments)
        |> Enum.map(& &1.name)

      resource
      # The tenant goes to `for_read`: the alias leg's prepare reads the
      # site's flagged names when the query is built.
      |> Ash.Query.for_read(action, Map.take(query.arguments, arg_names), tenant: query.tenant)
      |> Ash.Query.select([:id])
      |> read_named_or_none(query.tenant)
      |> Enum.map(& &1.id)
    end)
    |> Enum.uniq()
  end

  # An overlay type whose `name_lexemes` migration is not generated yet
  # (`alias_filter/1`) names nothing by its fields, as
  # `KilnCMS.Search.hybrid/3` answers without its alias leg, rather than
  # failing the semantic read.
  defp read_named_or_none(query, tenant) do
    # authorize?: false — see above: ids only, which only widen an exemption
    # on rows the semantic action still reads under the caller's policies.
    # The system actor holds no content read by design (#1402).
    Ash.read!(query, tenant: tenant, authorize?: false)
  rescue
    error ->
      message = Exception.message(error)

      if message =~ "name_lexemes" and
           (message =~ "undefined_column" or message =~ "does not exist"),
         do: [],
         else: reraise(error, __STACKTRACE__)
  end

  # A caller running this leg across many resources can embed the query once
  # and hand the vector down in the query context — `KilnCMS.Search.global/2`
  # does, because it fans out one search per content type and would otherwise
  # pay an identical embedding per section. Embedding is by far the most
  # expensive step in a semantic search, so that is the difference between one
  # embedding per request and one per registered type.
  #
  # `:unavailable` means the caller tried and failed; don't retry it here once
  # per section. No context at all means nobody embedded ahead of us — the
  # single-resource callers (the per-type search routes) land here.
  defp query_vector(query) do
    case query.context do
      %{query_vector: vector} when is_list(vector) -> {:ok, vector}
      %{query_vector: :unavailable} -> :error
      _ -> KilnCMS.Search.embed_query(Ash.Query.get_argument(query, :query))
    end
  end

  defmacro __using__(opts) do
    case Keyword.keys(opts) -- @use_options do
      [] ->
        :ok

      unknown ->
        IO.warn(
          "unknown option(s) #{inspect(unknown)} to `use KilnCMS.CMS.Content` are ignored; " <>
            "the options are #{inspect(@use_options)}. A later release may give an unknown " <>
            "name a meaning, and 2.0 makes an unknown option a compile error.",
          Macro.Env.stacktrace(__CALLER__)
        )
    end

    type = Keyword.fetch!(opts, :type)
    plural = Keyword.get(opts, :plural, "#{type}s")
    table = Keyword.get(opts, :table, "#{type}s")
    domain = Keyword.get(opts, :domain, KilnCMS.CMS)
    excerpt? = Keyword.get(opts, :excerpt?, false)
    dynamic? = Keyword.get(opts, :dynamic?, false)

    # The schema.org @type this type's :json_ld surface fires as its main node
    # (#357, GEO) — e.g. "BlogPosting", "FAQPage". Must be in
    # `KilnCMS.Firing.SchemaOrg.types/0`; unknown values fall back to Article
    # at fire time. Dynamic entries resolve theirs from the TypeDefinition row.
    schema_org_type = Keyword.get(opts, :schema_org_type, "Article")

    # Optional pathauto slug pattern (#454), e.g. "[yyyy]-[mm]-[title]" — see
    # `KilnCMS.Slug.Pattern`. Unknown tokens fail the build here; nil keeps
    # the default derivation (focus keyphrase → title).
    slug_pattern = opts |> Keyword.get(:slug_pattern) |> KilnCMS.Slug.Pattern.validate!()

    # Optional pathauto ALIAS pattern (#485), e.g.
    # "/products/shoes/size/[field:size]" — auto-fills `path_alias`.
    alias_pattern =
      opts |> Keyword.get(:alias_pattern) |> KilnCMS.Slug.Pattern.validate!(usage: :alias)

    # Optional computed-title template (#2287), e.g.
    # "{{ field.last_name }}, {{ field.first_name }}" — the computed-field
    # language (`KilnCMS.CMS.Computed`). A syntax error or a `title`/`slug`
    # reference fails the build; nil = titles are typed by hand.
    title_template = opts |> Keyword.get(:title_template) |> KilnCMS.CMS.Titles.validate!()

    # Optional default SEO patterns (#805), e.g. "[title] | [site-name]" — see
    # `KilnCMS.Seo.Pattern`. Unknown tokens fail the build here. Resolved at
    # render time for records whose own field is blank; nil = no default.
    seo_title_pattern =
      opts |> Keyword.get(:seo_title_pattern) |> KilnCMS.Seo.Pattern.validate!()

    seo_description_pattern =
      opts |> Keyword.get(:seo_description_pattern) |> KilnCMS.Seo.Pattern.validate!()

    # Robots defaults for NEW documents of this type (#2256): what `noindex` /
    # `nofollow` start as when the caller does not say. Not retroactive.
    noindex_default =
      opts |> Keyword.get(:noindex_default, false) |> robots_default!(:noindex_default)

    nofollow_default =
      opts |> Keyword.get(:nofollow_default, false) |> robots_default!(:nofollow_default)

    # Field-level localization of record attributes (#1327), e.g.
    # `[shared: [:seo_image], fallback: [:excerpt]]` — see
    # `KilnCMS.I18n.FieldLocalization`. Validated here, so a typo fails the
    # build; left out, nothing is shared or inherited.
    localization =
      opts |> Keyword.get(:localization) |> KilnCMS.I18n.FieldLocalization.validate!(excerpt?)

    # Derive the per-type names from `type` by the project's naming convention.
    resource = __CALLER__.module
    related_name = :"related_#{type}s"
    related_arg = :"related_#{type}_ids"

    # The mergeable relationships, as {complete-set argument, relationship}
    # (#639). One list drives the arguments, the manage_relationship changes,
    # `NormalizeManagedArguments` and `MergeArguments` on both `:update` and
    # `:autosave` — eight hand-written blocks before, where a relationship added
    # to one and missed in another is a silent asymmetry between explicit Save
    # and autosave rather than a compile error.
    #
    # The related arguments manage `curated_<type>s`, the unsorted write side
    # of `related_<type>s` over the same join: `manage_relationship` can't
    # take a relationship sorted with `parent()` (`KilnCMS.CMS.RelatedLink`).
    curated_name = :"curated_#{type}s"
    mergeable = [{:tag_ids, :tags}, {related_arg, curated_name}]

    # `tag_ids` → `add_tag_ids` / `remove_tag_ids`. Derived, not spelled, so the
    # verbs cannot drift from the argument they merge against.
    merge_verbs = fn complete -> {:"add_#{complete}", :"remove_#{complete}"} end

    # Every argument name the merge machinery owns, in declaration order.
    merge_arg_names =
      Enum.flat_map(mergeable, fn {complete, _rel} ->
        {add, remove} = merge_verbs.(complete)
        [complete, add, remove]
      end)

    # The argument trio and the three `manage_relationship` changes for one
    # relationship. Emitted per action rather than shared, because an action's
    # changes are its own.
    #
    # Non-destructive merge verbs (#521 for tags, #637 for the related array).
    # The complete-set argument is exactly that — a whole set — so a
    # partial-update caller (REST/GraphQL/MCP) that only knows the one link it
    # cares about detaches every other by omission. The verbs merge against the
    # current links instead: `add_*` relates what is listed and leaves the rest
    # alone, `remove_*` unrelates what is listed and is a no-op for ids that
    # aren't attached (so it stays idempotent). Combining a complete-set
    # argument with its verbs is refused outright by `MergeArguments` rather
    # than resolved by declaration order.
    merge_arguments = fn ->
      for {complete, _rel} <- mergeable do
        {add, remove} = merge_verbs.(complete)

        quote do
          argument unquote(complete), {:array, :uuid}
          argument unquote(add), {:array, :uuid}
          argument unquote(remove), {:array, :uuid}
        end
      end
    end

    # The related list's order, kept in its links' `position` (#2025): after
    # the `manage_relationship` changes, which relate the ids as a set. Tags
    # have no order. A create has no `add_` verb to place.
    order_related_change = fn verbs? ->
      add = if verbs?, do: elem(merge_verbs.(related_arg), 0)

      quote do
        change {KilnCMS.CMS.Changes.OrderRelatedLinks,
                complete: unquote(related_arg), add: unquote(add)}
      end
    end

    merge_changes = fn ->
      for {complete, relationship} <- mergeable do
        {add, remove} = merge_verbs.(complete)

        quote do
          change manage_relationship(unquote(complete), unquote(relationship),
                   type: :append_and_remove
                 )

          change manage_relationship(unquote(add), unquote(relationship), type: :append)

          # Not `type: :remove`, whose `on_no_match: :error` would turn removing
          # an already-detached link into a failure; the rest are Ash defaults,
          # spelled out because idempotency is the documented contract here.
          change manage_relationship(unquote(remove), unquote(relationship),
                   on_lookup: :ignore,
                   on_match: :unrelate,
                   on_no_match: :ignore,
                   on_missing: :ignore
                 )
        end
      end ++ [order_related_change.(true)]
    end

    # `:create`'s half of the same list: the complete-set argument and its
    # `manage_relationship`, with no verbs — a create has no existing links to
    # merge against, so the complete set is unambiguously the whole set (#521).
    #
    # Driven off `mergeable` all the same (#639). Hand-writing it left a second
    # source of truth: a relationship added to the list gained the argument on
    # `:update` and `:autosave` and silently did not on `:create`, so a headless
    # create passing it failed with `NoSuchInput` while the equivalent update
    # succeeded — the same drift class, one action over.
    create_merge_arguments = fn ->
      for {complete, _rel} <- mergeable do
        quote do
          argument unquote(complete), {:array, :uuid}
        end
      end
    end

    create_merge_changes = fn ->
      for {complete, relationship} <- mergeable do
        quote do
          change manage_relationship(unquote(complete), unquote(relationship),
                   type: :append_and_remove
                 )
        end
      end ++ [order_related_change.(false)]
    end

    normalize_create_merge_arguments =
      quote do
        change {KilnCMS.CMS.Changes.NormalizeManagedArguments,
                arguments: unquote(Enum.map(mergeable, &elem(&1, 0)))}
      end

    merge_validations = fn ->
      for {complete, _rel} <- mergeable do
        {add, remove} = merge_verbs.(complete)

        quote do
          validate {KilnCMS.CMS.Validations.MergeArguments,
                    complete: unquote(complete), add: unquote(add), remove: unquote(remove)}
        end
      end
    end

    # Must precede every `manage_relationship`: those changes read the argument
    # at change-time and snapshot it onto the changeset, so a later
    # `set_argument` would normalize nothing.
    normalize_merge_arguments =
      quote do
        change {KilnCMS.CMS.Changes.NormalizeManagedArguments,
                arguments: unquote(merge_arg_names)}
      end

    # AshOban worker/scheduler module names (kept identical to hand-written ones).
    pub_worker = Module.concat([resource, Workers, PublishScheduled])
    pub_scheduler = Module.concat([resource, Schedulers, PublishScheduled])
    unpub_worker = Module.concat([resource, Workers, UnpublishScheduled])
    unpub_scheduler = Module.concat([resource, Schedulers, UnpublishScheduled])
    purge_worker = Module.concat([resource, Workers, PurgeTrashed])
    purge_scheduler = Module.concat([resource, Schedulers, PurgeTrashed])
    sweep_worker = Module.concat([resource, Workers, SweepUntitled])
    sweep_scheduler = Module.concat([resource, Schedulers, SweepUntitled])
    archive_worker = Module.concat([resource, Workers, ArchiveScheduled])
    archive_scheduler = Module.concat([resource, Schedulers, ArchiveScheduled])

    # The two trigger predicates below are written once and used twice: as the
    # trigger's `where` and as the filter on the action it runs (ADR 0074).
    # AshOban checks the `where` when its worker reads the record, not when the
    # action writes, so the action has to repeat it word for word (#3132).
    purge_due =
      quote do
        expr(^ref(:archived_at) <= ago(unquote(@trash_retention_days), :day))
      end

    sweep_due =
      quote do
        expr(
          ^ref(:state) == :draft and
            like(^ref(:title), "Untitled %") and
            fragment("coalesce(cardinality(?), 0) = 0", ^ref(:blocks)) and
            ^ref(:updated_at) <= ago(unquote(@untitled_sweep_days), :day)
        )
      end

    # What every trashing does, by a person (`:destroy`) or by the nightly
    # sweep (`:sweep_untitled`).
    trash_changes =
      quote do
        # Compare-and-swap on the row (#2332): a second trash of a struct
        # loaded before the first is refused (`StaleRecord`), so it neither
        # re-runs `DeleteArtifacts` nor sends a second `deleted`.
        change filter(expr(is_nil(^ref(:archived_at))))
        change KilnCMS.CMS.Changes.DeleteArtifacts
        # A mirror has to hear about a deletion or it keeps serving the
        # document. A tombstone, not the body: a trashed draft was never
        # delivered, and its content is not a default subscriber's business.
        change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "deleted", payload: :tombstone}
        # Open editors hear it now rather than on their next write (#2529).
        change {KilnCMS.CMS.Changes.BroadcastContentLifecycle, event: :trashed}
        change KilnCMS.CMS.Changes.BroadcastCalendar
      end

    # What every hard delete does, by a person (`:purge`) or by the nightly
    # purge (`:purge_expired`).
    purge_changes =
      quote do
        # Only a row still in the trash (#2531). AshArchival leaves both
        # actions unfiltered (`exclude_destroy_actions`), so a held struct
        # whose row someone restored meanwhile hard-deleted live content — no
        # `deleted` webhook, no artifact cleanup. A miss is a `StaleRecord`,
        # and the hooks below roll back with it. The mirror of `:restore`.
        change filter(expr(not is_nil(^ref(:archived_at))))
        # No FK can reach the chunk table from every content table (#1940).
        change KilnCMS.CMS.Changes.DeleteChunkEmbeddings
        # Nor the block event log, which holds the document's bodies.
        change KilnCMS.CMS.Changes.DeleteBlockEvents
        # Each connecting `:reference` field's `on_target_delete` rule (R5):
        # `:restrict` refuses the purge, `:clear` takes this record out of
        # every referrer's value. `:keep` leaves the broken reference.
        change KilnCMS.CMS.Changes.ApplyTargetDeleteRules
        # An editor still open on the trashed row goes to the gone state (#2529).
        change {KilnCMS.CMS.Changes.BroadcastContentLifecycle, event: :purged}
      end

    accept =
      [:title, :slug, :path_alias] ++
        if(excerpt?, do: [:excerpt], else: []) ++
        if(dynamic?, do: [:type_definition_id], else: []) ++
        [
          :blocks,
          :seo_title,
          :seo_description,
          :seo_keywords,
          :seo_image,
          :canonical_url,
          :noindex,
          :nofollow,
          :locale,
          :audience,
          :custom_fields,
          :scheduled_at,
          # A date an editor without publish rights asks for (#1812). Not a
          # schedule: nothing fires on it. See the attribute.
          :proposed_publish_at,
          :unpublish_at,
          # Lifecycle (docs/content-lifecycles.md): the review cadence and what the
          # embargo end does when it fires. `last_reviewed_at` is deliberately
          # NOT here — it is an attestation, set only by `:mark_reviewed`, so an
          # ordinary save can never claim a human re-read the piece.
          :review_after_days,
          :expiry_action,
          :category_id,
          :featured_image_id
        ]

    extensions = [
      AshPaperTrail.Resource,
      AshStateMachine,
      AshOban,
      AshArchival.Resource,
      AshJsonApi.Resource,
      AshGraphql.Resource,
      AshAdmin.Resource,
      # Warns at compile time (an error under `--warnings-as-errors`) about a
      # `Changes.AllowTrashedWrites` marker that would not do what it says (#2530).
      KilnCMS.CMS.TrashedWritesExtension
    ]

    excerpt_attribute =
      if excerpt? do
        quote do
          attribute :excerpt, :string,
            public?: true,
            constraints: [max_length: KilnCMS.Limits.paragraph()]
        end
      end

    published_read =
      quote do
        # Public delivery: published content, newest first. Universal (#300):
        # every type — not just the blog — needs a server-side published-only
        # index a keyed delivery caller can't widen to drafts (#297).
        #
        # `state` only, and NOT the fuller "anonymous can read this" rule the
        # search twins pin (#1013). An index is a discovery surface, and gated
        # metadata is public here by deliberate design: `blog_index/2` reads
        # this action with `authorize?: false` and renders an audience-gated
        # post with a "Members" badge rather than hiding it, so its title and
        # excerpt are already public to an anonymous visitor. Narrowing this to
        # `audience == :public` would take the paywall teaser off the blog
        # index. `blocks` is not a public attribute on any read action, so no
        # body rides along either way.
        read :published do
          # Published, any audience, but never passphrase-locked (#1032).
          #
          # The audience axis is deliberately open here: `blog_index/2` reads
          # this with `authorize?: false` and renders a `:member` post with a
          # "Members" badge, because gated metadata is a *marketing* surface —
          # you want a reader to see that members-only content exists.
          #
          # A passphrase is not that. It is a shared secret handed to specific
          # people, and `docs/api.md` says a locked document is "absent from
          # every discovery surface … the only way to reach it is to know its
          # URL *and* its passphrase" — which listing its title, excerpt and
          # link in the index plainly defeats.
          #
          # It is a FILTER rather than a policy clause because the policy that
          # sweeps locked content out of the sitemap, feeds, `llms.txt`, search
          # and ActivityPub only fires for readers who fail
          # `ReadableContentType`, i.e. anonymous ones — and this action's own
          # caller passes `authorize?: false`, so no policy runs at all. #496
          # already needed four per-path guards for exactly this reason; the
          # index was a fifth path nobody had counted.
          filter expr(^ref(:state) == :published and is_nil(^ref(:access_password_hash)))

          # Filter/sort by admin-defined custom fields (typed JSONB access —
          # see the preparation). Declared before the default-sort build so a
          # `custom_sort` outranks `published_at` but not an explicit `sort`.
          argument :custom_filter, :map
          argument :custom_where, {:array, KilnCMS.CMS.Types.CustomFieldCondition}
          argument :custom_sort, :string
          prepare KilnCMS.CMS.Preparations.CustomFieldQuery

          prepare build(sort: [published_at: :desc])

          # Paginated for headless feed consumers (offset + keyset). `required?:
          # false` keeps `CMS.list_published_*` returning a plain list, but
          # `max_page_size` caps any explicit `page:` request — the public blog
          # index (see `ContentController.blog_index/2`) pages through it rather
          # than loading every row into memory.
          pagination offset?: true,
                     keyset?: true,
                     countable: true,
                     required?: false,
                     max_page_size: 100,
                     default_limit: 25
        end
      end

    # The matching GraphQL query for the `:published` read. Offset-paginated
    # for parity with the JSON:API `/published` feed (#195) — the `:published`
    # action caps results at `max_page_size` (100, default 25) so the delivery
    # surface can't be asked to load every published row at once.
    published_query =
      quote do
        list unquote(:"published_#{type}s"), :published,
          paginate_with: :offset,
          complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}
      end

    # JSON:API route for the published feed.
    published_route =
      quote do
        index :published, route: "/published"
      end

    # One published document by slug, through the locale fallback chain
    # (`Preparations.LocaleFallback`) — `?locale=`, `?fallback=false`,
    # `?fallback_locale=` arrive as the action's arguments. `modify_conn` puts
    # the served locale on the response (`x-kiln-locale`, `Content-Language`),
    # since a client that asked for `fr-CA` may have been answered in `fr`.
    #
    # The action's `audiences`/`unlocks` arguments are readable from the query
    # string here too (AshJsonApi exposes every public argument of a read), and
    # that is safe where it would not be on the actorless delivery path: this
    # route authorizes, and the `Content` read policies filter gated and locked
    # rows for a caller who is not entitled to them whatever the action's own
    # filter admits. Pinned by a test.
    by_slug_route =
      quote do
        get :public_by_slug,
          route: "/by-slug/:slug",
          modify_conn: &KilnCMSWeb.DeliveryLocale.modify_json_api_conn/4
      end

    # The headless surface. Compiled types each get their own typed schema;
    # the entry tier gets ONE generic surface shared by every dynamic type —
    # per-type typed schemas at runtime are impossible (Absinthe schemas are
    # compile-time), and that's the promotion pitch (D17). Consumers scope by
    # the filterable `type_name` calculation instead of a typed root.
    api_blocks =
      if dynamic? do
        quote do
          graphql do
            type :entry

            # Prices every to-many relationship that points at this type (the
            # related-content list, a media item's featured content) at its
            # `limit`, or at a fixed row count without one. ash_graphql priced it
            # as a single row, so the related list could nest inside itself
            # almost for free (`KilnCMSWeb.GraphqlLimits.list_complexity/3`).
            complexity {KilnCMSWeb.GraphqlLimits, :list_complexity}

            # Real-time headless: notifies on every entry write, resolved per
            # subscriber through the policy-scoped :read — anonymous
            # subscribers only ever receive published-visible data.
            subscriptions do
              pubsub KilnCMSWeb.Endpoint

              subscribe :entry_changed do
                action_types [:create, :update, :destroy]
                read_action :read
              end
            end

            # Curated, read-only public surface (D7) — the same delivery reads
            # compiled types expose, over the shared entry tier. All are
            # policy/state-filtered, so anonymous callers see published rows only.
            queries do
              # `hide_inputs [:audiences, :unlocks]` is a SECURITY control, not
              # tidiness:
              # AshGraphql auto-exposes public action arguments, so without it an
              # anonymous client could send
              # `entryBySlug(audiences: [MEMBER]) { blocks }` and walk straight
              # through the paywall. An argument absent from the schema is
              # rejected at Absinthe validation — strictly stronger than a policy.
              # (The argument cannot be `public? false` instead: `cast_params`
              # gates on `public?`, so a private argument can't be passed through
              # a code interface at all.)
              get :entry_by_slug, :public_by_slug do
                identity false
                hide_inputs [:audiences, :unlocks]
              end

              # Like every list below, priced by what it filters by as well as
              # by its rows (`KilnCMSWeb.GraphqlLimits.query_complexity/3`).
              list :entry_translations, :published_translations do
                hide_inputs [:audiences, :unlocks]
                complexity {KilnCMSWeb.GraphqlLimits, :query_complexity}
              end

              # The published index (newest first), across all dynamic types —
              # scope by the `type_name` filter like the plain list.
              list :published_entries, :published,
                paginate_with: :offset,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              # `paginate_with: nil` keeps these plain lists (the pre-pagination
              # schema shape); the actions' prepare caps unpaginated reads.
              list :search_entries, :search,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list :semantic_search_entries, :search_semantic,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list :autocomplete_entries, :autocomplete,
                complexity: {KilnCMSWeb.GraphqlLimits, :query_complexity}

              # Published-only delivery twins (#297) — state pinned server-side.
              list :search_published_entries, :search_published,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list :semantic_search_published_entries, :search_semantic_published,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list :autocomplete_published_entries, :autocomplete_published,
                complexity: {KilnCMSWeb.GraphqlLimits, :query_complexity}
            end

            # Write surface (#330) — one generic set over the shared entry tier.
            # `create_entry` needs a `type_definition_id`. Same policy stack as
            # the compiled types; `hide_inputs: [:blocks]` as above.
            mutations do
              create :create_entry, :create, hide_inputs: [:blocks]
              update :update_entry, :update, hide_inputs: [:blocks]
              update :submit_entry_for_review, :submit_for_review, hide_inputs: [:blocks]
              # The return half of the approve/return pair (#626). Admin-only via
              # `policy action(:return_to_draft)`, exactly like `publish_entry` —
              # routing it grants nobody anything the web editor didn't already.
              update :return_entry_to_draft, :return_to_draft, hide_inputs: [:blocks]
              update :publish_entry, :publish, hide_inputs: [:blocks]
              update :unpublish_entry, :unpublish, hide_inputs: [:blocks]
              destroy :delete_entry, :destroy, hide_inputs: [:blocks]
            end
          end

          json_api do
            type "entry"

            # Same compound-document surface as the compiled tier.
            includes [
              :tags,
              :category,
              :featured_image,
              :content_links,
              :incoming_links,
              unquote(related_name)
            ]

            routes do
              base "/entries"

              # One collection for all dynamic types — filter by the public
              # `type_name` calculation (`?filter[type_name]=recipe`).
              index :read
              index :search, route: "/search"
              index :search_semantic, route: "/semantic-search"
              index :autocomplete, route: "/autocomplete"
              # Published-only delivery twins (#297) — same query surface
              # minus `state`, filtered server-side, so a keyed service
              # caller can't be widened to drafts.
              index :search_published, route: "/search/published"
              index :search_semantic_published, route: "/semantic-search/published"
              index :autocomplete_published, route: "/autocomplete/published"
              unquote(published_route)
              unquote(by_slug_route)
              get :read, modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              # Write surface (#330) — the shared entry tier, same policy stack
              # as the compiled types. `create` requires `type_definition_id`
              # (discover it via `GET /api/json/type-definitions/by-name/:name`
              # — `KilnCMS.CMS.TypeDefinition`'s read-only routes — or MCP's
              # `read_type_definitions`). See docs/json-api.md → "Writing".
              post :create
              patch :update, modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :submit_for_review,
                route: "/:id/submit-for-review",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              # The return half of the approve/return pair (#626): without it a
              # headless reviewer can approve but has to switch to the web editor
              # to send anything back. Admin-only, like `publish` below.
              patch :return_to_draft,
                route: "/:id/return-to-draft",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :publish,
                route: "/:id/publish",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :unpublish,
                route: "/:id/unpublish",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              delete :destroy
            end
          end
        end
      else
        quote do
          graphql do
            type unquote(type)

            # See the entry tier above: to-many relationships pointing here
            # (`relatedPosts`, `featuredPosts`) are priced per row.
            complexity {KilnCMSWeb.GraphqlLimits, :list_complexity}

            # Real-time headless: notifies on create/update/destroy, resolved
            # per subscriber through the policy-scoped :read — anonymous
            # subscribers only ever receive published-visible data.
            subscriptions do
              pubsub KilnCMSWeb.Endpoint

              subscribe unquote(:"#{type}_changed") do
                action_types [:create, :update, :destroy]
                read_action :read
              end
            end

            # Curated public queries (D7 — deliberate exposure): published-content
            # delivery and search, nothing that lists drafts by default. The
            # authoring/workflow actions are exposed too, as the `mutations`
            # block below (#330 reversed D7's read-only stance), behind the same
            # role policies and API-key scope as the JSON:API write routes.
            queries do
              # Published-content delivery: one record by slug+locale, and every
              # published locale variant of a slug (hreflang alternates). Both reads
              # are state-filtered, so anonymous callers only ever see published rows.
              # `identity false` exposes the action's own slug/locale arguments
              # instead of the default `id` lookup.
              # `hide_inputs [:audiences, :unlocks]` — see the dynamic tier: both
              # delivery-widening arguments must stay off the GraphQL schema, or
              # an anonymous client could ask for gated (or passphrase-locked,
              # #496) content directly. `unlocks` takes fingerprints that are
              # never rendered anywhere, so this is defence in depth rather than
              # a live hole — but it is the same class of hole the `audiences`
              # control was built for, and a new delivery argument that skips it
              # is exactly how the next one gets missed.
              get unquote(:"#{type}_by_slug"), :public_by_slug do
                identity false
                hide_inputs [:audiences, :unlocks]
              end

              # Like every list below, priced by what it filters by as well as
              # by its rows (`KilnCMSWeb.GraphqlLimits.query_complexity/3`).
              list unquote(:"#{type}_translations"), :published_translations do
                hide_inputs [:audiences, :unlocks]
                complexity {KilnCMSWeb.GraphqlLimits, :query_complexity}
              end

              # The published index (newest first).
              unquote(published_query)

              # Headless search surface. Keyword + semantic search and typo-tolerant
              # title autocomplete, per content type. `paginate_with: nil` keeps
              # these plain lists (the pre-pagination schema shape); the actions'
              # prepare caps unpaginated reads instead.
              list unquote(:"search_#{type}s"), :search,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list unquote(:"semantic_search_#{type}s"), :search_semantic,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list unquote(:"autocomplete_#{type}s"), :autocomplete,
                complexity: {KilnCMSWeb.GraphqlLimits, :query_complexity}

              # Published-only delivery twins (#297) — state pinned server-side.
              list unquote(:"search_published_#{type}s"), :search_published,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list unquote(:"semantic_search_published_#{type}s"), :search_semantic_published,
                paginate_with: nil,
                complexity: {KilnCMSWeb.GraphqlLimits, :custom_where_complexity}

              list unquote(:"autocomplete_published_#{type}s"), :autocomplete_published,
                complexity: {KilnCMSWeb.GraphqlLimits, :query_complexity}
            end

            # Write surface (#330 — reverses D7). GraphQL mutations mirror the
            # JSON:API write routes and share the identical policy stack: a
            # read-only API key is forbidden every write; a `:read_write` key
            # acts as its owning user (create/update/submit as editor, publish as
            # admin). `hide_inputs: [:blocks]` keeps the non-public `blocks` union
            # out of every mutation input (AshGraphql can't build an input type
            # for it); body content goes through the public `block_tree` argument.
            mutations do
              create unquote(:"create_#{type}"), :create, hide_inputs: [:blocks]
              update unquote(:"update_#{type}"), :update, hide_inputs: [:blocks]

              update unquote(:"submit_#{type}_for_review"), :submit_for_review,
                hide_inputs: [:blocks]

              # The return half of the approve/return pair (#626), so a review
              # client can reject as well as approve. Admin-only via
              # `policy action(:return_to_draft)`, like `publish_#{type}`.
              update unquote(:"return_#{type}_to_draft"), :return_to_draft, hide_inputs: [:blocks]

              update unquote(:"publish_#{type}"), :publish, hide_inputs: [:blocks]
              update unquote(:"unpublish_#{type}"), :unpublish, hide_inputs: [:blocks]
              # Reversible soft-delete; hard `:purge` is never exposed.
              destroy unquote(:"delete_#{type}"), :destroy, hide_inputs: [:blocks]
            end
          end

          json_api do
            type unquote(Atom.to_string(type))

            # Compound documents: the relationships a consumer may `include=`
            # (AshJsonApi rejects anything not declared here). Content links
            # come in both directions so headless consumers can join relation
            # edges (and their kind/position/metadata) without extra routes.
            # `author` stays excluded: User is deliberately not a JSON:API
            # resource (PII redaction, #183).
            includes [
              :tags,
              :category,
              :featured_image,
              :content_links,
              :incoming_links,
              unquote(related_name)
            ]

            routes do
              # `:plural` is documented as "the delivery URL segment" — honor it
              # here too instead of the naive `"#{type}s"`, which misroutes
              # irregular nouns (`:modality` → `/modalitys`). Identical for every
              # regular type (page → /pages, post → /posts).
              base unquote("/#{plural}")

              # Collection + single-record reads for headless consumers. Filtering
              # (`filter[...]`), sorting (`sort=`) and pagination (`page[...]`) are
              # derived from the `:read` action and the resource's public fields —
              # documented in `docs/json-api.md`.
              index :read
              index :search, route: "/search"
              # Semantic (vector) search over the same surface as GraphQL's
              # `semanticSearch*` (#186). Degrades to no results when embeddings are
              # unavailable (KilnCMS.Search.semantic? false).
              index :search_semantic, route: "/semantic-search"
              index :autocomplete, route: "/autocomplete"
              # Published-only delivery twins (#297) — same query surface
              # minus `state`, filtered server-side, so a keyed service
              # caller can't be widened to drafts.
              index :search_published, route: "/search/published"
              index :search_semantic_published, route: "/semantic-search/published"
              index :autocomplete_published, route: "/autocomplete/published"
              unquote(published_route)
              unquote(by_slug_route)
              # `/:id` last so it can't shadow the static sub-paths above. Every
              # single-record response — this read and the writes below —
              # carries an `ETag` for `If-Match` (`KilnCMSWeb.ContentETag`).
              get :read, modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              # Write surface (#330 — reverses D7 for authenticated writers).
              # Same policy stack as `/mcp`: a read-only API key is forbidden
              # every write by the resource policies; a `:read_write` key acts as
              # its owning user (create/update/submit as an editor; publish as an
              # admin). Anonymous/JWT writers are governed by role alone. Body
              # content is written via the public `block_tree` argument (the raw
              # `blocks` union isn't exposed). See docs/json-api.md → "Writing".
              post :create
              patch :update, modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :submit_for_review,
                route: "/:id/submit-for-review",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              # The return half of the approve/return pair (#626): without it a
              # headless reviewer can approve but has to switch to the web editor
              # to send anything back. Admin-only, like `publish` below.
              patch :return_to_draft,
                route: "/:id/return-to-draft",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :publish,
                route: "/:id/publish",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              patch :unpublish,
                route: "/:id/unpublish",
                modify_conn: &KilnCMSWeb.ContentETag.put_etag/4

              # DELETE is a reversible soft-delete (AshArchival); hard `:purge`
              # is deliberately never routed and is API-key-banned.
              delete :destroy
            end
          end
        end
      end

    # A slug identifies a record within its locale — and, on the generic entry
    # tier, within its dynamic type.
    slug_identity = if dynamic?, do: [:type_definition_id, :slug, :locale], else: [:slug, :locale]

    # Public delivery reads. Both are consumed with `authorize?: false`
    # (anonymous headless/CDN delivery), so their filter is the *sole* security
    # boundary — it must gate the audience axis too, not just publish state
    # (see the read policy). On the entry tier they are additionally scoped by
    # the dynamic type, since slugs are only unique per type.
    # Paywall-safe projection (#337 Phase 2). Deliberately WITHOUT `:blocks`: the
    # teaser read exists to describe a document the caller may not read, so the
    # block tree must never be fetched for it. `Ash.Query.select/2` replaces
    # rather than merges and preparations run after caller query-building, so a
    # caller's `ensure_selected(:blocks)` cannot widen this.
    teaser_fields =
      [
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
        # `path_alias` so the canonical redirect still works on a teaser.
        :path_alias,
        :published_at,
        :updated_at
      ] ++
        if(excerpt?, do: [:excerpt], else: []) ++
        if(dynamic?, do: [:type_definition_id], else: [])

    # The locked-page projection (#496): everything the teaser carries, plus the
    # stored hash the unlock endpoint verifies against and the fingerprint it
    # mints a grant from. Still WITHOUT `:blocks` — a lock page describes a
    # document it is refusing to serve, so the body must not be fetched for it.
    locked_fields = teaser_fields ++ [:access_password_hash, :password_fingerprint]

    public_reads =
      if dynamic? do
        quote do
          read :public_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            # Optional (#1884): a missing `?locale=` starts the walk at the
            # site's default locale, as the delivery API's `DeliveryLocale.parse/1`
            # already did. It used to be a 400 on JSON:API and GraphQL only.
            # `allow_nil?: true` because AshJsonApi requires a non-nil argument
            # on the query string whatever its default; an explicit nil still
            # fails `Preparations.LocaleFallback`'s supported-locale check.
            argument :locale, :string,
              allow_nil?: true,
              default: &KilnCMS.I18n.default_locale/0

            argument :type_definition_id, :uuid, allow_nil?: false

            # Audiences the CALLER has already established the reader holds.
            # Defaults to `[]`, so every existing caller is bit-identical:
            # `:public` only. HIDDEN from GraphQL (`hide_inputs` on the query),
            # or an anonymous client could ask for gated content directly.
            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            # Unlock grants (#496) this request carries — fingerprints of
            # passphrases the caller has already proved, never a raw passphrase
            # and never client-authored: the controller only ever passes values
            # it read out of a signed cookie or a signed token.
            #
            # Matching the fingerprint HERE rather than in the controller is the
            # point: rotating the passphrase changes the hash, which changes the
            # fingerprint, so every outstanding grant stops selecting the row at
            # the moment of rotation. Default `[]` keeps every existing caller
            # locked out of locked content, which is the safe direction.
            argument :unlocks, {:array, :string}, default: []

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       (is_nil(^ref(:access_password_hash)) or
                          ^ref(:password_fingerprint) in ^arg(:unlocks)) and
                       ^ref(:slug) == ^arg(:slug) and
                       ^ref(:type_definition_id) == ^arg(:type_definition_id)
                   )

            # Locale fallback (`KilnCMS.I18n.Fallback`). `locale` is where the
            # walk starts; the site's chain continues it unless the caller
            # narrows it — `fallback: false` for the requested locale only,
            # `fallback_locale:` for that one locale instead of the chain.
            # Public on purpose: these are the request's own choice and widen
            # nothing, since every variant is still read through the filter
            # above. Resolved by `Preparations.LocaleFallback`, which also
            # refuses a locale the deployment does not run.
            argument :fallback, :boolean, default: true
            argument :fallback_locale, :string

            prepare KilnCMS.CMS.Preparations.LocaleFallback
          end

          read :published_translations do
            argument :slug, :string, allow_nil?: false
            argument :type_definition_id, :uuid, allow_nil?: false

            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            # Unlock grants (#496) this request carries — fingerprints of
            # passphrases the caller has already proved, never a raw passphrase
            # and never client-authored: the controller only ever passes values
            # it read out of a signed cookie or a signed token.
            #
            # Matching the fingerprint HERE rather than in the controller is the
            # point: rotating the passphrase changes the hash, which changes the
            # fingerprint, so every outstanding grant stops selecting the row at
            # the moment of rotation. Default `[]` keeps every existing caller
            # locked out of locked content, which is the safe direction.
            argument :unlocks, {:array, :string}, default: []

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       (is_nil(^ref(:access_password_hash)) or
                          ^ref(:password_fingerprint) in ^arg(:unlocks)) and
                       ^ref(:slug) == ^arg(:slug) and
                       ^ref(:type_definition_id) == ^arg(:type_definition_id)
                   )
          end

          read :teaser_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            argument :locale, :string, allow_nil?: false
            argument :type_definition_id, :uuid, allow_nil?: false

            # Requires a NON-public audience, so this action can never stand in
            # for `:public_by_slug` — and never returns a row a plain visitor was
            # already entitled to see.
            # It names the gated audiences this release knows (#3508): one it
            # does not know may have no teaser at all.
            filter expr(
                     ^ref(:state) == :published and
                       ^ref(:audience) in ^KilnCMS.CMS.Audiences.gated() and
                       ^ref(:slug) == ^arg(:slug) and ^ref(:locale) == ^arg(:locale) and
                       ^ref(:type_definition_id) == ^arg(:type_definition_id)
                   )

            prepare build(select: unquote(teaser_fields))
          end

          # Locate a LOCKED published document (#496) in order to render its
          # passphrase form, or to verify a submitted passphrase.
          #
          # It takes `:audiences` for a reason that is easy to miss: the lock is
          # ANDed with the audience axis, so this read must only match a document
          # the reader would otherwise be entitled to. Without that clause a
          # locked members-only post would prompt an anonymous visitor for a
          # passphrase that, once entered, still left them at the paywall — and
          # the delivery funnel tries the lock page before the paywall, so the
          # paywall would never render at all. Consumed with
          # `authorize?: false` like the other delivery reads, so this filter is
          # the sole boundary — note it *requires* a passphrase to be set, so it
          # can never stand in for `:public_by_slug` and never returns a row an
          # unlocked visitor was already entitled to read.
          #
          # The projection is the teaser's (no `:blocks`) plus the hash: the
          # whole point of a lock page is to describe a document without
          # serving it.
          read :locked_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            argument :locale, :string, allow_nil?: false
            argument :type_definition_id, :uuid, allow_nil?: false

            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       not is_nil(^ref(:access_password_hash)) and
                       ^ref(:slug) == ^arg(:slug) and ^ref(:locale) == ^arg(:locale) and
                       ^ref(:type_definition_id) == ^arg(:type_definition_id)
                   )

            prepare build(select: unquote(locked_fields))
          end
        end
      else
        quote do
          read :public_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            # Optional (#1884): a missing `?locale=` starts the walk at the
            # site's default locale, as the delivery API's `DeliveryLocale.parse/1`
            # already did. It used to be a 400 on JSON:API and GraphQL only.
            # `allow_nil?: true` because AshJsonApi requires a non-nil argument
            # on the query string whatever its default; an explicit nil still
            # fails `Preparations.LocaleFallback`'s supported-locale check.
            argument :locale, :string,
              allow_nil?: true,
              default: &KilnCMS.I18n.default_locale/0

            # See the dynamic tier above: default `[]` keeps every existing
            # caller unchanged, and the argument is hidden from GraphQL.
            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            # Unlock grants (#496) this request carries — fingerprints of
            # passphrases the caller has already proved, never a raw passphrase
            # and never client-authored: the controller only ever passes values
            # it read out of a signed cookie or a signed token.
            #
            # Matching the fingerprint HERE rather than in the controller is the
            # point: rotating the passphrase changes the hash, which changes the
            # fingerprint, so every outstanding grant stops selecting the row at
            # the moment of rotation. Default `[]` keeps every existing caller
            # locked out of locked content, which is the safe direction.
            argument :unlocks, {:array, :string}, default: []

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       (is_nil(^ref(:access_password_hash)) or
                          ^ref(:password_fingerprint) in ^arg(:unlocks)) and
                       ^ref(:slug) == ^arg(:slug)
                   )

            # Locale fallback (`KilnCMS.I18n.Fallback`). `locale` is where the
            # walk starts; the site's chain continues it unless the caller
            # narrows it — `fallback: false` for the requested locale only,
            # `fallback_locale:` for that one locale instead of the chain.
            # Public on purpose: these are the request's own choice and widen
            # nothing, since every variant is still read through the filter
            # above. Resolved by `Preparations.LocaleFallback`, which also
            # refuses a locale the deployment does not run.
            argument :fallback, :boolean, default: true
            argument :fallback_locale, :string

            prepare KilnCMS.CMS.Preparations.LocaleFallback
          end

          # Every published locale variant of a slug, for hreflang alternates
          # and the language switcher.
          read :published_translations do
            argument :slug, :string, allow_nil?: false

            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            # Unlock grants (#496) this request carries — fingerprints of
            # passphrases the caller has already proved, never a raw passphrase
            # and never client-authored: the controller only ever passes values
            # it read out of a signed cookie or a signed token.
            #
            # Matching the fingerprint HERE rather than in the controller is the
            # point: rotating the passphrase changes the hash, which changes the
            # fingerprint, so every outstanding grant stops selecting the row at
            # the moment of rotation. Default `[]` keeps every existing caller
            # locked out of locked content, which is the safe direction.
            argument :unlocks, {:array, :string}, default: []

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       (is_nil(^ref(:access_password_hash)) or
                          ^ref(:password_fingerprint) in ^arg(:unlocks)) and
                       ^ref(:slug) == ^arg(:slug)
                   )
          end

          # Locate a GATED published document in order to render a paywall for a
          # reader who may not read it. Consumed with `authorize?: false` like the
          # other delivery reads, so this filter is the sole boundary — note it
          # *requires* a non-public audience and never selects `:blocks`.
          read :teaser_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            argument :locale, :string, allow_nil?: false

            filter expr(
                     ^ref(:state) == :published and
                       ^ref(:audience) in ^KilnCMS.CMS.Audiences.gated() and
                       ^ref(:slug) == ^arg(:slug) and ^ref(:locale) == ^arg(:locale)
                   )

            prepare build(select: unquote(teaser_fields))
          end

          # Locate a LOCKED published document (#496) — see the dynamic tier
          # above for why the filter requires a passphrase and the projection
          # excludes the block tree.
          read :locked_by_slug do
            get? true
            argument :slug, :string, allow_nil?: false
            argument :locale, :string, allow_nil?: false

            argument :audiences, {:array, :atom},
              default: [],
              constraints: [items: [one_of: KilnCMS.CMS.Audiences.all()]]

            filter expr(
                     ^ref(:state) == :published and
                       (^ref(:audience) == :public or ^ref(:audience) in ^arg(:audiences)) and
                       not is_nil(^ref(:access_password_hash)) and
                       ^ref(:slug) == ^arg(:slug) and ^ref(:locale) == ^arg(:locale)
                   )

            prepare build(select: unquote(locked_fields))
          end
        end
      end

    # Headless search reads, generated in pairs (#297): keyword search,
    # semantic search, and autocomplete each ship a `*_published` delivery
    # twin whose `state == :published` filter is pinned **server-side** — the
    # search counterpart of the plain index vs `:published`. The read policy
    # alone doesn't protect delivery consumers here: a bearer API key
    # authorizes as the account that minted it, so with an editor/admin key
    # the base actions silently match drafts — and, until #1013, gated and
    # locked rows too. The twins cannot be widened by any credential, and they
    # drop the `state` facet argument (dead weight against the pinned filter).
    # Both flavors come from one template so their query surfaces can't drift.
    join_and = fn clauses ->
      Enum.reduce(clauses, fn clause, acc -> quote(do: unquote(acc) and unquote(clause)) end)
    end

    # The pinned filter is the whole "an anonymous visitor could read this" rule,
    # not just `state` (#1013). It used to pin state alone, which made the twins
    # exactly as leaky as the base actions for the caller they exist to protect:
    # an API key authorizes as the account that minted it, the `OrgAdmin` bypass
    # above authorizes that account for everything, and the twins then returned
    # audience-gated and passphrase-locked rows to a front end holding a
    # delivery key. `docs/api.md` already promised the opposite for locked
    # documents ("absent from every discovery surface … keyword and semantic
    # search").
    #
    # What leaked here is metadata — title, slug, excerpt, SEO — since `blocks`
    # is not a public attribute on any read action. `GET /api/search` was the
    # one that leaked body text, through its `highlight` calc over
    # `search_text`; that endpoint is now actorless (#1013).
    #
    # Deliberately the same three clauses as
    # `KilnCMS.CMS.Audiences.public_to_anonymous?/1` (#1006) — that function is
    # the in-memory statement of this rule; these are the SQL one, and the two
    # cannot share code. If one changes, change the other.
    pinned_state =
      quote do
        ^ref(:state) == :published and ^ref(:audience) == :public and
          is_nil(^ref(:access_password_hash))
      end

    # The optional facets shared by keyword + semantic search — category,
    # author, tags (content carrying any of them), custom fields, and (base
    # flavor only) workflow state. `custom_filter` is a facet, not a sort:
    # relevance/distance is the order unless the caller passes an explicit
    # `sort` (see the prepare in each action).
    facet_args = fn published? ->
      [
        quote(do: argument(:category_id, :uuid)),
        quote(do: argument(:author_id, :uuid)),
        if(published?, do: nil, else: quote(do: argument(:state, :atom))),
        quote(do: argument(:tag_ids, {:array, :uuid})),
        quote(do: argument(:custom_filter, :map)),
        quote(do: argument(:custom_where, {:array, KilnCMS.CMS.Types.CustomFieldCondition})),
        quote(do: prepare(KilnCMS.CMS.Preparations.CustomFieldQuery))
      ]
      |> Enum.reject(&is_nil/1)
    end

    # `custom_sort` on the PUBLIC search actions only (`:search`, `:search_published`
    # and the two semantic ones) — deliberately not in `facet_args`, which is
    # also spliced into the internal legs (`:search_title`, `:search_alias`,
    # `:search_han`, `:search_compound`, `:search_any*`): `read_named_ids/1`
    # forwards a semantic request's arguments to those, so a custom sort there
    # would change which rows count as "named". Order: explicit `sort` >
    # `custom_sort` > relevance/distance > recency (the `CustomFieldQuery`
    # prepare in `facet_args` runs before each action's own relevance sort,
    # and `Ash.Query.sort/2` appends).
    sort_arg = [quote(do: argument(:custom_sort, :string))]

    facet_clauses = fn published? ->
      [
        quote(do: is_nil(^arg(:category_id)) or ^ref(:category_id) == ^arg(:category_id)),
        quote(do: is_nil(^arg(:author_id)) or ^ref(:author_id) == ^arg(:author_id)),
        if(published?,
          do: nil,
          else: quote(do: is_nil(^arg(:state)) or ^ref(:state) == ^arg(:state))
        ),
        quote(do: is_nil(^arg(:tag_ids)) or exists(tags, ^ref(:id) in ^arg(:tag_ids)))
      ]
      |> Enum.reject(&is_nil/1)
    end

    # Exposed on the public API (JSON:API index routes, GraphQL lists) —
    # without a bound, a broad query returns every matching row. For semantic
    # search the bound isn't just response size: an `ORDER BY embedding <=>
    # $1` without a LIMIT can't use the HNSW index — Postgres computes the
    # distance for every embedded row.
    search_pagination =
      quote do
        pagination offset?: true,
                   keyset?: true,
                   countable: true,
                   required?: false,
                   max_page_size: 100,
                   default_limit: 25
      end

    # Locale-aware full-text search over the trigger-maintained, weighted
    # `search_vector`. Scopes results to one `locale` (default: the configured
    # default) and stems with that locale's text-search config
    # (`kiln_regconfig/1`), so French content is matched with French rules,
    # etc. The prepare resolves the locale (setting it back so the filter sees
    # it too), then orders by relevance (`ts_rank_cd` over the weighted
    # vector — title and name hits outrank field hits, which outrank body
    # hits; an adjacent phrase outranks scattered terms), newest to break ties. `Ash.Query.sort/2`
    # APPENDS: these keys rank after whatever the caller already sorted on, so
    # an explicit JSON:API/GraphQL `sort` overrides relevance and relevance
    # degrades to the tiebreaker. That contract is pinned by test ("explicit
    # sort= overrides relevance", JsonApiTest) — don't switch to
    # prepend/unsort without meaning to.
    #
    # `terms` picks the query's semantics. `:all` is `plainto_tsquery` — an
    # implicit AND of every lexeme, right for most queries and the primary
    # `:search`. `:any` ORs the same lexemes instead (`:search_any`): the
    # fallback `KilnCMS.Search.hybrid/3` runs when the AND comes up short,
    # because AND fails closed on a query that names two records ("banana bread
    # sourdough starter" matches neither Banana Bread nor Sourdough Starter —
    # no document contains all four words) and on a question form, which ANDs eight
    # lexemes and matches nothing. The OR query is built IN SQL from
    # `plainto_tsquery`'s own tokenisation — its text form is `'a' & 'b'`,
    # and rewriting the operator hands `to_tsquery` an expression it
    # produced itself — so user text never reaches `to_tsquery`, which
    # raises on syntax (`a & | b`) where `plainto_tsquery` only strips it.
    # Ranked by `ts_rank_cd` over the OR query, so a record matching more of
    # the terms rises above one matching a single term.
    #
    # In both, the query's LAST lexeme matches as a prefix (`'lia':*`): search
    # runs as the reader types, and a whole-word match fails closed on the
    # word still being typed — "huang lia" matched nothing, where "huang"
    # before it matched Huang Lian and "huang lian" after it matched again.
    # Same in-SQL rewrite as the OR form: `:*` is appended to the last quoted
    # lexeme of `plainto_tsquery`'s text, so user text still never reaches
    # `to_tsquery`. The rewrite is parsed under `'simple'`, not the locale's
    # config: its lexemes are already stemmed, and stemming them a second
    # time shortens the prefix ("databse" → 'databs' → 'datab':*, which then
    # matches "database"). A prefix query matches everything the whole-word query
    # does, so nothing that matched before stops matching; what it adds is
    # scored lower (see `search_rank`).
    #
    # Every expression built from the query alone — the tsquery here, the
    # ones `search_rank`/`search_rank_any`/`highlight`/`passage` rank and mark
    # with, the query's tsvector in the title and alias legs — is wrapped in
    # a scalar `(SELECT …)` (#1725). Uncorrelated, that is an InitPlan:
    # computed ONCE per execution. Bare, it was computed once per *row*
    # whenever Postgres ran the statement on a generic plan, which it switches
    # a prepared statement to after five executions on a connection — that
    # is, almost always in production. `plainto_tsquery` parses and stems
    # the query text, so a common word matching 1,500 posts parsed it 4,500
    # times (the filter's recheck and both ranks): measured on the benchmark
    # corpus, 17–24 ms for the keyword leg on a generic plan against 5 ms
    # with the InitPlans, whose results are the same values.
    search_read = fn name, published?, terms ->
      match_ast =
        case terms do
          :all ->
            quote do
              fragment(
                "search_vector @@ (SELECT to_tsquery('simple', regexp_replace(plainto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*')))",
                ^arg(:locale),
                ^arg(:query)
              )
            end

          :any ->
            quote do
              fragment(
                "search_vector @@ (SELECT to_tsquery('simple', replace(regexp_replace(plainto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*'), ' & ', ' | ')))",
                ^arg(:locale),
                ^arg(:query)
              )
            end
        end

      rank_calc =
        case terms do
          :all -> :search_rank
          :any -> :search_rank_any
        end

      filter_ast =
        join_and.(
          List.wrap(if(published?, do: pinned_state)) ++
            [quote(do: ^ref(:locale) == ^arg(:locale)), match_ast] ++
            facet_clauses.(published?)
        )

      quote do
        read unquote(name) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          unquote(search_pagination)

          unquote_splicing(facet_args.(published?))
          unquote_splicing(if(terms == :all, do: sort_arg, else: []))

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    q = Ash.Query.get_argument(query, :query)

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> Ash.Query.sort([
                      {unquote(rank_calc), {%{locale: locale, query: q}, :desc}},
                      {:inserted_at, :desc}
                    ])
                    |> KilnCMS.CMS.Content.cap_unbounded()
                  end,
                  only_when_valid?: true
        end
      end
    end

    # Semantic search: embed the query and return embedded content ordered by
    # cosine distance (nearest first), backed by the HNSW index. Returns
    # nothing when semantic search is disabled or the query can't be embedded.
    semantic_read = fn name, published? ->
      filter_ast =
        join_and.(
          List.wrap(if(published?, do: pinned_state)) ++
            [
              quote(do: not is_nil(^ref(:embedding))),
              quote(do: ^ref(:locale) == ^arg(:locale))
            ] ++ facet_clauses.(published?)
        )

      quote do
        read unquote(name) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          unquote(search_pagination)

          unquote_splicing(facet_args.(published?))
          unquote_splicing(sort_arg)

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> KilnCMS.CMS.Content.semantic_sort()
                  end,
                  only_when_valid?: true
        end
      end
    end

    # Typo-tolerant title autocomplete: same-locale rows whose title matches
    # the prefix (case-insensitive) or is trigram-similar (handles typos),
    # ordered by similarity, capped at 10. The base flavor has no state facet
    # at all — anonymous callers are policy-filtered to published, but a keyed
    # editor caller gets draft suggestions; the published twin is the only
    # way to narrow it.
    autocomplete_read = fn name, published? ->
      filter_ast =
        join_and.(
          List.wrap(if(published?, do: pinned_state)) ++
            [
              quote(do: ^ref(:locale) == ^arg(:locale)),
              quote do
                fragment("? ILIKE ? || '%'", ^ref(:title), ^arg(:prefix)) or
                  fragment("? <% ?", ^arg(:prefix), ^ref(:title))
              end
            ]
        )

      quote do
        read unquote(name) do
          argument :prefix, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    prefix = Ash.Query.get_argument(query, :prefix)

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> Ash.Query.sort([{:title_similarity, {%{prefix: prefix}, :desc}}])
                    |> Ash.Query.limit(10)
                  end,
                  only_when_valid?: true
        end
      end
    end

    # The entity leg of `KilnCMS.Search.hybrid/3`: rows whose *title* the
    # query contains — keyword search turned around. The title's lexemes, as
    # a phrase (`phraseto_tsquery`), must occur in that order in the query's
    # tsvector, both under the locale's text-search config, so the match is
    # case-insensitive, stemmed and stop-word aware exactly as the keyword leg
    # is: "Banana Bread" is named by "banana bread sourdough starter", and a
    # title of nothing but stop words never matches anything. It exists because
    # `plainto_tsquery` ANDs every query lexeme, so a query naming two records
    # matches neither of them — the surviving hits are whatever happens to
    # mention everything (the search-ranking report, P2). Longest
    # title first: the most specific name the query contains outranks a
    # one-word title it also happens to contain. Facets narrow it like the
    # other legs. No published twin: this is internal to fusion, not an API
    # action.
    #
    # The phrase match itself has no index shape — it builds a tsquery from
    # every row's title — so on its own it was a sequential scan of the type
    # on every search, the slowest statement of a rare-word query (#1712). It
    # is guarded by a prefilter that does: the title's lexemes, as an array,
    # must overlap the query's. That is implied by the phrase match, never
    # narrower than it — a title whose lexemes all occur in the query shares
    # at least one with it, and a title with none (all stop words) matches
    # neither — so it changes which rows the scan *reads*, not which it
    # returns. Its left side is, character for character, the expression of
    # the `<table>_title_lexemes_index` GIN index below, which is what lets
    # Postgres answer it from the index: the row's own `locale` column, not
    # the argument (equal, by the clause before it, but the planner matches
    # index expressions by text).
    #
    # The match itself is built in the prepare
    # (`KilnCMS.CMS.Content.title_filter/1`), because a Han query adds a
    # second way to be named to it — see there.
    title_read = fn name ->
      filter_ast = join_and.([quote(do: ^ref(:locale) == ^arg(:locale))] ++ facet_clauses.(false))

      quote do
        read unquote(name) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          unquote_splicing(facet_args.(false))

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> KilnCMS.CMS.Content.title_filter()
                    |> Ash.Query.sort([{:title_length, :desc}, {:inserted_at, :desc}])
                    |> KilnCMS.CMS.Content.cap_unbounded()
                  end,
                  only_when_valid?: true
        end
      end
    end

    # The title leg over the record's other names: every custom field an
    # admin flagged `names_record` (`KilnCMS.CMS.NameFields`) is phrase-
    # matched against the query the way the title is, so a query that
    # contains a record's Latin name, pinyin spelling or trade name finds the
    # record as surely as one that contains its title. The flagged fields are
    # a per-site fact read at query time, so the match is built in the
    # prepare (`KilnCMS.CMS.Content.alias_filter/1`) rather than declared
    # here; with none flagged the leg returns nothing at no cost. Facets and
    # locale narrow it like the title leg; internal to fusion, no published
    # twin, same as `:search_title`.
    alias_read = fn name ->
      filter_ast = join_and.([quote(do: ^ref(:locale) == ^arg(:locale))] ++ facet_clauses.(false))

      quote do
        read unquote(name) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          unquote_splicing(facet_args.(false))

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> KilnCMS.CMS.Content.alias_filter()
                  end,
                  only_when_valid?: true
        end
      end
    end

    # The Han leg of `KilnCMS.Search.hybrid/3` (A8): rows whose
    # `search_vector` holds the query's Han text as character bigrams
    # (`KilnCMS.Search.HanGrams`) — `吴茱萸` as `'吴茱' <-> '茱萸'` — so a
    # Chinese word is found inside a longer unsegmented run, where the
    # keyword leg sees one lexeme per run and matches only a run that is
    # exactly the word or starts with it. Ranked by `han_rank`, newest to
    # break ties. A query with no Han matches nothing here, and `hybrid/3`
    # does not run the leg for one. Facets and locale narrow it like the
    # keyword leg; internal to fusion, no published twin, same as
    # `:search_title`.
    han_read = fn name ->
      filter_ast =
        join_and.(
          [
            quote(do: ^ref(:locale) == ^arg(:locale)),
            quote do
              fragment("search_vector @@ (SELECT kiln_han_tsquery(?))", ^arg(:query))
            end
          ] ++ facet_clauses.(false)
        )

      quote do
        read unquote(name) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
          argument :locale, :string

          unquote_splicing(facet_args.(false))

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
                    locale =
                      Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

                    q = Ash.Query.get_argument(query, :query)

                    query
                    |> Ash.Query.set_argument(:locale, locale)
                    |> Ash.Query.sort([{:han_rank, {%{query: q}, :desc}}, {:inserted_at, :desc}])
                    |> KilnCMS.CMS.Content.cap_unbounded()
                  end,
                  only_when_valid?: true
        end
      end
    end

    # The compound leg: the title and alias legs over the query's rewrites —
    # a name written spaced or joined differently from the record's
    # (`KilnCMS.Search.NameTerms`). The rewrites are made per query, against
    # the site's name terms, by `KilnCMS.Search.hybrid/3`, and passed here as
    # two aligned lists; the match is built in the prepare
    # (`KilnCMS.CMS.Content.compound_filter/1`) because the flagged name
    # fields are a per-site fact. Internal to fusion, no published twin.
    compound_read = fn name ->
      filter_ast = join_and.([quote(do: ^ref(:locale) == ^arg(:locale))] ++ facet_clauses.(false))

      quote do
        read unquote(name) do
          argument :variants, {:array, :string}, allow_nil?: false
          argument :spans, {:array, :string}, allow_nil?: false
          argument :locale, :string

          unquote_splicing(facet_args.(false))

          filter expr(unquote(filter_ast))

          prepare fn query, _context ->
            locale = Ash.Query.get_argument(query, :locale) || KilnCMS.I18n.default_locale()

            query
            |> Ash.Query.set_argument(:locale, locale)
            |> KilnCMS.CMS.Content.compound_filter()
          end
        end
      end
    end

    search_actions =
      quote do
        (unquote_splicing([
           search_read.(:search, false, :all),
           search_read.(:search_published, true, :all),
           search_read.(:search_any, false, :any),
           search_read.(:search_any_published, true, :any),
           semantic_read.(:search_semantic, false),
           semantic_read.(:search_semantic_published, true),
           autocomplete_read.(:autocomplete, false),
           autocomplete_read.(:autocomplete_published, true),
           title_read.(:search_title),
           alias_read.(:search_alias),
           han_read.(:search_han),
           compound_read.(:search_compound)
         ]))
      end

    # The generic entry tier belongs to its admin-defined type; slugs, public
    # reads and (Phase 3) delivery are all scoped through it.
    type_definition_rel =
      if dynamic? do
        quote do
          belongs_to :type_definition, KilnCMS.CMS.TypeDefinition do
            allow_nil? false
            public? true
          end
        end
      end

    # The owning dynamic type's name string, as an expression calculation so
    # headless consumers can filter the generic entries surface by type
    # (`filter[type_name]=recipe` / `filter: {typeName: {eq: "recipe"}}`)
    # without resolving TypeDefinition ids.
    type_name_calc =
      if dynamic? do
        quote do
          calculate :type_name, :string, expr(type_definition.name) do
            public? true
          end
        end
      end

    # The review cadence actually in force for a record: its own
    # `review_after_days`, or — for the dynamic entry tier, which is the tier
    # whose types an operator defines and therefore the tier where a per-type
    # default has somewhere to live — the owning `TypeDefinition`'s default.
    #
    # Spliced as a raw expression fragment into both `effective_review_after_days`
    # and `due_at` rather than having the second reference the first. Chaining
    # expression calculations works, but this one crosses a relationship on one
    # of the two tiers, and a duplicated three-line fragment is a smaller thing
    # to get wrong than a join that only exists on `Entry`.
    #
    # Compiled types (`Page`, `Post`, anything from `mix kiln.gen.content`) have
    # no `TypeDefinition` row to fall back to, so for them the effective cadence
    # is simply the per-record one. That asymmetry is stated in
    # `docs/content-lifecycles.md`; the alternative — a site-wide default — was
    # not taken, because a fallback that reaches across every type at once is the
    # shape that silently re-enables a cadence a team deliberately cleared.
    cadence_expr =
      if dynamic? do
        quote do
          if is_nil(^ref(:review_after_days)) do
            type_definition.default_review_after_days
          else
            ^ref(:review_after_days)
          end
        end
      else
        quote do
          ^ref(:review_after_days)
        end
      end

    # When this record next needs a human to re-read it: the last attestation —
    # or, for content published under a cadence but never yet reviewed, the
    # publish itself — plus the cadence.
    #
    # No guard for the null cases: every one of them (no cadence, never
    # published, never reviewed) makes one operand NULL, and NULL propagates
    # through the arithmetic to a NULL `due_at`, which is exactly "not due".
    due_at_expr =
      quote do
        datetime_add(
          if is_nil(^ref(:last_reviewed_at)) do
            ^ref(:published_at)
          else
            ^ref(:last_reviewed_at)
          end,
          unquote(cadence_expr),
          :day
        )
      end

    # Compiled types export the discovery hooks `KilnCMS.CMS.ContentTypes`
    # scans for. The entry tier deliberately does NOT — dynamic types are
    # discovered from `TypeDefinition` rows — and instead marks itself so
    # shared changes (custom fields, cache busting) can branch.
    markers =
      if dynamic? do
        quote do
          @doc false
          def __kiln_dynamic_entry__, do: true
        end
      else
        quote do
          # Marks this resource as a KilnCMS content type and records its
          # singular type atom, so generated types appear everywhere with no
          # extra wiring.
          def __kiln_content_type__, do: unquote(type)

          # The plural used for code-interface names, the delivery URL segment,
          # and discovery.
          def __kiln_content_plural__, do: unquote(plural)

          # The plural as an atom, for keying per-type sections (e.g. global
          # search results). `String.to_atom` is safe here: it runs inside the
          # `unquote` at macro expansion, on a compile-time macro option (D4 —
          # no user input), never per-request.
          # sobelow_skip ["DOS.StringToAtom"]
          def __kiln_content_section__, do: unquote(String.to_atom(plural))

          # The schema.org @type of this type's fired :json_ld main node
          # (#357, GEO). Dynamic entries carry theirs on the TypeDefinition
          # row instead, so the entry tier has no marker.
          def __kiln_schema_org_type__, do: unquote(schema_org_type)

          # Optional pathauto slug pattern (#454); nil = default derivation.
          # Dynamic entries carry theirs on the TypeDefinition row.
          def __kiln_content_slug_pattern__, do: unquote(slug_pattern)

          # Optional pathauto alias pattern (#485); nil = no auto alias.
          def __kiln_content_alias_pattern__, do: unquote(alias_pattern)

          # Optional computed-title template (#2287); nil = hand-typed titles.
          # Dynamic entries carry theirs on the TypeDefinition row.
          def __kiln_content_title_template__, do: unquote(title_template)

          # Optional default SEO patterns (#805); nil = the record's own
          # fields. Dynamic entries carry theirs on the TypeDefinition row.
          def __kiln_seo_title_pattern__, do: unquote(seo_title_pattern)

          def __kiln_seo_description_pattern__, do: unquote(seo_description_pattern)

          # Robots defaults for new documents (#2256); dynamic entries carry
          # theirs on the TypeDefinition row.
          def __kiln_noindex_default__, do: unquote(noindex_default)

          def __kiln_nofollow_default__, do: unquote(nofollow_default)
        end
      end

    # The record attributes this type shares across its locale variants or
    # fills along the fallback chain (#1327) — `%{shared: [...], fallback:
    # [...]}`, both empty unless the `localization:` option names some. On
    # both tiers: the entry tier declares none, and answers so.
    markers =
      quote do
        unquote(markers)

        def __kiln_localization__, do: unquote(Macro.escape(localization))
      end

    quote do
      use Ash.Resource,
        domain: unquote(domain),
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: unquote(extensions),
        # The primary :read carries the (optional) custom-field filter/sort
        # arguments + preparation, which no-op when absent — internal uses of
        # the primary read (relationship loads, policy checks) are unaffected.
        primary_read_warning?: false

      # `Ash.Sort.expr_sort/2` in `related_<type>s`'s sort.
      require Ash.Sort

      unquote(api_blocks)

      # Multi-tenancy (epic #336): every content row is partitioned by its
      # owning organization via an `org_id` column (Ash `:attribute` strategy —
      # chosen over schema-per-tenant so the single pgvector HNSW / trigram
      # indexes and the one Meilisearch index aren't multiplied per site).
      # `global?: true` keeps a tenant OPTIONAL for now: existing tenant-less
      # code paths (editor, seeds, anonymous headless delivery) keep working and
      # land in the default org (see the `org_id` attribute default). The
      # delivery reads run `authorize?: false`, so once a second org exists the
      # tenant MUST be threaded onto every such read (a later stacked PR) — until
      # then the single default org makes tenant-less reads safe.
      multitenancy do
        strategy :attribute
        attribute :org_id
        global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
      end

      # Content-focused AshAdmin overrides (issue #25). AshAdmin is the dev/CRUD
      # inspector, not the editor — these just make it pleasant: group the content
      # types together, show editorial columns at a glance instead of every raw
      # attribute, surface only the meaningful actions (hiding the internal
      # `:set_embedding` / `:set_published_version_id` / scheduler writes), and
      # label content with its title wherever it's referenced.
      admin do
        resource_group :content

        # Friendly datatable: identity + timing. Internal columns (search_text,
        # embedding, embedded_at, lock_version, published_version_id) are
        # deliberately omitted. `:state` is omitted too: `:published_at` conveys
        # publish status here, and the full `:state` is shown on the record page.
        table_columns [:title, :slug, :audience, :locale, :published_at, :updated_at]

        format_fields published_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                      scheduled_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                      unpublish_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                      last_reviewed_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                      inserted_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                      updated_at: {KilnCMS.CMS.Admin, :format_datetime, []}

        # Show title (not the UUID) when this content appears as a relationship,
        # and in relationship select/typeahead inputs on other resources.
        relationship_display_fields [:title]
        label_field :title

        # Trim the action lists to what a developer actually drives by hand. The
        # search/autocomplete reads and the scheduler/embedding writes are still
        # callable in code — they're just noise in the admin.
        read_actions [:read, :trashed]
        create_actions [:create]

        update_actions [
          :update,
          :submit_for_review,
          :return_to_draft,
          :publish,
          :unpublish,
          :archive,
          :mark_reviewed,
          :restore,
          :restore_version
        ]

        destroy_actions [:destroy, :purge]

        # Handy derived values on the show view.
        show_calculations [
          :published,
          :word_count,
          :reading_time_minutes,
          :health,
          :due_at,
          :effective_review_after_days
        ]

        form do
          field :seo_description, type: :long_text
          field :canonical_url, type: :short_text
        end
      end

      paper_trail do
        change_tracking_mode(:changes_only)
        store_action_name?(true)
        # The generated `*.Version` resource inherits this resource's `:attribute`
        # multitenancy (epic #336), so its table needs the tenant column as a real
        # attribute rather than buried in the freeform `changes` map — otherwise
        # version creation (in the same transaction as the source write) has no
        # `org_id` to satisfy the inherited multitenancy. The version inherits
        # `global?: true` too, so tenant-less writes still work.
        attributes_as_attributes([:org_id])
        # `access_password_hash`/`password_fingerprint` are ignored (#496) so a
        # bcrypt hash never lands in version history, where it would outlive
        # every rotation and be readable by anyone who can read versions.
        #
        # `next_occurrence_at` is ignored (#766) for the reason `embedding` is:
        # it is derived from `custom_fields`, which IS versioned, so a version
        # carrying it would show a redundant field in every diff of an event —
        # and one that moves on its own, since the sweep advances it without any
        # editorial change at all.
        #
        # The draft-write provenance (#2273) is ignored because the version
        # read scope is wider than its field policy: a `:draft_write` key reads
        # the history of every draft its OWNER authored (`DraftWriteOwnDrafts`,
        # which autosave coalescing needs), but may see provenance only on the
        # drafts IT created (`DraftWriteOwnProvenance`). In `changes` a second
        # key on the same owner would read the first key's `on_behalf_of`. The
        # columns are stamped once at create and no action writes them, so the
        # row already holds the only value history could: nothing is lost.
        ignore_attributes([
          :created_via_key_id,
          :created_via_key_name,
          :on_behalf_of,
          :inserted_at,
          :updated_at,
          :embedding,
          :embedded_at,
          :next_occurrence_at,
          :lock_version,
          :search_weighted,
          :access_password_hash,
          :password_fingerprint
        ])

        # Background embedding writes aren't editorial changes — keep the
        # `:set_embedding` action out of the version history.
        ignore_actions([
          :set_embedding,
          :set_published_version_id,
          :set_oembed_metadata,
          :set_next_occurrence,
          :backdate_published_at,
          :reassign_author,
          :reindex_search_text
        ])

        # No FK from version -> source, so a `:purge` can hard-delete a record
        # whose history exists. Versions of purged content are kept as audit rows.
        reference_source?(false)
        # "Who" on each version (#352): the acting user, when the write carried
        # one. Nilify on user deletion — the audit row must outlive the account.
        belongs_to_actor(:user, KilnCMS.Accounts.User,
          domain: KilnCMS.Accounts,
          on_delete: :nilify
        )

        # How much a published edit matters (`KilnCMS.CMS.Severity`): stored on
        # the version row of the edit itself, filled from
        # `changeset.context[:paper_trail_metadata]` by `Changes.RecordChangeSeverity`.
        # Nullable and without a default: `nil` means "no safety field changed
        # on this version" (and is what every version written before this
        # column existed reads as).
        metadata :change_severity, :atom,
          constraints: [one_of: [:critical, :notable, :routine]],
          allow_nil?: true

        # Why the edit was made (`KilnCMS.CMS.ChangeNotes`): stored on the
        # version row of the edit itself, filled from
        # `changeset.context[:paper_trail_metadata]` by `Changes.RecordChangeNote`.
        # Nullable: `nil` is an edit nobody explained.
        metadata :change_note, :string,
          constraints: [max_length: KilnCMS.CMS.ChangeNotes.max_length()],
          allow_nil?: true

        mixin({KilnCMS.CMS.VersionPolicies, :policies, []})
        version_extensions(authorizers: [Ash.Policy.Authorizer])
      end

      state_machine do
        initial_states [:draft]
        default_initial_state :draft

        transitions do
          transition :submit_for_review, from: :draft, to: :in_review
          transition :return_to_draft, from: :in_review, to: :draft
          transition :publish, from: [:draft, :in_review], to: :published
          transition :publish_scheduled, from: [:draft, :in_review], to: :published
          transition :unpublish, from: :published, to: :draft
          transition :unpublish_scheduled, from: :published, to: :draft
          transition :archive, from: [:draft, :in_review, :published], to: :archived
          # The `:archive` expiry action. `from: :published` only — the
          # trigger's `where` selects published rows, and an embargo end has no
          # meaning for content that was never live.
          transition :archive_scheduled, from: :published, to: :archived
          # Archive must not be a one-way door (audit U-H3): a mistaken (or
          # bulk) archive is recoverable by returning the record to draft.
          transition :unarchive, from: :archived, to: :draft
          # An importer restoring a record's source state, without replaying the
          # editorial events (see the action).
          transition :restore_imported_state, from: :draft, to: [:in_review, :archived]
        end
      end

      # Background publishing of scheduled content + nightly purge of old trash.
      oban do
        # Multi-tenancy (epic #336): the scheduler's `where` scan runs globally
        # (each org scanned explicitly via list_tenants under strict tenancy) and
        # see every org's due records), while each worker action re-runs under the
        # record's own `org_id` tenant — so a scheduled publish/unpublish/purge/
        # sweep fires each record into the right site. AshOban also auto-partitions
        # the per-record job unique keys by tenant.
        use_tenant_from_record? true

        triggers do
          trigger :publish_scheduled do
            action :publish_scheduled
            queue :scheduling
            scheduler_cron "* * * * *"
            # Strict-tenancy prep (#419): schedulers scan per org, not globally.
            list_tenants KilnCMS.Accounts.ListOrgIds

            where expr(
                    ^ref(:state) in [:draft, :in_review] and not is_nil(^ref(:scheduled_at)) and
                      ^ref(:scheduled_at) <= now()
                  )

            worker_read_action :read
            worker_module_name unquote(pub_worker)
            scheduler_module_name unquote(pub_scheduler)
          end

          # The embargo end: take published content back down once its
          # `unpublish_at` passes (same minute-cron cadence as scheduled
          # publishing).
          #
          # `expiry_action == :unpublish` partitions this against
          # `:archive_scheduled` below in SQL, and excludes `:flag` from both:
          # a flagged record keeps its past `unpublish_at` precisely so the
          # `health` calculation can keep reading `:expired`, which a worker
          # that cleared the timestamp would erase within a minute.
          trigger :unpublish_scheduled do
            action :unpublish_scheduled
            queue :scheduling
            scheduler_cron "* * * * *"
            # Strict-tenancy prep (#419): schedulers scan per org, not globally.
            list_tenants KilnCMS.Accounts.ListOrgIds

            where expr(
                    ^ref(:state) == :published and not is_nil(^ref(:unpublish_at)) and
                      ^ref(:unpublish_at) <= now() and ^ref(:expiry_action) == :unpublish
                  )

            worker_read_action :read
            worker_module_name unquote(unpub_worker)
            scheduler_module_name unquote(unpub_scheduler)
          end

          # The same embargo end for content configured to archive rather than
          # return to draft. Identical cadence and shape to the trigger
          # above; the `expiry_action` predicates are mutually exclusive.
          trigger :archive_scheduled do
            action :archive_scheduled
            queue :scheduling
            scheduler_cron "* * * * *"
            list_tenants KilnCMS.Accounts.ListOrgIds

            where expr(
                    ^ref(:state) == :published and not is_nil(^ref(:unpublish_at)) and
                      ^ref(:unpublish_at) <= now() and ^ref(:expiry_action) == :archive
                  )

            worker_read_action :read
            worker_module_name unquote(archive_worker)
            scheduler_module_name unquote(archive_scheduler)
          end

          trigger :purge_trashed do
            # Not `:purge`, which ignores the retention window for "Empty
            # trash": this one deletes only a row still past it (#3132).
            action :purge_expired
            # `:purgeable`, not `:trashed`: a record a `:restrict` reference
            # field still links to (R5) would refuse its purge every night.
            # It stays in the trash, unscheduled, until it is unlinked; the
            # worker re-reads through the same action, so one linked since
            # it was scheduled is dropped as no longer applying.
            read_action :purgeable
            worker_read_action :purgeable
            queue :default
            scheduler_cron "0 3 * * *"
            # Strict-tenancy prep (#419): schedulers scan per org, not globally.
            list_tenants KilnCMS.Accounts.ListOrgIds

            where unquote(purge_due)

            worker_module_name unquote(purge_worker)
            scheduler_module_name unquote(purge_scheduler)
          end

          # "New page/post" persists an "Untitled …" record immediately, so
          # abandoning the editor leaves an empty scaffold behind. Sweep drafts
          # that still have the scaffold title, no blocks, and no edits for
          # @untitled_sweep_days into the trash (soft delete — restorable for
          # the retention window above).
          trigger :sweep_untitled do
            # Not `:destroy`, which trashes any live row: this one takes only a
            # draft that is still an abandoned scaffold (#3132).
            action :sweep_untitled
            queue :default
            scheduler_cron "45 3 * * *"
            # Strict-tenancy prep (#419): schedulers scan per org, not globally.
            list_tenants KilnCMS.Accounts.ListOrgIds

            where unquote(sweep_due)

            worker_read_action :read
            worker_module_name unquote(sweep_worker)
            scheduler_module_name unquote(sweep_scheduler)
          end
        end
      end

      # Let `:trashed` see soft-deleted rows, and `:purge` and `:purge_expired`
      # actually hard-delete. `:sweep_untitled` stays off the list: it trashes.
      archive do
        exclude_read_actions([:trashed, :purgeable])
        exclude_destroy_actions([:purge, :purge_expired])
      end

      postgres do
        table unquote(table)
        repo KilnCMS.Repo

        # The `:search` action's GIN index is on the trigger-maintained
        # `search_vector` column (locale-weighted tsvector) — created in the
        # `add_locale_weighted_search` migration alongside the trigger, since the
        # column isn't an Ash-managed attribute.
        # Purging a parent must NEVER delete its children (#1597). They become
        # roots instead — the call `KilnCMS.CMS.Tag` makes for its group, with a
        # great deal more at stake here: a cascade would take a subtree of
        # published documents with it. Trash is archival and touches no FK.
        references do
          reference :parent, on_delete: :nilify
        end

        # The alias and compound legs' prefilter (`Content.alias_filter/1`):
        # the lexemes of the record's names — `search_weighted`'s `A`
        # bucket, its title and every field that `names_record` — under its
        # own locale's text-search config, and their runs of Han
        # (`kiln_han_runs/1`): the parser reads `黄芪abc` as one word, which a
        # Han query `黄芪` names by its runs (`han_named/1`) without sharing a
        # lexeme with it. Generated, so Postgres keeps it in
        # step with `search_weighted` on every write, whichever path makes it,
        # and fills it for every existing row when the column is added. `NULL`
        # where `search_weighted` is (a row the guard cannot vouch for).
        #
        # A column rather than the same expression over `search_weighted`:
        # reading one element of that array detoasts all of it, the body's
        # bucket included, so the guard cost about as much per row as the
        # match it skips. Like `search_vector`, it is not an Ash attribute;
        # the legs read it in fragments.
        custom_statements do
          statement :name_lexemes do
            up unquote(
                 "ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS name_lexemes text[] " <>
                   "GENERATED ALWAYS AS (CASE WHEN search_weighted IS NULL THEN NULL " <>
                   "ELSE tsvector_to_array(to_tsvector(kiln_regconfig(locale), " <>
                   "coalesce(search_weighted[1], ''))) || " <>
                   "kiln_han_runs(search_weighted[1]) END) STORED"
               )

            down unquote("ALTER TABLE #{table} DROP COLUMN IF EXISTS name_lexemes")
          end

          # The read-only SQL reporting views (#2295, `KilnCMS.Reporting.ViewSql`):
          # the schema, then this table's two views. They read the live
          # `field_definitions` and `type_definitions`, hence `after_tables`.
          statement :reporting_schema do
            up unquote(KilnCMS.Reporting.ViewSql.create_schema())
            down unquote(KilnCMS.Reporting.ViewSql.keep_schema())
          end

          statement :reporting_strip_function do
            up unquote(KilnCMS.Reporting.ViewSql.strip_function())
            down unquote(KilnCMS.Reporting.ViewSql.keep_function())
          end

          statement :reporting_view do
            up unquote(KilnCMS.Reporting.ViewSql.records_view(table, to_string(type), dynamic?))
            down unquote(KilnCMS.Reporting.ViewSql.drop_records_view(table))
            after_tables ["field_definitions", "type_definitions"]
          end

          statement :reporting_field_values_view do
            up unquote(
                 KilnCMS.Reporting.ViewSql.field_values_view(table, to_string(type), dynamic?)
               )

            down unquote(KilnCMS.Reporting.ViewSql.drop_field_values_view(table))
            after_tables ["field_definitions", "type_definitions"]
          end
        end

        custom_indexes do
          # Delivery lookup for multi-segment path aliases (#485) — hit on the
          # URL-miss fallback, so it must seek. Partial: most rows have none.
          index [:path_alias],
            name: unquote("#{table}_path_alias_index"),
            where: "path_alias IS NOT NULL",
            all_tenants?: true

          # Postgres does not index FK columns for you, and the derived index
          # under multitenancy would be `(org_id, parent_id)` — which the
          # `ON DELETE SET NULL` cascade's `parent_id`-only scan cannot seek,
          # and neither can a `children` load. `all_tenants?` keeps a plain
          # `(parent_id)` index for both (mirrors `tags_tag_group_lookup_index`).
          # Built CONCURRENTLY like the console indexes below: a large content
          # table keeps taking writes while it builds.
          index [:parent_id],
            name: unquote("#{table}_parent_lookup_index"),
            all_tenants?: true,
            concurrently: true

          # HNSW index for approximate nearest-neighbour search over embeddings,
          # using cosine distance (`<=>`). The `embedding vector_cosine_ops`
          # column string carries the opclass through to the generated DDL.
          # `all_tenants?: true` keeps `org_id` OUT of the index (epic #336):
          # pgvector HNSW indexes cannot be multicolumn, so the tenant filter
          # rides the query's `WHERE org_id = ?` instead (a post-filter over the
          # shared ANN graph — the reason `:attribute` beats schema-per-tenant).
          index ["embedding vector_cosine_ops"],
            name: unquote("#{table}_embedding_hnsw_index"),
            using: "hnsw",
            all_tenants?: true

          # Trigram GIN index on title for typo-tolerant autocomplete (the `%`
          # similarity operator + `similarity(...)`). `gin_trgm_ops` opclass is
          # carried through via the column string. `all_tenants?: true` keeps it
          # single-column too (a multicolumn GIN over a plain uuid column would
          # need `btree_gin`); the tenant filter rides the query.
          index ["title gin_trgm_ops"],
            name: unquote("#{table}_title_trgm_index"),
            using: "gin",
            all_tenants?: true

          # The title leg's prefilter (`:search_title`, #1712): each title's
          # lexemes under its own locale's text-search config, as an array, so
          # `&&` against the query's lexemes is an index lookup rather than a
          # tsvector built from every title on every search. The expression
          # must stay identical to the one in the action's filter, or the
          # planner stops matching it. `all_tenants?: true` for the same
          # reason as the trigram index. Built CONCURRENTLY: it is one GIN
          # build per content table on upgrade, and a large table should keep
          # taking writes while it runs.
          index ["tsvector_to_array(to_tsvector(kiln_regconfig(locale), title))"],
            name: unquote("#{table}_title_lexemes_index"),
            using: "gin",
            all_tenants?: true,
            concurrently: true

          # Custom-field equality, `in` and list-has (#2291). The filter is
          # `custom_fields @> jsonb_build_object(name, value)`, so ONE index
          # covers every field name on every dynamic type: the name sits inside
          # the indexed value. `jsonb_path_ops` is the smaller, faster opclass
          # and supports exactly `@>`. It does NOT serve range, sort, `not_eq`,
          # `ilike` or `null` (see `CustomFieldQuery.contains/3`). Built
          # CONCURRENTLY: `entries` is large. A failed build leaves an INVALID
          # index; drop it and retry.
          index ["custom_fields jsonb_path_ops"],
            name: unquote("#{table}_custom_fields_gin_index"),
            using: "gin",
            all_tenants?: true,
            concurrently: true

          # Point-lookup index for the delivery hot path (`public_by_slug`).
          # `:unique_slug` is now the `org_id`-LEADING `(org_id, slug, locale)`
          # composite, which Postgres can't seek for a tenant-less delivery read
          # (PR1 reads set no tenant under `global?: true`). `all_tenants?: true`
          # keeps this one `org_id`-free so `(slug, locale)` lookups seek again;
          # once the delivery path threads the tenant (a later PR) it becomes
          # redundant with the composite and can be dropped.
          index [:slug, :locale],
            name: unquote("#{table}_slug_locale_lookup_index"),
            all_tenants?: true

          # The "what's on" delivery index (#766): `WHERE org_id = ? AND
          # next_occurrence_at >= ?` ordered ascending. Codegen prepends the
          # tenant column on a multitenant resource, so the created index is
          # `(org_id, next_occurrence_at)` — which is exactly the seek this
          # needs, leading column equality then a range on the sort key.
          #
          # ASCENDING is the point. A btree IS ascending-nulls-last, so this
          # ordering is servable by a plain index; `DESC NULLS LAST` is servable
          # by none (see the repo's Postgres notes), and it would have needed an
          # expression index of its own. "Soonest first" is ascending, and the
          # window's lower bound drops the NULL rows before ordering ever comes
          # up, so the sort has no nulls to place.
          #
          # Partial, because nearly every row is NULL: a site with one event
          # type and forty thousand pages indexes the events, not the pages.
          index [:next_occurrence_at],
            name: unquote("#{table}_next_occurrence_index"),
            where: "next_occurrence_at IS NOT NULL"

          # The two expiry schedulers' scan: `state = 'published' AND
          # unpublish_at <= now()`, once a minute, per org, per content table.
          # Partial on both predicates because the rows that satisfy them are a
          # rounding error against the table — an embargo is a rare thing to set,
          # and the scan otherwise degrades linearly with a site's archive.
          #
          # `expiry_action` is NOT in the index: it partitions three ways with no
          # selectivity to add once the partial predicate has already cut the set
          # to "published rows carrying an embargo end", which is small enough to
          # filter in the heap.
          index [:unpublish_at],
            name: unquote("#{table}_unpublish_at_index"),
            where: "unpublish_at IS NOT NULL AND state = 'published'"

          # The freshness sweep and the calendar's review-due lane both ask for
          # published content carrying a cadence, ordered by when it falls due.
          # `due_at` itself is a calculation over two columns and a possible
          # join, so it cannot be indexed directly; this indexes the term the
          # sweep actually ranges on and leaves the arithmetic to the heap.
          #
          # NULLS FIRST is not requested and not needed: a record with a cadence
          # but no `last_reviewed_at` counts from `published_at`, and the sweep's
          # window drops NULL `due_at` rows before ordering arises.
          index [:last_reviewed_at],
            name: unquote("#{table}_last_reviewed_at_index"),
            where: "review_after_days IS NOT NULL AND state = 'published'"

          # The console's content list (#1593) reads one site's rows in one of
          # three orders, 50 at a time, continuing from a keyset. Without an
          # index on the order, every page sorts the whole site (a top-N heap
          # sort over every row: ~7 ms at 30,000 posts, linear after that);
          # with one, a page reads 51 index entries and stops. Codegen prepends
          # `org_id`, which is the equality the tenant filter supplies, so each
          # index is `(org_id, <sort key>, id)` — the trailing `id` is the
          # keyset's tiebreaker, so a page boundary inside a run of equal keys
          # is a seek too. The list's other filters (status, author, …) ride
          # whichever index the order picks; the author, category and
          # scheduled facets have their own indexes from
          # `add_hot_path_indexes`.
          #
          # `updated_at DESC, id DESC` is a backward scan of the first. The
          # published order puts never-published rows last, which no plain
          # btree serves (a backward scan puts NULLs first), so that one
          # declares its own direction. Built CONCURRENTLY: a large content
          # table keeps taking writes while each one builds.
          index [:updated_at, :id],
            name: unquote("#{table}_console_updated_index"),
            concurrently: true

          index [:title, :id],
            name: unquote("#{table}_console_title_index"),
            concurrently: true

          index ["published_at DESC NULLS LAST", "id DESC"],
            name: unquote("#{table}_console_published_index"),
            concurrently: true

          # Range/sort btrees for the custom fields a site lists in
          # `config :kiln_cms, :indexed_custom_fields` (#2359, ADR 0025).
          # Nothing by default. `org_id`-leading (codegen's default under
          # multitenancy): the tenant filter is the equality, the field the
          # order.
          unquote_splicing(KilnCMS.CMS.IndexedCustomFields.index_entries(table))
        end
      end

      actions do
        default_accept unquote(accept)

        # Primary read, tuned for headless list consumers (JSON:API `index
        # :read`). Offset paging for page-numbered UIs, keyset for stable deep
        # cursors; `default_limit`/`max_page_size` bound the response size and
        # `countable` lets clients ask for a total. `required?: false` (with the
        # default `paginate_by_default?: false`) keeps internal `CMS.list_*`
        # callers returning plain lists — only callers that pass `page:` (the
        # JSON:API layer, when `page[...]` is supplied) get a paginator.
        read :read do
          primary? true

          # Filter/sort by admin-defined custom fields — one JSONB map, so the
          # derived `filter[...]`/`sort=` machinery can't reach into it. The
          # preparation turns these into typed `get_path` predicates/sort keys
          # validated against the FieldDefinition registry (docs/json-api.md).
          argument :custom_filter, :map
          argument :custom_where, {:array, KilnCMS.CMS.Types.CustomFieldCondition}
          argument :custom_sort, :string
          prepare KilnCMS.CMS.Preparations.CustomFieldQuery

          pagination offset?: true,
                     keyset?: true,
                     countable: true,
                     required?: false,
                     max_page_size: 100,
                     default_limit: 25
        end

        # Soft-delete (AshArchival). Non-atomic so the cache-busting after_action
        # change can run. `DeleteArtifacts` purges any fired artifacts so a
        # soft-deleted (archived) record can't keep being served from the
        # artifact cache/table — matters now that soft-delete is reachable over
        # the headless write API (#330), not just admin-only from LiveView.
        destroy :destroy do
          primary? true
          require_atomic? false
          # Trashing takes no content input (#3579). AshArchival turns this
          # destroy into an UPDATE, so an inherited `default_accept` (17
          # attributes) wrote whatever the caller sent onto the trashed row,
          # past every check `:update` runs (`SlugAvailable`, `SeoUrls`, the
          # optimistic lock, `RecordSlugRedirect`), to come back on restore.
          # It also made GraphQL's `deletePage`/`deleteEntry` input require
          # `title`, `slug` and `typeDefinitionId`.
          accept []
          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          unquote(trash_changes)
        end

        # The `sweep_untitled` trigger's own trashing (#3132): `:destroy`, but
        # only of a row that is still a scaffold nobody touched. A draft edited
        # or published after the worker read it is a `StaleRecord`, which
        # AshOban answers by canceling the job. No API routes it.
        destroy :sweep_untitled do
          require_atomic? false
          accept []
          change filter(unquote(sweep_due))
          unquote(trash_changes)
        end

        create :create do
          primary? true
          # A blank/omitted slug is derived from the title (stop words
          # stripped), so a title alone is enough to create content.
          # A type's `title_template` owns the title (#2287); BEFORE the slug,
          # which follows it, and before `ApplyCustomFields`.
          change KilnCMS.CMS.Changes.DeriveTitle
          change KilnCMS.CMS.Changes.DeriveSlug
          change KilnCMS.CMS.Changes.DeriveAlias
          # The type's robots defaults, only where the caller left a flag out (#2256).
          change KilnCMS.CMS.Changes.ApplyRobotsDefaults
          # Stamp the acting user as the author (system/seed creates leave nil).
          change relate_actor(:author, allow_nil?: true)
          # A draft a `:draft_write` API key creates records which key (and the
          # service's opaque `X-Kiln-On-Behalf-Of`) it came from (#2273).
          change KilnCMS.CMS.Changes.StampDraftWriteProvenance
          # Set the many-to-many links from lists of ids (nil/omitted = no change).
          # No merge verbs here: a create has no existing links to merge against,
          # so `tag_ids` is unambiguously the whole set (#521).
          unquote_splicing(create_merge_arguments.())
          unquote(normalize_create_merge_arguments)
          unquote_splicing(create_merge_changes.())

          # Headless block-body writes (#330): the `blocks` union isn't public on
          # the auto API, so accept the body as a public array of block maps and
          # cast it into the union (sanitized on cast). Omitted = empty body.
          argument :block_tree, {:array, :map}
          # …or the body as Markdown (`KilnCMS.Markdown`); not both. Untrimmed:
          # leading indentation is a code block, not noise.
          argument :body_markdown, :string, constraints: [trim?: false, allow_empty?: true]
          change KilnCMS.CMS.Changes.ApplyBlocksInput
          # Refuses a custom field hidden from the writer (#2281). BEFORE the
          # change that reads the payload.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.ApplyCustomFields
          # Refuses a value for a field that is being renamed, reshaped or
          # deleted right now (#3875). Here and on every action below that
          # builds the custom fields; AFTER the change that does.
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          # AFTER `ApplyCustomFields`: the schedule this reads is the coerced
          # value that changeset writes, not the editor's raw parts (#766).
          change KilnCMS.CMS.Changes.SetNextOccurrence
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.EnqueueOEmbed

          # Shared-passphrase lock (#496). Two arguments rather than one because
          # blank must mean "unchanged", not "clear" — see
          # `Changes.ApplyAccessPassword`. `access_password` is sensitive so it
          # never shows up in a logged changeset.
          argument :access_password, :string, sensitive?: true
          argument :remove_access_password, :boolean, default: false
          change KilnCMS.CMS.Changes.ApplyAccessPassword

          validate KilnCMS.CMS.Validations.SlugAvailable
          validate KilnCMS.CMS.Validations.PathAliasValid
          validate KilnCMS.CMS.Validations.SeoUrls
          validate KilnCMS.CMS.Validations.ScheduleOrder
          # MCP authoring is draft-only: a tool call may not give the new
          # record a publish date (docs/mcp.md).
          validate KilnCMS.CMS.Validations.McpDraftOnly
          # A new translation may not carry a shared value its source does not
          # (#1860) — the next shared-field copy would overwrite it. AFTER the
          # changes above (the derived slug, the cast body, the coerced custom
          # fields). Copies of stored rows opt out; see the validation.
          validate KilnCMS.I18n.Validations.SharedFieldsReadOnly
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar

          # `<type>.created` carries the new draft's full body, so the event is
          # opt-in on an endpoint (`WebhookEndpoint.default_events/1`).
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "created"}
        end

        update :update do
          primary? true
          require_atomic? false
          # How much this edit matters, asked for only when it touches a field
          # the site lists as safety-relevant (`KilnCMS.CMS.Severity`); stored on
          # the edit's version row. Optional: omitted, a safety edit is recorded
          # `:notable`. Ignored when no safety field changed.
          argument :change_severity, :atom, constraints: [one_of: [:critical, :notable, :routine]]
          # Why this edit was made (`KilnCMS.CMS.ChangeNotes`), stored on the
          # edit's version row. Optional, unless the editor asks for it.
          argument :change_note, :string,
            constraints: [max_length: KilnCMS.CMS.ChangeNotes.max_length()]

          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          # Over the APIs and MCP, a lost race is a conflict, not a not-found (#4030).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # Optimistic concurrency: only apply if the in-memory `lock_version`
          # still matches the row, incrementing it on success. Two editors saving
          # the same draft no longer silently clobber each other — the loser gets
          # a `StaleRecord` error and must reload.
          change optimistic_lock(:lock_version)
          # The workflow writes (`:publish`, `:unpublish`, …) keep
          # `lock_version`, so the lock alone would let a struct read before one
          # of them through, with everything below still judged by its `state`:
          # the takedown policies (`Checks.LiveOrScheduled`), the gates, and
          # whether the edit re-fires and is announced. A `scheduled_at` set
          # since the read is the lock's to catch: a save sets it, and every
          # save bumps the lock.
          change KilnCMS.CMS.Changes.StateUnchangedSinceRead
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE everything that reads them:
          # a title, a slug and an alias are derived from them too.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          # A change of type leaves behind what the old type did not declare
          # public, unless private in both. AFTER the restore, which brings the
          # whole stored map.
          change KilnCMS.CMS.Changes.LeaveOldTypeFields
          # Clearing the slug regenerates it from the title — see `:create`.
          # A type's `title_template` owns the title (#2287); BEFORE the slug,
          # which follows it, and before `ApplyCustomFields`.
          change KilnCMS.CMS.Changes.DeriveTitle
          change KilnCMS.CMS.Changes.DeriveSlug
          change KilnCMS.CMS.Changes.DeriveAlias
          # Renaming a published slug leaves a 301 behind at the old URL.
          change KilnCMS.CMS.Changes.RecordSlugRedirect
          unquote_splicing(merge_arguments.())
          unquote(normalize_merge_arguments)
          unquote_splicing(merge_changes.())

          # Headless block-body writes (#330) — see `:create`. Omitted argument
          # leaves the existing body untouched (a metadata-only PATCH is safe).
          argument :block_tree, {:array, :map}
          argument :body_markdown, :string, constraints: [trim?: false, allow_empty?: true]
          change KilnCMS.CMS.Changes.ApplyBlocksInput
          change KilnCMS.CMS.Changes.ApplyCustomFields
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          # AFTER `ApplyCustomFields` — see `:create` (#766).
          change KilnCMS.CMS.Changes.SetNextOccurrence
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.EnqueueOEmbed

          # Shared-passphrase lock (#496). Two arguments rather than one because
          # blank must mean "unchanged", not "clear" — see
          # `Changes.ApplyAccessPassword`. `access_password` is sensitive so it
          # never shows up in a logged changeset.
          argument :access_password, :string, sensitive?: true
          argument :remove_access_password, :boolean, default: false
          change KilnCMS.CMS.Changes.ApplyAccessPassword

          # Edits to already-published content fire a `<type>.updated` webhook;
          # `only_when: :published` keeps draft edits and autosaves silent.
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "updated", only_when: :published}

          # Re-fire when editing already-live content (#330). Firing is otherwise
          # bound to `:publish`; an in-place edit of a published record (headless
          # write-through, in-context editing) would leave the fired artifact
          # stale. `only_when: :published` keeps draft edits/autosaves silent.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published}
          # Field-level localization (#1327): copy shared values between the
          # locale variants and re-fire the ones that inherit. A no-op until a
          # type opts a field in.
          change KilnCMS.I18n.Changes.EnqueueSharedFields

          unquote_splicing(merge_validations.())

          # On a translation, a `:shared` field belongs to the source variant:
          # a value the next shared-field copy would overwrite is refused here
          # rather than accepted and lost (#1860). AFTER the changes above, so
          # it sees the cast body and the coerced custom fields.
          validate KilnCMS.I18n.Validations.SharedFieldsReadOnly

          validate KilnCMS.CMS.Validations.SlugAvailable
          validate KilnCMS.CMS.Validations.PathAliasValid
          validate KilnCMS.CMS.Validations.SeoUrls
          validate KilnCMS.CMS.Validations.ScheduleOrder

          # MCP authoring is draft-only: a tool call may not edit a live,
          # scheduled or release-held record through `:update`, which would
          # put the edit in front of readers unreviewed, nor set a publish
          # date. `save_*_working_copy` holds a live edit instead
          # (docs/mcp.md).
          validate KilnCMS.CMS.Validations.McpDraftOnly

          # The alt-text gate is on publish (#403), but `:update` re-fires
          # artifacts for an already-published record — so editing a live page
          # to show an alt-less image bypassed the gate entirely (#722). Re-run
          # it here, but only when it can matter: the record is (still)
          # published, and the body is in the params at all — a metadata-only
          # PATCH, and every draft edit, stays untouched. `only_new: true` scopes
          # it to images this edit newly leaves undescribed, so a page that
          # already carried one (published before the gate) stays editable.
          # Autosave is deliberately exempt (a draft in progress is not an
          # assertion the page is done).
          validate {KilnCMS.CMS.Validations.MediaAltText, only_new: true},
            where: [changing(:blocks), attribute_equals(:state, :published)]

          # Same reasoning for the claim gate (#377): `:update` re-fires
          # artifacts for a live record, so editing a published page to add a
          # flagged claim would ship it without ever passing `:publish`.
          # `only_new: true` scopes it to claims this edit introduces, so
          # switching the gate on doesn't make every page that already carried
          # one un-editable.
          #
          # No `changing(...)` guard, unlike the alt-text gate above. That one
          # can key on `:blocks` because blocks are the only thing it reads;
          # this also reads the title and SEO fields, since a claim in the meta
          # description ships to a search results page. `where:` is an AND, so
          # there is no "any of these four changed" to express — and it would
          # buy nothing: an update that touched none of them diffs to zero new
          # offenders and passes anyway. The gate is opt-in, so the scan it
          # costs is one an operator asked for.
          validate {KilnCMS.CMS.Validations.ComplianceClaims, only_new: true},
            where: [attribute_equals(:state, :published)]

          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        # Debounced draft autosave from the editor. Writes the same content as
        # `:update`, but as a distinct action so its PaperTrail versions are
        # tagged `version_action_name: :autosave` and can be coalesced — a save
        # per editor pause would otherwise flood history (issue #32).
        # `CoalesceAutosaveVersions` collapses the trailing run of autosave
        # versions into a single snapshot after each save — except for rows an
        # anchor has already committed to, which are immutable, so with
        # `audit_anchor_every_write` on nothing is collapsed at all (#671).
        # Drafts only, and enforced HERE rather than only in the editor (#1015).
        # It used to be a LiveView invariant — `perform_autosave/1` bails unless
        # `draft?(socket)` — which is not the same as the action refusing. This
        # action inherits `default_accept`, so it can write `audience`, and it
        # carries `ApplyAccessPassword` — but it has no `FireArtifacts` and no
        # `NotifyWebhooks`, because a draft edit is silent by design. That
        # combination on a *published* row is the bad one: it would gate or lock
        # a live document while firing nothing, so the artifacts, the feeds and
        # the Meilisearch index (#1006, #496) would all keep serving the
        # ungated version, with nothing anywhere recording that the document
        # had changed.
        #
        # `change filter` and not `validate attribute_equals`: the guard has to
        # be a compare-and-swap on the ROW, the way the workflow transitions
        # below are. A validation reads the struct the editor loaded, so a
        # publish landing between load and write would sail past it — which is
        # exactly the race, not a hypothetical. A miss raises `StaleRecord`,
        # which `ContentEditorLive` already turns into "this content changed
        # elsewhere, reload" (#137). The global `Changes.RefuseTrashed` adds
        # the same kind of row filter for the trash (#2332): an editor still
        # open on a record someone trashed cannot autosave into it.
        update :autosave do
          require_atomic? false
          change filter(expr(^ref(:state) == :draft))
          change optimistic_lock(:lock_version)
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE everything that reads them:
          # a title, a slug and an alias are derived from them too.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          # A change of type leaves behind what the old type did not declare
          # public, unless private in both. AFTER the restore, which brings the
          # whole stored map.
          change KilnCMS.CMS.Changes.LeaveOldTypeFields
          # Clearing the slug regenerates it from the title — see `:create`.
          # A type's `title_template` owns the title (#2287); BEFORE the slug,
          # which follows it, and before `ApplyCustomFields`.
          change KilnCMS.CMS.Changes.DeriveTitle
          change KilnCMS.CMS.Changes.DeriveSlug
          change KilnCMS.CMS.Changes.DeriveAlias
          # Mirrors `:update`'s tag arguments (#521). Autosave isn't on any API
          # surface, but `ContentEditorLive.do_autosave/1` feeds this action the
          # params it collected for the `:update` form — so the moment the tag
          # picker grows a merge input, an action that didn't declare it would
          # fail every debounce with `NoSuchInput` while explicit Save kept
          # working. Declaring them keeps the two actions interchangeable.
          unquote_splicing(merge_arguments.())
          unquote(normalize_merge_arguments)
          unquote_splicing(merge_changes.())
          unquote_splicing(merge_validations.())

          change KilnCMS.CMS.Changes.ApplyCustomFields
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          # AFTER `ApplyCustomFields` — see `:create` (#766).
          change KilnCMS.CMS.Changes.SetNextOccurrence
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.EnqueueOEmbed

          # Shared-passphrase lock (#496). Two arguments rather than one because
          # blank must mean "unchanged", not "clear" — see
          # `Changes.ApplyAccessPassword`. `access_password` is sensitive so it
          # never shows up in a logged changeset.
          argument :access_password, :string, sensitive?: true
          argument :remove_access_password, :boolean, default: false
          change KilnCMS.CMS.Changes.ApplyAccessPassword

          change KilnCMS.CMS.Changes.CoalesceAutosaveVersions
          # A translation's shared fields — see `:update` (#1860).
          validate KilnCMS.I18n.Validations.SharedFieldsReadOnly
          validate KilnCMS.CMS.Validations.SlugAvailable
          validate KilnCMS.CMS.Validations.PathAliasValid
          validate KilnCMS.CMS.Validations.SeoUrls
          validate KilnCMS.CMS.Validations.ScheduleOrder
        end

        # The working copy of a live document (docs/working-copy.md). The
        # editor's autosave and Save on a PUBLISHED row: writes the working
        # columns and nothing else, so readers, search, feeds and the
        # artifacts keep serving the published content. The exact complement of
        # `:autosave`'s `state == :draft` filter, and a row-level CAS for the
        # same reason (#1015): a struct that predates an unpublish must be
        # refused at the row, not judged by a stale `state`.
        #
        # `StampWorkingCopy` sets `working_copy_at`, or clears the copy when
        # nothing in it differs from the live row — a working copy exists only
        # while it runs ahead. Coalesced like `:autosave`, since it fires per
        # debounce.
        #
        # `fields` holds the rest of the content (#1815): the held settings —
        # SEO, custom fields, category, featured image, tags, related content,
        # slug — in the params `:update` takes, judged by `:update` itself
        # through a probe changeset and stored as `working_fields`
        # (`Changes.StageWorkingFields`; the list is
        # `KilnCMS.CMS.WorkingCopy.held_param_keys/1`). Operational settings —
        # audience, the passphrase, schedule, lifecycle — are not accepted
        # here and still save through `:update`.
        # Where the document sits (#1597, D21 — `KilnCMS.CMS.ContentTree`).
        #
        # Its own action rather than two more attributes on `default_accept`,
        # for three reasons. A move is a distinct editorial act, and the tree
        # UI's drag-and-drop wants one call rather than a general update. It
        # keeps `parent_id`/`position` off the public API surface, which the
        # first slice of the tree deliberately does not change — `accept` feeds
        # the GraphQL/JSON:API *input* types, so putting them there would make
        # the tree writable headlessly before it is readable, and the read side
        # is waiting on a `Checks.LinkEndsReadable`-style gate so a published
        # page's children cannot enumerate its drafts (#1594's lesson). And it
        # is where the bound on a subtree move belongs when D21's fan-out
        # measurement lands: re-deriving every descendant's alias is a property
        # of moving, not of saving.
        #
        # `Validations.ContentPlacement` guards the placement itself; it is
        # declared globally and fires here because this changes `parent_id`.
        update :move do
          require_atomic? false
          accept [:parent_id, :position]

          # A move changes the correct `[ancestors]`-derived path of this
          # document AND everything beneath it, so the subtree's aliases are
          # re-derived after the commit. See
          # `KilnCMS.CMS.Workers.RegenerateSubtreeAliases` for why that is a
          # job rather than part of the write.
          change KilnCMS.CMS.Changes.EnqueueAliasRegeneration
        end

        update :save_working_copy do
          require_atomic? false
          accept [:working_title, :working_blocks]
          argument :fields, :map

          # The `save_*_working_copy` MCP tools' input (docs/mcp.md): the
          # working attributes are internal, so a tool sends the held title and
          # body under these public arguments, the body in the same two shapes
          # `:update` takes. The editor sends the attributes and none of these.
          argument :title, :string, constraints: [max_length: KilnCMS.Limits.line()]
          argument :block_tree, {:array, :map}
          argument :body_markdown, :string, constraints: [trim?: false, allow_empty?: true]

          # Over MCP, a lost race is a conflict, not a not-found (#4070).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # The filter below also misses a record that was never published,
          # which is no race: the tool names `update_*` instead.
          validate KilnCMS.CMS.Validations.McpWorkingCopyPublished
          change filter(expr(^ref(:state) == :published))
          change optimistic_lock(:lock_version)
          # `present/1` would read the live `title` attribute; the argument alone decides.
          change set_attribute(:working_title, arg(:title)),
            where: [argument_does_not_equal(:title, nil)]

          change {KilnCMS.CMS.Changes.ApplyBlocksInput, target: :working_blocks}
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE the change that reads them.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.StageWorkingFields
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          # The held title follows the held fields (#2287); BEFORE the stamp,
          # which compares it with the live title.
          change {KilnCMS.CMS.Changes.DeriveTitle, target: :working_title}
          change KilnCMS.CMS.Changes.StampWorkingCopy
          change KilnCMS.CMS.Changes.CoalesceAutosaveVersions
          # A translation's shared fields in the held body (#1860). The held
          # settings in `fields` already met this check in `:update`'s probe.
          validate {KilnCMS.I18n.Validations.SharedFieldsReadOnly, blocks: :working_blocks}
        end

        # "Publish changes": the working copy becomes the published text. Same
        # URL, same `published_at`, no workflow email — a correction inside a
        # live entry is not the entry going out — but everything derived from
        # the text moves (search, embedding, artifacts, the `updated` webhook
        # consumers already handle for a live edit), and
        # `RecordPublishedVersion` re-points `published_version_id` at this
        # write's version, which is the one the history panel marks live.
        #
        # `optimistic_lock` FIRST: `PromoteWorkingCopy` reads the working copy
        # off `changeset.data`, so the struct must be the row. A stale struct
        # (an autosave landed from another tab) fails the lock rather than
        # publishing an older draft. The gates are the `:update` pair
        # (`only_new: true`) rather than `:publish`'s, because this is an edit
        # to a live page in every way that matters to them. A held struct of a
        # page someone has since trashed is refused by the global
        # `Changes.RefuseTrashed` (#2332): no re-fire, no `updated` after the
        # `deleted`.
        update :publish_changes do
          require_atomic? false
          accept []
          # How much this edit matters, asked for only when it touches a field
          # the site lists as safety-relevant (`KilnCMS.CMS.Severity`); stored on
          # the edit's version row. Optional: omitted, a safety edit is recorded
          # `:notable`. Ignored when no safety field changed.
          argument :change_severity, :atom, constraints: [one_of: [:critical, :notable, :routine]]
          # Why this edit was made (`KilnCMS.CMS.ChangeNotes`), stored on the
          # edit's version row. Optional, unless the editor asks for it.
          argument :change_note, :string,
            constraints: [max_length: KilnCMS.CMS.ChangeNotes.max_length()]

          # The lost-update guard's decisions (#1815): `%{"seo_title" =>
          # "mine" | "theirs", ...}` or `%{"*" => ...}` for a key the live page
          # changed after the draft was saved. See `Changes.PromoteWorkingCopy`.
          argument :resolve, :map
          change optimistic_lock(:lock_version)

          change filter(expr(^ref(:state) == :published and not is_nil(^ref(:working_copy_at))))

          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE the change that reads them.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.PromoteWorkingCopy
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          # A held rename leaves its 301 now, when the new address goes live.
          change KilnCMS.CMS.Changes.RecordSlugRedirect
          # AFTER `PromoteWorkingCopy`: held custom fields move the schedule.
          change KilnCMS.CMS.Changes.SetNextOccurrence

          validate {KilnCMS.CMS.Validations.MediaAltText, only_new: true},
            where: [changing(:blocks)]

          validate {KilnCMS.CMS.Validations.ComplianceClaims, only_new: true}
          # Held values were valid when saved; a slug or alias may have been
          # claimed since.
          validate KilnCMS.CMS.Validations.SlugAvailable
          validate KilnCMS.CMS.Validations.PathAliasValid
          validate KilnCMS.CMS.Validations.SeoUrls
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.EnqueueOEmbed
          change KilnCMS.CMS.Changes.RecordPublishedVersion
          change KilnCMS.CMS.Changes.FireArtifacts
          # Field-level localization (#1327): copy shared values between the
          # locale variants and re-fire the ones that inherit. A no-op until a
          # type opts a field in.
          change KilnCMS.I18n.Changes.EnqueueSharedFields
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "updated"}
        end

        # "Discard the changes": the published text is back in the editor. The
        # discarded words are not deleted — the `:save_working_copy` version
        # that last wrote them is left in history, and restoring it brings the
        # working copy back (`Changes.RestoreVersion`). This write records a
        # version of its own, so the discard is visible in the panel too.
        update :discard_changes do
          require_atomic? false
          accept []
          change optimistic_lock(:lock_version)

          change filter(expr(^ref(:state) == :published and not is_nil(^ref(:working_copy_at))))

          change set_attribute(:working_title, nil)
          change set_attribute(:working_blocks, [])
          change set_attribute(:working_fields, %{})
          change set_attribute(:working_base, %{})
          change set_attribute(:working_copy_at, nil)
        end

        # Keyword search (all terms, and the any-term relaxation the hybrid
        # falls back to), semantic search, and autocomplete — each paired with
        # its `*_published` delivery twin (state pinned server-side, #297) —
        # plus the fusion-internal title, alias and Han legs (`:search_title`,
        # `:search_alias`, `:search_han`, no twins).
        # Generated from one template each above (`search_read`/
        # `semantic_read`/`autocomplete_read`/`title_read`), where the behavior
        # is documented. All go through the read policy, so anonymous callers
        # only ever match published content — the twins exist for *keyed*
        # delivery callers, whose editor/admin identity would otherwise widen
        # the base actions to drafts. `:search_any`/`:search_any_published`
        # are not routed either: they are `KilnCMS.Search.hybrid/3`'s fallback
        # leg, defined with the twin so a delivery surface that pins state has
        # the same choice the other three pairs give it.
        unquote(search_actions)

        update :submit_for_review do
          require_atomic? false
          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          # Over the APIs and MCP, a lost race is a conflict, not a not-found (#4030).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # A workflow transition takes no content input, and its UPDATE is a
          # compare-and-swap on the current state — see `:return_to_draft` for the
          # full rationale (#873); this closes the same two gaps on the other three
          # routed transitions (#879).
          accept []
          change filter(expr(^ref(:state) == :draft))
          change transition_state(:in_review)
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "in_review"}
          change {KilnCMS.CMS.Changes.NotifyWorkflowEmail, event: :submitted_for_review}
        end

        update :return_to_draft do
          require_atomic? false
          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          # Over the APIs and MCP, a lost race is a conflict, not a not-found (#4030).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # A workflow transition takes no content input. Without this the action
          # inherits `default_accept` (17 attributes), so `PATCH
          # /:id/return-to-draft` with a populated `attributes` object would write
          # content while skipping everything `:update` attaches — the optimistic
          # lock, `SlugAvailable`/`PathAliasValid`/`SeoUrls`, `RecordSlugRedirect`,
          # `SetSearchText`, `EnqueueEmbedding`. `docs/json-api.md` has always said
          # these routes "carry no attributes"; now that is true of this one (#626).
          accept []

          # The state machine checks `changeset.data.state` — the in-memory struct
          # — and the resulting UPDATE carries no state predicate, so two admins
          # acting on an `:in_review` record concurrently can both win. A publish
          # committing first and this landing second would leave `state: :draft`
          # with `published_at`, a published version and live artifacts, which
          # `unpublish` can then never clear because it requires `:published`.
          # Filtering makes the write a real compare-and-swap.
          change filter(expr(^ref(:state) == :in_review))
          change transition_state(:draft)
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "returned_to_draft"}
          change {KilnCMS.CMS.Changes.NotifyWorkflowEmail, event: :returned_to_draft}
        end

        update :publish do
          require_atomic? false
          # How much this edit matters, asked for only when it touches a field
          # the site lists as safety-relevant (`KilnCMS.CMS.Severity`); stored on
          # the edit's version row. Optional: omitted, a safety edit is recorded
          # `:notable`. Ignored when no safety field changed.
          argument :change_severity, :atom, constraints: [one_of: [:critical, :notable, :routine]]
          # Why this edit was made (`KilnCMS.CMS.ChangeNotes`), stored on the
          # edit's version row. Optional, unless the editor asks for it.
          argument :change_note, :string,
            constraints: [max_length: KilnCMS.CMS.ChangeNotes.max_length()]

          # FIRST, so its `before_action` hook registers before the two
          # block-reading validations below defer themselves to the same phase:
          # an open collab session's prose rides in on this write or is lost
          # with the DocServer (#1061), and the gates must judge what actually
          # publishes. No-op when nobody is editing.
          change KilnCMS.CMS.Changes.CheckpointCollabRoom
          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          # Over the APIs and MCP, a lost race is a conflict, not a not-found (#4030).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # The row's own custom fields and the current definitions, under the
          # row's lock (#3876): this action takes no optimistic lock, so the
          # struct may predate a field rename. BEFORE the gates that read them.
          change KilnCMS.CMS.Changes.RefreshCustomFields
          # No content input, and a compare-and-swap on state (#879) — see
          # `:return_to_draft`. Without the filter a publish landing after a
          # concurrent transition would stamp `published_at` + artifacts onto a
          # row another writer had already moved out of a publishable state.
          accept []
          # Compliance gate (#356): block publish when a required editorial consent
          # is missing (config-gated, no-op by default — see the validation).
          validate KilnCMS.CMS.Validations.RequiredConsent
          # Accessibility gate (#403), config-gated and off by default: a publish
          # is refused when the document shows an image with neither alt text nor
          # a `decorative` mark.
          validate KilnCMS.CMS.Validations.MediaAltText, before_action?: true
          # Claim gate (#377), config-gated and off by default: a publish is
          # refused when the document carries a phrase an `:error`-severity
          # compliance rule matches. Same rules the editor's compliance panel
          # advises on, so the gate can never disagree with the panel the
          # author has been reading.
          validate KilnCMS.CMS.Validations.ComplianceClaims, before_action?: true
          # A required custom field may still be blank on a draft: the editor's
          # scaffold create defers `required`, and a title-only write never
          # checks it. Nothing publishes with one empty.
          validate KilnCMS.CMS.Validations.RequiredCustomFields, before_action?: true
          change filter(expr(^ref(:state) == :draft or ^ref(:state) == :in_review))
          change transition_state(:published)
          change set_attribute(:published_at, &DateTime.utc_now/0)
          # A publish never used to change content, so it carried none of the
          # derived-column changes. It can now (#1061), and a published document
          # that cannot be found by its own published words is a poor answer.
          # After the checkpoint, because hooks run in registration order.
          change KilnCMS.CMS.Changes.SetSearchText
          # Computed fields re-derive on the PUBLISH day, and the fire below
          # carries that pinned date: a draft saved on Monday and published on
          # Wednesday must not store Monday's `days_between(today(), …)` while
          # its artifact says Wednesday's. Never touches an editable value —
          # this is `ApplyCustomFields`' computed-only refresh path.
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE the change that reads them.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.ApplyCustomFields
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.RecordPublishedVersion
          change KilnCMS.CMS.Changes.FireArtifacts
          # Field-level localization (#1327): copy shared values between the
          # locale variants and re-fire the ones that inherit. A no-op until a
          # type opts a field in.
          change KilnCMS.I18n.Changes.EnqueueSharedFields
          change KilnCMS.CMS.Changes.NotifyWebhooks
          change {KilnCMS.CMS.Changes.NotifyWorkflowEmail, event: :published}
          change KilnCMS.CMS.Changes.AutoCompleteTasks
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        update :publish_scheduled do
          # Run by the AshOban scheduler once `scheduled_at` has passed.
          require_atomic? false
          # No content input, as on `:publish`. Without this it inherits
          # `default_accept`; the same on the two scheduled takedowns below.
          accept []
          # Same room checkpoint as `:publish`, and for the same reason (#1061).
          # "A scheduled publish is never under an open room" is false: schedule
          # for 09:00, keep editing collaboratively, and the cron fires at 09:00
          # into a live room. FIRST, so the gates below see the merged tree.
          change KilnCMS.CMS.Changes.CheckpointCollabRoom
          # The row's own custom fields, as on `:publish` (#3876).
          change KilnCMS.CMS.Changes.RefreshCustomFields
          # Same compliance gate as `:publish` (#356) — a scheduled publish must
          # also satisfy any required consent.
          validate KilnCMS.CMS.Validations.RequiredConsent
          # Accessibility gate (#403), config-gated and off by default: a publish
          # is refused when the document shows an image with neither alt text nor
          # a `decorative` mark.
          validate KilnCMS.CMS.Validations.MediaAltText, before_action?: true
          # Same claim gate as `:publish` (#377) — a scheduled publish is still
          # a publish, and a claim that must not go live at 09:00 by hand must
          # not go live at 09:00 by scheduler either.
          validate KilnCMS.CMS.Validations.ComplianceClaims, before_action?: true
          # A required custom field may still be blank on a draft: the editor's
          # scaffold create defers `required`, and a title-only write never
          # checks it. Nothing publishes with one empty.
          validate KilnCMS.CMS.Validations.RequiredCustomFields, before_action?: true
          # A compare-and-swap (#2746), as on `:publish` (#879): the UPDATE
          # lands only while the row still satisfies the trigger's `where`,
          # word for word. The worker reads the record, then spends its
          # before_action phase in the checkpoint and gates above; a publish,
          # an archive or a reschedule in that window turns this write into a
          # `StaleRecord`, which AshOban cancels as `:trigger_no_longer_applies`.
          # Nothing fires: the side effects below run on a committed write only.
          change filter(
                   expr(
                     ^ref(:state) in [:draft, :in_review] and not is_nil(^ref(:scheduled_at)) and
                       ^ref(:scheduled_at) <= now()
                   )
                 )

          change transition_state(:published)
          change set_attribute(:published_at, &DateTime.utc_now/0)
          change set_attribute(:scheduled_at, nil)
          # A publish never used to change content, so it carried none of the
          # derived-column changes. It can now (#1061), and a published document
          # that cannot be found by its own published words is a poor answer.
          # After the checkpoint, because hooks run in registration order.
          change KilnCMS.CMS.Changes.SetSearchText
          # Computed fields re-derive on the PUBLISH day, and the fire below
          # carries that pinned date: a draft saved on Monday and published on
          # Wednesday must not store Monday's `days_between(today(), …)` while
          # its artifact says Wednesday's. Never touches an editable value —
          # this is `ApplyCustomFields`' computed-only refresh path.
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE the change that reads them.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.ApplyCustomFields
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.RecordPublishedVersion
          change KilnCMS.CMS.Changes.FireArtifacts
          # Field-level localization (#1327): copy shared values between the
          # locale variants and re-fire the ones that inherit. A no-op until a
          # type opts a field in.
          change KilnCMS.I18n.Changes.EnqueueSharedFields
          change KilnCMS.CMS.Changes.NotifyWebhooks
          change {KilnCMS.CMS.Changes.NotifyWorkflowEmail, event: :published}
          change KilnCMS.CMS.Changes.AutoCompleteTasks
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        update :restore_version do
          # Reverts content fields to a previous PaperTrail version (captured as
          # a new version itself). Workflow state is left unchanged.
          require_atomic? false
          accept []
          # How much this edit matters, asked for only when it touches a field
          # the site lists as safety-relevant (`KilnCMS.CMS.Severity`); stored on
          # the edit's version row. Optional: omitted, a safety edit is recorded
          # `:notable`. Ignored when no safety field changed.
          argument :change_severity, :atom, constraints: [one_of: [:critical, :notable, :routine]]
          # Why this edit was made (`KilnCMS.CMS.ChangeNotes`), stored on the
          # edit's version row. Optional, unless the editor asks for it.
          argument :change_note, :string,
            constraints: [max_length: KilnCMS.CMS.ChangeNotes.max_length()]

          argument :version_id, :uuid, allow_nil?: false
          # The row must still be the struct the caller holds (#2532), checked
          # FIRST. `RestoreVersion` writes from a `before_action` and judges
          # the struct: its state picks the claim and alt-text gates, its slug
          # the redirect, and a force-change equal to it is dropped. So the
          # write is filtered on the held `lock_version` (and bumps it, which
          # makes every pre-restore struct stale in turn) and on the held
          # `state`, because the workflow writes (`:publish`, `:unpublish` and
          # their scheduled twins, which fold a working copy into the text,
          # `:archive`, `:unarchive`) keep `lock_version`. A miss on either is
          # `StaleRecord`, and the trash is `Changes.RefuseTrashed`'s filter.
          # Known gap: a write that keeps both still lets a held struct pass,
          # with that write's columns stale: the computed-field refresh and
          # field conversion and `:resnapshot_media` (`custom_fields`),
          # `:set_oembed_metadata` (fetched embed data inside blocks), `:move`
          # and `:reassign_author`. None of them moves the state, slug or text.
          change optimistic_lock(:lock_version)
          change KilnCMS.CMS.Changes.StateUnchangedSinceRead
          change KilnCMS.CMS.Changes.RestoreVersion

          # A restore is a content write, so everything derived from content has
          # to move with it (#691). Declared AFTER `RestoreVersion`, which writes
          # the restored values from a `before_action` hook — hooks run in
          # registration order, so `SetSearchText` sees the reverted document and
          # not the one being replaced.
          change KilnCMS.CMS.Changes.RecordSlugRedirect
          # `next_occurrence_at` is derived from `custom_fields`, and a restore
          # can revert the schedule — so it moves with the rest of the derived
          # values rather than being left pointing at the replaced document's
          # dates (#766, and the same argument #691 made for `search_text`).
          change KilnCMS.CMS.Changes.SetNextOccurrence
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.EnqueueOEmbed
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "updated", only_when: :published}
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published}
          # Field-level localization (#1327): copy shared values between the
          # locale variants and re-fire the ones that inherit. A no-op until a
          # type opts a field in.
          change KilnCMS.I18n.Changes.EnqueueSharedFields
        end

        update :unpublish do
          require_atomic? false
          # `If-Match` / `expected_lock_version` (docs/json-api.md, "Concurrency"):
          # refused with a 412 unless the row is still the version the client
          # read. A no-op without either.
          argument :expected_lock_version, :integer
          change KilnCMS.CMS.Changes.CheckExpectedVersion
          # Over the APIs and MCP, a lost race is a conflict, not a not-found (#4030).
          change KilnCMS.CMS.Changes.ReportWriteConflict
          # No content input, and a compare-and-swap on state (#879) — see
          # `:return_to_draft`.
          accept []
          change filter(expr(^ref(:state) == :published))
          change transition_state(:draft)
          # A pending working copy becomes the draft's text (docs/working-copy.md)
          # — the author's latest words, with the text that was live kept as
          # the version `published_version_id` pointed at. BEFORE `SetSearchText`,
          # which is here only because the fold can change the text.
          change KilnCMS.CMS.Changes.FoldWorkingCopy
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.ClearPublishedVersion
          change KilnCMS.CMS.Changes.DeleteArtifacts
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "unpublished"}
          change KilnCMS.CMS.Changes.NotifySubscribersWithdrawn
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        update :unpublish_scheduled do
          # Run by the AshOban scheduler once `unpublish_at` has passed on a
          # record whose `expiry_action` is `:unpublish` — the scheduled mirror
          # of `:unpublish`, clearing the schedule so the trigger can't re-fire.
          require_atomic? false
          accept []
          # A compare-and-swap on the trigger's `where` (#2746), as on
          # `:publish_scheduled`: an archive, an unpublish, an extended
          # `unpublish_at` or a switched `expiry_action` since the worker's
          # read is a `StaleRecord`, and the job is cancelled.
          change filter(
                   expr(
                     ^ref(:state) == :published and not is_nil(^ref(:unpublish_at)) and
                       ^ref(:unpublish_at) <= now() and ^ref(:expiry_action) == :unpublish
                   )
                 )

          change transition_state(:draft)
          change set_attribute(:unpublish_at, nil)
          # Same fold as `:unpublish` (docs/working-copy.md).
          change KilnCMS.CMS.Changes.FoldWorkingCopy
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          change KilnCMS.CMS.Changes.ClearPublishedVersion
          change KilnCMS.CMS.Changes.DeleteArtifacts
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "unpublished"}
          change KilnCMS.CMS.Changes.NotifySubscribersWithdrawn
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        # The `:archive` expiry action's worker — the same embargo end,
        # landing on `:archived` instead of `:draft`.
        #
        # A separate action and a separate trigger rather than one worker
        # branching on `expiry_action`, because the branch is a *state
        # transition*: `AshStateMachine` wants each declared, and a single
        # action carrying two `transition_state` changes is not a thing. Two
        # triggers whose `where` clauses partition on `expiry_action` also mean
        # the partition is enforced in SQL, so neither worker can ever pick up a
        # record the other owns — or a `:flag` record, which belongs to neither.
        #
        # `unpublish_at` is cleared here for the reason it is above: an archived
        # record can be unarchived, and one that came back to draft still
        # carrying a past embargo end would be re-expired the minute it was
        # published again, by a deadline nobody re-set.
        update :archive_scheduled do
          require_atomic? false
          accept []
          # The same compare-and-swap as `:unpublish_scheduled` (#2746), on
          # this trigger's `where`.
          change filter(
                   expr(
                     ^ref(:state) == :published and not is_nil(^ref(:unpublish_at)) and
                       ^ref(:unpublish_at) <= now() and ^ref(:expiry_action) == :archive
                   )
                 )

          change transition_state(:archived)
          change set_attribute(:unpublish_at, nil)
          # Same fold as `:unpublish` (docs/working-copy.md).
          change KilnCMS.CMS.Changes.FoldWorkingCopy
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          # Same teardown as `:archive` on a published record — the artifacts and
          # the published version would otherwise orphan (#879 pt 3).
          change KilnCMS.CMS.Changes.ClearPublishedVersion
          change KilnCMS.CMS.Changes.DeleteArtifacts
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "unpublished"}
          change KilnCMS.CMS.Changes.NotifySubscribersWithdrawn
          # As on `:archive`: every landing on `:archived` says so.
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "archived", payload: :tombstone}
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        # A human attests this content is still correct, resetting the
        # freshness clock. Deliberately its own action rather than a field on
        # `:update`:
        #
        #   * `last_reviewed_at` is absent from `default_accept`, so no ordinary
        #     save — and no API client, and no automation — can claim a review
        #     happened. The only way to write it is to mean it.
        #   * `store_action_name?(true)` puts `:mark_reviewed` on the PaperTrail
        #     version, so "who said this was still right, and when" is answerable
        #     from history rather than inferred from a timestamp.
        #   * `CoalesceAutosaveVersions` only ever collapses `:autosave` rows, so
        #     an attestation is never merged away by a later editing run.
        #
        # `accept []`: there is no content input. Any state, not just published —
        # attesting a draft before it goes live is a reasonable thing to do, and
        # the record simply reads `:fresh` (as all unpublished content does)
        # until the publish makes the cadence bite.
        update :mark_reviewed do
          require_atomic? false
          accept []
          change set_attribute(:last_reviewed_at, &DateTime.utc_now/0)
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        update :archive do
          require_atomic? false
          # Same no-input + compare-and-swap treatment as the other transitions
          # (#879). `from: [:draft, :in_review, :published]`, so the CAS predicate
          # is "not already archived".
          accept []
          change filter(expr(^ref(:state) in [:draft, :in_review, :published]))
          change transition_state(:archived)
          # A published record's pending working copy folds into the row, as
          # on `:unpublish` (docs/working-copy.md); a no-op for every other
          # state, which cannot carry one.
          change KilnCMS.CMS.Changes.FoldWorkingCopy
          change KilnCMS.CMS.Changes.SetSearchText
          change KilnCMS.CMS.Changes.EnqueueEmbedding
          # Archiving a *published* record must tear down its published version and
          # artifacts exactly as `:unpublish` does — otherwise they orphan (no race
          # needed, #879 pt 3). Both are harmless when archiving a draft/in_review
          # record: there are no artifacts to purge, and `ClearPublishedVersion`
          # writes a nil `published_version_id` that was already nil.
          change KilnCMS.CMS.Changes.ClearPublishedVersion
          change KilnCMS.CMS.Changes.DeleteArtifacts
          # Archiving a published record removes it from delivery exactly as
          # `:unpublish` does, so it emits the same event (#914) — a
          # subscriber/CDN watching for content leaving delivery must not care
          # which editor action caused that. `only_when: :was_published`, not
          # `:published`: this action always lands on `:archived`, so a plain
          # `:published` check (the resulting state) would never fire, and
          # archiving a draft/in_review record — which was never delivered —
          # correctly stays silent.
          change {KilnCMS.CMS.Changes.NotifyWebhooks,
                  event: "unpublished", only_when: :was_published}

          change {KilnCMS.CMS.Changes.NotifySubscribersWithdrawn, only_when: :was_published}

          # …and `archived` fires from every state, as a body-less tombstone:
          # `unpublished` answers "did this leave delivery", `archived` answers
          # "did this leave the working set", and a mirror of drafts (fed by
          # `created`) needs the second as much as a publish mirror needs the
          # first.
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "archived", payload: :tombstone}

          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        # Sends archived content back to draft (the state-machine inverse of
        # :archive).
        #
        # `accept []` + `change filter` for the reasons #626 and #879 gave the
        # other four transitions — this was the fifth and never got them. A
        # workflow transition takes no content input, and without `accept []`
        # this one inherited `default_accept`: all 17 attributes, `:audience`
        # and `:blocks` among them, writable through an action that attaches no
        # `FireArtifacts`, no `NotifyWebhooks`, no `optimistic_lock` and none of
        # the `SlugAvailable`/`SeoUrls`/`ScheduleOrder` validations. It is not
        # routed on JSON:API or GraphQL, but AshAdmin renders every accepted
        # input as a form field, so unarchiving was a way to rewrite a body and
        # an audience while recording nothing.
        update :unarchive do
          require_atomic? false
          accept []
          change filter(expr(^ref(:state) == :archived))
          change transition_state(:draft)
          # Any open editorial calendar re-queries its window. NOT on
          # `:autosave`: a broadcast per debounce would wake every open grid
          # in the org every few seconds while one person types.
          change KilnCMS.CMS.Changes.BroadcastCalendar
          # The inverse of `archived`. Always lands on a draft, so this is
          # always the tombstone — see `:restore`.
          change {KilnCMS.CMS.Changes.NotifyWebhooks,
                  event: "restored", payload: :full_when_published}
        end

        # Public delivery reads (`:public_by_slug`, `:published_translations`)
        # — defined above as `public_reads`, entry-tier variants scoped by
        # `type_definition_id`.
        unquote(public_reads)

        unquote(published_read)

        # Soft-deleted ("trashed") records — the only read that bypasses
        # AshArchival's automatic `is_nil(archived_at)` filter.
        read :trashed do
          # Keyset pagination is required for the AshOban auto-purge trigger;
          # `required?: false` keeps plain `list_trashed_*` calls returning lists.
          pagination keyset?: true, required?: false
          filter expr(not is_nil(^ref(:archived_at)))
        end

        # The trash the nightly purge may delete: `:trashed` minus the records
        # a `:reference` field set to keep linked records from being deleted
        # (`on_target_delete: :restrict`, R5) still links to — the purge
        # would only be refused. Read by the `purge_trashed` trigger.
        read :purgeable do
          pagination keyset?: true, required?: false
          filter expr(not is_nil(^ref(:archived_at)))
          prepare KilnCMS.CMS.Preparations.SkipRestrictedTargets
        end

        # Bring a soft-deleted record back by clearing its archival timestamp.
        update :restore do
          accept []
          require_atomic? false
          # Exempt from `Changes.RefuseTrashed`, and its mirror image: the row
          # must still be trashed (#2332), so a second restore of a held
          # struct is refused rather than re-firing and sending `restored`
          # twice.
          change filter(expr(not is_nil(^ref(:archived_at))))
          change set_attribute(:archived_at, nil)

          # While it sat in the trash another record may have taken a
          # `unique` custom-field value (#2276): the lookup ignores trashed
          # records, so the restore re-checks.
          change KilnCMS.CMS.Changes.CheckUniqueFields

          # `next_occurrence_at` is relative to the clock (`Events.Index.anchor/1`),
          # so a value computed while the row sat in the trash (up to 30 days) is
          # stale again by the time it comes out, and the sweep and the backfill
          # are both live-only. Restore is the one moment a right value can be
          # computed (#2621). The contrast with #2533, which walks the trash: what
          # that writes (field shape, media snapshots) is source data that cannot
          # be re-derived at restore time; this is derived from the row's own
          # `custom_fields` plus the clock. `:restore_version` recomputes it too.
          change KilnCMS.CMS.Changes.SetNextOccurrence

          # Trashing is a soft delete: `:destroy` runs `DeleteArtifacts`, which
          # purges the fired artifacts AND enqueues a Meilisearch removal — but
          # it does not change `state`, so a trashed published document is still
          # `:published` underneath. Restoring it therefore puts it straight back
          # on the delivery path with no artifacts and no search entry, and
          # nothing would rebuild them until an unrelated edit re-fired it (#1025).
          #
          # `only_when: :published` because restoring a trashed *draft* has
          # nothing to rebuild — a draft never had artifacts to purge, and firing
          # one would publish an artifact for unpublished content.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published}

          # `restored`, the inverse of the `deleted` that trashing emits — not
          # `published`, which would read as a second publish of a document
          # nobody re-published. A published document is back on the delivery
          # path, so a mirror gets the body to re-ingest; a draft gets the
          # tombstone, for the reason `deleted` does.
          change {KilnCMS.CMS.Changes.NotifyWebhooks,
                  event: "restored", payload: :full_when_published}

          # A gone editor turns into a reload offer (#2529).
          change {KilnCMS.CMS.Changes.BroadcastContentLifecycle, event: :restored}
          change KilnCMS.CMS.Changes.BroadcastCalendar
        end

        # Permanent hard delete (bypasses archival), whatever the row's age:
        # "Empty trash" and *Delete permanently*. Admin only via the destroy
        # policy. The nightly purge runs `:purge_expired`.
        destroy :purge do
          require_atomic? false
          unquote(purge_changes)
        end

        # The `purge_trashed` trigger's own hard delete (#3132): `:purge`, but
        # only of a row still past the retention window. One restored and
        # trashed again after the worker read it starts a new window, so it is a
        # `StaleRecord` and AshOban cancels the job. No API routes it.
        destroy :purge_expired do
          require_atomic? false
          accept []
          change filter(unquote(purge_due))
          unquote(purge_changes)
        end

        # Internal (R5): takes a purged record out of this record's
        # `:reference` fields whose `on_target_delete` is `:clear`, written by
        # `ContentLinks.TargetDelete` as `CMS.Bookkeeping.system/0` from inside
        # the purge's transaction. The target rides in the changeset context
        # (`Changes.ClearReferenceTarget`), so no API surface can reach it, and
        # nothing routes it. An ordinary content write otherwise: versioned,
        # optimistic-locked, its edges rewritten from the new value
        # (`Changes.SyncReferenceLinks`), and a published record re-fired and
        # announced, so nothing delivered still names the purged record.
        update :clear_reference_target do
          require_atomic? false
          accept []
          # Always runs inside the purge's transaction, by design. Its
          # `after_transaction` hooks (the fire, the webhook) only insert Oban
          # jobs, which then commit or roll back with the purge.
          change set_context(%{warn_on_transaction_hooks?: false})
          change optimistic_lock(:lock_version)
          # No `Changes.GuardNewFieldValues` (#3875): this only takes items out of
          # values the row already holds, which the lock above covers.
          change KilnCMS.CMS.Changes.ClearReferenceTarget
          change KilnCMS.CMS.Changes.SetSearchText
          # Exempt from `Changes.RefuseTrashed`: a trashed referrer is cleared
          # too, so it cannot come back naming the purged record. It is not
          # re-fired or announced, though (#2332): its artifacts were purged
          # when it was trashed and its subscribers already heard `deleted`.
          # A struct check is safe here: `TargetDelete` read it inside the
          # purge's transaction.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published},
            where: [attribute_equals(:archived_at, nil)]

          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "updated", only_when: :published},
            where: [attribute_equals(:archived_at, nil)]
        end

        # Background-maintained semantic embedding, written by
        # `KilnCMS.Search.EmbeddingWorker`. Kept separate from `:update` so it
        # neither re-runs the content changes nor enqueues another embedding, and
        # it's excluded from PaperTrail (see the `paper_trail` block).
        #
        # A `nil` embedding CLEARS the vector (and `embedded_at`): the worker does
        # that when a previously indexed document is passphrase-locked (#496).
        # With `allow_nil?: false` an explicit `nil` was a `Required` error, so
        # the clear silently never happened and locked content stayed reachable
        # through document-level semantic search.
        update :set_embedding do
          require_atomic? false
          # Its argument only: `default_accept` would let a caller write content
          # past every check `:update` runs. The same on `:reindex_search_text`
          # and `:set_next_occurrence`.
          accept []
          argument :embedding, KilnCMS.Search.Vector, allow_nil?: true
          change set_attribute(:embedding, arg(:embedding))
          change set_attribute(:embedded_at, &DateTime.utc_now/0), where: present(:embedding)
          change set_attribute(:embedded_at, nil), where: absent(:embedding)
          # A vector is derived from the content, not a change to it: the
          # document's `updated_at` stays put (#1585 follow-up).
          change KilnCMS.CMS.Changes.KeepUpdatedAt
        end

        # Internal: wire `published_version_id` after publish without a new
        # PaperTrail row (see `ignore_actions` above).
        update :set_published_version_id do
          require_atomic? false
          accept [:published_version_id]
          # The publish stamped `updated_at` already. A second time, moments
          # later, gave the row a revision the publish never announced (#3951).
          change KilnCMS.CMS.Changes.KeepUpdatedAt
        end

        # Internal: restore a publication date an importer carried over (#487).
        #
        # Its own action for the same reason `:set_published_version_id` is.
        # `:publish` stamps `published_at` with `utc_now`, so a bulk importer has
        # to put the source date back afterwards — and doing that through
        # `:update` dragged the whole edit chain along: `NotifyWebhooks` and
        # `FireArtifacts` are both `only_when: :published`, and the record IS
        # published by then, so a 4,000-post import emitted 4,000 spurious
        # `updated` webhooks and re-fired every artifact a second time.
        update :backdate_published_at do
          require_atomic? false
          accept [:published_at]
        end

        # Internal: put an imported draft back into the workflow state it had on
        # the source site — `in_review` or `archived` (#487).
        #
        # The importer creates every record as a draft, and until this action it
        # left the non-published ones there, so a restored backup quietly
        # returned archived content to the editors' draft list. Not through
        # `:submit_for_review`/`:archive`: those are editorial events, and an
        # import replaying them would email every reviewer once per in-review
        # record (`NotifyWorkflowEmail`) and send a webhook per record to every
        # subscriber. The archive teardown (`ClearPublishedVersion`,
        # `DeleteArtifacts`) has nothing to act on for a record that was never
        # published, which is the only thing this is called on.
        #
        # Unlike the two actions above, it is NOT in `ignore_actions`: a state
        # change is an editorial fact, and the record's history should show it
        # arriving in that state rather than read as a draft forever.
        update :restore_imported_state do
          require_atomic? false
          accept []

          argument :state, :atom do
            allow_nil? false
            constraints one_of: [:in_review, :archived]
          end

          change filter(expr(^ref(:state) == :draft))

          change fn changeset, _context ->
            AshStateMachine.transition_state(
              changeset,
              Ash.Changeset.get_argument(changeset, :state)
            )
          end
        end

        # Internal: attribute an imported record to its original author (#950).
        #
        # `:create` carries `relate_actor(:author)`, which stamps whoever is
        # running the import — correct for authored content, wrong for migrated
        # content, where the byline belongs to whoever wrote it on the old site.
        # Its own action for the same reason the two above are: `:update` would
        # fire `NotifyWebhooks` and `FireArtifacts` for what is bookkeeping.
        #
        # The create still runs under the OPERATOR's actor, so an import can
        # never mint content a mapped author was not allowed to create; only the
        # attribution moves afterwards.
        update :reassign_author do
          require_atomic? false
          accept [:author_id]
        end

        # Internal: write resolved oEmbed metadata back onto the blocks (#489).
        #
        # Its own action rather than `:update`, for the reasons `:set_embedding`
        # is: `:update` carries `optimistic_lock`, `NotifyWebhooks` and
        # `FireArtifacts`, and is not in `ignore_actions`. Resolving one embed
        # on a published post through it would emit a spurious `updated` webhook
        # to every subscriber, re-fire every artifact, cut a history version
        # attributed to nobody, and bump `updated_at` (reordering
        # `updated_at`-sorted feeds and sitemaps) plus `lock_version` — which,
        # since the resolve is enqueued from `:autosave` too, would land while
        # an editor is typing and make their next autosave a `StaleRecord`.
        #
        # Artifacts still need re-firing so the card reaches delivery, but that
        # is the worker's decision (only when the document is published), not a
        # side effect of every metadata write.
        update :set_oembed_metadata do
          require_atomic? false
          accept [:blocks]

          # `search_text` is denormalized by a change on the editorial actions,
          # and a resolved embed's title is the only text an embed block has
          # ever contributed to it. Without this, a document whose embeds
          # resolved in the background stays unsearchable by those titles until
          # some unrelated save happens to recompute it.
          change KilnCMS.CMS.Changes.SetSearchText

          # `updated_at` still moves: Ash writes it on every update action and a
          # change cannot override that. It is bounded rather than fixed — a
          # resolve only ever runs seconds after the save that enqueued it, and
          # a resolved document never re-enqueues (`EnqueueOEmbed` requires a
          # blank title), so the bump lands on a document whose `updated_at` had
          # just moved anyway. What would have been a real problem is the
          # *version*, the *webhook* and the *lock*, and this action carries
          # none of those.
        end

        # Internal: recompute `search_text` against the fragment-expanded block
        # tree, written by `KilnCMS.Firing.Engine.fire/2` (#910).
        #
        # A `%Fragment{}` block's own `search_text/1` is always `""` — it
        # renders nothing itself — so the denormalized `search_text`
        # `Changes.SetSearchText` sets on the editorial actions never carries a
        # fragment's words: those actions see only the raw, unexpanded tree.
        # `fire/2` already builds the expanded one for the rendered surfaces;
        # this is its own action for the same reasons `:set_oembed_metadata`
        # is — no webhook, no re-fired version, no lock bump for a derived
        # column — and accepts no `:blocks`, since this never touches the
        # document's own stored content, only the search text summarizing it.
        update :reindex_search_text do
          require_atomic? false
          accept []
          argument :search_text, :string, allow_nil?: false
          # Optional so a caller that predates it still reindexes; the
          # trigger then falls back to the unweighted vector.
          argument :search_weighted, {:array, :string},
            constraints: [nil_items?: true, items: [allow_empty?: true, trim?: false]]

          change set_attribute(:search_text, arg(:search_text))
          change set_attribute(:search_weighted, arg(:search_weighted))
          # Re-indexing is not editing: a sweep that recomputes every published
          # document's text (a `searchable` flag flipped) must not restamp
          # them all as updated now (`Changes.KeepUpdatedAt`).
          change KilnCMS.CMS.Changes.KeepUpdatedAt
        end

        # Internal: field-level localization's copy of a document's `:shared`
        # values from its default-locale variant into this one (#1327), written
        # by `KilnCMS.I18n.SharedFields` as the `:localization` system actor.
        #
        # Unlike the bookkeeping actions above this one changes content, so it
        # keeps what a content change carries: it writes a version (the sync
        # delta API reports the variant as an upsert), takes the optimistic
        # lock (a copy racing an editor's save fails and the job retries on
        # the fresh row), recomputes `search_text`, re-fires a published row
        # and sends its `updated` webhook. What it does not take is input: the
        # values ride in the changeset context (`Changes.ApplySharedFields`),
        # so no API surface can reach it, and nothing routes it.
        update :sync_shared_fields do
          require_atomic? false
          accept []
          change optimistic_lock(:lock_version)
          change KilnCMS.I18n.Changes.ApplySharedFields
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          change KilnCMS.CMS.Changes.SetSearchText
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published}
          change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "updated", only_when: :published}
        end

        # Internal: re-derive the computed custom fields on a date the caller
        # pins in the changeset context (`:computed_today`), written by
        # `KilnCMS.CMS.Computed.DailyRefresh` as the `:computed_fields` system
        # actor once per site day, for the published records of a type with a
        # `today()` formula.
        #
        # Its own action for the reasons `:set_next_occurrence` is — it runs on
        # a SCHEDULE over rows nobody touched — so no `lock_version` bump (an
        # open editor's next save must not become a `StaleRecord` because the
        # date changed), no `updated` webhook to every subscriber per record
        # per day, and `updated_at` stays put (`Changes.KeepUpdatedAt`): a
        # countdown moving is not someone editing the document.
        #
        # It IS versioned, unlike that one: the value it writes is delivered
        # content (`custom_fields` on every API surface), and the sync delta API
        # learns what changed from version rows — a versionless write would
        # leave every mirror holding yesterday's countdown.
        #
        # Instead of the optimistic lock, a compare-and-swap on the
        # `lock_version` the refresh READ: the map it writes is built from that
        # read, so an editor's save landing in between must win, not be
        # overwritten with the values it replaced. The editor's save derived
        # today's value itself; the refresh just loses (`StaleRecord`).
        update :refresh_computed do
          require_atomic? false
          accept []
          change KilnCMS.CMS.Changes.UnchangedSinceRead
          # The hidden custom fields' stored values go back under the record
          # this write is built on (#2281). BEFORE the change that reads them.
          change KilnCMS.CMS.Changes.RestoreHiddenFields
          change KilnCMS.CMS.Changes.ApplyCustomFields
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          change KilnCMS.CMS.Changes.KeepUpdatedAt
          # The fire carries the pinned date (`Changes.FireArtifacts`), so the
          # artifact derives exactly what this write stored.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published}
        end

        # Internal: re-take every stored `:media` custom-field snapshot from
        # the current library item (`KilnCMS.Media.Snapshot`), written by
        # `mix kiln.media.resnapshot` as the `:media` system actor — a record
        # saved before the snapshot grew dimensions and variants, or before its
        # item's variants were derived, gets them without an editor re-saving.
        #
        # Shaped like `:refresh_computed`, for the same reasons: a bulk pass
        # over rows nobody touched keeps `updated_at` and `lock_version`, sends
        # no webhook, and loses to an editor's save in between
        # (`UnchangedSinceRead`). Versioned, because what it writes is
        # delivered (`custom_fields` on every API surface) and the sync delta
        # API reads changes from version rows. A published record re-fires.
        # A trashed row is written too, and not fired. Its version row is
        # harmless: the sync API classifies a changed document by its current
        # row, so a trashed one is at most a tombstone (`KilnCMS.Firing.Sync`).
        update :resnapshot_media do
          require_atomic? false
          accept []
          change KilnCMS.CMS.Changes.UnchangedSinceRead
          change {KilnCMS.CMS.Changes.ApplyCustomFields, resnapshot: :media}
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          change KilnCMS.CMS.Changes.KeepUpdatedAt
          # Exempt from `Changes.RefuseTrashed` (#2533): a contract step must
          # reach trashed rows too. Fired only when the row the write returned
          # is out of the trash, not judged on the struct: a restore between
          # the read and this write bumps no `lock_version`.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published, skip_trashed: true}
        end

        # Internal: move a JSON-in-text value into a `:group` field (written by
        # `mix kiln.fields.convert` as the `:field_conversion` system actor,
        # `KilnCMS.CMS.FieldConversion`). The parsed rows ride in the changeset
        # context, not as input, and go through the same coercion an editor's
        # save of the group runs; every other key is left as stored, the
        # source field included (expand/migrate/contract).
        #
        # Shaped like `:resnapshot_media`: a backfill over rows nobody touched
        # keeps `updated_at` and `lock_version`, sends no webhook, and loses to
        # an editor's save in between. Versioned, because the group is
        # delivered content and the sync delta API reads version rows. A
        # published record re-fires; a trashed one is written and not fired,
        # as on `:resnapshot_media`. A live record's pending working copy gets
        # the same conversion of its own held value, or publishing the copy
        # would put back a map without the group.
        update :convert_custom_field do
          require_atomic? false
          accept []
          change KilnCMS.CMS.Changes.UnchangedSinceRead
          change {KilnCMS.CMS.Changes.ApplyCustomFields, convert: true}
          change KilnCMS.CMS.Changes.GuardNewFieldValues
          change KilnCMS.CMS.Changes.KeepUpdatedAt
          # Exempt from `Changes.RefuseTrashed` (#2533): a contract step must
          # reach trashed rows too. Fired only when the row the write returned
          # is out of the trash, not judged on the struct: a restore between
          # the read and this write bumps no `lock_version`.
          change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published, skip_trashed: true}
        end

        # Internal: advance the materialized "what's on" sort key once an
        # occurrence has gone by (#766), written by `KilnCMS.Events.Sweep`.
        #
        # Its own action for the reasons `:set_embedding` and
        # `:set_oembed_metadata` are, and more sharply: this one fires on a
        # SCHEDULE, over rows nobody touched. Through `:update` a nightly sweep
        # of a venue's back catalogue would cut a history version per event
        # attributed to nobody, emit an `updated` webhook per event to every
        # subscriber, re-fire every artifact, and bump `lock_version` — turning
        # an open editor's next save into a `StaleRecord` because a gig finished.
        #
        # Excluded from PaperTrail (see `ignore_actions`), and nothing is busted:
        # the delivery index is not response-cached, and its `cache-control`
        # window is shorter than the sweep's period.
        update :set_next_occurrence do
          require_atomic? false
          accept []
          # Nullable on purpose — an event whose series has ended advances to
          # "nothing coming up", and that is a write of `nil`, not a skip.
          argument :next_occurrence_at, :utc_datetime_usec, allow_nil?: true
          change set_attribute(:next_occurrence_at, arg(:next_occurrence_at))
        end
      end

      # `word_count`, `path`, `effective_seo_*`, `related_links`, `block_ids`
      # have no `expression/2` (computed in Elixir, not SQL) and are declared
      # `sortable? false` for it — but Ash's own sort-field resolution only
      # honors that flag across a relationship, not for a local sort, so
      # `sort=word_count` would otherwise crash instead of being rejected
      # like `filter[word_count]=...` already is. Applies to every read
      # action (`:read`, `:published`, `:trashed`, ...), not just the
      # primary one — see the preparation module.
      preparations do
        prepare KilnCMS.CMS.Preparations.RejectUnsortableCalculations

        # Under a preview grant (#1887), the record it names comes back as its
        # working copy. Ahead of the masking below, so the snapshots it masks
        # are the ones the copy holds.
        prepare KilnCMS.CMS.Preparations.PreviewWorkingCopy

        # A `:reference` snapshot names its target's id, slug and title as
        # they were when this record was saved, a draft's included: leave out
        # the ones the actor could not read directly. Read-side only; the
        # stored value is untouched, and editors read it whole.
        prepare KilnCMS.CMS.Preparations.MaskUnreadableReferences

        # A private custom field (#2044) is for the site's editors and admins:
        # leave its value out for every other reader. Same skips as above.
        prepare KilnCMS.CMS.Preparations.MaskPrivateFields

        # Formatted text is printed as HTML: what an API or a reader is given
        # is what a save would store, also where a row is older than that rule.
        prepare KilnCMS.CMS.Preparations.CleanFormattedText
      end

      # Invalidate the public delivery cache whenever published content changes
      # (applies to every create/update/destroy action; no-ops for draft-only
      # writes — see the change module).
      changes do
        # A trashed row takes no update (#2332): every update action gets a
        # row filter `is_nil(archived_at)`, so a struct loaded before someone
        # trashed the record can no longer write into it (an autosave, a
        # *Publish changes* that re-fires and announces `updated` after
        # `deleted`). `:restore`, `:clear_reference_target` and the two
        # contract-step backfills (`:convert_custom_field`,
        # `:resnapshot_media`) are exempt; see the change module.
        change KilnCMS.CMS.Changes.RefuseTrashed, on: [:update]

        change KilnCMS.CMS.Changes.BustContentCache, on: [:create, :update, :destroy]

        # Per-field write scoping for editors (granular RBAC #332, slice 3):
        # when the editor's effective `field_grants` names this type, changing
        # an attribute outside the grant rejects the write. One generic change
        # on every update action — transitions carry no content attributes and
        # pass untouched; admins are exempt (see the change module).
        change KilnCMS.CMS.Changes.EnforceFieldGrants, on: [:update]

        # Per-custom-field grants and read restrictions (#2281). Global
        # changes run AFTER an action's own, so this judges the coerced map
        # `ApplyCustomFields` wrote, against the keys the editor supplied. On
        # create too: a hidden key cannot be written, nor one outside a
        # per-key grant. (`RestoreHiddenFields` is the action-level change
        # that runs BEFORE `ApplyCustomFields` and `PromoteWorkingCopy`.)
        change KilnCMS.CMS.Changes.EnforceCustomFieldGrants, on: [:create, :update]

        # A proposed publish date (#1812) is answered by a real one: setting
        # `scheduled_at`, or publishing, clears the proposal.
        change KilnCMS.CMS.Changes.ClearProposedPublishAt, on: [:update]

        # A `path_alias` written by anyone but `Changes.DeriveAlias` is a
        # person's (#1890): every action that writes one records it, so an
        # alias set through the working copy, a restore or an import is never
        # later mistaken for a derived one and rewritten by a move.
        change KilnCMS.CMS.Changes.TrackAliasDerivation, on: [:create, :update]

        # An entry's type is its parent's and its children's (#4028): a change
        # of type is refused while it has either, and a move reads both types
        # again under a lock. Locks rows, so its hooks come after
        # `GuardNewFieldValues`'. Nothing to do on a compiled type.
        change KilnCMS.CMS.Changes.HoldEntryType, on: [:create, :update]

        # Block field policies (#51): `editable_by` on a `Kiln.Block` field was
        # enforced only by the editor filtering the fields it renders, so the
        # write API / MCP / GraphQL could set an admin-only field as an editor.
        # Checks the cast block tree in a before_action hook; admins exempt.
        change KilnCMS.CMS.Changes.EnforceBlockFieldPolicy, on: [:create, :update]

        # A fragment block's `ref` had no write-time check (#911 follow-up to
        # #479): a dangling target saved cleanly, and the target read ran
        # `authorize?: false` even though the picker offering it is
        # actor-scoped. Resolves each fragment's target under the ACTING
        # actor's own read policy; admins/system writes exempt (see the
        # change module).
        change KilnCMS.CMS.Changes.ValidateFragmentReferences, on: [:create, :update]

        # Reference edges (#1594): every live `:reference` custom field value
        # also has a `ContentLink` row, so "what links here" is a lookup. Runs
        # on every write and reconciles only when the stored map moved; the
        # working copy's held fields are not live and write no edge.
        change KilnCMS.CMS.Changes.SyncReferenceLinks, on: [:create, :update, :destroy]

        # Tamper-evident history (#356): with `audit_anchor_every_write` on,
        # extend the signed anchor chain after every versioned write, closing
        # the between-publish window. Off by default and skipped for publishes
        # (RecordPublishedVersion anchors those) — see the change module.
        change KilnCMS.CMS.Changes.AnchorVersion, on: [:create, :update, :destroy]

        # Mandatory change severity: a published edit that touches a field the
        # site lists as safety-relevant carries a severity on its version row
        # (`KilnCMS.CMS.Severity`). LAST among the changes, so it sees what the
        # others wrote — `PromoteWorkingCopy`'s promoted values included — and
        # decides in a `before_action` hook, after `RestoreVersion`'s fold.
        # Why the edit was made (`KilnCMS.CMS.ChangeNotes`), onto the same
        # version row. BEFORE `RecordChangeSeverity`, whose hook merges into
        # the paper-trail metadata this writes.
        change KilnCMS.CMS.Changes.RecordChangeNote, on: [:update]

        change KilnCMS.CMS.Changes.RecordChangeSeverity, on: [:update]

        # The block event log (D14): what this write did to the document's
        # live `blocks`, appended in its transaction. Global, not per action:
        # `blocks` is also written from `before_action` hooks and by actions
        # that accept no content. After every change that can touch `blocks`,
        # so its hook reads the stored row last; no hook at all for a type the
        # log does not record. See the change module.
        change KilnCMS.CMS.Changes.RecordBlockEvents, on: [:create, :update]

        # What a read restriction hides from an editor (#2281) is left out of
        # the record a write RETURNS too (JSON:API, GraphQL, MCP and the
        # console all serialize it). After the commit, and registered last, so
        # no other hook, version or notification sees the masked record.
        change KilnCMS.CMS.Changes.MaskHiddenFields, on: [:create, :update]
      end

      validations do
        # Where a document may sit: under a parent of its own type in its own
        # org, within `ContentTree.max_depth/0` counting the subtree it carries,
        # never inside its own subtree. Only on writes that actually change
        # `parent_id` — an unconditional depth check freezes a too-deep row,
        # because outdenting it is itself a write.
        validate {KilnCMS.CMS.Validations.ContentPlacement, []}, on: [:create, :update]

        # A content slug is a URL component by definition (#1062). Same charset
        # as taxonomy (#1044): lowercase letters, digits, and single hyphens
        # between them. `DeriveSlug` already produces conforming values for the
        # generated path; this catches explicit slugs from the editor, JSON:API,
        # and importers that would otherwise persist `a/b` as a live path.
        validate match(:slug, ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/) do
          # Only when the slug is being written. Without this, `Match` reads the
          # attribute's *current* value on every update, so a row stored before
          # this rule existed could no longer be edited at all — renaming a
          # title, or changing blocks, would fail on a slug field nobody touched,
          # and the only way out would be to change a live public URL. Declining
          # to migrate legacy rows and then freezing them is the worst of both.
          where changing(:slug)
          message "must be lowercase letters, digits and single hyphens between them"
        end

        # A record in a state a newer release wrote (#3508) is not written by
        # this one. Each authoring write decides between "a draft, write the
        # row" and "live, write the working copy" by asking whether the state
        # is `:published`, and an unknown state would take the draft path on a
        # record that may be live to the release that knows it. Trashing,
        # restoring and purging it are refused for the same reason.
        #
        # Every update and destroy is refused but the ones named in
        # `Content.unknown_state_writes/0`, so an action added later is
        # refused until someone decides otherwise.
        validate KilnCMS.CMS.Validations.KnownState do
          on [:update, :destroy]
          where negate(action_is(KilnCMS.CMS.Content.unknown_state_writes()))
        end
      end

      policies do
        # The AshOban scheduler publishes scheduled content as a trusted job.
        bypass AshOban.Checks.AshObanInteraction do
          authorize_if always()
        end

        # API keys default to **read-only** access (headless/third-party
        # delivery): a `:read` key can never mutate content, even one minted on
        # an editor/admin account. A `:read_write` key (LLM/automation authoring
        # via `/mcp` — docs/mcp.md) falls through to the owning user's role
        # policies below instead. Both run before the admin bypass so they
        # aren't short-circuited. Defense-in-depth: the JSON:API/GraphQL
        # delivery surface exposes only reads regardless (D7).
        policy action_type([:create, :update]) do
          # The `:draft_write` scope (#2273): the one key that is neither
          # read-only nor `:read_write`. A SEPARATE policy, ABOVE the admin
          # bypass, so it holds whatever role the key owner has at request time
          # — promoting the owner after the key was minted widens nothing. It
          # forbids everything but the allowlist in `Checks.DraftWriteKey`
          # (create; update/autosave of the owner's own `:draft` rows), and
          # `ApiKeyWithoutWriteAccess` below is left alone: it still matches
          # this key, so the allowlisted case is authorized HERE and skips it.
          forbid_if {KilnCMS.Accounts.Checks.DraftWriteKey, mode: :outside_allowlist}
          authorize_if {KilnCMS.Accounts.Checks.DraftWriteKey, mode: :any}
          forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
          authorize_if always()
        end

        # Hard delete is never available to any API key, whatever its
        # scope or the owning user's role — an automation credential has no
        # business permanently destroying content (the write API doesn't route
        # it either). Reversible removals (soft-delete/unpublish/archive) remain.
        # `:purge_expired` and `:sweep_untitled` are the nightly triggers' own
        # actions (#3132): no key runs those either.
        policy action([:purge, :purge_expired, :sweep_untitled]) do
          forbid_if AshAuthentication.Checks.UsingApiKey
          authorize_if always()
        end

        # Soft-delete (`:destroy`, AshArchival — reversible via restore) follows
        # the write scope like create/update (#330): a read-only key can never
        # delete; a `:read_write` key falls through to the owning user's role
        # (admin-only, per the destroy policy below), same model as `/mcp`.
        policy action(:destroy) do
          forbid_if {KilnCMS.Accounts.Checks.DraftWriteKey, mode: :any}
          forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
          authorize_if always()
        end

        # Admins may do anything.
        bypass KilnCMS.CMS.Checks.OrgAdmin do
          authorize_if always()
        end

        # Read access combines the publishing workflow with the consumer-facing
        # audience (KilnCMS.CMS.Audiences) — the *read* axis, separate from the
        # editorial role:
        #   • editors (and admins, via the bypass above) see every record;
        #   • `:public` published content stays world-readable (anonymous
        #     headless delivery / public site);
        #   • audience-restricted published content is visible only to a
        #     signed-in reader who belongs to that audience.
        # Drafts/in-review/archived remain editors-only. The audience grant
        # resolves PER-ORG through `Checks.InAudience` (#337 Phase 2): reading it
        # off the global `User.audiences` column made a membership bought on one
        # site widen access on every other, since memberships are org-scoped while
        # that column is not. An anonymous caller resolves to `[]` and is simply
        # not authorized by that grant, rather than erroring.
        # Granular RBAC read axis (#332): the editors-see-everything grant is
        # scoped by the editor's effective `readable_types` — empty means all
        # (the default). A restricted editor reading an out-of-scope type falls
        # through to the published/audience filters below, i.e. reads it like
        # any signed-in consumer.
        #
        # A verified preview token (#1887) adds the one record it names, on the
        # primary read only (`Checks.PreviewGrant`): what an editor with draft
        # visibility chose to share, readable by a headless front end through
        # the same JSON:API reads it uses for published content.
        policy action_type(:read) do
          authorize_if KilnCMS.CMS.Checks.ReadableContentType
          authorize_if expr(^ref(:state) == :published and ^ref(:audience) == :public)
          authorize_if KilnCMS.CMS.Checks.InAudience
          authorize_if KilnCMS.CMS.Checks.PreviewGrant

          # A `:draft_write` key (#2273) also reads the drafts it authored, so a
          # PATCH can load its row. Nothing else unpublished, no one else's.
          authorize_if KilnCMS.Accounts.Checks.DraftWriteOwnDrafts
        end

        # Passphrase-locked content (#496) is invisible to every authorized
        # read. A SEPARATE policy block, because Ash ANDs policies and ORs the
        # checks within one: folding this into the block above would have made
        # the lock an alternative grant, so an `InAudience` reader would have
        # read a locked document without the passphrase. The issue asks for the
        # opposite — a lock applies "regardless of audience".
        #
        # This one block is what keeps locked content out of the sitemap, the
        # feeds, `llms.txt`, the calendar, ActivityPub, keyword/semantic search
        # and related-content. Every one of those reads actorless with
        # `authorize?: true`, so none of them needs (or gets) its own filter —
        # and a surface added later inherits the exclusion instead of having to
        # remember it.
        #
        # Delivery is the deliberate exception: `:public_by_slug` and friends run
        # `authorize?: false`, so their own filters carry the unlock grant.
        # Editors still see everything through `ReadableContentType` (and admins
        # through the bypass above); a *restricted* editor reading an
        # out-of-scope type reads it as a consumer does, which here means they
        # need the passphrase too. A preview token passes the lock as well: it
        # shares the minter's own view of the record, and `GET /preview/:token`
        # has always shown a locked draft.
        policy action_type(:read) do
          authorize_if KilnCMS.CMS.Checks.ReadableContentType
          authorize_if expr(is_nil(^ref(:access_password_hash)))
          authorize_if KilnCMS.CMS.Checks.PreviewGrant
        end

        # Authoring and workflow transitions are reserved for editors (and admins
        # via the bypass above). Every state-machine action is an update action.
        # Granular RBAC (#332): an editor may author only the content types in
        # their `editable_types` scope — empty means all (the default), so
        # unrestricted editors are unchanged.
        policy action_type([:create, :update]) do
          authorize_if KilnCMS.CMS.Checks.EditableContentType

          # A `:draft_write` key (#2273) authors drafts regardless of its
          # owner's tier (the owner is a viewer-tier service account). The
          # allowlist and its row conditions live in `Checks.DraftWriteKey`;
          # the forbid above, not this grant, is what bounds the key.
          authorize_if {KilnCMS.Accounts.Checks.DraftWriteKey, mode: :within_allowlist}

          # The internal, system-only update actions (#1402). Admitted HERE
          # rather than through a `bypass action(...)` at the top of the stack,
          # because a bypass would also skip every policy declared below it —
          # including ones a later PR adds, which is the whole thing the system
          # actor is supposed to stop happening. `forbid_unless` narrows this
          # policy's remaining grant to exactly the actions below before
          # offering it, so nothing else on the resource is affected: for a
          # person the first clause has already decided, and for a system actor
          # every other action forbids here.
          #
          #   * `:reindex_search_text` — recomputes the denormalized
          #     `search_text` from the fragment-expanded block tree
          #     (`KilnCMS.Firing.Engine.fire/2`).
          #   * `:set_embedding` — writes the document-level search vector
          #     (`KilnCMS.Search.EmbeddingWorker`).
          #   * `:set_published_version_id` — points the record at the
          #     version its publish just wrote, or clears it on unpublish
          #     (`Changes.RecordPublishedVersion` / `ClearPublishedVersion`,
          #     as `KilnCMS.CMS.Bookkeeping.system/0`, #1659).
          #   * `:refresh_computed` — re-derives computed custom fields on the
          #     site's new day (`KilnCMS.CMS.Computed.DailyRefresh`).
          #   * `:sync_shared_fields` — copies the default-locale variant's
          #     `:shared` field values into this variant (#1327,
          #     `KilnCMS.I18n.SharedFields`). The one content write here, and
          #     versioned like one: the values it writes are ones a person
          #     already published on the source variant.
          #   * `:clear_reference_target` — takes a purged record out of the
          #     `:reference` fields set to clear on delete (R5,
          #     `ContentLinks.TargetDelete`), as `CMS.Bookkeeping.system/0`.
          #     A content write, versioned and locked like the one above.
          #   * `:resnapshot_media` — re-takes stored `:media` snapshots from
          #     the current library item (`mix kiln.media.resnapshot`), as the
          #     `:media` pipeline actor.
          #   * `:convert_custom_field` — moves a JSON-in-text value into a
          #     `:group` field (`mix kiln.fields.convert`), as the
          #     `:field_conversion` actor.
          #
          # None accepts a content field, only the value it stores where it
          # takes one at all, and none has a caller that is a person. Keep the
          # list that way: an action anyone else calls does not belong in it.
          # Each is admitted to the one subsystem that calls it (#1747).
          forbid_unless action([
                          :clear_reference_target,
                          :convert_custom_field,
                          :refresh_computed,
                          :reindex_search_text,
                          :resnapshot_media,
                          :set_embedding,
                          :set_published_version_id,
                          :sync_shared_fields
                        ])

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :computed_fields, action: :refresh_computed}

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :firing, action: :reindex_search_text}

          authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media, action: :resnapshot_media}

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :field_conversion, action: :convert_custom_field}

          authorize_if {KilnCMS.Checks.SystemActor, subsystem: :search, action: :set_embedding}

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :cms_bookkeeping, action: :set_published_version_id}

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :localization, action: :sync_shared_fields}

          authorize_if {KilnCMS.Checks.SystemActor,
                        subsystem: :cms_bookkeeping, action: :clear_reference_target}
        end

        # The derived columns are the system's to write. The policy above admits
        # an editor to every update action, so these say no to one here. It only
        # narrows: who else may call them is still decided above. The occurrence
        # index has no actor (`KilnCMS.Events.Index` runs `authorize?: false`).
        policy action([:reindex_search_text, :set_embedding, :set_next_occurrence]) do
          forbid_if KilnCMS.CMS.Checks.EditableContentType
          authorize_if always()
        end

        # Publishing is an admin approval step — editors submit for review
        # instead — unless the site lets editors publish
        # (`SiteEditorialSettings.editors_can_publish`, asked at `/setup`). The
        # `action_type([:create, :update])` policy above still applies, so an
        # editor scoped to some content types can publish only those.
        #
        # Taking content down is the same approval step as putting it up
        # (#2134): unpublish and archive (from any state — archiving a draft
        # also takes it out of an admin's review queue), and their scheduled
        # twins, which only the AshOban scheduler runs, through the bypass.
        # `:unarchive` lands on draft — nothing goes online or offline — so it
        # stays with the editor-level policy above, as does `:publish_changes`
        # (docs/working-copy.md).
        policy action([
                 :publish,
                 :publish_scheduled,
                 :unpublish,
                 :unpublish_scheduled,
                 :archive,
                 :archive_scheduled
               ]) do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
          authorize_if KilnCMS.CMS.Checks.EditorMayPublish
        end

        # A publish date IS a publish: the AshOban scheduler publishes whatever
        # `scheduled_at` names through the bypass above, with nobody checked
        # at go-live. So setting, moving or clearing it takes the same
        # permission as Publish — otherwise "an admin approves everything"
        # would be one date field away from meaning nothing. (Releases close
        # the same hole on `ContentRelease.:schedule`.)
        policy changing_attributes([:scheduled_at]) do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
          authorize_if KilnCMS.CMS.Checks.EditorMayPublish
        end

        # An unpublish date on a live record IS an unpublish, for the same
        # reason (#2134): the scheduler retires whatever `unpublish_at` names,
        # through the bypass, and `expiry_action` says whether that retirement
        # unpublishes, archives or only flags. Only while the record is
        # published or already scheduled to publish (`Checks.LiveOrScheduled`):
        # a date on a scheduled draft would take it down after the scheduled
        # publish with nobody approving it. On an unscheduled draft, or a
        # create, the date does nothing until a publisher publishes (or
        # schedules) the whole record.
        #
        # Two policies, not one: `changing_attributes([a, b])` matches only
        # when BOTH change, so a combined list would let either change alone
        # through — and must never be folded into the `scheduled_at` policy
        # above for the same reason.
        policy [changing_attributes([:unpublish_at]), KilnCMS.CMS.Checks.LiveOrScheduled] do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
          authorize_if KilnCMS.CMS.Checks.EditorMayPublish
        end

        policy [changing_attributes([:expiry_action]), KilnCMS.CMS.Checks.LiveOrScheduled] do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
          authorize_if KilnCMS.CMS.Checks.EditorMayPublish
        end

        # Sending reviewed content back to the author is admin-only.
        policy action(:return_to_draft) do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
        end

        # Hard deletes are admin-only.
        policy action_type(:destroy) do
          forbid_if always()
        end

        # Trash browsing and restore are admin-only too (mirrors delete).
        #
        # The editor inspector's "Restore from Trash" link (#2336) asks
        # `ContentTypes.can_restore?` on its own, inside the Trash section that
        # `may_trash?` (the destroy policy above) gates. Both are admin-only
        # today, so no actor may trash but not restore. If these two policies
        # ever split, add that actor's test to `move_to_trash_test.exs` (#3583).
        policy action([:trashed, :restore]) do
          forbid_if always()
        end
      end

      # Who may SEE the three provenance fields (#2273); see ADR 0012. The
      # catch-all below is what keeps every other field exactly as the resource
      # policies above decide it: Ash requires a field policy for ALL fields once
      # one exists, and `authorize_if always()` on `:*` adds no restriction.
      # A forbidden field is `%Ash.ForbiddenField{}` in an actor-scoped result:
      # JSON:API omits it; GraphQL returns null plus a `forbidden_field` error
      # entry for that field only, the rest of the read intact. A filter or sort
      # on it sees `nil`, so it is no oracle. Reads with `authorize?: false`
      # (webhooks, the preview endpoint, sync, fired artifacts, search indexing)
      # are not subject to field policies and never serialize these fields:
      # their serializers name their fields.
      field_policies do
        field_policy [:created_via_key_id, :created_via_key_name, :on_behalf_of] do
          # Editor and admin tiers, by the same editorial-read notion that lets
          # them see unpublished content (an out-of-scope editor does not).
          authorize_if KilnCMS.CMS.Checks.ReadableContentType
          # A `:draft_write` key sees the provenance of its own drafts, not of
          # another key's (even one on the same owner).
          authorize_if KilnCMS.Accounts.Checks.DraftWriteOwnProvenance
        end

        field_policy :* do
          authorize_if always()
        end
      end

      attributes do
        uuid_primary_key :id

        # The owning organization (epic #336 — Ash `:attribute` multitenancy).
        # Set automatically: Ash force-changes it from the tenant on a
        # tenant-scoped create, and this `default` stamps the default org on a
        # tenant-less create (`global?: true`), so existing single-tenant writes
        # keep working. Never accepted from API input (`writable?: false` and
        # absent from `default_accept`) — it's the sole cross-site boundary.
        attribute :org_id, :uuid do
          allow_nil? false
          default &KilnCMS.Accounts.default_org_id/0
          writable? false
          public? false
        end

        attribute :title, :string,
          allow_nil?: false,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.line()]

        attribute :slug, :string,
          allow_nil?: false,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.identifier()]

        unquote(excerpt_attribute)

        # Typed polymorphic block tree (Kiln v2 — decision D11). `BlockUnion`'s
        # cast is legacy-tolerant: legacy stored rows convert lazily on read and
        # legacy params still cast, so this flip needs no data migration. Rich-text
        # HTML / media URLs are sanitized inside the cast (`TypedBlocks.sanitize_attrs/1`),
        # the one write-path sanitizer — there is no separate save-time change.
        # Not `public?` — the auto JSON:API/GraphQL surface can't render a union of
        # embedded resources cleanly, and the v2 API surface is the *fired*
        # artifacts (`KilnCMS.Firing.Engine.read/3`), not the raw editable tree.
        # Still accepted on create/update (see `accept`) and read internally by the
        # editor/firing/delivery.
        attribute :blocks, {:array, KilnCMS.CMS.BlockUnion} do
          default []
          public? false
        end

        attribute :seo_title, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.line()]

        attribute :seo_description, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.paragraph()]

        # Comma-separated keyphrases; the first is the focus keyphrase and
        # drives slug auto-derivation (Yoast-style: slug = focus keyphrase).
        attribute :seo_keywords, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.line()]

        # Optional multi-segment path alias (#485): when set, the record's
        # canonical public URL (`/products/shoes/size/42`) — the flat
        # `/<prefix>/<slug>` URL 301s to it. The slug stays the single-segment
        # internal handle. Validated by `Validations.PathAliasValid`.
        attribute :path_alias, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.url()]

        # Whether Kiln derived `path_alias` from the type's alias pattern
        # (`true`) or a person wrote it (`false`), recorded at write time
        # (#1890) instead of inferred by re-deriving and comparing. `nil` on a
        # row saved before 1.7, or with no alias: unknown, and a regeneration
        # falls back to the inference (`KilnCMS.CMS.Slugs.underived?/2`).
        # Written only by `Changes.DeriveAlias` and
        # `Changes.TrackAliasDerivation`; no action accepts it.
        attribute :path_alias_derived, :boolean

        # Provenance of a draft a headless service created with a
        # `:draft_write` API key (#2273). Plain values, deliberately NOT a
        # foreign key to `api_keys`: the record of how a draft arrived outlives
        # the key being revoked, expired or deleted. Stamped only by
        # `Changes.StampDraftWriteProvenance` (no action accepts them). Never
        # read by a policy.
        #
        # Public so JSON:API and GraphQL can carry them, but ONLY through the
        # field policies below: `on_behalf_of` is whatever opaque string the
        # service sent, possibly an end-user identifier, and a published
        # document is world-readable. An actor the policy refuses gets the field
        # omitted (JSON:API) or null (GraphQL), never an error.
        attribute :created_via_key_id, :uuid, public?: true

        attribute :created_via_key_name, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.line()]

        attribute :on_behalf_of, :string,
          public?: true,
          constraints: [max_length: KilnCMS.CMS.Changes.StampDraftWriteProvenance.max_length()]

        # og:image URL and rel=canonical for SEO/social.
        attribute :seo_image, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.url()]

        attribute :canonical_url, :string,
          public?: true,
          constraints: [max_length: KilnCMS.Limits.url()]

        # Robots directives for this document (#2256). Document-level and shared
        # across locales; a copy and a translation inherit them from the source.
        # Rendered as `<meta name="robots">` / `x-robots-tag` and used to leave the
        # document out of discovery surfaces — delivery (APIs, sync) is unaffected.
        attribute :noindex, :boolean,
          default: false,
          allow_nil?: false,
          public?: true

        attribute :nofollow, :boolean,
          default: false,
          allow_nil?: false,
          public?: true

        attribute :locale, :string,
          default: "en",
          public?: true,
          constraints: [max_length: KilnCMS.Limits.identifier()]

        # Consumer-facing access tier (KilnCMS.CMS.Audiences). `:public` (the
        # default) keeps a published record world-readable; any other audience
        # restricts published reads to signed-in users who belong to it (see the
        # read policy). Public on the API so headless clients can label gated
        # content — the policy, not field hiding, is the access boundary.
        #
        # A `KnownAtom` (#3508): an audience this release doesn't know (a newer
        # release's, or one since taken out of `config :kiln_cms, :audiences`)
        # loads, is never `:public`, and is in no reader's audiences
        # (`KilnCMS.Accounts.Scoping.audiences/2`), so staff alone read the
        # record.
        attribute :audience, KilnCMS.Types.KnownAtom do
          constraints one_of: KilnCMS.CMS.Audiences.all()
          default :public
          allow_nil? false
          public? true
        end

        # Shared-passphrase lock for PUBLISHED content (#496). Independent of
        # `audience` and composed by AND: a locked record inside a gated
        # audience needs both. `nil` (the default) means unlocked, which is
        # what every existing row is.
        #
        # Never public on any API and never in a delivery projection — the only
        # reads that select it are the unlock endpoints, which need it to verify
        # a submitted passphrase. See `KilnCMS.CMS.ContentPassword` for why the
        # fingerprint exists alongside it.
        attribute :access_password_hash, :string do
          public? false
          sensitive? true
        end

        # `sha256(access_password_hash)` — what an unlock grant names. Kept as a
        # stored column rather than computed per request so the delivery read
        # can match it **in the filter**: that makes passphrase rotation
        # invalidate every outstanding grant structurally, instead of relying on
        # a controller check.
        attribute :password_fingerprint, :string do
          public? false
        end

        # Admin-UI-defined custom fields (decision D4 — schema stays compile-time,
        # but *fields* are data-driven). Values are keyed by `FieldDefinition.name`
        # and coerced/validated against the registry on write by
        # `Changes.ApplyCustomFields`. Public so headless clients get the extra
        # fields; the editor renders one input per definition.
        attribute :custom_fields, :map do
          default %{}
          allow_nil? false
          public? true
        end

        # Denormalized "when is this on next", maintained by
        # `Changes.SetNextOccurrence` on write and `KilnCMS.Events.Sweep` on a
        # schedule; `nil` for the overwhelming majority of records, which carry
        # no schedule at all. `KilnCMS.Events.Index` is the argument for storing
        # it and for what `nil` means. Internal, like `search_text`: the sort is
        # applied server-side by the delivery routes, and a public attribute
        # would put a derived timestamp on every type's API surface — including
        # every type that will never have an event in it.
        attribute :next_occurrence_at, :utc_datetime_usec, public?: false

        attribute :published_at, :utc_datetime_usec, public?: true

        # PaperTrail version id of the immutable snapshot whose fold is the
        # text readers get — the last `:publish`, `:publish_scheduled` or
        # `:publish_changes`. Internal — not exposed via the public APIs.
        attribute :published_version_id, :uuid

        # The working copy of a LIVE document (docs/working-copy.md,
        # `KilnCMS.CMS.WorkingCopy`): the title and body the editor is typing
        # into while `title` / `blocks` keep serving readers. Set only while
        # `state == :published` — `:save_working_copy` refuses any other state
        # at the row, `:publish_changes` / `:discard_changes` clear them, and
        # the retiring transitions fold them back into the row. `nil` means
        # "nothing pending", which is what every existing row is, so this
        # needs no data migration. Typed like `blocks` rather than one JSONB
        # map, so the union's cast sanitizes the working body exactly as it
        # does the live one — the signed-in preview renders it.
        #
        # Internal: never on the public APIs (delivery must serve the
        # published text only), but versioned by PaperTrail so a discarded
        # working copy survives as history.
        # Sibling order within a parent (or among the roots, for `parent_id`
        # nil). Ties break on `title` wherever this is read, so an unordered set
        # still lists predictably. See `KilnCMS.CMS.ContentTree`.
        attribute :position, :integer do
          allow_nil? false
          default 0
          # Public once the tree is a deliberate API surface — see `parent` in
          # `relationships` for why that is not this slice.
          public? false
        end

        attribute :working_title, :string do
          public? false
          constraints max_length: KilnCMS.Limits.line()
        end

        # `[]` and never NULL, unlike `blocks`: `Ash.Type.Union`'s array
        # `prepare_change` walks the OLD value, so a nullable union array
        # cannot be force-changed at all once it is nil. `working_copy_at` is
        # the sentinel; an empty tree here says nothing on its own.
        attribute :working_blocks, {:array, KilnCMS.CMS.BlockUnion} do
          default []
          allow_nil? false
          public? false
        end

        # The rest of the working copy (#1815): every held field that differs
        # from the live row — SEO, custom fields, category, featured image,
        # slug, tags, related content — keyed by attribute (or relationship
        # argument) name, JSON-native. `%{}` means nothing beyond the text is
        # held, which is what every existing row is. See
        # `KilnCMS.CMS.WorkingCopy` for which fields are held and why.
        attribute :working_fields, :map do
          default %{}
          allow_nil? false
          public? false
        end

        # The lost-update guard's record (#1815): for each key the copy holds
        # (`"title"`, `"blocks"`, a held field), a fingerprint of the LIVE
        # value it was based on. "Publish changes" compares it with the live
        # value then, so an API edit made after the draft was saved is never
        # overwritten silently. `%{}` (every existing row) means no base was
        # recorded, and such a key promotes as it always did.
        # `KilnCMS.CMS.WorkingCopy.reconcile/1`.
        attribute :working_base, :map do
          default %{}
          allow_nil? false
          public? false
        end

        attribute :working_copy_at, :utc_datetime_usec, public?: false

        # When set in the future, the AshOban scheduler publishes this record once
        # the time passes (cleared on publish).
        attribute :scheduled_at, :utc_datetime_usec, public?: true

        # A publish date PROPOSED by someone who may not set `scheduled_at`
        # (#1812) — an editor on a site where only admins publish. Nothing
        # fires on it: no scheduler trigger reads it, and it never publishes
        # anything by itself. It becomes `scheduled_at` when someone with
        # publish rights schedules or publishes the record (or confirms the
        # proposal, which is the same write), and
        # `Changes.ClearProposedPublishAt` clears it then. Writable by anyone
        # who may update the record, which is the point: the policy on
        # `scheduled_at` does not apply to it.
        #
        # Internal, like the other editor-only workflow columns
        # (`working_title`): never on the public APIs or in a delivery
        # projection — a reader has no use for a date nobody has agreed to.
        attribute :proposed_publish_at, :utc_datetime_usec, public?: false

        # The embargo end: when set, the AshOban scheduler retires this record
        # once the time passes. What "retires" means is `expiry_action` below;
        # for the default `:unpublish` it goes back to draft with its artifacts
        # deleted, and the timestamp is cleared so the trigger can't re-fire.
        attribute :unpublish_at, :utc_datetime_usec, public?: true

        # What the embargo end does when `unpublish_at` passes. One
        # timestamp, three outcomes — rather than a second `expires_at` column
        # racing this one:
        #
        #   * `:unpublish` — back to draft, artifacts deleted (the behaviour
        #     that shipped, hence the default; recoverable, nothing is lost).
        #   * `:archive` — straight to `:archived`. More final, and the right
        #     answer for content that should leave the editor's working set
        #     rather than reappear in the draft list every quarter.
        #   * `:flag` — nothing happens to the row. It stays published and
        #     `unpublish_at` stays in the past, which is precisely what makes
        #     `health` read `:expired` forever: the signal is the calculation,
        #     not a state change. For content that must not silently vanish
        #     from a live site (a legal notice, a product safety sheet) but does need
        #     a human told that its stated shelf life has run out.
        #
        # `:flag` is the reason the two scheduler triggers below both exclude
        # it in their `where` — a flagged record is never picked up by either,
        # so no worker has to know how to do nothing.
        #
        # A `KnownAtom` (#3508): an action this release doesn't know is in
        # neither `where` either, so it acts as `:flag` does.
        attribute :expiry_action, KilnCMS.Types.KnownAtom do
          allow_nil? false
          default :unpublish
          public? true
          constraints one_of: [:unpublish, :archive, :flag]
        end

        # Freshness cadence: how many days a published record stays
        # trustworthy before a human should re-read it. `nil` means "no cadence"
        # and is the default for everything that exists today — freshness is
        # opt-in per piece, with a per-type default for the dynamic entry tier
        # (`TypeDefinition.default_review_after_days`). Bounded at three years
        # because a cadence longer than that is indistinguishable from none, and
        # at one day below because the sweep runs daily.
        attribute :review_after_days, :integer do
          public? true
          constraints min: 1, max: 1095
        end

        # When a human last attested this content is still correct — the one
        # timestamp PaperTrail cannot give you, because "someone edited it" and
        # "someone confirmed it is still right" are different claims and only
        # the second resets the clock. Written solely by `:mark_reviewed` (it is
        # absent from `default_accept`), and seeded at publish for content that
        # has a cadence but has never been reviewed.
        attribute :last_reviewed_at, :utc_datetime_usec, public?: true

        # Denormalized plain-text maintained by `Changes.SetSearchText` and
        # queried by the `search` action. Internal.
        attribute :search_text, :string

        # The same text bucketed by role for `search_vector`'s weights (#2175
        # A3): `[a, b, c, d]` — title and the fields that name the record;
        # the summary fields and the leading words of the searchable custom
        # fields; the rest of those; the body. Maintained beside `search_text`
        # by `Changes.SetSearchText` and read only by the database trigger
        # (`kiln_search_vector_refresh()`), which falls back to the old
        # title-`A`/`search_text`-`B` vector while it is `nil`. Internal.
        attribute :search_weighted, {:array, :string},
          constraints: [nil_items?: true, items: [allow_empty?: true, trim?: false]]

        # Semantic-search embedding of `search_text`, plus when it was last
        # computed. Maintained by `KilnCMS.Search.EmbeddingWorker`; internal
        # (never exposed via the APIs, ignored by PaperTrail). `nil` until first
        # embedded, or always when semantic search is disabled.
        attribute :embedding, KilnCMS.Search.Vector
        attribute :embedded_at, :utc_datetime_usec

        # Optimistic-concurrency version, bumped on every `:update` (see the
        # action's `optimistic_lock`). Public and read-only, so a headless
        # client can say which version it is writing from — the `ETag` a
        # single-resource read carries is built from it and `state`, and
        # `expected_lock_version` / `If-Match` refuse a write from any other
        # (`Changes.CheckExpectedVersion`). Never accepted as input: the
        # editor's own lock reads it off the record it loaded.
        attribute :lock_version, :integer, allow_nil?: false, default: 1, public?: true

        # Public so headless consumers can serialize and sort on them (Ash 3
        # defaults attributes to public?: false, and AshJsonApi rejects a
        # non-public sort field as invalid_sort — sort=-inserted_at simply
        # errored before this). Still non-writable; `published_at` remains the
        # editorial recency field for published feeds.
        timestamps(public?: true)

        # Declared rather than left to `AshStateMachine`, to make it a
        # `KnownAtom` (#3508). Last, where that put it, so the API's field
        # order holds. A state this release doesn't know is never
        # `:published`: no delivery read, policy or trigger matches the row,
        # no transition leaves it, and the authoring writes refuse it (the
        # validation below).
        attribute :state, KilnCMS.Types.KnownAtom do
          allow_nil? false
          default :draft
          public? true
          constraints one_of: KilnCMS.CMS.Content.states()
        end
      end

      relationships do
        unquote(type_definition_rel)

        # The owning organization (epic #336). The FK backs referential integrity
        # and AshAdmin display; the tenant axis itself is the `org_id` attribute
        # above (set from tenant/default), so this is not writable and not in
        # `default_accept`.
        belongs_to :organization, KilnCMS.Accounts.Organization do
          source_attribute :org_id
          define_attribute? false
          attribute_writable? false
          public? false
        end

        # The user who authored this record. Nullable so existing/system content
        # without an actor is valid. Exposed via the public APIs, but only the
        # safe byline fields (`id`, `name`) serialize — email, role, and notify
        # prefs are `public? false` on User (#183), so `?include=author` /
        # `author { ... }` can never return author PII.
        belongs_to :author, KilnCMS.Accounts.User do
          allow_nil? true
          public? true
        end

        # Many-to-one: belongs to at most one category (one-to-many inverse).
        belongs_to :category, KilnCMS.CMS.Category do
          allow_nil? true
          public? true
        end

        # Where this document sits in the content tree (#1597, D21). Same type
        # only, so this is a real FK rather than a bare UUID — see
        # `KilnCMS.CMS.ContentTree` for why, and for why it is not the term
        # hierarchy and not the menu.
        # NOT on the public API surface yet, deliberately. A published page's
        # `children` would otherwise enumerate its DRAFT children to an
        # anonymous reader — the leak `Checks.LinkEndsReadable` had to close for
        # `incoming_links` (#1594). Exposing the tree headlessly is worth doing,
        # but it needs that gate (and a decision about pagination) rather than
        # falling out of a `public? true` on the first slice.
        belongs_to :parent, unquote(resource) do
          allow_nil? true
          public? false
        end

        # The inverse. Ordered the way the tree is read everywhere: the
        # editor-chosen `position` first, `title` as the tiebreaker.
        has_many :children, unquote(resource) do
          destination_attribute :parent_id
          sort position: :asc, title: :asc
          public? false
        end

        # Many-to-one: the lead/hero image.
        belongs_to :featured_image, KilnCMS.CMS.MediaItem do
          allow_nil? true
          public? true
        end

        # Many-to-many: free-form tags via the shared polymorphic `Tagging` join
        # (one table for every content type — no per-type join resource).
        many_to_many :tags, KilnCMS.CMS.Tag do
          through KilnCMS.CMS.Tagging
          source_attribute_on_join_resource :subject_id
          destination_attribute_on_join_resource :tag_id
          public? true
        end

        # Self-referential many-to-many: editor-curated "related" content, the
        # `kind: :related` rows of the shared `content_links` table read through
        # `KilnCMS.CMS.RelatedLink`. In the editor's order — each link's
        # `position` (#2025, `KilnCMS.CMS.RelatedOrder`) — with the id breaking
        # ties among links saved before positions were kept. Read-only: the
        # `related_<type>_ids` arguments write `curated_<type>s` below.
        many_to_many unquote(related_name), unquote(resource) do
          through KilnCMS.CMS.RelatedLink
          source_attribute_on_join_resource :source_id
          destination_attribute_on_join_resource :target_id
          public? true

          sort [
            {Ash.Sort.expr_sort(^KilnCMS.CMS.RelatedOrder.position_expr(), :integer),
             :asc_nils_last},
            {:id, :asc}
          ]
        end

        # The write side of `related_<type>s`: the same join, unsorted, so
        # `manage_relationship` can look up the records it relates (see
        # `KilnCMS.CMS.RelatedLink`). Not public — read `related_<type>s`.
        many_to_many unquote(curated_name), unquote(resource) do
          through KilnCMS.CMS.RelatedLink
          source_attribute_on_join_resource :source_id
          destination_attribute_on_join_resource :target_id
          public? false
        end

        # The raw outgoing `ContentLink` rows for this record (it as `source`),
        # so relations that carry a payload are reachable: each row exposes
        # `kind`, `position`, `label` and the `metadata` map. Use this (instead
        # of the typed `related_*` m2m above) when you need the link attributes —
        # e.g. `load: [content_links: []]` then read `link.metadata`.
        has_many :content_links, KilnCMS.CMS.ContentLink do
          destination_attribute :source_id
          public? true
        end

        # The reverse: links pointing *at* this record (it as `target`) — "what
        # links to me", with the same per-link payload.
        has_many :incoming_links, KilnCMS.CMS.ContentLink do
          destination_attribute :target_id
          public? true
        end
      end

      calculations do
        unquote(type_name_calc)

        # Convenience flag for the published state (no `?` suffix — GraphQL names
        # can't contain it).
        calculate :published, :boolean, expr(^ref(:state) == :published) do
          public? true
        end

        # --- lifecycle (docs/content-lifecycles.md) --------------------------
        #
        # All three are **expression** calculations, and that is the design, not
        # an implementation detail. A stored `health` column is a staleness bug
        # with a cron job attached: it is wrong for every row between the moment
        # a deadline passes and the moment a sweep gets to it, which is the exact
        # window an editor is asking the question in. Computed in SQL, it is
        # right on every read — and it filters and sorts, so
        # `?filter[health]=overdue` and the editor's Health column are one
        # `WHERE`, not a full scan in Elixir.

        # The cadence in force — the record's own, else the type's default (the
        # entry tier only). See `cadence_expr` above.
        calculate :effective_review_after_days, :integer, expr(unquote(cadence_expr)) do
          public? true
        end

        # When a human should next re-read this. NULL means "never" — no
        # cadence, or nothing to count from.
        calculate :due_at, :utc_datetime_usec, expr(unquote(due_at_expr)) do
          public? true
        end

        # The freshness axis, orthogonal to `state` — which is why `:expired` is
        # a health value and not a sixth state: the state machine answers "where
        # is this in the publishing workflow", and a live document whose shelf
        # life ran out is still, factually, published.
        #
        #   :fresh    — nothing to do. Also everything unpublished: only live
        #               content ages, a draft cannot mislead a reader.
        #   :due_soon — falls due within the week. Warn, don't nag.
        #   :due      — past due, within a week's grace.
        #   :overdue  — past due by more than a week.
        #   :expired  — `unpublish_at` has passed and the row is still published.
        #
        # For the `:unpublish`/`:archive` expiry actions that is a sub-minute
        # window before the cron catches it; for `:flag` it is permanent, and
        # permanent is the point.
        #
        # `:due` and `:overdue` split on the same seven days `:due_soon` uses,
        # so the escalation is symmetric around the deadline rather than picking
        # a second arbitrary constant.
        calculate :health,
                  :atom,
                  expr(
                    cond do
                      ^ref(:state) != :published ->
                        :fresh

                      not is_nil(^ref(:unpublish_at)) and ^ref(:unpublish_at) <= now() ->
                        :expired

                      is_nil(unquote(due_at_expr)) ->
                        :fresh

                      unquote(due_at_expr) <= ago(unquote(@review_grace_days), :day) ->
                        :overdue

                      unquote(due_at_expr) <= now() ->
                        :due

                      unquote(due_at_expr) <= from_now(unquote(@review_grace_days), :day) ->
                        :due_soon

                      true ->
                        :fresh
                    end
                  ) do
          public? true
          constraints one_of: [:fresh, :due_soon, :due, :overdue, :expired]
        end

        # Total word count across the embedded block tree.
        calculate :word_count, :integer, KilnCMS.CMS.Calculations.WordCount do
          public? true
          filterable? false
          sortable? false
        end

        # Reading time in whole minutes, derived from `word_count` at the
        # configured words-per-minute rate (#492) — so consumers stop each
        # reimplementing words ÷ WPM against a different constant.
        calculate :reading_time_minutes, :integer, KilnCMS.CMS.Calculations.ReadingTime do
          public? true
          # Neither this nor `word_count` has an `expression/2`, so a filter or
          # sort on them raises out of AshSql as a 500. Declaring them unusable
          # turns that into a proper rejection at the query layer.
          filterable? false
          sortable? false
        end

        # Full public URL path (type prefix + slug, e.g. `/blog/my-post`) so
        # headless consumers can link without hard-coding the URL scheme.
        calculate :path, :string, KilnCMS.CMS.Calculations.PublicPath do
          public? true
          # No `expression/2` — the path is assembled from the type registry,
          # not a column — so a filter or sort raised out of AshSql as an
          # unhandled 500 (#1139). Declaring it unusable turns that into a
          # proper `InvalidFilterReference` rejection at the query layer,
          # exactly as `word_count` and friends already do.
          filterable? false
          sortable? false
        end

        # The SEO fields as anything *rendering* them should read them: the
        # author's own value, else the type's #805 pattern expanded (#1102).
        # The stored `seo_title`/`seo_description` keep saying exactly what a
        # human typed — which is what the editor's SEO panel, the analyzer and
        # the export need them to say — so this is a second field rather than a
        # change to the first.
        calculate :effective_seo_title,
                  :string,
                  {KilnCMS.CMS.Calculations.EffectiveSeo, field: :seo_title} do
          public? true
          # No `expression/2` — the pattern lives in the type registry, not in a
          # column — so a filter or sort on this would raise out of AshSql as a
          # 500. Declaring them unusable rejects at the query layer instead,
          # exactly as `word_count` and `related_links` do.
          filterable? false
          sortable? false
        end

        calculate :effective_seo_description,
                  :string,
                  {KilnCMS.CMS.Calculations.EffectiveSeo, field: :seo_description} do
          public? true
          filterable? false
          sortable? false
        end

        # The curated related links, projected to `[%{id, title, slug}]` (#996).
        # A calculation rather than `load [related_*s: [...]]` because `load`
        # cannot project — see `KilnCMS.CMS.Calculations.RelatedLinks`.
        calculate :related_links,
                  {:array, :map},
                  {KilnCMS.CMS.Calculations.RelatedLinks, relationship: unquote(related_name)} do
          public? true
          # No expression, so a filter or sort would raise out of AshSql as a
          # 500; declaring them unusable rejects at the query layer instead —
          # same reason `word_count` does.
          filterable? false
          sortable? false
        end

        # The block tree projected to `_id`/`_type` only, nested children in
        # the positions they render (#954). This is the READ surface for block
        # identity: the write path accepts `_id` back, and `EnforceBlockFieldPolicy`
        # requires a nested admin-set value to return under the child id that
        # held it — a demand that is only fair because this makes the ids
        # readable on drafts (the fired artifact covers published content).
        # Carries no field values, so the non-`public?` `blocks` boundary and
        # `hide_inputs: [:blocks]` are untouched; drafts stay editor-scoped by
        # the row read policy.
        # Field-level localization (#1327): the values this variant inherits
        # along the site's locale fallback chain for the fields its type marks
        # `:fallback`, each with the locale it came from —
        # `%{"excerpt" => %{"value" => …, "locale" => "en"}, "custom_fields" =>
        # %{"caption" => %{…}}}`. Empty when nothing is inherited. JSON:API and
        # GraphQL serve it only when a client asks for it, so every existing
        # response is unchanged; the row's own attributes are never rewritten.
        calculate :inherited_fields, :map, KilnCMS.I18n.Calculations.InheritedFields do
          public? true
          filterable? false
          sortable? false
        end

        # The plain-text rendition of the `:text` custom fields whose definition
        # sets `deliver_plain` (`KilnCMS.CMS.PlainFields`), for a client that
        # cannot render their HTML. Served only on request, like
        # `inherited_fields`; `custom_fields` itself is untouched.
        calculate :custom_fields_plain, :map, KilnCMS.CMS.Calculations.CustomFieldsPlain do
          public? true
          filterable? false
          sortable? false
        end

        # The Portable Text rendition of the rich `:text` custom fields whose
        # definition sets `deliver_portable` (`KilnCMS.CMS.PortableFields`), for
        # a native client that renders prose without a browser engine. Served
        # only on request, like `custom_fields_plain`.
        calculate :custom_fields_portable,
                  :map,
                  KilnCMS.CMS.Calculations.CustomFieldsPortable do
          public? true
          filterable? false
          sortable? false
        end

        calculate :block_ids, {:array, :map}, KilnCMS.CMS.Calculations.BlockIds do
          public? true
          # No `expression/2`, so a filter or sort would raise out of AshSql as
          # a 500; declaring them unusable rejects at the query layer instead —
          # same reason `word_count` does.
          filterable? false
          sortable? false
        end

        # How much the document's latest safety edit mattered, and when it was
        # made (`KilnCMS.CMS.LatestEdit`): read back from the version rows,
        # `nil` unless the document is published. Public so a viewer-level key
        # sees them on JSON:API and GraphQL, as on `/api/sync`.
        calculate :latest_edit, :map, KilnCMS.CMS.Calculations.LatestEditLookup do
          public? false
          filterable? false
          sortable? false
        end

        calculate :latest_edit_severity,
                  :atom,
                  KilnCMS.CMS.Calculations.LatestEditSeverity do
          public? true
          constraints one_of: [:critical, :notable, :routine]
          filterable? false
          sortable? false
        end

        calculate :latest_edit_at,
                  :utc_datetime_usec,
                  KilnCMS.CMS.Calculations.LatestEditAt do
          public? true
          filterable? false
          sortable? false
        end

        # Full-text relevance of a row against a query — higher is more
        # relevant. Used to order the `:search` action; `query`/`locale` are the
        # same values that action filters on, so the weighted `search_vector` is
        # ranked with the matching locale's text-search config. The action
        # matches the last term as a prefix, so the rank is the whole-word
        # score plus the prefix score: a finished word ("huang qi") scores on
        # both for Huang Qi and on the prefix alone for Huang Qin, so the
        # whole-word match is favoured.
        #
        # `ts_rank_cd` (cover density, #2175 A3), not `ts_rank`: a cover is a
        # span holding every query term, scored by the weights of its words
        # and divided by the words between them. `ts_rank` scored each term's
        # occurrences apart and saturated near 1 on any long document that
        # repeated them, so a monograph scattering "clears", "heat", "dries"
        # and "dampness" outranked the record whose own field says "clears
        # heat and dries dampness". A query of two or more words adds a third
        # score, its phrase (`phraseto_tsquery`, last word a prefix): a record
        # holding the words in order and adjacent scores it, and one that only
        # repeats them apart — many covers, each thin — gets nothing from it.
        # Every content table ranks with this one expression over the one
        # trigger's weights, so a rank still compares across sections
        # (`KilnCMS.Search.global/2`). Internal.
        calculate :search_rank,
                  :float,
                  expr(
                    fragment(
                      "ts_rank_cd(search_vector, (SELECT plainto_tsquery(kiln_regconfig(?), ?))) + ts_rank_cd(search_vector, (SELECT to_tsquery('simple', regexp_replace(plainto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*')))) + CASE WHEN (SELECT numnode(phraseto_tsquery(kiln_regconfig(?), ?))) > 1 THEN ts_rank_cd(search_vector, (SELECT to_tsquery('simple', regexp_replace(phraseto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*')))) ELSE 0 END",
                      ^arg(:locale),
                      ^arg(:query),
                      ^arg(:locale),
                      ^arg(:query),
                      ^arg(:locale),
                      ^arg(:query),
                      ^arg(:locale),
                      ^arg(:query)
                    )
                  ) do
          argument :locale, :string, allow_nil?: false
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end

        # `search_rank` against the any-term (OR) form of the same query —
        # orders the `:search_any` action. `ts_rank_cd` over an OR query grows
        # with every term the row matches, so a record naming two of the
        # query's four words outranks one naming a single word. The query is
        # rewritten from `plainto_tsquery`'s own text form, exactly as the
        # action's filter does it, whole-word score plus prefix score as in
        # `search_rank`. Internal.
        calculate :search_rank_any,
                  :float,
                  expr(
                    fragment(
                      "ts_rank_cd(search_vector, (SELECT to_tsquery(kiln_regconfig(?), replace(plainto_tsquery(kiln_regconfig(?), ?)::text, ' & ', ' | ')))) + ts_rank_cd(search_vector, (SELECT to_tsquery('simple', replace(regexp_replace(plainto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*'), ' & ', ' | '))))",
                      ^arg(:locale),
                      ^arg(:locale),
                      ^arg(:query),
                      ^arg(:locale),
                      ^arg(:query)
                    )
                  ) do
          argument :locale, :string, allow_nil?: false
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end

        # `search_rank` for the Han leg (`:search_han`): `ts_rank` against the
        # query's Han bigrams (`kiln_han_tsquery/1`, `KilnCMS.Search.HanGrams`),
        # which the stored vector carries at the weight of the text they came
        # from — a title's above a body's. Internal.
        calculate :han_rank,
                  :float,
                  expr(
                    fragment(
                      "coalesce(ts_rank(search_vector, (SELECT kiln_han_tsquery(?))), 0)",
                      ^arg(:query)
                    )
                  ) do
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end

        # A highlighted snippet of the match — the surrounding text with the
        # query terms wrapped in `<mark>`. Loaded on demand by passing the same
        # `query`/`locale`, e.g. `load: [highlight: %{query: q, locale: loc}]`.
        # The text is cut to `KilnCMS.Limits.search/0`, not refused: a constraint on
        # a calculation's argument reaches a GraphQL client as an unknown error.
        # NOTE: `ts_headline` does not HTML-escape the source, so renderers must
        # escape everything except the `<mark>` tags before treating it as HTML.
        calculate :highlight,
                  :string,
                  expr(
                    fragment(
                      "ts_headline(kiln_regconfig(?), coalesce(search_text, ''), (SELECT to_tsquery('simple', regexp_replace(plainto_tsquery(kiln_regconfig(?), left(?, ?))::text, '''$', ''':*'))), 'StartSel=<mark>, StopSel=</mark>, MaxFragments=2, MaxWords=18, MinWords=5')",
                      ^arg(:locale),
                      ^arg(:locale),
                      ^arg(:query),
                      ^KilnCMS.Limits.search()
                    )
                  ) do
          argument :locale, :string, allow_nil?: false
          argument :query, :string, allow_nil?: false
          public? true
        end

        # A grounding excerpt: what a reader who has to answer FROM the text
        # gets, where `highlight` is what a reader deciding whether to click
        # gets. The same `ts_headline`, tuned up (three fragments of up to 40
        # words, no `<mark>` tags) and with a floor: a headline under 120
        # characters is replaced by the document's opening 300. The short
        # headline happens precisely when the match cluster is the
        # title-and-headings prefix of `search_text` — a query that names the
        # record — where `MaxFragments` hands back the matched words and
        # nothing around them: "Banana Bread Ingredients Method Ripe Bananas"
        # grounds no answer, and a well-behaved generator truthfully reports
        # that its sources say nothing. The headline is computed once, in the
        # subselect, rather than once to measure and once to return; the
        # `<mark>` selectors are stripped there too (an empty selector has to
        # be written `StartSel=""`, and Postgres rejects it unquoted). Plain
        # text — not HTML-safe, like `highlight`. Loaded on demand by
        # `KilnCMS.Ask` (`Search.global(..., passage: true)`). Internal.
        calculate :passage,
                  :string,
                  expr(
                    fragment(
                      "(SELECT CASE WHEN length(h.text) >= 120 THEN h.text ELSE left(coalesce(?, ''), 300) END FROM (SELECT regexp_replace(ts_headline(kiln_regconfig(?), coalesce(?, ''), (SELECT to_tsquery('simple', regexp_replace(plainto_tsquery(kiln_regconfig(?), ?)::text, '''$', ''':*'))), 'StartSel=<mark>, StopSel=</mark>, MaxFragments=3, MaxWords=40, MinWords=15'), '<mark>|</mark>', '', 'g') AS text) AS h)",
                      ^ref(:search_text),
                      ^arg(:locale),
                      ^ref(:search_text),
                      ^arg(:locale),
                      ^arg(:query)
                    )
                  ) do
          argument :locale, :string, allow_nil?: false
          argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end

        # Word-level trigram similarity of the autocomplete prefix to the title
        # (0–1, higher is closer) — matches a short query against any word in the
        # title. Orders the `:autocomplete` action. Internal.
        calculate :title_similarity,
                  :float,
                  expr(fragment("word_similarity(?, ?)", ^arg(:prefix), ^ref(:title))) do
          argument :prefix, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
        end

        # The title's length in characters. Orders the `:search_title` leg so
        # the longest — most specific — title the query contains ranks first.
        # Internal.
        calculate :title_length, :integer, expr(string_length(^ref(:title)))

        # Whether this row is one of `ids` — the rows the query names, by
        # title or by a flagged name field. Ranks them ahead of the distance
        # sort in the `:search_semantic` action. Internal (sorting only).
        calculate :named_by_query, :boolean, expr(^ref(:id) in ^arg(:ids)) do
          argument :ids, {:array, :uuid}, allow_nil?: false
        end

        # Cosine distance (pgvector `<=>`) between a row's embedding and the
        # query vector — smaller is more similar. Used to order the
        # `:search_semantic` action. Internal (sorting only).
        # The query vector is inlined as a float array, so cast it to `vector`
        # for pgvector's `<=>` cosine-distance operator.
        calculate :semantic_distance,
                  :float,
                  expr(fragment("? <=> ?::vector", ^ref(:embedding), ^arg(:query_vector))) do
          argument :query_vector, KilnCMS.Search.Vector, allow_nil?: false
        end
      end

      identities do
        identity :unique_slug, unquote(slug_identity)
      end

      unquote(markers)
    end
  end
end
