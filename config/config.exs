# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :ash_oban, pro?: false

# The build-time Mix environment, baked into the release so runtime code can
# refuse unsafe combinations (e.g. dev_routes enabled in a :prod release — see
# KilnCMS.Application). Compile-time only; never overridden at runtime.
config :kiln_cms, :compile_env, config_env()

config :kiln_cms, Oban,
  engine: Oban.Engines.Basic,
  notifier: Oban.Notifiers.Postgres,
  # Split by workload so a bulk publish / embedding backfill can't starve mail,
  # webhooks, or the cron-driven triggers. The every-minute scheduled
  # publish/unpublish (embargo) triggers get their own :scheduling queue so a
  # busy :default (bulk work, daily purge/sweep) can't leave them queued past
  # their one-minute cadence. Total worker concurrency here is ~34 — size
  # POOL_SIZE accordingly in production (see config/runtime.exs and
  # docs/performance.md).
  # Newsletter fan-out/delivery gets its own :newsletter queue so a large blast
  # can't starve transactional :mail.
  # Inbound payment webhooks get :billing so a provider redelivery backfill can't
  # starve anything else, and so an entitlement grant is never queued behind a
  # newsletter blast (total worker concurrency is now 60 — size POOL_SIZE
  # accordingly).
  queues: [
    firing: 5,
    search: 5,
    mail: 3,
    newsletter: 3,
    billing: 3,
    media: 3,
    webhooks: 3,
    scheduling: 5,
    # Outbound link checking (#474). Deliberately the narrowest queue: every job
    # is a request to somebody else's server, paced per domain by
    # KilnCMS.Links.Throttle, and a wide queue would just produce more jobs
    # snoozing on the same buckets.
    link_check: 3,
    # Like `link_check`, deliberately narrow: every job is a signed request to
    # somebody else's server, and a fediverse fan-out is many of them at once.
    federation: 3,
    # Web Push (#628). Its own queue rather than `:mail`: a push is a
    # third-party HTTP call with connect + receive timeouts and five attempts,
    # and a reviewer with several devices multiplies it — none of which may
    # queue in front of a password-reset email.
    push: 3,
    # In-app backups (#484). Concurrency ONE: two simultaneous `pg_dump`s of
    # the same database is never what anyone wanted, and the panel's whole
    # premise is that there is a most-recent backup. Its own queue so a dump
    # that runs for minutes can't leave a publish or a password-reset email
    # queued behind it.
    backups: 1,
    # A backup's step chain (#2218), one step at a time per node; the backup
    # lock makes it one per cluster. The `backups` queue above only runs
    # legacy jobs enqueued before the upgrade and goes next minor.
    backup_steps: 1,
    # The boot-time occurrence backfill (`KilnCMS.Events.BackfillWorker`,
    # #2750). Its own queue for the reason `backup_steps` has one: a node of
    # the previous release polls `:default`, and picking up a job keyed to a
    # newer recurrence engine there would recompute with the old engine and
    # complete it. One job per engine version per day, so concurrency one.
    occurrence_backfill: 1,
    # The billing webhook sweeper's AshOban scheduler and worker jobs (#3159,
    # `KilnCMS.Billing.WebhookEvent`). Its own queue for the reason above: a
    # node of the previous release polls `:default`, and fetching a job for a
    # worker module it does not have fails it.
    billing_sweeper: 1,
    # Billing's scheduled upkeep (#3303, #3304): the webhook event retention
    # purge and the hourly membership reconcile, which calls the payment
    # provider per stale row. Its own queue so a slow provider does not hold
    # up the sweeper above, and new rather than `:billing_sweeper` because a
    # node of the previous release polls that one (it shipped in v1.14.1) and
    # has no module for these workers.
    billing_maintenance: 1,
    # Editor operations that back up first (#2228, Empty trash and deleting a
    # form with submissions, `KilnCMS.Backups.Before.OperationWorker`). Each
    # job waits in its one attempt for its backup, so it holds a slot for as
    # long as the backup takes; the request refuses beyond 3 at once
    # instance-wide. Its own queue: a node of the previous release doesn't
    # have the worker.
    backup_operations: 3,
    # Read-back checks of consumers' pages (#3951, `KilnCMS.Readback`). Narrow
    # like `link_check`: every job is a request to somebody else's server,
    # paced per host, and a stopped one holds its slot for up to 30 seconds.
    # Its own queue: a node of the previous release doesn't have the workers.
    readback: 3,
    # The media derive sweep (#3295, `KilnCMS.Media.DeriveSweepWorker`), which
    # probes each store and so can wait on one that hangs. Not `media`, whose
    # few slots uploads need, and new because a node of the previous release
    # doesn't have the worker.
    media_maintenance: 1,
    default: 10
  ],
  repo: KilnCMS.Repo,
  plugins: [
    # The crontab is assembled in KilnCMS.Application.oban_config/0 rather than
    # written here, so a runtime override (KILN_GOVERNANCE_CHECKPOINT_CRON) sets
    # a plain `:kiln_cms` key instead of reaching into this nested keyword list.
    # `Config` DEEP-MERGES keyword lists, so overriding one entry of a plugin
    # tuple from runtime.exs is a footgun with a history here (#608).
    {Oban.Plugins.Cron, []},
    # Delete finished jobs after 7 days. Without this, `oban_jobs` grows
    # without bound AND retains job args indefinitely — and mail jobs carry
    # rendered email bodies containing live auth-token URLs (magic links,
    # password resets). Those tokens expire in hours, well inside this window,
    # so pruning bounds both the table size and how long token/PII data sits
    # in the database (and in backups).
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7}
    # `Oban.Lifeline` (rescue of jobs orphaned `executing` by a shutdown) is
    # appended in KilnCMS.Application.oban_config/0, from
    # `:oban_rescue_after_minutes` below — for the same #608 reason as Cron.
  ]

# How long a job may sit `executing` before `Oban.Lifeline` decides its node
# died under it and puts it back to `available` (or `discarded` once its
# attempts are spent) — #1718. Without a rescuer, a job killed by a deploy's
# shutdown stays `executing` for ever and, if `unique`, blocks every later
# enqueue of itself. MUST exceed the longest legitimate job: the rescue is
# purely time-based, so a live job older than this runs twice. The longest
# bounded job is a backup step (`KilnCMS.Backups.StepWorker.timeout/1`, 2 h),
# hence 3 h.
# `false` switches rescuing off (e.g. for Oban Pro's DynamicLifeline).
# Runtime override: KILN_OBAN_RESCUE_AFTER_MINUTES.
config :kiln_cms, :oban_rescue_after_minutes, 180

config :kiln_cms,
  ash_domains: [
    KilnCMS.Accounts,
    KilnCMS.CMS,
    KilnCMS.Analytics,
    KilnCMS.Firing,
    KilnCMS.History,
    KilnCMS.SearchIndex,
    KilnCMS.Mail,
    KilnCMS.Notifications,
    KilnCMS.Newsletter,
    KilnCMS.Automation,
    KilnCMS.Billing,
    KilnCMS.Backups,
    KilnCMS.Federation,
    KilnCMS.Experiments,
    KilnCMS.Social,
    KilnCMS.Security
    # The core stays project-agnostic. A downstream project registers its own
    # content domain (e.g. `MyApp.Catalog`) by appending to this list in its
    # OWN config — it must NOT be listed here, since it isn't compiled into the
    # reusable core. Ash and AshOban iterate `ash_domains` at compile and boot, so
    # a nonexistent module here crashes the release ("not a Spark DSL module").
  ],
  # Domains scanned by `KilnCMS.CMS.ContentTypes` for content types. Core types
  # (page/post) live on KilnCMS.CMS; each downstream project adds its catalog
  # domain in its own config (same reason as ash_domains above — keep it out of
  # the core default so a clean build/boot doesn't reference a missing module).
  content_domains: [KilnCMS.CMS],
  # Tools served by the `/mcp` endpoint (docs/mcp.md). Read at compile time by
  # `KilnCMSWeb.Router`; every name must match a `tools` block on a configured
  # Ash domain (the core set lives on `KilnCMS.CMS`). Like `ash_domains`, a
  # downstream project's config REPLACES this list — restate the core tools and
  # append your own (defined in a `tools` block on your content domain).
  # Publishing/destroying tools are deliberately absent: an LLM authors drafts
  # and submits them for review; a human approves.
  mcp_tools: [
    :read_pages,
    :read_posts,
    :read_entries,
    :read_type_definitions,
    :read_field_definitions,
    :read_tags,
    :read_tag_groups,
    :read_categories,
    :search_content,
    :create_page,
    :update_page,
    :save_page_working_copy,
    :submit_page_for_review,
    :create_post,
    :update_post,
    :save_post_working_copy,
    :submit_post_for_review,
    :create_entry,
    :update_entry,
    :save_entry_working_copy,
    :submit_entry_for_review,
    :create_tag,
    :create_category,
    :update_tag,
    :update_category,
    :read_menus,
    :read_redirects,
    :read_media,
    :search_media,
    :read_page_versions,
    :read_post_versions,
    :read_entry_versions,
    :read_content_links,
    :create_content_link,
    :update_content_link
  ],
  # Default "from" address for transactional email (auth confirmation/reset).
  # Override per environment in runtime.exs for production.
  email_from: {"KilnCMS", "noreply@kilncms.dev"}

