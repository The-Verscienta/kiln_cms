import Config
config :kiln_cms, Oban, testing: :manual

# As in development: a form's redirect may use plain HTTP on this machine
# (#2264). `RedirectSaveTest` covers it being off, as in production.
config :kiln_cms, KilnCMS.Forms.Redirect, allow_local_http: true

# No backup heartbeat process (#2218): it would beat and sweep the lock on a
# timer against the sandbox. Tests drive `KilnCMS.Backups.Heartbeat.tick/1`.
config :kiln_cms, KilnCMS.Backups, heartbeat?: false

# The free-space check (#2423) reads a fixed 1 PB, not the runner's disk, so
# the backup tests pass on a nearly full CI runner. Tests that check the
# check set their own reading; one reads the real `df`.
config :kiln_cms, KilnCMS.Backups, free_space: fn _path -> {:ok, 1_125_899_906_842_624} end

# Directory queues (#2845) on, as in production, but driven through a recorder:
# under `testing: :manual` Oban's notifier still runs, so a real
# `Oban.start_queue/1` would start a producer fetching from the sandbox.
# `KilnCMS.Test.DirQueueControl` keeps each test's queues to itself.
config :kiln_cms, KilnCMS.Backups,
  dir_queues?: true,
  dir_queue_control: KilnCMS.Test.DirQueueControl

# `KilnCMS.Backups.fail_freshness_runs/0` (#2225): a test can make the
# freshness read of the run history fail. Compiled in only here.
config :kiln_cms, :backup_freshness_test_seam, true

# No boot-time occurrence backfill (#766). Every test runs inside a rolled-back
# sandbox, but application boot is OUTSIDE them — so an enqueue there commits a
# real `oban_jobs` row, which `DataCase.drain_oban/0` then re-executes inside
# whichever unrelated test drains next. `test_helper.exs` deletes stray rows and
# warns when it does; leaving this on would make that warning fire on every run
# and train away a signal that exists to catch real leakage.
config :kiln_cms, :occurrence_backfill_on_boot, false
config :kiln_cms, :legacy_audiences_migration_on_boot, false
config :kiln_cms, :sync_exposure_backfill_on_boot, false
config :kiln_cms, :totp_secret_backfill_on_boot, false
config :kiln_cms, :webhook_url_backfill_on_boot, false
config :kiln_cms, :erasure_backfill_on_boot, false
config :kiln_cms, :section_layout_sweep_on_boot, false
config :kiln_cms, :stranded_release_item_sweep_on_boot, false
config :kiln_cms, :ml_dsa_key_generation_on_boot, false
config :kiln_cms, :formatted_values_repair_on_boot, false

# Keep DNS checks and the port-25 preflight off the network in tests; explicit
# `dns:`/`tcp:` opts in DnsCheck tests still override these.
config :kiln_cms, KilnCMS.Mail.DnsCheck,
  dns: KilnCMS.Test.StubDNS,
  tcp: KilnCMS.Test.StubTCP

# Run best-effort analytics writes (page-view + search-query recording) inline
# rather than in a detached supervised task, so the upsert stays on the test's
# ExUnit SQL sandbox connection — avoids a connection leaking past the owning
# test and racing assertions. See ContentController / SearchPaletteLive.
config :kiln_cms, :async_analytics, false
# Never cache the dynamic-type registry in tests: the cache is one global
# Cachex key while test sandboxes are per-test, so a cached registry would
# leak one async test's TypeDefinitions into another's requests.
config :kiln_cms, KilnCMS.CMS.ContentTypes, cache_registry?: false
# Route outbound webhook HTTP through a Req.Test stub in tests.
config :kiln_cms, KilnCMS.Webhooks, req_options: [plug: {Req.Test, KilnCMS.Webhooks}]
# The optional CDN purge (`KILN_CDN_PURGE_URL`) is unset here, like a default
# deployment; its tests set a URL and stub the receiver.
config :kiln_cms, KilnCMS.CDN, req_options: [plug: {Req.Test, KilnCMS.CDN}]

# oEmbed (#489) is OFF by default everywhere, including here — the tests that
# need it turn it on themselves, so nothing accidentally makes an outbound
# request. `req_options` points at a Req.Test stub for when they do; the
# SafeUrl `resolve_dns: false` below is what lets a stub host resolve at all.
config :kiln_cms, KilnCMS.OEmbed,
  enabled: false,
  req_options: [plug: {Req.Test, KilnCMS.OEmbed}]

# Webhook URL validation: skip DNS resolution for Req.Test stub hosts.
config :kiln_cms, KilnCMS.Webhooks.SafeUrl, require_https: false, resolve_dns: false

# ActivityPub federation (#491). **Off**, like production — the federation
# tests turn it on for themselves via `KilnCMS.FederationFixtures`. Leaving it
# on globally would make every publish in the whole suite enqueue an
# announcement job, which is a side effect on tests that have nothing to do
# with federation (and did visibly perturb the hybrid-search suite).
# Outbound requests (actor fetches, inbox deliveries) go through a Req.Test stub.
config :kiln_cms, KilnCMS.Federation,
  enabled: false,
  req_options: [plug: {Req.Test, KilnCMS.Federation}]

# Content experiments (#499). Off, like production — the experiment tests turn it
# on for themselves. On globally it would make every delivery request in the
# suite consult the running-experiment cache, and would flip experimented pages
# to `no-store` under tests that assert cache headers.
config :kiln_cms, KilnCMS.Experiments, enabled: false

# Security alerts (#2245) off for the suite: recording an event claims a row
# lock on its alert window, and two sandboxed tests minting an API key would
# wait on each other's uncommitted claim of the same platform window. Tests
# about alerts turn them on for themselves (async: false).
config :kiln_cms, KilnCMS.Security.Alerts, enabled: false

# The deployment-wide failed sign-in signal off for the suite, for the same
# reason: its installation-wide counter rows are written by every failed
# sign-in, and sandboxed tests would wait on each other's uncommitted rows.
# Tests about it turn it on for themselves (async: false).
config :kiln_cms, KilnCMS.Accounts.SignInVelocity, enabled: false

# Outbound link checking (#474). Every request goes to a Req.Test stub; nothing
# in the suite may reach the real web. The per-host throttle is widened to
# effectively off, because pacing is tested directly (`Links.Throttle`) and
# leaving it at its two-second production window would make any test that
# checks two URLs on one stub host wait for it.
config :kiln_cms, KilnCMS.Links.External, req_options: [plug: {Req.Test, KilnCMS.Links.External}]
config :kiln_cms, KilnCMS.Links.Throttle, per_host: {10_000, 1_000}

# Read-back checks (#3951): off until a test approves a target, and then every
# look goes to a Req.Test stub. The pacing is widened for the reason above.
config :kiln_cms, KilnCMS.Readback, req_options: [plug: {Req.Test, KilnCMS.Readback}]
config :kiln_cms, KilnCMS.Readback.Throttle, per_host: {10_000, 1_000}

# S3 storage adapter: dummy credentials + route ExAws HTTP through a Req.Test
# stub, so the adapter is exercised end-to-end (signing included) with no live S3.
config :ex_aws, access_key_id: "test", secret_access_key: "test", region: "us-east-1"

config :kiln_cms, KilnCMS.Storage.S3,
  bucket: "kiln-test",
  public_base_url: "https://cdn.test/kiln-test",
  req_options: [plug: {Req.Test, KilnCMS.Storage.S3}]

# Route Unsplash HTTP through a Req.Test stub. No access key here — the
# integration stays disabled unless a test opts in by merging one into the
# `:unsplash` app env.
config :kiln_cms, :unsplash, req_options: [plug: {Req.Test, KilnCMS.Unsplash}]

# Route the upstream update check through a Req.Test stub, so no test ever
# reaches api.github.com. Left enabled so the enabled/disabled branches can
# both be exercised by overriding this per-test.
config :kiln_cms, Kiln.Updates, req_options: [plug: {Req.Test, Kiln.Updates}]

# The plugin health check (#2244) is off by default here: it inherits the
# update check's `enabled: true`, and with the dependency fixture plugin
# installed every System or Security posture test would otherwise ask the
# stub. Its tests enable it per case; requests go to a Req.Test stub.
config :kiln_cms, Kiln.Plugins.Health,
  enabled: false,
  req_options: [plug: {Req.Test, Kiln.Plugins.Health}]

# The security notices feed (#2522) is off by default here for the same
# reason, and because the core's own notices check would otherwise ask it on
# every System or Security posture mount. Tests that read it set `url:`
# (unset follows the update feed, kilncms.dev's); requests go to a Req.Test
# stub.
config :kiln_cms, Kiln.SecurityNotices,
  url: false,
  req_options: [plug: {Req.Test, Kiln.SecurityNotices}]