# In-app backups (#484). Defaults mirror `scripts/backup.sh`'s, so the cron
# path and the app path land in the same directory with the same retention
# without an operator stating either twice. `media_dir` stays nil on an S3
# deployment: the bucket is backed up provider-side, and tarring the wrong
# directory produces something that looks like a media backup and restores
# nothing. Overridden from the environment in runtime.exs.
config :kiln_cms, KilnCMS.Backups,
  enabled: true,
  dir: "/var/backups/kiln",
  media_dir: nil,
  keep_days: 14,
  stale_after_hours: 36,
  # Target ceiling on one media part's input bytes (400 MB) and the exclusion
  # globs (#2218). Overridden by BACKUP_MEDIA_PART_MB / BACKUP_MEDIA_EXCLUDE.
  media_part_bytes: 400 * 1_048_576,
  media_exclude: [],
  # The free-space check before the dump and the media (#2423,
  # `KilnCMS.Backups.Preflight`): on, with a 256 MB margin on top of each
  # estimate plus 10%. Overridden by BACKUP_FREE_SPACE_CHECK.
  free_space_check: true,
  free_space_margin_bytes: 256 * 1_048_576,
  # Each node's backup heartbeat (#2218, `KilnCMS.Backups.Heartbeat`): beats
  # every 30 s, frees the backup lock from a node that stopped. Off in test.
  heartbeat?: true,
  # Where each `BACKUP_*` value came from (`KilnCMS.Backups.Settings`), which
  # `config/runtime/prod/backups.exs` records. Empty here, so dev and test
  # read every source as the default.
  sources: %{}

# Media blob storage. Swap the adapter for S3/MinIO in production (configure
# the bucket/endpoint/credentials in runtime.exs).
config :kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.Local

# ExAws (used by KilnCMS.Storage.S3) routes HTTP through Req rather than hackney.
config :ex_aws,
  json_codec: Jason,
  http_client: KilnCMS.Storage.S3.ReqClient

# Public base URL of every absolute public link (sitemap, feeds, canonical). A
# release sets it from PUBLIC_BASE_URL, else https://<PHX_HOST> (#1833).
config :kiln_cms, :public_base_url, "http://localhost:4000"

# Semantic search — pgvector storage + local Bumblebee embeddings. Disabled by
# default: with `semantic: false` the model/serving never start and content
# writes skip embedding work, so the lean install pays nothing. Flip `semantic`
# to true (and run `mix kiln.embed_all` once) to enable it. See
# docs/semantic-search-plan.md.
config :kiln_cms, KilnCMS.Search,
  semantic: false,
  embedder: KilnCMS.Search.Embedder.Bumblebee,
  model: "BAAI/bge-small-en-v1.5",
  dim: 384,
  # The block leg of hybrid search: documents ranked by their nearest
  # per-block embedding (the rows the fire pipeline already writes), so a
  # section deep in a long document can vouch for it. On wherever semantic
  # search is on; costs one indexed nearest-neighbour query per content type
  # per search. See `KilnCMS.Search.block_leg?/0`.
  block_leg: true,
  # The tag leg of hybrid search: documents carrying a tag whose name embeds
  # within `tag_leg_threshold` (default: `suggest_tags_threshold`) of the
  # query, at most `tag_leg_limit` tags per query, at half weight. On
  # wherever semantic search is on. See `KilnCMS.Search.tag_leg?/0`.
  tag_leg: true,
  # Chunked document embeddings (#1940): also embed the part of a long
  # record's `search_text` past the model's window, in overlapping chunks of
  # `chunk_overlap` tokens' overlap, at most `chunk_max_per_document` per
  # record, so the block leg and the relevance floor see the whole record.
  # Off by default — about 2× the embedding work for long records; run
  # `mix kiln.embed_all` after turning it on. Overridden at runtime by
  # SEARCH_CHUNK_LONG_DOCUMENTS. See `KilnCMS.Search.chunk_long_documents?/0`.
  chunk_long_documents: false,
  chunk_overlap: 64,
  chunk_max_per_document: 8,
  # Optional reranking of every search surface's fused results by a local
  # cross-encoder — the public search page, the editor palette, /api/search
  # and /api/ask alike. Off by default: it is CPU inference over every
  # candidate on every query. To rerank only /api/ask's bounded, per-question
  # candidate set, leave this off and set `KilnCMS.Ask`'s `rerank` below; the
  # model loads at boot when either is on.
  rerank: false,
  reranker: KilnCMS.Search.Reranker.Bumblebee,
  rerank_model: "BAAI/bge-reranker-base",
  # Cosine-distance ceiling for a semantic hit, or nil for none. Nearest
  # neighbours always exist, so without a ceiling the semantic leg answers
  # every query — gibberish included — and "no results" never happens. The
  # right value is model- and corpus-specific, so there is no safe default to
  # ship: measure it with `mix kiln.search.measure_floor golden.json` (the
  # same golden set `mix kiln.search.eval` scores) and re-measure when the
  # corpus grows. Hybrid search applies it only to hits the semantic leg
  # alone returned — a record any other leg finds is never floored — while
  # the per-type semantic-search routes exempt only a title match, so the
  # task prints an edge for each. A number or nil; anything else raises. See
  # `KilnCMS.Search.semantic_max_distance/0`.
  semantic_max_distance: nil,
  # Cosine-distance ceiling on a tag suggestion (#851). Unlike the ceiling
  # above this ships a number, because the candidate set is the site's whole
  # tag list: with no ceiling, a site with five tags suggests all five for
  # every document, however unrelated. Model-specific, and NOT `nil`-able the
  # way its neighbour is — see `KilnCMS.Search.suggest_tags_threshold/0` for
  # why, and for how to measure your own.
  #
  # MEASURED against the model above, not derived (#1086): over a labelled
  # corpus, tags a human would tick land at 0.21-0.43 and tags they would not
  # at 0.35-0.56. The bands overlap, so this is a choice about which error to
  # make — 0.35 keeps 21 of 27 wanted tags and admits 10 of 253 unwanted,
  # roughly four suggestions per document against a `limit: 5` ceiling. The
  # corpus and the numbers are `KilnCMS.TagSuggestionCorpus`; the reasoning is
  # in docs/rag.md.
  suggest_tags_threshold: 0.35,
  # Cosine-distance ceiling on a near-duplicate (#1086). Measured on the same
  # corpus: a reworded copy of a document sits at 0.04, another document on the
  # same subject at 0.19-0.21, an unrelated one at 0.37. 0.1 separates "this is
  # the same article" from "this is about the same thing" with room on both
  # sides. A config key rather than a literal for the reason its sibling is one:
  # the number is a property of the model, and an operator who changes the model
  # has no way to change this.
  near_duplicate_threshold: 0.1,
  # Rate-limit budget for computing an embedding on demand: the fallback in
  # `KilnCMS.Search.Related.centroid/2` for a document with no stored vector
  # (one model inference per block), plus one inference per un-cached tag in
  # `suggest_tags/2` (#1076). Both buckets must pass, same shape as
  # `KilnCMS.Seo`'s below; sized well above that one because a single local
  # embedding is far cheaper than an LLM completion, and `suggest_tags/2` can
  # spend one unit per untagged taxonomy tag in a single call.
  embedding_per_user_limit: {60, :timer.minutes(1)},
  embedding_per_org_limit: {600, :timer.hours(1)},
  # The share of `embedding_per_org_limit` that UNATTENDED callers (the
  # `flag_duplicates` / `suggest_tags` automation reactions) may spend, the
  # same #943 reserve `KilnCMS.Seo`'s `unattended_share` implements. The
  # remainder stays available to an editor's own duplicates/tags panel.
  embedding_unattended_share: 0.5