# The HTTP governance witness (#733) reaches an operator-configured transparency
# log. Never dialled for real in tests; the stub stands in for the log.
config :kiln_cms, KilnCMS.Governance.Witness.HTTP,
  req_options: [plug: {Req.Test, KilnCMS.Governance.Witness.HTTP}]

# Route social-provider HTTP (#497) through a Req.Test stub, so no test ever
# reaches bsky.social or somebody's Mastodon instance. Nothing posts without a
# configured account, so this is a safety net rather than the gate.
config :kiln_cms, KilnCMS.Social, req_options: [plug: {Req.Test, KilnCMS.Social}]

# App-icon verification (#629) fetches an operator-supplied URL server-side to
# measure it. Stubbed here so the suite never dials out; tests that exercise the
# absolute-URL branch install their own `Req.Test.stub/2`.
config :kiln_cms, KilnCMS.Branding.AppIcon,
  req_options: [plug: {Req.Test, KilnCMS.Branding.AppIcon}]

# Media sideloading (#487) fetches attachment URLs taken from an uploaded export
# file — the most content-chosen fetch in the system. Stubbed so the importer
# never dials a site being migrated away from; a test that lets media through
# installs its own `Req.Test.stub/2`, and one that does not gets a loud
# "no stub" failure rather than a silent network attempt.
config :kiln_cms, KilnCMS.Media.Ingest, req_options: [plug: {Req.Test, KilnCMS.Media.Ingest}]

# Web Push (#628). No VAPID keys by default, so `KilnCMS.Push.enabled?/0` is
# false and the suite's editorial actions enqueue no push jobs — the push tests
# configure a pair explicitly. `req_options` points the sender at a stub for
# when they do.
config :kiln_cms, KilnCMS.Push, req_options: [plug: {Req.Test, KilnCMS.Push}]

# Route payment-provider HTTP through a Req.Test stub, so no test ever reaches
# api.stripe.com. Billing still stays inert unless a test configures credentials
# on the `KilnCMS.Billing.Settings` singleton — `configured?/0` gates every
# surface — so the stub is only reachable once a test opts in.
config :kiln_cms, KilnCMS.Billing, req_options: [plug: {Req.Test, KilnCMS.Billing}]

# Extra locales so the locale-aware delivery tests have something to switch to.
config :kiln_cms, :i18n, default_locale: "en", locales: ["en", "fr", "es"]

# Resolve GraphQL subscriptions synchronously in the publishing (test) process
# so reads stay on the test's sandbox connection.
config :kiln_cms, start_subscription_batcher: false

config :kiln_cms, token_signing_secret: "DxVOH7q7LauTIqk0KY8Mj2auM6QzdpHw"
config :bcrypt_elixir, log_rounds: 1
config :ash, policies: [show_policy_breakdowns?: true], disable_async?: true

# In tests, prevent async Task-based analytics recording (view counts, search queries)
# which can produce noisy "owner exited" DB connection errors under Ecto sandbox
# when the task outlives the test process. Tests that assert on the side-effects
# call the record functions synchronously instead.
config :kiln_cms, :analytics_enabled, false

# Rate-limit overrides for the suite.
#
# `:api` / `:delivery` / `:gql` / `:probe` stay raised: those doors still see
# enough traffic from a *single* test's own address (or from `build_conn/0`
# callers that have not moved onto ConnCase's unique default) that the real
# production ceilings would 429 unrelated assertions.
#
# `:register` used to be raised alongside `:auth` (#715, #724), because every
# ConnCase request peered from `127.0.0.1` and shared one bucket. ConnCase's
# setup now mints a per-test address (#936), so `:register` exercises the
# shipped ceiling. Files that deliberately share an address — proving a
# per-account budget is not per-IP — opt back in with `loopback_conn/0`.
#
# `:auth` itself went back to being raised (#747), not because #936 didn't
# work — it did, for every test that uses ConnCase's per-test `conn` — but a
# long tail of controller/LiveView tests still build their own bare
# `build_conn()` against an `:auth`-bucket route (a redirect-to-/sign-in
# assertion, a replay/hold/tamper case reusing the setup `conn`, …), which
# peers from loopback and pools onto one `auth:127.0.0.1` bucket regardless of
# #936. #726 then added real volume to that shared bucket — every two-factor
# verify is a *second* `:auth` request alongside its sign-in — and #747 also
# doubled the production ceiling for the same reason, so the untouched test
# default would have filled twice as fast per 2FA test as it used to. Sized
# generously against the suite's own volume, not against production —
# `SignInRateLimitTest` reads this value rather than hardcoding it, so it
# still spends a real, finite budget on its own address to prove the
# boundary; it is just a larger one now.
#
# `:unlock` stays raised: the lock suite still posts a dozen passphrases from
# one address in a window (#496).
config :kiln_cms, KilnCMSWeb.RateLimit,
  limits: %{
    api: {1_000_000, :timer.minutes(1)},
    delivery: {1_000_000, :timer.minutes(1)},
    auth: {500, :timer.minutes(1)},
    # Same reason (#496): the lock suite posts a dozen passphrases from one
    # address in one window, and the shipped 10/min would 429 whichever test
    # happened to run last. `RateLimit.default_limits/0` still pins the real
    # number, so the threat model stays asserted.
    unlock: {200, :timer.minutes(1)},
    preview_api: {1_000_000, :timer.minutes(1)},
    gql: {1_000_000, :timer.minutes(1)},
    probe: {1_000_000, :timer.minutes(1)},
    # Every `live/2` in the suite is a root join from the same (unresolved)
    # address (#1183); `LiveJoinBudgetTest` lowers this back for its own tests.
    live_join: {1_000_000, :timer.minutes(1)},
    # Every frame the collab suite pushes is charged to the seeded actor
    # (#1305), and one test's actor may push many; raised out of the way, and
    # `CollabChannelTest`/`SocketEventBudgetTest` lower it back for their own
    # budget tests.
    collab_event: {1_000_000, :timer.minutes(1)},
    # Same reason as `live_join` above, for the `/ws/*` sockets
    # (`KilnCMSWeb.SocketJoinBudget`); `SocketJoinBudgetTest` lowers these back
    # for its own tests.
    gql_join: {1_000_000, :timer.minutes(1)},
    bridge_join: {1_000_000, :timer.minutes(1)},
    collab_join: {1_000_000, :timer.minutes(1)},
    # `GET /api/feed` connects (#2275); `ChangeFeedControllerTest` lowers it back for
    # its own 429 test.
    feed_join: {1_000_000, :timer.minutes(1)},
    # The export suite downloads many times as the same seeded actors
    # (#2293); `ContentExportControllerTest` lowers it back for its 429 test.
    export: {1_000_000, :timer.minutes(1)}
  }

# Per-account auth budgets (#478). The whole suite signs in as seeded users and
# sends reset/magic-link mail, and every bucket keys on the email — so the real
# limits would have unrelated auth tests refusing each other's sign-ins and
# swallowing each other's mail (the ETS table is node-wide and is not reset
# between test files). `KilnCMS.Accounts.AccountThrottleTest` tightens all four
# back down per-test, under `async: false`, to assert the real behaviour.
config :kiln_cms, KilnCMS.Accounts.AccountThrottle,
  budget: 1_000_000,
  window: :timer.minutes(15),
  mail_budget: 1_000_000,
  mail_window: :timer.hours(1),
  # Per sender (#2451): the suite's seeded admins send many invitations.
  invitation_sender_budget: 1_000_000,
  # The second-factor budget (#714) keys on a user id rather than an email, so
  # it cannot collide across test files the way the others can — but the 2FA
  # controller suite drives several attempts against one seeded user, and the
  # real budget of 5 is small enough to reach by accident. Raised on the same
  # principle; `AccountThrottleTest` tightens it back per-test.
  second_factor_budget: 1_000_000,
  second_factor_window: :timer.minutes(15)