# "Ask your content" — `/api/ask` (docs/rag.md). Generation is a runtime.exs
# switch (ASK_MODEL); this one reranks the question's retrieved candidates
# with the `KilnCMS.Search` reranker above WITHOUT turning it on for every
# search surface — a bounded, per-question cost (at most `limit` candidates
# per content type) rather than inference on every keystroke of the editor
# palette. Off by default for the two reasons the report that asked for it
# gives: reranking fixes the ORDER of what the fused legs returned, not what
# they missed, and the cross-encoder runs on the CPU — the report's own host
# has no AVX2. The model loads at boot when this or `Search`'s `rerank` is on.
# `ASK_RERANK` overrides it in runtime.exs.
config :kiln_cms, KilnCMS.Ask, rerank: false

# AI-assisted SEO drafting (#60). The deterministic analysis and score in the
# editor are ALWAYS on and need none of this — the block below gates the
# optional "propose a title/description/keywords" step only, and is off by
# default: with `generator: nil` no module is called and no content leaves the
# deployment. The intended production setup is an on-prem endpoint
# (`model: "ollama:llama3.1"`); a hosted provider works too, and is announced at
# boot and in the editor. API keys are resolved by `req_llm` from its own
# environment, never read or stored by Kiln. See docs/seo.md.
# Timezone database (#480). Elixir ships none, so `DateTime.shift_zone/2` and
# anything wall-clock returns `{:error, :utc_only_time_zone_database}` without
# it. Set globally rather than per-call: a caller that forgets does not get a
# subtly-UTC answer, it gets an error.
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Editorial advisory checks (#476, #495, #377) — the non-blocking advice panels
# in the content editor. Order here is display order. Plugins append their own
# via the `advisories/0` callback on `Kiln.Plugin`; a check that raises is
# dropped and logged rather than taking the editor down. See `Kiln.Advisory`.
#
# Three namespaces: `Kiln.Advisory.Checks.*` are feature-neutral (an
# accessibility panel wants them verbatim), `KilnCMS.Seo.Checks.*` are
# search-specific, `KilnCMS.Compliance.Checks.*` are claim checks. Which panel
# each one appears in is the check's own `lenses/0`, not this list — see
# `Kiln.Advisory`.
config :kiln_cms, Kiln.Advisory,
  checks: [
    KilnCMS.Seo.Checks.Meta,
    KilnCMS.Seo.Checks.Keyphrase,
    KilnCMS.Seo.Checks.Indexability,
    KilnCMS.Seo.Checks.Readability,
    # #551 parity gaps. Both are `:info`-only and English-gated: a pixel width
    # is a model of a font Google can change, and a regex-grade passive
    # detector has error bars that a warning would misrepresent.
    KilnCMS.Seo.Checks.PixelWidth,
    KilnCMS.Seo.Checks.PassiveVoice,
    Kiln.Advisory.Checks.Headings,
    Kiln.Advisory.Checks.ImageAlt,
    Kiln.Advisory.Checks.VideoCaptions,
    Kiln.Advisory.Checks.InternalLinks,
    Kiln.Advisory.Checks.LinkText,
    Kiln.Advisory.Checks.AllCaps,
    KilnCMS.Compliance.Checks.Claims,
    KilnCMS.Compliance.Checks.Disclaimer
  ]

# Editorial claim checking (#377) — the compliance panel. Registered above but
# inert until `enabled: true`: both checks return `:n_a` while it is off, so an
# install that never asked for this pays a map lookup and shows no panel.
#
# `require_at_publish` is the separate, harder switch — it turns an
# `:error`-severity match into a refused publish
# (`KilnCMS.CMS.Validations.ComplianceClaims`) rather than advice.
#
# The shipped rule pack is deliberately narrow, and is meant to be extended per
# publication. See `KilnCMS.Compliance` for why bare curative vocabulary
# ("cures", "heals") is NOT in it.
#
# This is the DEPLOYMENT-WIDE layer (#857). Each site's own answer lives on its
# `KilnCMS.CMS.SiteCompliance` row, edited at `/editor/compliance`, and
# `KilnCMS.Compliance.Settings` resolves the two — a site with no row inherits
# exactly what is here, which is what a single-tenant install wants.
config :kiln_cms, KilnCMS.Compliance,
  enabled: false,
  require_at_publish: false,
  disclaimer: nil,
  rules: :default

# Form submission spam scoring (#477) — post-storage triage on top of the
# honeypot/rate-limit pre-storage defenses in `KilnCMS.Forms`. Order here is
# irrelevant (weights just sum); a check that raises is dropped and logged
# rather than failing a visitor's submission. Plugins append their own via
# the `spam_checks/0` callback on `Kiln.Plugin`. See `Kiln.Forms.SpamCheck`.
config :kiln_cms, Kiln.Forms.SpamCheck,
  threshold: 50,
  checks: [
    Kiln.Forms.SpamCheck.Checks.LinkDensity,
    Kiln.Forms.SpamCheck.Checks.DisallowedKeywords,
    Kiln.Forms.SpamCheck.Checks.FillTime,
    Kiln.Forms.SpamCheck.Checks.LocaleMismatch
  ]

# `req_llm` (and its `llm_db` catalog) source a `.env` from the working
# directory into the OS environment at application start, unconditionally —
# including on a default install with drafting off. That would let a stray
# `.env` beside a release quietly populate the production environment, and a
# developer's local one bleed into `mix test`. Kiln reads no provider secrets
# itself, so nothing here needs it.
config :req_llm, load_dotenv: false
config :llm_db, load_dotenv: false

config :kiln_cms, KilnCMS.Seo,
  generator: nil,
  model: nil,
  temperature: 0.3,
  max_tokens: 700,
  timeout_ms: 20_000,
  max_input_chars: 12_000,
  min_words: 50,
  title_max: 60,
  description_max: 160,
  keyword_max: 5,
  # Both buckets must pass: per-user stops a stuck button, per-org is the
  # actual spend ceiling.
  per_user_limit: {20, :timer.minutes(1)},
  per_org_limit: {200, :timer.hours(1)},
  # The share of `per_org_limit` that UNATTENDED callers — the #942 automation
  # reactions, which nobody is waiting on — may spend. The remainder is
  # reserved for an editor clicking "Suggest with AI", so a background rule
  # cannot leave them staring at a rate-limit error caused by something they
  # can neither see nor inspect (#943). 0.0 stops automation drafting against
  # this budget entirely; 1.0 restores the old shared-bucket behaviour.
  unattended_share: 0.5

# Block-level AI assist in the content editor (#60) — draft, continue,
# summarize, rewrite, shorten or expand one rich-text block.
#
# A SEPARATE switch from KilnCMS.Seo above, deliberately. That one sends a
# page's text and gets three short metadata strings back; this one also sends
# the editor's typed instruction and returns prose for the page body. An
# operator who accepted the first has not thereby accepted the second.
#
# Off by default: with `generator: nil` the editor renders no assist control
# and nothing leaves the deployment. See docs/ai-assist.md.
config :kiln_cms, KilnCMS.Assist,
  generator: nil,
  model: nil,
  # Warmer than SEO drafting: that path wants the most predictable phrasing of
  # a fixed fact, this one drafts prose a person will edit.
  temperature: 0.6,
  max_tokens: 1_200,
  timeout_ms: 45_000,
  max_input_chars: 8_000,
  max_instruction_chars: 500,
  max_output_chars: 6_000,
  # Tighter than SEO drafting on both counts. A generation here is many more
  # tokens than three metadata strings, so the same click costs more.
  per_user_limit: {10, :timer.minutes(1)},
  per_org_limit: {150, :timer.hours(1)}

# Optional Meilisearch backend — typo-tolerant, faceted keyword search over
# published content (Project Plan Phase 6). Disabled by default: with
# `enabled: false` no content write or publish ever talks to Meilisearch, so the
# lean install pays nothing. Enable it (and point it at a running instance — the
# `search` Docker Compose profile starts one) here or, for production, in
# runtime.exs via MEILI_* env vars. Run `mix kiln.meili.reindex` once after
# enabling. See docs/meilisearch.md.
config :kiln_cms, KilnCMS.Search.Meilisearch,
  enabled: false,
  url: "http://localhost:7700",
  master_key: nil,
  index: "kiln_content"

# Register pgvector's Postgrex extension so `vector` columns encode/decode.
config :kiln_cms, KilnCMS.Repo, types: KilnCMS.PostgrexTypes

# First-class static / edge export of fired artifacts (#353). The firing engine
# already produces immutable per-surface artifacts; this exports them to a
# static directory tree for CDN/air-gapped deploys (`mix kiln.export.static`, or
# the enqueuable KilnCMS.Firing.StaticExportWorker for admin/cron triggers).
# `output_dir` is the worker's destination — nil means the worker is a no-op, so
# it's safe to schedule before an operator picks a destination. See
# docs/static-export.md.
config :kiln_cms, KilnCMS.Firing.StaticExport,
  output_dir: nil,
  surfaces: [:web, :json, :json_ld, :llm]

# Nx's backend is set per-env: EXLA.Backend in dev/test, Nx.BinaryBackend (Nx's
# default) elsewhere. EXLA is excluded from the prod build because its
# from-source XLA NIF is too heavy for the build host; semantic search is
# disabled by default there.
#
# And since #1321 the :exla dep is not in a dev/test build either unless
# `KILN_ML` is on, so config/dev.exs and config/test.exs set that key
# conditionally — configuring an application that is not in the tree makes Mix
# warn on every boot. See config/ml_flag.exs.

# Organization name used as the JSON-LD publisher and as the provenance signing
# identity. Override in runtime.exs. Deliberately instance-wide: `KilnCMS.Branding`
# falls back to it, but per-site branding must not change what a signature attests.
config :kiln_cms, :site_name, "KilnCMS"

# White-label branding defaults (#48, see `KilnCMS.Branding`) — the instance-wide
# layer under each site's own `KilnCMS.CMS.SiteBranding` row. Override at runtime
# via SITE_NAME / BRAND_LOGO_URL / BRAND_PRIMARY_COLOR (config/runtime.exs).
# Unset keys fall through to the stock KilnCMS defaults, so a deployment that
# configures nothing renders exactly as before.
config :kiln_cms, :branding, []

# GraphQL schema introspection. Enabled by default for local/dev tooling;
# disabled in production (config/prod.exs) so the public /gql endpoint doesn't
# expose a full schema map for reconnaissance.
config :kiln_cms, :graphql_introspection, true

# The API documentation surface: the OpenAPI 3 document at
# `/api/json/open_api` and the Swagger UI explorer over it. Enabled by default
# for local/dev tooling; disabled in production (config/prod.exs) for the same
# reason introspection is, since #330 made the described surface include the
# write routes. `API_DOCS_ENABLED` overrides at runtime for operators
# publishing a public API. See `KilnCMSWeb.Plugs.ApiDocs`.
config :kiln_cms, :api_docs, true

# Open self-registration. `true` (default) lets anyone create a `:viewer`
# account via `/register`; set to `false` for an invite-only / internal CMS,
# which hides the registration route and rejects the registration action.
config :kiln_cms, :registration_enabled, true

# Multi-tenancy (epic #336). `true`: additional organizations may be created and
# each is served in isolation by host. The tenant axis is fully threaded — the
# `SetTenant` plug scopes the headless GraphQL/JSON:API surfaces from the request
# host, and every controller / LiveView / worker read on a per-site resource
# passes the tenant (verified by the pre-lift cross-org audit) — so a request on
# one site's host only ever sees that org's data.
#
# Whether a tenant-less read fails open or closed is `:strict_tenancy` below
# (#419) — on by default, so it fails closed.
#
# Set to `false` to hard-refuse a second org (a kill switch for single-tenant
# installs). The seeded default org is created by the backfill migration, which
# bypasses this guard, so bootstrapping is unaffected either way.
config :kiln_cms, :multitenancy_enabled, true

# Strict (fail-closed) tenancy (#419): every action on an org-scoped resource
# REQUIRES a tenant (`global?: false`); the sanctioned exceptions are marked
# `multitenancy :bypass` per action (newsletter token lookups). COMPILE-TIME:
# the value is baked into the resource DSL — changing it needs a recompile.
# The standard test env compiles fail-open for the pre-#419 suite; a dedicated
# CI leg (KILN_STRICT_TEST=1, --only strict_tenancy) exercises the strict
# build. Set `false` only to restore the legacy fail-open rollout behavior.
config :kiln_cms, :strict_tenancy, true

# Strict host→tenant matching (#563). Unrelated to `:strict_tenancy` above:
# that one is compile-time and about resources requiring a tenant, this one is
# RUNTIME (`TENANT_STRICT_HOST`) and about which tenant an unrecognized request
# `Host` resolves to. Off ⇒ the default org, which is right for a single-host
# install and wrong for a multi-tenant one, where it serves the default site's
# content to anyone with an unmatched Host. `:auto` (#1547) is on exactly when
# more than one organization exists; `true`/`false` override it. See
# `KilnCMSWeb.Tenant.strict_host?/0` and `KilnCMSWeb.Tenant.OrgCount`.
config :kiln_cms, :tenant_strict_host, :auto

# The operator's ceiling over form framing (#1133, `EMBED_ORIGINS_LOCKED`):
# locked, `EMBED_ORIGINS` is the most any form's or org's own embed allowlist
# may open, not only the default. `:auto` (#1618) locks exactly when more than
# one organization exists — the same verdict `:tenant_strict_host` reads — so
# on a single-org install the operator and the org admin stay one party, and on
# a shared one the operator's list caps every tenant. `true`/`false` override
# it. See `KilnCMS.Forms.EmbedCeiling.locked?/0`.
config :kiln_cms, :embed_origins_locked, :auto

# Tamper-evident history anchors (#356): at every publish, the document's full
# PaperTrail version chain is folded into a canonical hash and recorded
# (RSA-signed when a provenance signing key is configured — see
# `config :kiln_cms, KilnCMS.Provenance` below). Cheap (one hash fold + local
# sign per publish); disable only if the audit surface is unwanted.
config :kiln_cms, :audit_anchors_enabled, true

# Anchor EVERY versioned write, not just publishes (#356). Publish-time
# anchoring leaves edits between two publishes covered only retroactively;
# this closes that window at the cost of one signature and one `history_anchors`
# row per save. Off by default: a regulated deployment wants it, a blog does
# not. Anchors fold incrementally, so the cost does not grow with history.
#
# Override per deployment at runtime with KILN_AUDIT_ANCHOR_EVERY_WRITE=true
# (runtime.exs) — no rebuild needed to turn it back off.
config :kiln_cms, :audit_anchor_every_write, false

# Org-wide anchor-chain checkpoints (#666). Anchors make history tamper-evident
# against everything except TRUNCATION: delete a document's newest anchors and
# the surviving prefix still verifies, because nothing inside the document says
# how many there were. A checkpoint is the statement from outside — a signed
# Merkle commitment to every document's head anchor, minted on the cron below.
# Cheap: one signature per org per run plus a row per document whose head moved.
config :kiln_cms, :governance_checkpoints_enabled, true

# Where checkpoints are PUBLISHED. The default keeps them in the database, which
# still catches an attacker who deletes anchors and forgets `chain_checkpoints`
# — and does not survive one who remembers. A deployment that needs the property
# to actually hold points this at a sink its database credentials cannot rewrite:
# KILN_GOVERNANCE_WITNESS=file|s3 in runtime.exs. See KilnCMS.Governance.Witness.
config :kiln_cms, KilnCMS.Governance.Witness, adapter: KilnCMS.Governance.Witness.None

# How often a checkpoint is minted. Nightly by default because the cost is one
# signature per org, but the cadence is a SECURITY parameter, not a performance
# one: anchors minted since the last checkpoint are not yet witnessed, so the
# window in which a chain can be truncated undetected is exactly one interval.
# A regulated deployment shortens it (KILN_GOVERNANCE_CHECKPOINT_CRON="0 * * * *").
# `false` disables the scheduled run without disabling checkpoints, for a
# deployment that drives `mix kiln.audit.checkpoint` from its own scheduler.
config :kiln_cms, :governance_checkpoint_cron, "40 3 * * *"

# When the external link sweep runs (#474). Safe to leave scheduled everywhere:
# outbound checking is opt-in per site, so with nobody opted in this reads one
# settings row per org and stops. Nightly, and offset from the checkpoint run so
# two per-org sweeps don't start in the same minute. `false` disables the
# schedule for a deployment that drives `KilnCMS.Links.Sweep.run/0` itself.
config :kiln_cms, :link_check_cron, "20 4 * * *"

# When the task due-soon/overdue digest runs (#501): groups each org's open
# tasks due today-or-earlier or within the next few days by assignee and
# sends one email per assignee. Mornings, so the digest is waiting when an
# editor starts their day rather than landing overnight. `false` disables the
# schedule for a deployment that drives its own equivalent.
config :kiln_cms, :task_digest_cron, "0 8 * * *"

# When the occurrence sweep advances `next_occurrence_at` (#766). HOURLY, and
# that period IS the feature's staleness window: the "what's on" index sorts on
# a stored value, so an event that finished stays at the top of the listing
# until the next run. Offset to :50 so it doesn't share a minute with anything
# above. Cheap to leave scheduled everywhere — a site with no event-shaped
# content does one indexed probe per content type and matches nothing. `false`
# disables the schedule for a deployment that drives `KilnCMS.Events.Sweep.run/0`
# itself.
config :kiln_cms, :occurrence_sweep_cron, "50 * * * *"

# The deferred A/V metadata strip (#1122). `:sync` (default) remuxes on the
# upload request, bounded (#1112); `:deferred` stages the upload to PRIVATE
# storage as `quarantined: true` and `KilnCMS.Media.AVStripWorker` strips,
# promotes and releases it — needs `Storage.private_available?/0`, else falls
# back to `:sync` with a warning. `KILN_AV_STRIP_MODE` in runtime.exs.
config :kiln_cms, :av_metadata_strip, :sync

# Hourly removal of held uploads whose file is gone or whose strip keeps failing
# (`KilnCMS.Media.QuarantineReaper`, #1122): row purged, private blob deleted,
# once older than `:media_quarantine_max_age_hours` (24). `false` disables.
config :kiln_cms, :media_quarantine_reaper_cron, "20 * * * *"

# Hourly sweep of the federation replay nonce store (#967,
# `KilnCMS.Federation.SeenSignatureSweeper`): rows past their `expires_at`
# cannot verify anyway, so this is hygiene. `false` disables.
config :kiln_cms, :federation_nonce_sweep_cron, "40 * * * *"

# When the content-freshness sweep runs (docs/content-lifecycles.md): finds
# published content whose `health` has gone :overdue or :expired and dispatches
# an automation event per record, so a team can turn staleness into assigned
# work. Daily, and early — a review reminder is a cadence measured in months, so
# the minute it lands does not matter, but it should be waiting when someone
# starts their day rather than arriving mid-afternoon. Before the task digest
# (08:00) so a task this raises is in the morning's digest rather than
# tomorrow's. `false` disables the schedule for a deployment driving
# `KilnCMS.CMS.HealthSweep.run/0` itself.
config :kiln_cms, :health_sweep_cron, "30 7 * * *"

# When the security audit log is pruned to each org's retention window (#2241).
# Daily, off-peak. `false` disables the schedule for a deployment driving
# `KilnCMS.Security.prune/1` itself.
config :kiln_cms, :security_log_prune_cron, "20 3 * * *"

# Whether booting enqueues the one-off occurrence backfill (#766). On, because
# the alternative is an upgrade step a human has to remember, and the feature
# silently does nothing until they do — the migration cannot fill
# `next_occurrence_at` and the sweep above will not, since it visits rows whose
# occurrence has PASSED and a NULL has passed nothing.
#
# Deduplicated per recurrence engine version per day at the database level, so
# replicas queue one job between them and a release that changes the expansion
# (`KilnCMS.Events.Recurrence.engine_version/0`) always gets its own run. Cheap
# when there is nothing to do: the pass writes only rows whose value actually
# changes. Turn it off for a deployment that would rather
# run `mix kiln.occurrences.backfill` on its own terms.
config :kiln_cms, :occurrence_backfill_on_boot, true

# Whether booting enqueues the one-off sync-exposure backfill (#2275,
# `KilnCMS.Firing.SyncExposureBackfill`): every document public at that moment
# is recorded as disclosed, so the change feed may name it when it is later
# withdrawn. Deduplicated for a day; a redundant run writes nothing new.
config :kiln_cms, :sync_exposure_backfill_on_boot, true

# Whether booting enqueues the TOTP secret backfill
# (`KilnCMS.Accounts.TotpSecretBackfill`): secrets still stored in plaintext
# move to their encrypted columns. Ten minutes after boot, deduplicated for a
# day; a redundant run writes nothing.
config :kiln_cms, :totp_secret_backfill_on_boot, true

# Whether booting enqueues the webhook URL backfill (#2794,
# `KilnCMS.Webhooks.UrlBackfill`): endpoint URLs still stored in plaintext are
# cleared once their encrypted copy is written, and full URLs in the delivery
# log are masked. Ten minutes after boot, deduplicated for a day. Turn it off
# for a rolling deploy that takes longer than that.
config :kiln_cms, :webhook_url_backfill_on_boot, true

# Whether booting enqueues the erasure backfill
# (`KilnCMS.Accounts.ErasureBackfill`): accounts erased by an earlier release
# get the erasure steps added since (#2991: their linked newsletter
# subscriptions are deleted). Ten minutes after boot, deduplicated for a day;
# a redundant run writes nothing.
config :kiln_cms, :erasure_backfill_on_boot, true

# Whether booting enqueues the section layout sweep
# (`KilnCMS.CMS.SectionLayoutSweep`, #3060): section layouts no field carries
# any more, left by 1.9.x and 1.10.x, are deleted, so a field filed under that
# name later does not inherit them. Ten minutes after boot, deduplicated for a
# day; a redundant run deletes nothing.
config :kiln_cms, :section_layout_sweep_on_boot, true

# Whether booting enqueues the stranded release item sweep
# (`KilnCMS.CMS.StrandedReleaseItemSweep`, #3072): release items left pending
# on a release that already went live, was rolled back or archived are
# cancelled, so their records can join another release. Each is logged at
# info. Ten minutes after boot, deduplicated for a day; a redundant run
# cancels nothing.
config :kiln_cms, :stranded_release_item_sweep_on_boot, true

# Whether booting enqueues the generation of an ML-DSA-65 content-signing key
# (`KilnCMS.Provenance.GenerateMlDsaKeyWorker`, #3829), for an install that has
# an RSA one and no ML-DSA-65 one. Ten minutes after boot; not queued where a
# key exists, or on a runtime without ML-DSA-65.
config :kiln_cms, :ml_dsa_key_generation_on_boot, true

# Whether booting enqueues the repair of formatted text values
# (`KilnCMS.CMS.FormattedValuesRepair`, #3944): what a field held when an
# earlier release made it formatted text is stored as a save would store it.
# Ten minutes after boot, one at a time; a run that finds nothing to repair
# writes nothing.
config :kiln_cms, :formatted_values_repair_on_boot, true

# Enterprise SSO via OpenID Connect (#331). Compile-time gate (like
# :registration_enabled's route conditional): `enabled: false` (default) means
# no SSO strategy is compiled — no sign-in button, no OAuth routes, zero
# surface. To enable: set `enabled: true` here (or in a deploy overlay),
# recompile, and provide OIDC_CLIENT_ID / OIDC_CLIENT_SECRET / OIDC_ISSUER /
# OIDC_REDIRECT_URI at runtime. OIDC_LABEL and OIDC_ID_TOKEN_ALG: docs/sso.md.
config :kiln_cms, :sso_oidc, enabled: false

# Content locales. Content is modelled per-locale (unique [slug, locale]); the
# delivery layer serves the requested locale with a fallback to the default.
# Non-default locales are served under a `/<locale>/…` URL prefix.
config :kiln_cms, :i18n, default_locale: "en", locales: ["en"]

# Consumer-facing access tiers ("audiences"). Independent of the editorial RBAC
# role (`:admin`/`:editor`/`:viewer`, which gates *authoring*): an audience
# gates which signed-in end-users may *read* a published record. `:public` is
# always implied (world-readable) and must stay first. Content carries one
# `audience`; a user carries the set of `audiences` they belong to, and may read
# a gated record only if its audience is in that set (editors/admins see all).
# Override per-deployment, e.g. `[:public, :member, :premium]`.
config :kiln_cms, :audiences, [:public, :member]

# How many days soft-deleted (trashed) content is retained before the nightly
# AshOban `purge_trashed` trigger hard-deletes it.
config :kiln_cms, :trash, retention_days: 30

# How many days recorded editor search queries (KilnCMS.Analytics.SearchQuery)
# are retained before the nightly AshOban `purge_expired` trigger deletes them.
# Rows carry no actor/IP, but the query text can contain PII or confidential
# titles, so it isn't kept indefinitely. See docs/data-flows.md (#213, #220).
config :kiln_cms, :search_analytics, retention_days: 90

# How many days of daily content-view buckets (KilnCMS.Analytics.ContentViewDay)
# are retained before the nightly AshOban `purge_expired` trigger deletes them.
# A bucket is (content type, id, UTC day, count) with no visitor data at all, so
# unlike search queries this is a capacity limit rather than a privacy one; a
# year-plus keeps year-over-year comparisons resolvable (#45).
config :kiln_cms, :view_analytics, retention_days: 400

# Referrer attribution (KilnCMS.Analytics.ReferrerDay, #619) — off by default.
# Runtime-readable (`Application.get_env/3`, not `compile_env`): set
# KILN_ANALYTICS_REFERRERS=true to enable without a rebuild. See
# config/runtime.exs and docs/environment-variables.md.
config :kiln_cms, :analytics_referrers, enabled: false

config :ash_graphql, authorize_update_destroy_with_error?: true

# GraphQL subscriptions (real-time headless): the DSL is opt-in while beta.
# Fields are declared per content resource (see KilnCMS.CMS.Content).
config :ash_graphql, :subscriptions, true

# `audio/mp4` and `text/vtt` are absent from the `mime` package's table (#494),
# and two things break without them: `allow_upload`'s `accept: ~w(.m4a .vtt)`
# refuses to compile an extension it can't resolve to a type, and
# `KilnCMS.Storage.S3` sets each object's stored `Content-Type` from
# `MIME.from_path/1` — an `.m4a` would go up as `application/octet-stream` and
# come back down as a file no browser will play.
#
# Note for anyone changing this: the `mime` package reads its config at COMPILE
# time, so an edit here needs `mix deps.clean mime --build` to take effect.
config :mime,
  extensions: %{"json" => "application/vnd.api+json"},
  types: %{
    "application/vnd.api+json" => ["json"],
    "audio/mp4" => ["m4a"],
    "text/vtt" => ["vtt"],
    # XLIFF 2.0, the translation-vendor interchange format (#502). Registered
    # because `allow_upload(accept: ~w(.xlf .xliff))` refuses an extension MIME
    # cannot resolve — and because the export's `content-type` should name what
    # the file is rather than fall back to octet-stream.
    "application/xliff+xml" => ["xlf", "xliff"]
  }

config :ash_json_api,
  show_public_calculations_when_loaded?: false,
  authorize_update_destroy_with_error?: true

config :ash,
  # Ash 3.33 refuses to compile until this is chosen. `:codepoints` is what
  # the SQL data layer counts, so a `max_length` validated in Elixir and one
  # enforced atomically in Postgres agree, and a value's stored size is
  # bounded (a grapheme can carry unbounded combining characters; `:mixed`
  # keeps the old grapheme count and that gap).
  default_string_length_count: :codepoints,
  allow_forbidden_field_for_relationships_by_default?: true,
  include_embedded_source_by_default?: false,
  show_keysets_for_all_actions?: false,
  default_page_type: :keyset,
  policies: [no_filter_static_forbidden_reads?: false],
  keep_read_action_loads_when_loading?: false,
  default_actions_require_atomic?: true,
  read_action_after_action_hooks_in_order?: true,
  bulk_actions_default_to_errors?: true,
  transaction_rollback_on_error?: true,
  redact_sensitive_values_in_errors?: true,
  known_types: [AshPostgres.Timestamptz, AshPostgres.TimestamptzUsec]

config :spark,
  formatter: [
    remove_parens?: true,
    "Ash.Resource": [
      section_order: [
        :authentication,
        :token,
        :user_identity,
        :graphql,
        :json_api,
        :admin,
        :postgres,
        :resource,
        :code_interface,
        :actions,
        :policies,
        :pub_sub,
        :preparations,
        :changes,
        :validations,
        :multitenancy,
        :attributes,
        :relationships,
        :calculations,
        :aggregates,
        :identities
      ]
    ],
    "Ash.Domain": [
      section_order: [
        :graphql,
        :json_api,
        :admin,
        :resources,
        :policies,
        :authorization,
        :domain,
        :execution
      ]
    ]
  ]

config :kiln_cms,
  namespace: KilnCMS,
  ecto_repos: [KilnCMS.Repo],
  generators: [timestamp_type: :utc_datetime]

# Configure the endpoint
config :kiln_cms, KilnCMSWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # `root_layout` so error pages carry the same `<html>`/`<head>` shell —
  # app.css, brand tokens, favicon, title — as an ordinary page (#681). Without
  # it, a `NoRouteError` 404 or a 500 rendered by the endpoint's error renderer
  # shipped the branded markup as raw unstyled HTML, while a `/:slug` 404 (an
  # ordinary controller render through the `:browser` pipeline) came back fully
  # styled — two 404s on one site that looked nothing alike. `layout: false`
  # stays: the error templates supply their own inner `Layouts.public` chrome,
  # so only the root shell is missing. The root layout's CSRF `<meta>` is now
  # resolved through `Layouts.csrf_token/0`, which fails safe, so an error
  # rendered from a conn outside the normal pipeline still renders the shell
  # instead of risking a second failure inside the handler.
  render_errors: [
    formats: [html: KilnCMSWeb.ErrorHTML, json: KilnCMSWeb.ErrorJSON],
    layout: false,
    root_layout: {KilnCMSWeb.Layouts, :root}
  ],
  pubsub_server: KilnCMS.PubSub,
  live_view: [signing_salt: "LPPY3qp7"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :kiln_cms, KilnCMS.Mailer, adapter: Swoosh.Adapters.Local

# Cryptographically signed / provenance-verified content (#340). When enabled,
# each fired :web/:json/:json_ld artifact gets a C2PA-*style* detached manifest:
# a signed SHA-256 hash bound to a claim (signer identity, AI-generation
# disclosure, origin, version, timestamp), verifiable via /api/provenance/*.
# **On by default since 1.7** (#1929): /setup generates a signing key unless one
# is mounted, and an install with no key serves its artifacts `unsigned` rather
# than refusing them. `enabled: false` (KILN_PROVENANCE_ENABLED=false) produces
# no manifest and 404s the endpoints. See docs/provenance.md.
#
# `signing_key` reuses KilnCMS.Keys (the DKIM signing infra): `:dkim` shares the
# mail signing key, or point at a dedicated content-signing key with
# `{:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}}` / `{:file, %{"path" => …}}`
# (PKCS#1 RSA PEM, like DKIM). Configure the key source in runtime.exs for prod.
#
# `enabled`, `signing_key` and `retired_keys` are ALSO settable from the
# environment — KILN_PROVENANCE_ENABLED / _KEY_FILE / _RETIRED_KEY_FILES in
# runtime.exs (#608) — so a released image can turn provenance on, mount a key
# and register a rotated-out key without a rebuild. Values set there override
# the defaults below.
config :kiln_cms, KilnCMS.Provenance,
  enabled: true,
  # Human-readable signer identity; defaults to :site_name when unset.
  signer: nil,
  # Origin URL recorded in the claim; defaults to :public_base_url when unset.
  origin: nil,
  # Default AI disclosure when a document doesn't set custom_fields["ai_disclosure"]:
  # :human | :ai_assisted | :ai_generated.
  ai_disclosure: :human,
  signing_key: {:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}},
  # A mounted ML-DSA-65 key for the manifests' second signature (#3829), as an
  # `{:env, …}` or `{:file, …}` source (KILN_PROVENANCE_ML_DSA_KEY_FILE sets the
  # latter). nil signs with the generated one.
  ml_dsa_signing_key: nil,
  # Whether a manifest needs both signatures to be `verified` (#3829); one that
  # rests on RSA alone is then `unverifiable`. Off, because everything fired
  # before there was an ML-DSA-65 key rests on RSA alone: re-fire it first.
  # KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES sets it.
  require_both_signatures: false,
  # Keys that no longer sign but must still VERIFY: manifests and history
  # anchors (#356) record the key that signed them, so without this a rotation
  # would blind everything signed before it. Register the retired key's
  # **public half** — that is all verification needs, so the old private key
  # can be destroyed. Same provider tuples as `signing_key`, or a raw PEM.
  #   retired_keys: [{:file, %{"path" => "/etc/kiln/keys/2025.pub.pem"}}]
  #
  # This is the key to use HERE. KILN_PROVENANCE_RETIRED_KEY_FILES writes a
  # separate `:retired_key_files` (bare paths) that KeyRegistry.retired/0 unions
  # with this one, so the env var can only ADD verification keys — it is a second
  # key because Config deep-merges keyword lists and a list of `{:file, %{…}}`
  # tuples is one, so a runtime write to :retired_keys would Keyword.merge into
  # this list and silently drop its :file entries. Do not set :retired_key_files
  # here: it has one writer (runtime.exs) and a runtime write REPLACES it.
  retired_keys: []

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  kiln_cms: [
    # --format=esm + --splitting: dynamic import() (the lazily loaded TipTap
    # editor) becomes a separate content-hashed chunk instead of shipping in
    # app.js to every public visitor. Root layout loads app.js type="module".
    args:
      ~w(js/app.js --bundle --splitting --format=esm --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  kiln_cms: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Kept out of the request log: a passphrase, and the bearer grants that ride in
# a query string for a caller that cannot set headers — a preview token
# (`?preview_token=`, #1887) and a passphrase grant (`?unlock=`, #496).
# `invite_token` (#2135): the site-invitation link's path parameter, which
# accepts the invitation for whoever holds it. This filters the logged params
# map only; a token in the request path is redacted from the request line by
# `KilnCMSWeb.RequestRedaction` (#2449), as for `/magic_link` and
# `/password-reset` tokens.
# Human verification (#2249). Off until the operator names a provider and its
# keys (config/runtime/console.exs); the secret defaults to CHALLENGE_SECRET_KEY.
config :kiln_cms, KilnCMS.Challenge, secret_key: {:env, %{"var" => "CHALLENGE_SECRET_KEY"}}

# The request log's parameter filter. Kept under `:kiln_cms`, not Phoenix's own
# `:filter_parameters`: Phoenix compiles that when it starts, before the plugins
# are loaded, so `KilnCMS.Application` compiles this list into it at boot
# instead, with every installed human-verification provider's field appended
# (#2508). An overlay extends Kiln's filter by setting this key (copy the list
# and add to it). One that sets `config :phoenix, :filter_parameters` itself
# replaces Kiln's filter outright: Kiln then appends nothing to it, and only
# warns at boot about a field it misses.
config :kiln_cms, :filter_parameters, [
  "password",
  "passphrase",
  "preview_token",
  "unlock",
  "invite_token",
  # A sign-in unlock link's path parameter (#2250); `"unlock"` above already
  # matches it as a substring, named here so removing that one cannot drop it.
  "unlock_token",
  # Human-verification tokens (#2249): ours, and the fields the built-in
  # providers' own markup posts (reCAPTCHA's always, Turnstile's if it were
  # ever rendered with its default input). A plugin provider's field is added
  # at boot (`KilnCMS.Application`).
  "challenge_token",
  "cf-turnstile-response",
  "g-recaptcha-response",
  # The same token on a public form submission.
  "_kiln_challenge",
  # Credentials a socket's connect params or a link's params carry: the
  # collab and GraphQL sockets' `token` / `Authorization`, the bridge's
  # `api_key`, and the `:token` of a sign-in, reset or preview link. Matching
  # is by substring and case-sensitive, hence both spellings of
  # `Authorization`. KilnCMS.Config.Redaction warns at boot if one is dropped.
  "token",
  "secret",
  "authorization",
  "Authorization",
  "api_key",
  # The address typed into Forms → Form settings → Erase a visitor's entries
  # (`erase[email]`, #3813): LiveView's debug-level event log would otherwise
  # write the very address being erased. Masks the whole `erase` map.
  "erase",
  # Visitor and user addresses (#3843): a form's email field, sign-in's
  # `user[email]`, the API's `email`. Matched by substring like the rest, so
  # it also masks `notify_emails`, `email_verified` and the like.
  "email"
]

# Phoenix's own key, left empty for `KilnCMS.Application` to fill at boot. nil
# (not Phoenix's default `["password", "token"]`) is how boot tells Kiln's
# filter from one an overlay set here itself, and Phoenix compiles nothing
# while it is nil. Nothing writes params before the boot fills it; anything
# that did would raise rather than log them unfiltered.
config :phoenix, :filter_parameters, nil

# The embedded form's human-verification mount (#2249): an esbuild profile of
# its own, with no splitting, since the embed iframe loads this one file and
# never app.js. Declared here rather than beside `kiln_cms` above so the line
# anchors in docs/environment-variables.md stay put; `config` merges the two.
config :esbuild,
  kiln_challenge_embed: [
    args:
      ~w(js/challenge_static.js --bundle --format=esm --target=es2022 --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# The script for signed-out content pages (#2402): `assets/js/public.js`, picked
# over app.js by `KilnCMSWeb.Layouts.js_bundle_path/1`. A profile of its own,
# not a second entry in `kiln_cms`: with `--splitting` the two would share a
# chunk, one more request on every page. No splitting here either; it is one
# small file. After the profiles above for the same reason as
# `kiln_challenge_embed`: the docs' line anchors into this file stay put.
config :esbuild,
  kiln_public: [
    args:
      ~w(js/public.js --bundle --format=esm --target=es2022 --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Error tracking (Sentry). The DSN is only set in config/runtime.exs from the
# SENTRY_DSN env var, so with no DSN every capture is a no-op — dev, test, and
# precommit never reach out to Sentry. Transport uses the default Finch client
# (Finch is already in the tree via Req), so no extra HTTP client is pulled in.
# Oban job failures are captured automatically; request context is attached by
# `Sentry.PlugContext` in the endpoint. Source context is packaged into the
# release by `mix sentry.package_source_code` (see Dockerfile).
config :sentry,
  enable_source_code_context: true,
  root_source_code_paths: [File.cwd!()],
  # Drop expected retry noise: transient mail-delivery failures are raised so
  # Oban retries (greylisting, a blip), and reporting each attempt of each
  # recipient buries real issues. The systemic relay-outage case is surfaced
  # once, aggregated, by KilnCMS.Mail.RelayAlert. See KilnCMS.SentryFilter.
  before_send: {KilnCMS.SentryFilter, :before_send},
  integrations: [oban: [capture_errors: true]]

# OpenTelemetry. Spans are dropped (`traces_exporter: :none`) and the
# instrumentation is never attached unless OTEL_EXPORTER_OTLP_ENDPOINT is set at
# runtime (config/runtime.exs flips `:otel_enabled` and the exporter on). This
# keeps dev/test/precommit free of tracing overhead and exporter connection
# noise. Instrumentation is wired up in KilnCMS.Application.setup_observability/0;
# see docs/observability.md.
config :kiln_cms, :otel_enabled, false

# Prometheus metrics exporter (#1362). Off: nothing records
# KilnCMSWeb.Telemetry.metrics/0 and no port is opened. The KILN_METRICS_*
# variables override these at runtime (config/runtime/observability.exs); see
# KilnCMSWeb.Metrics for why the listener is its own port on loopback.
config :kiln_cms, KilnCMSWeb.Metrics, enabled: false, port: 9568, bind: :loopback, token: nil

config :opentelemetry, traces_exporter: :none

# When the backup last-good markers are brought in step with the newest
# verified backup (#2554, `KilnCMS.Backups.MarkerSyncWorker`), for deployments
# that back up with host cron only. Cheap: a directory listing and one query.
# `false` disables it; `backup.sh prune` then keeps only the newest complete
# set unless an in-app backup writes the marker. Down here rather than with
# the other cron defaults so it shifts none of the line anchors
# docs/environment-variables.md keeps into this file.
config :kiln_cms, :backup_marker_sync_cron, "*/15 * * * *"

# When the in-app backup schedules are checked (part of #2219,
# `KilnCMS.Backups.Scheduler`): every minute, one read of the enabled
# schedules, and a backup asked for only when a schedule's window is due. A
# window is a schedule's occurrence, not a tick, so a coarser cadence
# (`*/5 * * * *`) only fires up to that much later. `false` disables it; the
# schedules then never run. Down here for the same reason as the line above.
config :kiln_cms, :backup_scheduler_cron, "* * * * *"

# When the backups held before an editor operation are swept (#2228,
# `KilnCMS.Backups.OperationHoldSweepWorker`): a hold whose backup failed or
# never came, whose operation never started, or whose operation stopped
# answering, moves on. One read of the open holds. `false` disables it. Down
# here for the same reason as the lines above.
config :kiln_cms, :backup_hold_sweep_cron, "*/5 * * * *"

# When upgrade requests whose time ran out are marked expired (ADR 0121,
# `KilnCMS.Security.UpgradeRequestSweepWorker`). One read, and it only
# tidies: a timed-out request is closed to every read and write already.
# `false` disables it. Down here for the same reason as the lines above.
config :kiln_cms, :upgrade_request_sweep_cron, "*/5 * * * *"

# When admin allowlists nobody confirmed in time are recorded as lapsed
# (#3941, `KilnCMS.Security.AdminAllowlistLapseWorker`). One read, and it only
# records: a lapsed list can't be confirmed and was never enforced. `false`
# (or KILN_ADMIN_ALLOWLIST_LAPSE_CRON) disables it. Down here for the same
# reason as the lines above.
config :kiln_cms, :admin_allowlist_lapse_cron, "*/5 * * * *"

# How long a pending upgrade request stays open before it expires, in
# seconds (ADR 0121, `KilnCMS.Security.UpgradeRequest.pending_ttl_s/0`). An
# hour. Read as 60 below a minute and as 86_400 above 24 hours. A claimed
# request's two hours are fixed and not set here.
config :kiln_cms, :upgrade_request_pending_ttl_s, 3600

# When one node fetches the search engines' published crawler IP ranges
# (#2586, KilnCMS.CrawlerVerification.RangesWorker) and sends them to the
# others. Every 6 hours; a list stays fresh for 24, so three runs in a row may
# fail before a list stops answering. A node with a stale list also queues a
# fetch of that list at boot and every 10 minutes (at most one job per 10
# minutes cluster-wide). `false` stops every automatic fetch, those included:
# nothing fetches a list unless the operator queues the job, so the lists go
# stale within a day and claims fall back to DNS (DuckDuckBot's go
# unverified). KILN_CRAWLER_RANGES=false turns the lists off altogether.
# Down here so the line anchors
# docs/environment-variables.md keeps into this file stay put.
config :kiln_cms, :crawler_ranges_cron, "17 */6 * * *"

# IndexNow (#2257, `KilnCMS.IndexNow`). Off here, so dev and test never submit;
# config/runtime/delivery.exs turns production to `:auto` (on unless the
# deployment carries a KILN_ENV_LABEL, or KILN_INDEXNOW says otherwise). The
# sweep picks up URLs a failed or capped flush left, every 10 minutes.
config :kiln_cms, KilnCMS.IndexNow, submit: false
config :kiln_cms, :index_now_sweep_cron, "*/10 * * * *"

# Private job arguments (#2992, `KilnCMS.Jobs.PrivateArgsScrub`): drops form
# submission data and automation payloads from finished jobs that still hold
# them, once ten minutes after boot (deduplicated for an hour) and daily.
# `false` on either turns that run off. Down here for the same line-anchor
# reason as the entry above.
config :kiln_cms, :private_args_scrub_on_boot, true
config :kiln_cms, :private_args_scrub_cron, "50 4 * * *"

# Form entry retention (#2265, `KilnCMS.Forms.RetentionWorker`): deletes form
# entries past their form's retention, or the site default, daily. `false`
# turns it off. Down here for the same line-anchor reason as the entry above.
config :kiln_cms, :form_retention_cron, "40 3 * * *"

# Registration expiry (#2515, `KilnCMS.Accounts.Registrations.ExpiryWorker`):
# turns away registrations still unconfirmed after a site's
# `expire_unconfirmed_after_days`, daily. `false` turns it off. Down here for
# the same line-anchor reason as the entry above.
config :kiln_cms, :registration_expiry_cron, "20 4 * * *"

# Billing webhook event retention (#3303, `KilnCMS.Billing.WebhookEventPurgeWorker`):
# deletes settled provider webhook events past their retention
# (`KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`, 30 by default) daily, off-peak.
# `false` turns it off. Down here for the same line-anchor reason as the entry
# above.
config :kiln_cms, :billing_webhook_purge_cron, "50 3 * * *"

# Billing membership reconcile (#3304, `KilnCMS.Billing.ReconcileWorker`): asks
# the payment provider about memberships whose events were probably lost, and
# applies what it reports. Hourly. `false` turns it off.
config :kiln_cms, :billing_reconcile_cron, "25 * * * *"

# Read-back checks (#3951, `KilnCMS.Readback.SweepWorker`): picks up the ones
# nobody is looking after, every 10 minutes. Makes no outbound request.
config :kiln_cms, :readback_sweep_cron, "*/10 * * * *"

# Media derivation left outstanding by a storage outage (#3295,
# `KilnCMS.Media.DeriveSweepWorker`): hourly, asks again for the poster,
# duration or variants of items whose job gave up. `false` turns it off.
config :kiln_cms, :media_derive_sweep_cron, "35 * * * *"

# Files attached to form entries (part of #2263, `KilnCMS.Forms.FileSweepWorker`):
# hourly, deletes those whose entry is gone and uploads that never became one.
# `false` turns it off.
config :kiln_cms, :form_file_sweep_cron, "20 * * * *"

# Block event retention (`KilnCMS.History.PruneWorker`): deletes a document's
# events below its newest snapshot older than the retention window
# (`KILN_DOCUMENT_EVENT_RETENTION_DAYS`, 90 by default, `0` keeps everything)
# daily, off-peak. `false` turns it off.
config :kiln_cms, :document_event_prune_cron, "10 4 * * *"

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

# Downstream project overlay. A deployment that layers a `projects/<name>/`
# subproject onto this repo (see projects/README.md) drops a `config/project.exs`
# next to this file to register its domains and plugin. Imported after the env
# config so the overlay can build on (and override) it. The reusable core never
# ships this file — the conditional makes a clean checkout a no-op.
if File.exists?(Path.join(__DIR__, "project.exs")), do: import_config("project.exs")