# Configure your database
#
# `hostname:` and `database:` are NOT here — they are in config/runtime.exs,
# under `config_env() == :test`, because both come from environment variables
# (POSTGRES_HOST, MIX_TEST_PARTITION) that differ between the CI shards and
# between local worktrees. Mix records the evaluated compile-time config in
# its build manifest and recompiles the whole app when the project's own
# values change, so a `database:` that varied per shard made every shard that
# restored another shard's cached `_build` recompile all of it (#1392).
# Runtime config is read at boot and never enters that record.
# The MIX_TEST_PARTITION row in docs/environment-variables.md anchors it.
config :kiln_cms, KilnCMS.Repo,
  username: "postgres",
  password: "postgres",
  pool: Ecto.Adapters.SQL.Sandbox,
  # ExUnit's default max_cases is ALSO schedulers * 2, so a pool of exactly
  # that size hands every concurrently-running test case one connection with
  # zero headroom. But a LiveView test needs several checkouts at once — the
  # test process, the LiveView, the per-request settings lookups, any spawned
  # task — and at saturation a new owner's checkout queues behind a full pool
  # and dies, which is the "owner exited" crash on rotating unrelated files
  # (#1348). The `+ 8` is that headroom.
  #
  # Deliberately NOT raised here: `queue_target`/`queue_interval`. The other
  # #1348 signature ("dropped from queue after ~995ms") comes from waiters on
  # a single sandbox owner's connection while a long transaction holds it.
  # Measured on a full local run, a 5s ceiling changed nothing — the same 80
  # waiters (all degrade-by-design settings lookups) still timed out, having
  # held >5s — while adding ~4s of wall time to each, +290s on the suite.
  pool_size: System.schedulers_online() * 2 + 8,
  # The per-statement `:timeout`, 30 s instead of Ecto's 15 s (#2545). Under a
  # loaded host any statement can exceed 15 s, not only the heavy ones: an
  # ordinary single-row insert in a setup failed `CustomFieldIndexTest`, a
  # `FieldDefinition` create was cancelled in `ReferenceLinksApiTest` (#2620),
  # and a `MailSettingsLiveTest` insert held its connection past 15 s, all in
  # full `mix precommit` runs. A slow statement is not a wrong one; the cost
  # is only paid by a test that is about to fail anyway. It stays well under
  # the sandbox's 120 s ownership timeout, so a statement that is really
  # wedged still fails the test instead of hanging it.
  timeout: :timer.seconds(30)

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :kiln_cms, KilnCMSWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "zXEJCKb9XY9OLFWheUXYzIb7uNd/polpymYt9sZ63H8kZSs9i/Bl7UAqiM2uGbHF",
  server: false

# In test we don't send emails
config :kiln_cms, KilnCMS.Mailer, adapter: Swoosh.Adapters.Test

# A site's own relay (#1322) is not merged over the mailer config above, so it
# needs its own stand-in: one that records the connection config it was handed,
# which is what a site-relay test asserts on. The SSRF check stays ON — tests
# use public-looking host names, which `SafeUrl`'s `resolve_dns: false` passes.
config :kiln_cms, KilnCMS.Mail.SiteRelay, adapter: KilnCMS.SiteRelayTestAdapter

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Use the EXLA (XLA) backend for Nx in tests — the :exla dep is only available in
# dev/test, and then only with `KILN_ML=1` (#1321). Prod/e2e fall back to
# Nx.BinaryBackend (see config/config.exs).
#
# Conditional, not unconditional: configuring an application that is not in the
# tree makes Mix print "You are configuring an application that does not really
# exist" on every boot of a lean build.
#
# This is the one value in this file that depends on the ENVIRONMENT rather
# than on this file's bytes, which matters for CI's shared `deps`/`_build`
# cache — see .github/actions/setup-mix, whose key hashes this file. The `ml`
# job is the only one that sets KILN_ML, and it carries its own MIX_BUILD_ROOT
# and its own cache key for exactly this reason.
Code.require_file(Path.expand("ml_flag.exs", __DIR__))

if KilnCMS.Config.MLFlag.enabled?() do
  config :nx, default_backend: EXLA.Backend
end

# Exercise the collab CRDT channel in tests (joins refuse when off).
config :kiln_cms, :collab_prototype, true
# Collab doc persistence + checkpoint materialization are exercised by their
# own (sync) test suites; off by default so DocServers spawned by async
# channel/editor tests never touch the sandboxed database from an unowned
# process.
config :kiln_cms, KilnCMS.Collab.Crdt, persist?: false, materialize?: false

# Field-lock takeovers wait this long for the holder's flush before moving on.
# Short so the "holder does not answer" path is testable without a 3 s wait;
# grace and idle keep their defaults (a test that needs them starts its own
# lock process with explicit timings).
config :kiln_cms, KilnCMS.Collab.FieldLock, flush_ms: 400

# The test-suite plugin (D18): exercises every plugin seam — block union
# membership, admin nav/route, supervision child, Oban queue merge.
config :kiln_cms, :plugins, [KilnCMS.FixturePlugin, KilnDepFixture.Plugin]

# A fixed CORS allowlist so the CORS tests can assert both the allowed and
# denied paths deterministically (prod default is `[]` / same-origin only).
config :kiln_cms, :cors_origins, ["https://frontend.test"]

# Same idea for embeddable forms (#562): a fixed allowlist so the route tests
# assert a real configured policy rather than the shipped default, which is
# same-origin only. Because this override is global, the shipped default is NOT
# covered by anything in an async test — that is what
# `test/kiln_cms_web/controllers/form_embed_default_test.exs` and
# `test/kiln_cms_web/live/form_builder_embed_warning_test.exs` are for: both are
# `async: false` and clear this key, so the zero-config path #562 is about is
# exercised through the real request pipeline rather than by passing a setting
# as an argument.
config :kiln_cms, :embed_origins, ["https://embedder.test"]

# OIDC SSO (#331): enabled in test with placeholder settings so the strategy,
# its routes, and the register action compile and are testable. No live IdP is
# contacted — tests drive the register action directly.
config :kiln_cms, :sso_oidc,
  enabled: true,
  client_id: "kiln-test-client",
  client_secret: "kiln-test-secret",
  base_url: "https://idp.example.test",
  redirect_uri: "http://localhost:4002/auth"

# Passkeys (#331): stub the Wax verification seam — tests exercise the real
# base64url plumbing, storage, counter regression, and token minting around it.
config :kiln_cms, KilnCMS.Accounts.WebAuthn, verifier: KilnCMS.StubWebAuthnVerifier

# RBAC scope memoization off: tests mutate memberships/roles mid-process and
# assert the new scope immediately (prod keeps the few-second process memo).
config :kiln_cms, KilnCMS.Accounts.Scoping, memo_ttl_ms: 0

# Strict tenancy (#419) is COMPILE-TIME; the main suite predates it and calls
# interfaces tenant-less (resolving the default org), so tests compile
# fail-open. The strict CI leg sets KILN_STRICT_TEST=true (or 1/yes/on) and
# runs the @moduletag :strict_tenancy smoke suite against a strict-compiled
# build. Parsed by the standalone snippet in strict_test_flag.exs — see its
# header for why this can't just call KilnCMS.Config.Env (#646).
Code.require_file("strict_test_flag.exs", __DIR__)

config :kiln_cms,
       :strict_tenancy,
       KilnCMS.Config.StrictTestFlag.strict?(System.get_env("KILN_STRICT_TEST"))

# A site's own single sign-on (#1561): every request to a site's identity
# provider — discovery, token endpoint, signing keys — goes to a `Req.Test`
# stub, so the suite runs the real OIDC flow without a network.
config :kiln_cms, KilnCMS.Accounts.SiteSso,
  req_options: [plug: {Req.Test, KilnCMS.Accounts.SiteSso}]

# Host matching (#1547): pinned OFF rather than left on `:auto`, and the
# VM-global verdict it reads (`KilnCMSWeb.Tenant.OrgCount`) is never moved by
# OrgCount itself. Auto reads that verdict, and since #1662 so does an explicit
# `false` (a `:multi` verdict refuses unknown hosts either way) — so if any test
# creating an org through the action could flip it to `:multi`, every later
# test's default `www.example.com` Host, which matches no org, would start being
# refused depending on test order. Tracking off means no count at boot, no
# periodic recount (it runs outside the SQL sandbox anyway), and no record or
# broadcast on create: the verdict stays `:unknown` for the run, which a pinned
# `false` treats as lenient. Tests of the verdict turn tracking on, set the
# verdict themselves, and restore both.
config :kiln_cms, :tenant_strict_host, false
config :kiln_cms, :tenant_org_tracking, false

# The console-origin refusal's test seam (threat model, residual 16; ADR 0093):
# compiles `KilnCMSWeb.Tenant`'s per-process console-host override into the test
# build, and into no other. A test calls
# `KilnCMS.ConsoleOriginHelpers.declare_console_host/0` to run as if
# `KILN_CONSOLE_HOST` were set, without changing routing or any other test's
# process. Nothing declared means the refusal decides as in production.
config :kiln_cms, :console_origin_test_seam, true

# The embed ceiling (#1618): pinned OFF for the same reason. Auto locks on the
# same VM-global verdict, so one test creating an org through the action would
# cap every other test's form and org embed lists at `:embed_origins` above —
# refusing their writes and clamping their served `frame-ancestors` depending
# on test order. Tests of auto set `:auto` and the verdict themselves.
config :kiln_cms, :embed_origins_locked, false

# Provenance is on by default from 1.7 (#1929), and with it every fire signs
# its artifacts when a key resolves. Off here so the suite does not depend on a
# key in the developer's shell or a generated one left in the test database; the
# provenance tests turn it on and supply a key themselves.
config :kiln_cms, KilnCMS.Provenance, enabled: false

# Breached-password check (#2240): off in the suite, so no test calls a third
# party; the tests that exercise it switch it on with a stub for their own
# duration (`KilnCMS.BreachedPasswordFixtures`).
config :kiln_cms, KilnCMS.Accounts.BreachedPassword, enabled: false

# Human verification (#2249). No provider is configured, so nothing is ever
# required; `KilnCMS.ChallengeFixtures.enable!/1` turns it on for a test with
# the fake provider (`KilnCMS.ChallengeFake`), and Turnstile's own tests point
# the transport at a `Req.Test` stub.
config :kiln_cms, KilnCMS.Challenge,
  providers: [KilnCMS.ChallengeFake],
  req_options: [plug: {Req.Test, KilnCMS.Challenge}]

# The sign-in unlock request (#2250) runs its lookup and mail inline, like
# `:async_analytics` above, so they stay on the test's sandbox connection;
# `KilnCMS.Accounts.SignInUnlockAsyncTest` turns the hand-off back on.
config :kiln_cms, KilnCMS.Accounts.SignInUnlock, async: false

# The headless recovery requests' hand-off (#2511) runs inline in tests too,
# for the same reason: the task would not own a sandbox connection.
config :kiln_cms, KilnCMS.Accounts.RecoveryRequest, async: false

# Search's per-sweep time budget (#2166) is 1.5 s by default: a `Search.global/2`
# sweep past it drops the legs it had not finished and answers those sections
# empty (`partial` in `Search.global_report/2`). On a loaded host, an async
# test's sweep can cross 1.5 s, and the test then fails on an empty result
# (#2337: the search page, `KilnCMS.Ask` and synonym tests). A generous budget
# keeps the budgeted path (deadlines, slots) under test without making the
# host's load part of the assertion. It stays well under the 30 s section
# ceiling (`@section_timeout`), so a wedged leg is cut at 10 s and the test
# fails on its empty result inside ExUnit's 60 s test timeout, rather than
# timing out the test. The tests about the budget set their own
# (`query_budget_test.exs`, `search_api_budget_test.exs`).
#
# How to tell if it happens anyway: a search test that finds nothing where it
# expected hits, with no error. Run the query through `Search.global_report/2`
# and look at `:partial`.
#
# `cut_grace` is 1 s, not production's 100 ms: a section the budget kills
# while it holds a connection takes down the SQL sandbox owner's connection,
# and every later read in the test fails (#2553). A loaded runner can
# take that long to finish the query a section is in. The budget tests'
# timing bounds leave room for it (budget 3 s + grace 1 s, under 6 s).
config :kiln_cms, KilnCMS.Search, query_budget: 10_000, cut_grace: 1_000

# A JSON field's schema check has a 1 s deadline in production. On a loaded
# runner even a tiny check can miss it, and a write test then gets "took too
# long" instead of the schema's own message (#3475, #3617). Tests of the
# deadline itself pass `deadline_ms:` to `FieldSchema.validate/3`.
config :kiln_cms, KilnCMS.CMS.FieldSchema, deadline_ms: 30_000

# Crawler verification (#2254) is on, like production, but asks
# `KilnCMS.Test.StubCrawlerResolver` instead of DNS: every address has no PTR
# record unless a test plants one, so nothing reaches the network. Tests that
# need a settled result without a lookup plant it with
# `KilnCMS.CrawlerVerification.put_result/4`.
#
# The caches are scaled down from 50,000 and 10,000 so a test can write more
# entries than a cache holds in well under a second and show that the bound
# evicts, and that a flood of rejections never evicts a verified result (#2588);
# the network-mark cache likewise (#2838).
config :kiln_cms, KilnCMS.CrawlerVerification,
  enabled: true,
  resolver: KilnCMS.Test.StubCrawlerResolver,
  max_entries: 2_000,
  max_verified_entries: 200,
  max_network_marks: 200

# Published crawler IP ranges (#2586): on, like production, but nothing
# fetches a list unless a test does, and every fetch goes to a Req.Test stub.
# `bootstrap?: false` keeps the application boot from queueing a fetch job,
# and the day-long `tick_ms` keeps `RangesSync`'s 10-minute check (which warns
# that no list is fresh) out of a long run's logs; its tests call it directly.
# Tests plant lists with `KilnCMS.CrawlerVerification.Ranges.put_fixture/3`.
config :kiln_cms, KilnCMS.CrawlerVerification.Ranges,
  enabled: true,
  bootstrap?: false,
  tick_ms: :timer.hours(24),
  req_options: [plug: {Req.Test, KilnCMS.CrawlerVerification.Ranges}]

# Backup destination adapters beyond Kiln's own and the plugins' (#2220): the
# fake whose settings make a call succeed, fail, raise, exit or hang, so the
# facade's boundary and the step chain can be tested without a real store,
# and a resumable one (#2223).
# Test-only; nothing else sets this key.
config :kiln_cms, KilnCMS.Backups.Destination,
  extra_adapters: [
    KilnCMS.Test.BackupDestinations.Fake,
    KilnCMS.Test.BackupDestinations.ResumableFake
  ]

# No boot-time job-args scrub (#2992), for the boot-enqueue reason at the top
# of this file. Down here so docs/environment-variables.md's line anchor into
# this file stays put.
config :kiln_cms, :private_args_scrub_on_boot, false

# S3 backup destinations (#2221): requests go to their own `Req.Test` stub
# (`KilnCMS.Test.FakeS3`), files of a few KiB already go in several parts,
# ranged reads are small, and retries don't wait. Down here so
# docs/environment-variables.md's line anchor into this file stays put.
config :kiln_cms, KilnCMS.Backups.Destination.S3,
  req_options: [plug: {Req.Test, KilnCMS.Backups.Destination.S3}],
  min_part_bytes: 1024,
  get_chunk_bytes: 1500

config :kiln_cms, KilnCMS.Backups.Retry, base_ms: 1, cap_ms: 4, margin_ms: 1_000

# WebDAV backup destinations (#2222): requests go to their own `Req.Test`
# stub (`KilnCMS.Test.FakeWebdav`). Down here so docs/environment-variables.md's
# line anchor into this file stays put.
config :kiln_cms, KilnCMS.Backups.Destination.Webdav,
  req_options: [plug: {Req.Test, KilnCMS.Backups.Destination.Webdav}]

# What the lock sweep records after it interrupts a backup (#3078) runs in
# the caller, so a test sees it once the sweep returns. The tests of the
# hand-off itself switch it back to `KilnCMS.Backups.Interrupts`' task.
config :kiln_cms, KilnCMS.Backups, interrupts: :inline

# Signs keyset pagination cursors (#3272). Without a secret Ash 3.38 encodes
# cursors as JSON, which the untyped key of a reference or media field sort
# (`CustomFieldQuery.Relations.sort_key/2`) cannot be. Production derives its own from SECRET_KEY_BASE (runtime/prod/web.exs).
config :ash, keyset_signing_secret: "06muyXbZ82dU1MsRnKdDa4cI6pIq4YZFSyG2etImfJY"

# A backup schedule's dead-man's-switch ping (#2229) answers from a stub too.
config :kiln_cms, KilnCMS.Backups.PingWorker,
  req_options: [plug: {Req.Test, KilnCMS.Backups.PingWorker}]

# IndexNow (#2257): never submits in test unless a test turns `submit` on, and
# then only to this stub.
config :kiln_cms, KilnCMS.IndexNow,
  submit: false,
  req_options: [plug: {Req.Test, KilnCMS.IndexNow}]

# The hourly ceilings on anonymous mail (`KilnCMS.Mail.AnonymousCeiling`) are
# one counter row per site and one for the instance, so every async test that
# signs someone up or submits an autoresponding form in the default site would
# write the same rows and wait on each other's open sandbox transactions. Off
# here; the ceilings' own tests, all `async: false`, turn them back on
# (`KilnCMS.AnonymousCeilingFixtures.enable!/1`).
config :kiln_cms, KilnCMS.Mail.AnonymousCeiling, enabled: false

# The cipher backup producers seal with (#3824): a test-only stand-in that is
# the real `KilnCMS.Backups.Crypt` unless a test switches it
# (`KilnCMS.Test.Sealer.use/1`), so CI without ML-KEM-768 (#3851) can test the
# producers. Read with `Application.compile_env`: a release can't swap it.
config :kiln_cms, KilnCMS.Backups.Seal, sealer: KilnCMS.Test.Sealer
