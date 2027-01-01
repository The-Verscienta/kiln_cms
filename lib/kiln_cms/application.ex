defmodule KilnCMS.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    assert_dev_routes_disabled_in_prod!()
    block_untrusted_image_loaders!()
    # A malformed revoked provenance key id refuses to boot: read as revoking
    # nothing, it would leave the key it meant to name trusted.
    :ok = KilnCMS.Provenance.KeyRegistry.validate_revoked!()
    setup_observability()
    # Strictly after `setup_observability/0` — that is where the Sentry logger
    # handler is attached, and reaching Sentry is the whole point (#634).
    KilnCMS.Config.Env.replay_collected()

    # Log Oban job lifecycle/exceptions. Without this, a failing delivery job
    # (e.g. a misconfigured mailer in prod) fails and retries silently — only
    # visible by querying `oban_jobs`. Attaching here makes those failures
    # show up in the logs, as the mailer config comment in runtime.exs assumes.
    # Kiln's own handler, not Oban's default logger: that one writes every
    # job's args, a mail job's recipient address among them (#3668).
    _ = KilnCMS.Jobs.Logger.attach()
    # Counts `/mcp` calls to a live-write tool a key is not offered: AshAi
    # answers those before any action runs (`KilnCMSWeb.Mcp.LiveWrites`).
    _ = KilnCMSWeb.Mcp.LiveWrites.attach()
    warn_if_no_mailer_in_prod()
    warn_if_mailer_tls_options_incompatible()
    warn_if_public_base_url_local()
    warn_if_secret_key_base_weak()
    warn_if_seo_drafting_egresses()
    warn_if_assist_egresses()
    warn_if_ask_egresses()
    warn_if_semantic_without_ml()
    warn_if_media_unwritable()
    warn_if_admin_allowlist_disabled()
    install_filter_parameters()
    warn_if_trace_redaction_missing()
    warn_if_challenge_provider_unusable()
    warn_if_challenge_test_keys_ignored()
    warn_if_challenge_api_sign_in_unset()
    log_crypto_capabilities()

    # Ensure custom AshPhoenix form error impls (e.g. for StaleRecord) are
    # loaded so they register with the protocol and prevent unhandled errors.
    _ = Code.ensure_loaded(KilnCMSWeb.AshFormErrors)

    # A `FieldDefinition` row loads its `field_type` with
    # `String.to_existing_atom/1`, and a plugin type's name (an overlay's
    # `:money`) exists as an atom only once a module naming it is loaded. The
    # registry names every type in a literal, so loading it here makes every
    # stored type loadable. A release preloads all modules; `mix phx.server`
    # and `mix run` load lazily, and there a page whose render read field
    # definitions before anything had touched the registry raised
    # `cannot load "money"` (the v1.8.0 upgrade rehearsal).
    {:module, _} = Code.ensure_loaded(KilnCMS.CMS.FieldTypes)

    # This boot's id, before any backup step can run (#2218): a step stamps it
    # on the backup lock, so a restarted node is told apart from a live one.
    _ = KilnCMS.Backups.init_boot_id()

    # The human-verification outage probe's slot (#2499), before any request
    # can need it: created once here, never lazily, so two first requests
    # cannot each make one and both probe.
    :ok = KilnCMS.Challenge.OutageProbe.setup()

    # This node's cached reading of installation-wide sign-in pressure, before
    # any sign-in can ask for it: created once here, for the same reason.
    :ok = KilnCMS.Accounts.SignInVelocity.Cache.setup()

    # The CA certificates a human-verification check needs, before any request
    # can need them, and while there are descriptors to read them with. Logs
    # its own failure, and never fails boot or holds it up for long.
    _ = KilnCMS.Challenge.load_ca_certificates()

    children = [
      KilnCMSWeb.Telemetry,
      # Aggregated log of CalendarLive's burst coalescing (#1336). The
      # `kiln_cms.calendar.requery` telemetry event has no production consumer
      # — `metrics/0` feeds LiveDashboard, which is compiled out with
      # `dev_routes` — so this is what actually reaches an operator. Silent
      # unless a calendar re-queried in the window.
      KilnCMS.CMS.CalendarRequeryMonitor,
      # Reclaim stale rate-limit buckets so an IP-rotating flood can't grow the
      # ETS table without bound (one row per `bucket:IP` otherwise lives forever).
      {KilnCMSWeb.RateLimit, clean_period: :timer.minutes(1), key_older_than: :timer.minutes(5)},
      # Cooldown bucket for the aggregated "relay unreachable" mail alert — one
      # fixed key, so the table stays tiny; a periodic clean keeps it honest.
      {KilnCMS.Mail.RelayAlert, clean_period: :timer.minutes(5)},
      # Once-a-minute log cooldown for mail the anonymous-mail ceilings
      # withhold: one fixed key per purpose and scope.
      {KilnCMS.Mail.AnonymousCeiling, clean_period: :timer.minutes(5)},
      # Cooldown buckets for the aggregated tenant-refusal-flood alert (#678) —
      # one fixed key per surface (`:plug`/`:live`/`:gql`/`:bridge`/`:collab`).
      {KilnCMSWeb.TenantRefusalAlert, clean_period: :timer.minutes(5)},
      # The node-local fallback for the shared auth budgets (#478, #1619). The
      # budgets themselves live in Postgres (`ThrottleStore`); this table is
      # only written while the database cannot answer. No `key_older_than`: the
      # fixed-window algorithm's cleaner deletes strictly on `expires_at`, and
      # never reads that option — setting it would be inert config that reads
      # like a floor.
      {KilnCMS.Accounts.ThrottleStore.Local, clean_period: :timer.minutes(5)},
      # Which security-alert thresholds this node already saw crossed in the
      # current window (#2639): one row per site that crossed one.
      {KilnCMS.Security.AlertTrips, clean_period: :timer.minutes(5)},
      # Per-user and per-org spend ceilings for every optional LLM feature (SEO
      # drafting, block assist). Started unconditionally: the table is empty
      # until someone asks for a generation, and starting it lazily would mean
      # the first request raced the supervisor.
      {KilnCMS.LLM.Budget, clean_period: :timer.minutes(5)},
      # Per-domain pacing for the external link checker (#474). Keyed by remote
      # host, so the table grows with the number of distinct hosts a sweep
      # touches — cleaned on the same schedule as the rest.
      {KilnCMS.Links.Throttle, clean_period: :timer.minutes(5)},
      # The same for read-back checks of consumers' pages (#3951).
      {KilnCMS.Readback.Throttle, clean_period: :timer.minutes(5)},
      # Caps concurrent on-the-fly image renders (`/media/:id/t/…`).
      KilnCMS.Media.TransformGate,
      # Caps concurrent malware scans (#2263). Opens no connection of its own, so
      # a scanner that is down or not set up does not matter to boot.
      KilnCMS.AntiVirus.Gate,
      # Bounded LRW content cache (see `KilnCMS.Cache.child_spec/1`).
      KilnCMS.Cache,
      # Generation tokens and last-known admin allowlists (#2502): unbounded
      # (a few keys per site) and never cleared, so a delivery flush or the
      # content cache's eviction cannot move one back. Explicit id for the
      # reason the WebAuthn store below gives.
      Supervisor.child_spec(
        {Cachex, [name: KilnCMS.Cache.generation_cache_name(), transactions: true]},
        id: KilnCMS.Cache.generation_cache_name()
      ),
      # Host→org resolution, on its own eviction schedule and the only cache
      # that remembers a miss (#659).
      KilnCMS.Cache.Hosts,
      # Per-org IP block rules, compiled, for the edge check (#2242). Its own
      # instance so a content bust never empties it and a flood of orgs cannot
      # evict published pages.
      KilnCMS.Security.IpBlocklist,
      # API keys verified on this node in the last 5 minutes, by hash, so a
      # rate-limit refusal can tell a real key from a forged one without a
      # database read (#2245). Before the Endpoint: the plugs write to it.
      KilnCMS.Security.ApiKeyTrip,
      # Each API key's last-use write, at most once an hour per key on this
      # node (#2523). Before the Endpoint: the plugs call it.
      KilnCMS.Accounts.ApiKeyUse,
      # Search-engine claims checked against DNS (#2254): the per-address
      # result cache, the single-flight table and a capped lookup supervisor.
      # Before the Endpoint, so the first request can already start a lookup;
      # a lookup that cannot start (busy, restarting) goes unchecked rather
      # than failing the request.
      KilnCMS.CrawlerVerification.Supervisor,
      # Content-addressed embedding vectors for the compute-on-demand path
      # (#852). Its OWN instance so an editing session cannot evict the
      # published records `Firing.Delivery` serves from during a DB outage
      # (#964).
      KilnCMS.Search.VectorCache,
      # Small dedicated store for in-flight WebAuthn challenges (#331) —
      # TTL-only, isolated from the content cache's busts/eviction pressure.
      # `child_spec/1` ids on the module, so a bare `{Cachex, …}` child needs an
      # explicit id: add a second one without it and the supervisor refuses to
      # start with a duplicate-id error.
      Supervisor.child_spec({Cachex, [name: KilnCMS.Accounts.WebAuthn.challenge_cache()]},
        id: KilnCMS.Accounts.WebAuthn.challenge_cache()
      ),
      # One-shot "breached password" notes between setting a password and the
      # sign-in that follows it (#2240) — TTL-only, node-local, best-effort, and
      # apart from the content cache so eviction pressure cannot drop one.
      Supervisor.child_spec({Cachex, [name: KilnCMS.Accounts.PasswordNotice.cache()]},
        id: KilnCMS.Accounts.PasswordNotice.cache()
      ),
      # Bounded LRW cache of remote ActivityPub actor documents (#966), so an
      # inbound activity that needs one does not re-fetch it per request. Its
      # own instance: the keys are URLs from unauthenticated callers, and a
      # burst of them must not evict anything that matters.
      KilnCMS.Federation.RemoteActor,
      # Bounded LRW firing-artifact cache (see `KilnCMS.Firing.Cache.child_spec/1`).
      KilnCMS.Firing.Cache,
      KilnCMS.Repo,
      {DNSCluster, query: Application.get_env(:kiln_cms, :dns_cluster_query) || :ignore},
      # Running backup steps, by chain (#2218), before Oban so a step can
      # register. `:duplicate`: the heartbeat's self-fence kills every one.
      {Registry, keys: :duplicate, name: KilnCMS.Backups.StepRegistry},
      # The heartbeat's backup-directory id reads (#2848), each in a task of
      # its own so a hung BACKUP_DIR can't hold up a beat. Single-flight per
      # heartbeat, so one at a time on a running node; at most four, so
      # heartbeats restarted on a hung mount can't pile up blocked readers
      # (each holds a dirty I/O scheduler, of which the VM has ten). Before
      # the heartbeat.
      {Task.Supervisor, name: KilnCMS.Backups.DirIdReaders, max_children: 4},
      # The last-good marker sync's backup-directory I/O (#3079), in tasks so
      # a hung BACKUP_DIR can't hold an Oban slot. Uncapped: the queue bounds
      # the tasks a job waits on, and the tracker below the ones it gave up
      # on (two, so the dirty I/O schedulers keep headroom beside the id
      # reads above). Both before Oban.
      {Task.Supervisor, name: KilnCMS.Backups.MarkerSyncIO},
      KilnCMS.Backups.MarkerSyncAbandoned,
      # What the backup lock sweep does after its commit when it interrupts a
      # backup (#3078): one task at a time, so a hung BACKUP_DIR holds one,
      # never the heartbeat or a request. Before Oban and the heartbeat.
      {Task.Supervisor, name: KilnCMS.Backups.InterruptTasks},
      KilnCMS.Backups.Interrupts,
      # Rescans of the backup destinations (#3838), up to ten minutes each and
      # going on when the page that asked goes away. Uncapped: only a platform
      # admin or the command line starts one, and one runs at a time.
      {Task.Supervisor, name: KilnCMS.Backups.RescanTasks},
      # The directory queues this node's heartbeat paused (#3095), kept
      # apart from it so a restarted heartbeat still resumes them. Before
      # the heartbeat.
      KilnCMS.Backups.DirQueues.Paused,
      # SFTP host key refusals this node met but couldn't stamp yet (#3767),
      # for retention to stamp before it prunes. Before Oban, whose backup
      # steps write it.
      KilnCMS.Backups.Destination.Sftp.PendingRefusals,
      # The self-fence's watchdog (#2848): kills this node's steps when the
      # heartbeat has not beaten for 90 s, even while a tick is stuck.
      backup_fence(),
      {Oban,
       AshOban.config(
         Application.fetch_env!(:kiln_cms, :ash_domains),
         oban_config()
       )},
      # This node's backup heartbeat (#2218): beats, sweeps the backup lock
      # and fences its own steps. After Oban, whose node name it beats under.
      backup_heartbeat(),
      {Phoenix.PubSub, name: KilnCMS.PubSub},
      # Subscribes this node to cluster-wide cache invalidations (#739), so a
      # deleted code-injection snippet stops executing everywhere rather than
      # on whichever node served the delete. After PubSub, which it needs.
      KilnCMS.Cache.ClusterBust,
      # Installs the search engines' published crawler IP ranges another node
      # fetched, answers peers asking for them, and queues a fetch when this
      # node has none fresh (#2586). After PubSub, which it subscribes to, and
      # Oban, which it queues on; before the Endpoint. Until it has a list,
      # claims fall back to DNS.
      KilnCMS.CrawlerVerification.RangesSync,
      # The change feed's local fan-out (#2083): one relay per scheduler,
      # keyed by org, so a publish hands its feed event off in one send
      # instead of delivering to every subscriber itself. After PubSub, which
      # it broadcasts on, and before the Endpoint, so it outlives the
      # subscribers on shutdown.
      {PartitionSupervisor,
       child_spec: KilnCMS.Delivery.Feed.Relay, name: KilnCMS.Delivery.Feed.Relays},
      # Whether more than one organization exists — what an unset
      # TENANT_STRICT_HOST decides strict host matching by (#1547). Counts
      # once in `init/1`, before the endpoint starts, so the first request
      # already has a verdict; after the Repo and PubSub, which it needs.
      KilnCMSWeb.Tenant.OrgCount,
      # Fire-and-forget tasks off the request hot path (best-effort page-view
      # analytics, search-query recording) so a DB write can't queue/slow
      # delivery. `max_children` bounds in-flight tasks: under a crawler/traffic
      # spike, excess best-effort writes are dropped instead of spawning without
      # limit and exhausting the DB pool (start_child returns {:error,
      # :max_children}, which callers treat as a dropped sample). Raised from 50
      # when page-view tracking gained its daily bucket (#45): each analytics
      # task made two round trips instead of one, so the same cap would have
      # halved the concurrency headroom before views start being dropped.
      #
      # Referrer attribution (#619) adds a third round trip to that same task
      # when `KILN_ANALYTICS_REFERRERS` is on — off by default, so this cap is
      # unchanged for now, but each task then lives measurably longer under
      # load and the same cap starts shedding samples sooner at a given
      # arrival rate. Revisit this number if a deployment enables the flag and
      # sees view/day-bucket undercounting increase.
      {Task.Supervisor, name: KilnCMS.TaskSupervisor, max_children: 100},
      # The sign-in unlock request's hand-off (#2250), apart from the shared
      # supervisor above so a burst of unlock requests cannot crowd out the
      # challenge gate or analytics, and they cannot crowd it out. A full
      # supervisor drops the request (`KilnCMS.Accounts.SignInUnlock`).
      {Task.Supervisor, name: KilnCMS.Accounts.SignInUnlock.TaskSupervisor, max_children: 20},
      # The headless password-reset and magic-link requests' hand-off (#2511,
      # `KilnCMS.Accounts.RecoveryRequest`), apart for the same reason. The two
      # kinds share it; a headless unlock request uses the unlock supervisor
      # above, as the browser form does. So a reset or magic-link flood cannot
      # shed unlock requests, but can shed each other.
      {Task.Supervisor, name: KilnCMS.Accounts.RecoveryRequest.TaskSupervisor, max_children: 20},
      # Media downloads bounded by `Ingest.store_url/2`'s `:fetch_timeout`
      # (#3327): API imports and the importers' sideloads, each up to a minute.
      # Apart from the shared supervisor so slow downloads cannot crowd out S3
      # multipart parts, the challenge gate or analytics. Sized to SafeFetch's
      # outbound slots, past which a download would only wait for one; a full
      # supervisor fails the download with `:too_many_outbound_requests`.
      {Task.Supervisor,
       name: KilnCMS.Media.FetchSupervisor, max_children: KilnCMS.SafeFetch.pool_slot_count()},
      # Security posture checks (#2252), one task per check per page load, each
      # under its own deadline. Apart from the shared supervisor so a page of
      # slow plugin checks cannot crowd out analytics or the challenge gate; a
      # full supervisor shows the check as busy (`Posture.Runner`).
      {Task.Supervisor, name: KilnCMS.Security.Posture.TaskSupervisor, max_children: 50},
      # Which posture reports are running, per site, so one site's pages can
      # hold only a few of the slots above at once (`Posture.with_slot/2`).
      {Registry, keys: :duplicate, name: KilnCMS.Security.Posture.Slots},
      KilnCMSWeb.Presence,
      KilnCMS.Collab.Locks,
      # Advisory field locks for the content editor (KilnCMS.Collab.FieldLock):
      # one process per record with a focused field, registered by its editing
      # topic. Stops itself once every field is free.
      {Registry, keys: :unique, name: KilnCMS.Collab.FieldLock.Registry},
      {DynamicSupervisor, name: KilnCMS.Collab.FieldLock.Supervisor, strategy: :one_for_one},
      # Collaborative-editing CRDT prototype (KilnCMS.Collab.Crdt): one
      # DocServer per open document, registered by channel topic. Idle-cheap —
      # servers only exist while editors are attached (+ a grace period).
      {Registry, keys: :unique, name: KilnCMS.Collab.Crdt.Registry},
      # `max_children` for the same reason as the task supervisor above (#676):
      # each DocServer pins a Yex NIF document in memory and lingers ten minutes
      # past its last client, so an unbounded supervisor is an unbounded amount
      # of resident memory. One server per document being edited, and #655 made
      # the key the resolved record, so a client can no longer conjure several
      # per document by varying the topic string — this bounds how many
      # documents can be open at once, not how many ways there are to name one.
      {DynamicSupervisor,
       name: KilnCMS.Collab.Crdt.DocSupervisor,
       strategy: :one_for_one,
       max_children: KilnCMS.Collab.Crdt.max_documents()},
      # Start a worker by calling: KilnCMS.Worker.start_link(arg)
      # {KilnCMS.Worker, arg},
      # The change feed's SSE streams (`GET /api/feed`, #2275): who is
      # streaming, for the per-client and per-node caps and the shutdown
      # drain, and which streams are replaying, for the replay gate. Before
      # the Endpoint, so they outlive every stream.
      {Registry, keys: :duplicate, name: KilnCMSWeb.FeedStream.Streams},
      {Registry, keys: :duplicate, name: KilnCMSWeb.FeedStream.Replays},
      # Start to serve requests, typically the last entry
      KilnCMSWeb.Endpoint,
      # AFTER the Endpoint, so it stops first: on shutdown it refuses new
      # streams and tells every open one to finish (a jittered `retry:` and
      # `event: shutdown`), so clients reconnect to another node with their
      # last id while the Endpoint is still up to close their connections.
      KilnCMSWeb.FeedStream.Drainer,
      # The build fingerprint the HTML ETag names (#2463), computed off the
      # boot path so the first pages find it ready. Temporary: a request
      # computes it itself if this has not finished, or did not.
      Supervisor.child_spec({Task, &KilnCMSWeb.BuildFingerprint.warm/0},
        id: KilnCMSWeb.BuildFingerprint
      ),
      {Absinthe.Subscription, KilnCMSWeb.Endpoint},
      {AshAuthentication.Supervisor, [otp_app: :kiln_cms]},
      # Dev only: warns (log + console banner) when the watchers leave a stale
      # or missing asset build behind (#1761). Starts nothing in other builds.
      KilnCMSWeb.DevAssets
    ]

    children = Enum.reject(children, &is_nil/1)

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: KilnCMS.Supervisor]

    with {:ok, pid} <-
           Supervisor.start_link(
             children ++
               subscription_batcher() ++
               embedding_children() ++
               reranker_children() ++
               [
                 # After the servings it warms: until it has run one search
                 # through them, the probes keep this node out of rotation
                 # (#2166). Opens at once where neither serving starts.
                 KilnCMS.Search.Warmup
               ] ++ Kiln.Plugins.children(),
             opts
           ) do
      # Needs the Repo, so it runs after the tree is up rather than alongside
      # the config-only warnings at the top of start/2.
      warn_if_strict_host_false_ignored()
      warn_if_console_shares_origin()
      warn_if_console_host_outside_rp_id()
      warn_if_embed_lists_over_ceiling()
      warn_if_chain_unsigned()
      warn_if_provenance_revocation()
      warn_if_org_slugs_unreachable()
      warn_if_org_domains_unreachable()
      enqueue_occurrence_backfill()
      enqueue_legacy_audiences_migration()
      enqueue_sync_exposure_backfill()
      enqueue_totp_secret_backfill()
      enqueue_erasure_backfill()
      enqueue_private_args_scrub()
      enqueue_section_layout_sweep()
      enqueue_stranded_release_item_sweep()
      enqueue_ml_dsa_key_generation()
      enqueue_formatted_values_repair()
      enqueue_webhook_url_backfill()
      {:ok, pid}
    end
  end

  # The upgrade safety net for the `User.audiences` fallback 1.0 removed
  # (#1543): moves any account that still relied on it onto a membership, so an
  # operator who skipped `mix kiln.deprecations --migrate-audiences` strands
  # nobody. See `KilnCMS.Accounts.LegacyAudiencesWorker`. Deliberately no
  # runtime env var to turn it off — it is access a paying reader already had.
  # Off in `:test` and `:e2e` only, for the committed-`oban_jobs` reason
  # `enqueue_occurrence_backfill/0` gives below.
  defp enqueue_legacy_audiences_migration do
    if Application.get_env(:kiln_cms, :legacy_audiences_migration_on_boot, true) do
      KilnCMS.Accounts.LegacyAudiencesWorker.enqueue()
    end
  end

  # The "what's on" index sorts on a stored `next_occurrence_at` (#766), and
  # nothing in the shipped feature computes a FIRST value for content that
  # predates the column: the migration cannot (the value is the recurrence
  # engine's output, not a function of other columns) and the hourly sweep will
  # not, because it visits rows whose occurrence has PASSED and a NULL has
  # passed nothing. That left an upgrade with a manual step — and a manual step
  # nobody performs is a feature that silently does not work.
  #
  # Enqueued rather than run here: this is boot, and `bin/migrate && bin/server`
  # already puts migrations in front of HTTP coming up. The job is deduplicated
  # for a day at the database level, so a rolling deploy across replicas queues
  # one, and it never raises — a node must not fail to start because a
  # background nicety could not be queued.
  #
  # Off in `:test`: the suite runs inside rolled-back sandboxes, so a job
  # enqueued at application boot COMMITS outside them and is then re-drained
  # into whichever unrelated test drains next (`test_helper.exs` deletes stray
  # `oban_jobs` at boot and warns when it does — this would make that warning
  # fire on every run, which is how a real signal gets trained away).
  defp enqueue_occurrence_backfill do
    if Application.get_env(:kiln_cms, :occurrence_backfill_on_boot, true) do
      KilnCMS.Events.BackfillWorker.enqueue()
    end
  end

  # The documents that were public before the change feed recorded what it
  # disclosed (#2275): see `KilnCMS.Firing.SyncExposureBackfill`. Off in `:test`
  # and `:e2e` for the committed-`oban_jobs` reason above.
  defp enqueue_sync_exposure_backfill do
    if Application.get_env(:kiln_cms, :sync_exposure_backfill_on_boot, true) do
      KilnCMS.Firing.SyncExposureBackfill.enqueue()
    end
  end

  # TOTP secrets still stored in plaintext move to their encrypted columns
  # at rest: see `KilnCMS.Accounts.TotpSecretBackfill`. Off in
  # `:test` and `:e2e` for the committed-`oban_jobs` reason above.
  defp enqueue_totp_secret_backfill do
    if Application.get_env(:kiln_cms, :totp_secret_backfill_on_boot, true) do
      KilnCMS.Accounts.TotpSecretBackfill.enqueue()
    end
  end

  # Webhook URLs still stored in plaintext are cleared, and full ones in the
  # delivery log masked (#2794): see `KilnCMS.Webhooks.UrlBackfill`. Off in
  # `:test` and `:e2e` for the committed-`oban_jobs` reason above.
  defp enqueue_webhook_url_backfill do
    if Application.get_env(:kiln_cms, :webhook_url_backfill_on_boot, true) do
      KilnCMS.Webhooks.UrlBackfill.enqueue()
    end
  end

  # Accounts erased before a step of erasure existed get that step (#2991:
  # their linked newsletter rows): see `KilnCMS.Accounts.ErasureBackfill`.
  # Off in `:test` and `:e2e` for the committed-`oban_jobs` reason above.
  defp enqueue_erasure_backfill do
    if Application.get_env(:kiln_cms, :erasure_backfill_on_boot, true) do
      KilnCMS.Accounts.ErasureBackfill.enqueue()
    end
  end

  # Finished jobs that still hold a form submission or an automation payload
  # have it dropped (#2992): see `KilnCMS.Jobs.PrivateArgsScrub`, which the
  # crontab also runs daily. Off in `:test` and `:e2e` for the
  # committed-`oban_jobs` reason above.
  defp enqueue_private_args_scrub do
    if Application.get_env(:kiln_cms, :private_args_scrub_on_boot, true) do
      KilnCMS.Jobs.PrivateArgsScrub.enqueue()
    end
  end

  # Section layouts no field carries, left by 1.9.x and 1.10.x (#3060), are
  # deleted: see `KilnCMS.CMS.SectionLayoutSweep`. Off in `:test` and `:e2e`
  # for the committed-`oban_jobs` reason above.
  defp enqueue_section_layout_sweep do
    if Application.get_env(:kiln_cms, :section_layout_sweep_on_boot, true) do
      KilnCMS.CMS.SectionLayoutSweep.enqueue()
    end
  end

  # Release items left `:pending` on releases that already went live, were
  # rolled back or archived (#3072) are cancelled: see
  # `KilnCMS.CMS.StrandedReleaseItemSweep`. Off in `:test` and `:e2e` for the
  # committed-`oban_jobs` reason above.
  defp enqueue_stranded_release_item_sweep do
    if Application.get_env(:kiln_cms, :stranded_release_item_sweep_on_boot, true) do
      KilnCMS.CMS.StrandedReleaseItemSweep.enqueue()
    end
  end

  # An install set up before #3829 has no ML-DSA-65 content-signing key and
  # gets one here: see `KilnCMS.Provenance.GenerateMlDsaKeyWorker`. Off in
  # `:test` and `:e2e` for the committed-`oban_jobs` reason above.
  defp enqueue_ml_dsa_key_generation do
    if Application.get_env(:kiln_cms, :ml_dsa_key_generation_on_boot, true) do
      KilnCMS.Provenance.GenerateMlDsaKeyWorker.enqueue()
    end
  end

  # Formatted text stored by a release that did not convert it when the field
  # stopped being plain (#3944) is put right: see
  # `KilnCMS.CMS.FormattedValuesRepair`. Off in `:test` and `:e2e` for the
  # committed-`oban_jobs` reason above.
  defp enqueue_formatted_values_repair do
    if Application.get_env(:kiln_cms, :formatted_values_repair_on_boot, true) do
      KilnCMS.CMS.FormattedValuesRepair.enqueue()
    end
  end

  # The core Oban config with plugin queues merged in (D18) — plugins declare
  # queues in code (`oban_queues/0`) instead of editing the host's config.
  #
  # Public (`@doc false`) only so a test can assert the assembled plugin list:
  # the crontab and the Lifeline rescuer are both injected here, and under
  # `testing: :manual` Oban starts no plugins at all — so an injector rewrite
  # that dropped the other's plugin would pass every other test.
  @doc false
  def oban_config do
    Application.fetch_env!(:kiln_cms, Oban)
    |> Keyword.update(:queues, Kiln.Plugins.oban_queues(), fn queues ->
      Keyword.merge(Kiln.Plugins.oban_queues(), queues)
    end)
    |> Keyword.update(:plugins, [], &(&1 |> with_cron_entries() |> with_lifeline()))
    |> with_demo_queue()
  end

  # `config :kiln_cms, KilnCMS.Backups, heartbeat?: false` (the test build)
  # starts none; tests drive `KilnCMS.Backups.Heartbeat.tick/1` directly.
  defp backup_heartbeat do
    if KilnCMS.Backups.Chain.heartbeat?(),
      do: KilnCMS.Backups.Heartbeat
  end

  # Started with the heartbeat, whose beats it watches.
  defp backup_fence do
    if KilnCMS.Backups.Chain.heartbeat?(),
      do: KilnCMS.Backups.Fence
  end

  # Rescue jobs orphaned in `executing` (#1718). A node stopped mid-deploy
  # gives its running jobs `shutdown_grace_period` (15 s) and then kills them;
  # the row stays `executing` for ever — never retried, never discarded, and
  # under `unique` it blocks every later enqueue of the same job.
  # `Oban.Lifeline` moves such a row back to `available` (or to `discarded`
  # once `max_attempts` is spent) after `rescue_after`.
  #
  # The rescuer is purely time-based: it cannot tell an orphan from a job that
  # is genuinely still running, so `rescue_after` must exceed the longest
  # legitimate run or a live job executes twice. The ceiling today is
  # `KilnCMS.Backups.StepWorker.timeout/1` (2 h); the default is 3 h, and
  # `test/kiln_cms/oban_lifeline_test.exs` fails if any worker's `timeout/1`
  # grows past it. See docs/deploy.md ("Jobs interrupted by a deploy").
  #
  # Injected here rather than written into `config :kiln_cms, Oban` for the
  # crontab's #608 reason: `KILN_OBAN_RESCUE_AFTER_MINUTES` sets a flat key. A
  # Lifeline already in the list (Oban Pro's, say) is left alone.
  defp with_lifeline(plugins) do
    cond do
      Enum.any?(plugins, &lifeline?/1) ->
        plugins

      rescue_after = oban_rescue_after() ->
        plugins ++ [{Oban.Lifeline, rescue_after: rescue_after}]

      true ->
        plugins
    end
  end

  defp lifeline?({module, _opts}), do: lifeline?(module)
  defp lifeline?(module) when is_atom(module), do: String.ends_with?(inspect(module), "Lifeline")
  defp lifeline?(_plugin), do: false

  @default_rescue_after_minutes 180

  @doc false
  # The rescue window in milliseconds, or `nil` when rescuing is switched off
  # (`KILN_OBAN_RESCUE_AFTER_MINUTES=false`). Like a cron expression, a bad
  # value costs the setting, never the boot: Oban validates plugin options with
  # a raise out of `Oban.Config.new/1`, which would take the whole supervision
  # tree down over a typo in an env var. A bad value keeps the default rather
  # than switching rescuing off — stranded jobs are the failure being fixed.
  @spec oban_rescue_after() :: pos_integer() | nil
  def oban_rescue_after do
    configured =
      Application.get_env(
        :kiln_cms,
        :oban_rescue_after_minutes,
        @default_rescue_after_minutes
      )

    case parse_rescue_minutes(configured) do
      {:ok, minutes} ->
        :timer.minutes(minutes)

      :off ->
        nil

      :error ->
        IO.puts(
          :standard_error,
          "KILN_OBAN_RESCUE_AFTER_MINUTES=#{inspect(configured)} is not a positive whole " <>
            "number of minutes - using the default of #{@default_rescue_after_minutes}. See #1718."
        )

        :timer.minutes(@default_rescue_after_minutes)
    end
  end

  defp parse_rescue_minutes(minutes) when is_integer(minutes) and minutes > 0, do: {:ok, minutes}
  defp parse_rescue_minutes(off) when off in [false, nil], do: :off

  defp parse_rescue_minutes(raw) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.downcase()

    case Integer.parse(trimmed) do
      _ when trimmed in ~w(false off no) -> :off
      {minutes, ""} when minutes > 0 -> {:ok, minutes}
      _ -> :error
    end
  end

  defp parse_rescue_minutes(_other), do: :error

  # The demo reset's own queue (`KilnCMS.Demo.ResetWorker`), started only in
  # demo mode so no other deployment runs an idle producer for it. One worker:
  # two concurrent restores of one database is never what anyone wanted.
  defp with_demo_queue(config) do
    if KilnCMS.Demo.enabled?() and is_list(config[:queues]),
      do: Keyword.update!(config, :queues, &Keyword.put_new(&1, :demo, 1)),
      else: config
  end

  # Scheduled work, assembled here rather than written into `config :kiln_cms,
  # Oban` so a runtime override sets a flat `:kiln_cms` key. `Config`
  # deep-merges keyword lists, so overriding one entry inside a nested plugin
  # tuple from `runtime.exs` is the shape that silently deleted config in #608.
  #
  # Each entry names its config key, its worker, and the env var an operator
  # would have set — the last so a rejected expression can say which variable to
  # fix rather than "a cron expression somewhere is wrong".
  @cron_schedules [
    {:governance_checkpoint_cron, KilnCMS.Governance.CheckpointWorker,
     "KILN_GOVERNANCE_CHECKPOINT_CRON",
     "governance checkpoints will NOT be minted on a schedule. See #666."},
    {:link_check_cron, KilnCMS.Links.SweepWorker, "KILN_LINK_CHECK_CRON",
     "outbound links will NOT be checked on a schedule. See #474."},
    {:task_digest_cron, KilnCMS.Notifications.TaskDigestWorker, "KILN_TASK_DIGEST_CRON",
     "task due-soon/overdue digests will NOT be sent on a schedule. See #501."},
    {:occurrence_sweep_cron, KilnCMS.Events.SweepWorker, "KILN_OCCURRENCE_SWEEP_CRON",
     "finished events will stay at the top of the \"what's on\" index. See #766."},
    {:media_quarantine_reaper_cron, KilnCMS.Media.QuarantineReaper,
     "KILN_MEDIA_QUARANTINE_REAPER_CRON",
     "quarantined A/V uploads whose metadata strip never completed will NOT be " <>
       "cleaned up. See #1122."},
    {:federation_nonce_sweep_cron, KilnCMS.Federation.SeenSignatureSweeper,
     "KILN_FEDERATION_NONCE_SWEEP_CRON",
     "the federation replay nonce store will grow without bound. See #967."},
    {:health_sweep_cron, KilnCMS.CMS.Workers.HealthSweepWorker, "KILN_HEALTH_SWEEP_CRON",
     "content that has gone past its review cadence will NOT raise automation " <>
       "events. See docs/content-lifecycles.md."},
    {:security_log_prune_cron, KilnCMS.Security.PruneWorker, "KILN_SECURITY_LOG_PRUNE_CRON",
     "security events will NOT be deleted at the end of their retention window. See #2241."},
    {:backup_marker_sync_cron, KilnCMS.Backups.MarkerSyncWorker, "KILN_BACKUP_MARKER_SYNC_CRON",
     "backups made by host cron will NOT get a last-good marker, so backup.sh prune keeps " <>
       "only the newest complete set. See #2554."},
    {:backup_scheduler_cron, KilnCMS.Backups.Scheduler, "KILN_BACKUP_SCHEDULER_CRON",
     "in-app backup schedules will NOT run; backups come only from host cron or Back up " <>
       "now. Refs #2219."},
    {:backup_hold_sweep_cron, KilnCMS.Backups.OperationHoldSweepWorker,
     "KILN_BACKUP_HOLD_SWEEP_CRON",
     "backups held before an editor operation will NOT be released when the operation " <>
       "never starts, nor a stuck operation's hold made releasable, nor a form whose " <>
       "delete job was killed opened again. Refs #2228, #3840."},
    {:private_args_scrub_cron, KilnCMS.Jobs.PrivateArgsScrub, "KILN_PRIVATE_ARGS_SCRUB_CRON",
     "finished jobs discarded after a crash will keep form submissions and automation " <>
       "payloads in their args until the next boot. See #2992."},
    {:form_retention_cron, KilnCMS.Forms.RetentionWorker, "KILN_FORM_RETENTION_CRON",
     "form entries will NOT be deleted at the end of their retention, so they are kept " <>
       "forever. See #2265."},
    {:registration_expiry_cron, KilnCMS.Accounts.Registrations.ExpiryWorker,
     "KILN_REGISTRATION_EXPIRY_CRON",
     "registrations still unconfirmed after a site's expiry will NOT be turned away, " <>
       "so they wait until an admin rejects them. See #2515."},
    {:crawler_ranges_cron, KilnCMS.CrawlerVerification.RangesWorker, "KILN_CRAWLER_RANGES_CRON",
     "search engines' published crawler IP ranges will NOT be fetched at all (no " <>
       "boot or stale-list fetch either): once a list is stale, DuckDuckBot stays " <>
       "unverified and other engines fall back to DNS. See #2586."},
    {:index_now_sweep_cron, KilnCMS.IndexNow.SweepWorker, "KILN_INDEXNOW_SWEEP_CRON",
     "IndexNow URLs left by a failed or capped submission will wait for the next " <>
       "publish instead of being retried. See docs/seo.md."},
    {:readback_sweep_cron, KilnCMS.Readback.SweepWorker, "KILN_READBACK_SWEEP_CRON",
     "read-back checks whose webhook or job was lost will stay open instead of being " <>
       "picked up again. See #3951."},
    {:document_event_prune_cron, KilnCMS.History.PruneWorker, "KILN_DOCUMENT_EVENT_PRUNE_CRON",
     "block events (document_events) will NOT be deleted at the end of their " <>
       "retention, so the table grows with every save. See docs/data-flows.md."},
    {:billing_webhook_purge_cron, KilnCMS.Billing.WebhookEventPurgeWorker,
     "KILN_BILLING_WEBHOOK_PURGE_CRON",
     "recorded payment-provider webhook events (customer emails and names) will NOT be " <>
       "deleted at the end of their retention, so they are kept forever. See #3303."},
    {:billing_reconcile_cron, KilnCMS.Billing.ReconcileWorker, "KILN_BILLING_RECONCILE_CRON",
     "paid memberships whose provider events were lost will NOT be repaired from the " <>
       "provider, so a lapsed subscription can keep granting access. See #3304."},
    {:media_derive_sweep_cron, KilnCMS.Media.DeriveSweepWorker, "KILN_MEDIA_DERIVE_SWEEP_CRON",
     "media whose poster, duration or variants could not be derived during a storage " <>
       "outage will NOT be asked for again once the store is back. See #3295."},
    {:form_file_sweep_cron, KilnCMS.Forms.FileSweepWorker, "KILN_FORM_FILE_SWEEP_CRON",
     "files of form entries are deleted only by the job each deletion queues: one whose " <>
       "job failed, and an upload that never became an entry, are kept forever. See #2263."},
    # No environment variable yet: the key is set in config only, so the
    # third element names it for the warning.
    {:upgrade_request_sweep_cron, KilnCMS.Security.UpgradeRequestSweepWorker,
     "config :kiln_cms, :upgrade_request_sweep_cron",
     "upgrade requests whose time ran out will NOT be marked expired, nor the event " <>
       "recorded, until the next request is made. See ADR 0121."},
    {:admin_allowlist_lapse_cron, KilnCMS.Security.AdminAllowlistLapseWorker,
     "KILN_ADMIN_ALLOWLIST_LAPSE_CRON",
     "an admin allowlist that lapses unconfirmed will NOT be recorded in the site's " <>
       "security log until the list is next saved. See #3941."},
    # Only ever set when KILN_DEMO_RESET=confirm (config/runtime.exs).
    {:demo_reset_cron, KilnCMS.Demo.ResetWorker, "KILN_DEMO_RESET_CRON",
     "the demo will NOT reset on a schedule. See docs/demo-mode.md."}
  ]

  # `false` (or nil) on any key leaves that entry out, for a deployment driving
  # the work from its own scheduler.
  defp with_cron_entries(plugins) do
    case Enum.flat_map(@cron_schedules, &cron_entry/1) do
      [] -> plugins
      entries -> inject_crontab(plugins, entries)
    end
  end

  defp cron_entry({key, worker, env_var, consequence}) do
    case cron_value(key) do
      {:ok, cron} ->
        [{cron, worker}]

      {:invalid, cron} ->
        IO.puts(
          :standard_error,
          "#{env_var}=#{inspect(cron)} is not a valid cron expression - " <> consequence
        )

        []

      :off ->
        []
    end
  end

  @doc false
  # The cron expression the scheduled-work key `key` resolves to, or nil when
  # it is off or unparseable: what the crontab holds for it. Silent; the boot
  # (`with_cron_entries/1`) is where an unparseable value warns. For a page or
  # a status that says whether a scheduled job runs here
  # (`KilnCMS.Backups.MarkerSyncWorker.enabled?/0`).
  @spec cron_expression(atom()) :: String.t() | nil
  def cron_expression(key) do
    case cron_value(key) do
      {:ok, cron} -> cron
      _off_or_invalid -> nil
    end
  end

  defp cron_value(key), do: cron_setting(Application.get_env(:kiln_cms, key, false))

  @doc false
  # What a scheduled-work key's configured value `value` resolves to:
  # `{:ok, cron}`, `:off` (`false`, nil, blank, `off`...), or `{:invalid, cron}`
  # when Oban can't parse it. Silent. For `KilnCMS.Backups.Scheduler.cron_state/1`,
  # which tells an invalid value from one that is off.
  @spec cron_setting(term()) :: {:ok, String.t()} | :off | {:invalid, String.t()}
  def cron_setting(cron) when is_binary(cron), do: parse_cron(String.trim(cron))
  def cron_setting(_disabled), do: :off

  defp inject_crontab(plugins, entries) do
    {plugins, injected?} =
      Enum.map_reduce(plugins, false, fn
        {Oban.Plugins.Cron, opts}, _ ->
          {{Oban.Plugins.Cron, Keyword.update(opts, :crontab, entries, &(entries ++ &1))}, true}

        plugin, injected? ->
          {plugin, injected?}
      end)

    # Silently doing nothing when the Cron plugin isn't there would stop
    # checkpoints being minted with no signal at all, which is the failure
    # mode #666 is least able to afford.
    if injected?, do: plugins, else: [{Oban.Plugins.Cron, crontab: entries} | plugins]
  end

  # The expression is VALIDATED here rather than handed to Oban raw. Oban parses
  # its crontab with a bang and raises out of `Oban.Config.new/1`, so an
  # unparseable value takes the whole supervision tree down — and the two values
  # an operator is most likely to try are exactly the ones that used to do it:
  # a blank `KILN_GOVERNANCE_CHECKPOINT_CRON=` (routine in `.env` files) and the
  # literal `false` the config comment names as the way to switch this off, which
  # arrives from the environment as the *string* `"false"`. A misconfigured
  # schedule must cost the schedule, never the boot.
  #
  # The off-spellings are the shared ones (`KilnCMS.Config.Env.false_values/0`),
  # matched in any case like every boolean variable (#2790): `FALSE` and ` Off `
  # are off, not an invalid expression. Only the comparison is lower-cased; an
  # expression or `@`-macro is returned exactly as trimmed.
  defp parse_cron(""), do: :off

  defp parse_cron(cron) do
    if String.downcase(cron) in KilnCMS.Config.Env.false_values() do
      :off
    else
      case Oban.Cron.Expression.parse(cron) do
        {:ok, _expression} -> {:ok, cron}
        {:error, _reason} -> {:invalid, cron}
      end
    end
  end

  # Wire up production observability. Both halves are no-ops unless configured,
  # so dev/test/precommit pay nothing and never reach a collector:
  #
  #   * OpenTelemetry tracing — attached only when OTEL_EXPORTER_OTLP_ENDPOINT is
  #     set (config/runtime.exs flips `:otel_enabled`). Instruments the HTTP
  #     server (Bandit), Phoenix + LiveView, Ecto queries, and Oban jobs. Ecto
  #     spans include the parameterized SQL (`db_statement: :enabled`) — safe
  #     because Ecto sends values as bound parameters, not inlined in the text.
  #   * Sentry — the logger handler that turns crashes into events is added only
  #     when SENTRY_DSN is set. Request context comes from `Sentry.PlugContext`
  #     in the endpoint; Oban errors via the built-in integration (config.exs).
  #     `Sentry.PlugCapture` is intentionally NOT used: on Bandit it double-reports.
  defp setup_observability do
    if Application.get_env(:kiln_cms, :otel_enabled, false) do
      OpentelemetryBandit.setup()
      OpentelemetryPhoenix.setup(adapter: :bandit, liveview: true)
      OpentelemetryEcto.setup([:kiln_cms, :repo], db_statement: :enabled)
      OpentelemetryOban.setup()
    end

    if Application.get_env(:sentry, :dsn) do
      _ =
        :logger.add_handler(:kiln_sentry_handler, Sentry.LoggerHandler, %{
          config: %{metadata: [:file, :line]}
        })
    end

    :ok
  end

  # Fail fast if a :prod release was built with `dev_routes` enabled — that would
  # expose AshAdmin (`/admin`, with an actor picker that can impersonate :admin),
  # LiveDashboard, and the Swoosh mailbox with no authentication. dev_routes is
  # compile-keyed (only config/dev.exs sets it), so this catches a mis-built
  # release rather than a legitimate dev/test boot. `mailbox_preview` (#1314)
  # is the narrower flag config/e2e.exs uses for the mailbox alone, and is
  # refused for the same reason.
  # libvips marks the loaders it has not fuzzed (SVG, CSV, raw, its own `.v`
  # format, and in other builds ImageMagick, MATLAB, FITS, …) as untrusted. Kiln
  # accepts none of those formats, but libvips picks a loader by sniffing the
  # bytes, so `Image.open/1` would still hand an upload to one before
  # `KilnCMS.ImageProcessor.validate_upload/1` rejects its format. Blocked here,
  # for the whole VM, before any child can open an image.
  #
  # `VIPS_BLOCK_UNTRUSTED` (set in the Docker image) does the same, but only if
  # it is in the environment when libvips initializes, and the `:image` app's
  # old attempt to set it from Elixir never reached libvips. This call does
  # not depend on that. It fails only on libvips older than 8.13, and a
  # security control that silently does not apply is worse than a failed boot.
  defp block_untrusted_image_loaders! do
    case Vix.Vips.block_untrusted_set(true) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "Refusing to boot: could not block libvips' untrusted loaders (#{reason}). " <>
                "Kiln needs libvips 8.13 or later."
    end
  end

  defp assert_dev_routes_disabled_in_prod! do
    if Application.get_env(:kiln_cms, :compile_env) == :prod and
         (Application.get_env(:kiln_cms, :dev_routes) or
            Application.get_env(:kiln_cms, :mailbox_preview)) do
      raise """
      Refusing to boot: `dev_routes` (or `mailbox_preview`) is enabled in a :prod
      release.

      This exposes /admin (AshAdmin), LiveDashboard, and the Swoosh mailbox
      without authentication. Rebuild the release without `config :kiln_cms,
      dev_routes: true` / `mailbox_preview: true` (they should only ever be set
      in config/dev.exs and config/e2e.exs).
      """
    end
  end

  # What this node's cryptography can do against a quantum computer (#3818),
  # once per boot. A :prod node that offers no hybrid key exchange warns: its
  # OTP was built against an OpenSSL without ML-KEM (the release image until
  # #3817, or a self-built one), and nothing else would say so. A warning, not
  # a raise: classical key exchange still works, and a strict profile that
  # refuses it is opt-in (#3822).
  #
  # Under KILN_CRYPTO_PROFILE=pq_required (#3822) a runtime without the hybrids
  # refuses to boot instead: a strict profile that silently ran classical would
  # be worse than none. Links it leaves unencrypted or unrestricted are named
  # at boot (`KilnCMS.Crypto.Strict.gaps/0`).
  #
  # So does a runtime that can't verify the ID tokens OIDC_ID_TOKEN_ALG says the
  # operator's provider signs (#4002).
  defp log_crypto_capabilities do
    caps = KilnCMS.Crypto.Capabilities.report()
    summary = KilnCMS.Crypto.Capabilities.summary(caps)

    if KilnCMS.Crypto.TLS.profile() == :pq_required do
      KilnCMS.Crypto.Strict.check_boot!(caps)
      Enum.each(KilnCMS.Crypto.Strict.gaps(), &KilnCMS.Config.Report.warn("crypto", &1))
    end

    KilnCMS.Accounts.OperatorSso.check_boot!(caps)

    if Application.get_env(:kiln_cms, :compile_env) == :prod and
         not KilnCMS.Crypto.Capabilities.post_quantum_key_exchange?(caps) do
      KilnCMS.Config.Report.warn(
        "crypto",
        "This release offers no post-quantum key exchange (#{summary}). Connections it " <>
          "opens to Postgres, storage, webhooks, mail and SFTP use classical key exchange " <>
          "only. Rebuild on an OTP compiled against OpenSSL 3.5 or later; the official " <>
          "image is. See docs/security-posture.md#post-quantum-key-exchange."
      )
    else
      Logger.info("Crypto: " <> summary)
    end
  end

  # Warn loudly at boot if a :prod release has no real mailer configured. All
  # outbound mail is queued, so registration/reset requests now *succeed* even
  # with no adapter (the Local adapter's storage process isn't started in a
  # release, so every delivery job is held and retried, #1843) — which means a
  # missing MAIL_MODE/SMTP_HOST is otherwise silent. A warning (not a hard
  # raise) keeps genuinely mail-less deployments bootable.
  defp warn_if_no_mailer_in_prod do
    adapter = Application.get_env(:kiln_cms, KilnCMS.Mailer, [])[:adapter]

    if Application.get_env(:kiln_cms, :compile_env) == :prod and
         adapter in [nil, Swoosh.Adapters.Local] do
      KilnCMS.Config.Report.warn(
        "mailer",
        "No mail delivery is configured (MAIL_MODE / SMTP_HOST unset). Outbound " <>
          "email — confirmations, password resets, notifications — will be queued " <>
          "but never delivered. Set MAIL_MODE=smtp (with SMTP_HOST) or MAIL_MODE=direct."
      )
    end
  end

  # Mailer TLS options Erlang refuses before it connects (#4074): a TLS 1.2
  # override in `config/project.exs` merged with the middlebox flag Kiln sets.
  # Every send then fails as `tls_failed`, which names neither. Not only in
  # :prod: the combination is broken in any environment that sends over SMTP.
  # A warning, not a repair: Kiln doesn't guess which option was meant. See
  # KilnCMS.Config.MailerTLS.
  defp warn_if_mailer_tls_options_incompatible do
    if message = KilnCMS.Config.MailerTLS.boot_warning() do
      KilnCMS.Config.Report.warn("mailer_tls_options", message)
    end
  end

  # A :prod boot whose public base URL is localhost (#1833): every feed,
  # sitemap, canonical tag and newsletter email link would point at this
  # machine. A warning, not a raise — a production build run locally is
  # legitimate. See KilnCMS.Config.PublicBaseUrl.
  defp warn_if_public_base_url_local do
    if message = KilnCMS.Config.PublicBaseUrl.boot_warning() do
      KilnCMS.Config.Report.warn("PUBLIC_BASE_URL", message)
    end
  end

  # A :prod SECRET_KEY_BASE that looks weak (#3827): published in this
  # repository, under 64 bytes, short of ~256 bits for its alphabet, or
  # patterned. Everything symmetric derives from it (the vault, cookies,
  # tokens), so its entropy is their ceiling. A warning, never a raise: a
  # refused boot would block the rotation that fixes it. The message never
  # carries the value. See KilnCMS.Config.SecretStrength.
  defp warn_if_secret_key_base_weak do
    if message = KilnCMS.Config.SecretStrength.boot_warning() do
      KilnCMS.Config.Report.warn("SECRET_KEY_BASE", message)
    end
  end

  # `TENANT_STRICT_HOST=false` on a deployment with more than one organization
  # (#1662). Until 0.12 that served the DEFAULT org's content, branding and
  # analytics to any request carrying an unrecognized Host, and this check
  # warned about it (#660). Kiln no longer honours `false` there — routing
  # refuses those hosts anyway — so what the operator needs to hear is the
  # opposite surprise: a setting they chose is being overridden, and anything
  # that relied on the fallback (a bare IP, a forgotten alias) now gets a 404.
  # An error, not a warning, for that reason.
  #
  # Boot is the WEAKEST of the three places this is checked, and deliberately
  # not the only one: it already happened by the time someone creates the second
  # org, and may not happen again for months (#660). Org creation and
  # `/editor/system` ask the same predicate — and it really is the same one,
  # rather than a second copy that drifts.
  #
  # Reported via `KilnCMS.Config.Report` (#1126), not a bare `Logger` call — the
  # stderr the config providers use is not an option here (this check needs the
  # database), and a plain log line alone never reaches Sentry.
  defp warn_if_strict_host_false_ignored do
    if KilnCMSWeb.Tenant.strict_host_false_ignored?() do
      KilnCMS.Config.Report.error(
        "strict_host",
        KilnCMSWeb.Tenant.strict_host_false_ignored_message()
      )
    end
  end

  # More than one organization and no `KILN_CONSOLE_HOST` (#1661): an org
  # admin's code injection runs same-origin with the console, so it can act as
  # any editor who opens that site signed in. Accepted at 1.0 with this warning
  # rather than forced (threat model, residual risk 16) — forcing a console host
  # needs an operator migration story. The second org's create and
  # `/editor/system` ask the same predicate.
  defp warn_if_console_shares_origin do
    if KilnCMSWeb.Tenant.console_shares_origin?() do
      KilnCMS.Config.Report.warn(
        "console_host",
        KilnCMSWeb.Tenant.console_shares_origin_message()
      )
    end
  end

  # `KILN_CONSOLE_HOST` outside `PHX_HOST` (#1688): the browser refuses the
  # passkeys' RP ID (the `PHX_HOST` host) on a console host that does not end
  # in it, so nobody can sign in or enroll with a passkey there. Changing the RP
  # ID would orphan every registered passkey, so this says so instead. Needs the
  # endpoint's URL, hence after the tree is up.
  defp warn_if_console_host_outside_rp_id do
    if not KilnCMSWeb.Plugs.ConsoleHost.passkey_capable?() do
      KilnCMS.Config.Report.warn(
        "console_host_passkeys",
        "KILN_CONSOLE_HOST (#{KilnCMSWeb.Plugs.ConsoleHost.console_host()}) is not " <>
          "PHX_HOST or a subdomain of it, so passkeys cannot be used on the " <>
          "console: their relying-party ID is the PHX_HOST host, and a browser " <>
          "only accepts it on hosts under it. Editors can still sign in with a " <>
          "password or SSO. Move the console host under PHX_HOST (for example " <>
          "console.<PHX_HOST>) to use passkeys there. See docs/multi-tenancy.md."
      )
    end
  end

  # An unset `EMBED_ORIGINS_LOCKED` caps form framing at `EMBED_ORIGINS` once a
  # second organization exists (#1618). A form or site-wide allowlist saved
  # before that, naming a site outside `EMBED_ORIGINS`, is clamped when served
  # rather than rewritten — so a partner site's iframe goes blank and nothing
  # else says why. Needs the Repo and the org-count verdict, hence here. The
  # org create that turns the cap on logs the same thing, and `/editor/system`
  # shows it for as long as it lasts.
  defp warn_if_embed_lists_over_ceiling do
    if message = KilnCMS.Forms.EmbedCeiling.overreach_warning() do
      KilnCMS.Config.Report.warn("embed_ceiling", message)
    end
  end

  # An org slug stored before slugs had to be DNS labels (#1710) may name a
  # host no browser can send — `Acme`, when the lookup is downcased — so that
  # site is unreachable at its subdomain, silently. Renaming a live tenant's
  # host is the operator's call, so boot only says so; `mix kiln.org_slugs`
  # lists the rows and downcases the ones where that is enough. `probe/2`: an
  # advisory read that must not stop a node starting.
  defp warn_if_org_slugs_unreachable do
    report =
      KilnCMS.Config.Report.probe(%{fixable: [], manual: []}, fn ->
        KilnCMS.Accounts.OrgSlugAudit.report()
      end)

    if message = KilnCMS.Accounts.OrgSlugAudit.warning(report) do
      KilnCMS.Config.Report.warn("org_slugs", message)
    end
  end

  # A custom domain stored before it was normalized on write (#3281) —
  # `WWW.Acme.com`, when the lookup is downcased — never resolves, so that
  # site is unreachable on its own domain, silently. As with slugs, boot only
  # says so; `mix kiln.org_domains` lists and fixes the rows.
  defp warn_if_org_domains_unreachable do
    report =
      KilnCMS.Config.Report.probe(%{fixable: [], manual: []}, fn ->
        KilnCMS.Accounts.CustomDomainAudit.report()
      end)

    if message = KilnCMS.Accounts.CustomDomainAudit.warning(report) do
      KilnCMS.Config.Report.warn("org_domains", message)
    end
  end

  # Splice detection inside an anchored range needs signed version rows
  # (#1056 / docs/chain-fold-order.md). Without a provenance key the chain
  # still anchors, but a splice is `:unverifiable` rather than tampering —
  # and the per-anchor "stored UNSIGNED" log is noise under every-write
  # anchoring. One shot at boot, gated so unused deployments stay quiet.
  # Not when the key that would sign is revoked (`unsigned_boot_warning?/0`):
  # `warn_if_provenance_revocation/0` says that instead.
  defp warn_if_chain_unsigned do
    if KilnCMS.Governance.Chain.unsigned_boot_warning?() do
      KilnCMS.Config.Report.warn(
        "chain_unsigned",
        "History anchoring is in use but no provenance signing key is configured. " <>
          "Anchors and version rows are stored unsigned, so a version row spliced " <>
          "into an anchored range is reported as an anomaly rather than as tampering. " <>
          "Set KILN_PROVENANCE_PRIVATE_KEY (or signing_key:) to get hard detection."
      )
    end
  end

  # A revoked provenance key (KILN_PROVENANCE_REVOKED_KEY_IDS) that is the
  # active one, so nothing signs, or that names none of this instance's keys.
  # KeyRegistry and Signer add no line of their own per call; the callers that
  # sign on a write (version rows, anchors, checkpoints) keep the per-write
  # "stored UNSIGNED" line they already log for a missing key.
  # Then the ML-DSA-65 key (#3829): the one that would sign is revoked, or the
  # mounted one can't be used, so manifests carry an RSA signature alone. Last,
  # that both are required and there is no ML-DSA-65 key.
  # `probe/2`: a generated key is a database read that must not stop a node
  # starting.
  defp warn_if_provenance_revocation do
    if KilnCMS.Provenance.enabled?() do
      []
      |> KilnCMS.Config.Report.probe(&KilnCMS.Provenance.KeyRegistry.revocation_report/0)
      |> Kernel.++(KilnCMS.Config.Report.probe([], &KilnCMS.Provenance.MlDsaKey.boot_report/0))
      |> Kernel.++(KilnCMS.Config.Report.probe([], &KilnCMS.Provenance.both_signatures_report/0))
      |> Enum.each(fn {source, message} -> KilnCMS.Config.Report.warn(source, message) end)
    end
  end

  # Enabling SEO drafting against a hosted provider means page content leaves
  # the deployment. That is a legitimate operator choice, but it should never be
  # a silent one — an editor clicking "Suggest" didn't make it. Announced once
  # at boot; the editor also carries a standing notice next to the button.
  defp warn_if_seo_drafting_egresses do
    if KilnCMS.Seo.enabled?() and KilnCMS.Seo.egress?() do
      KilnCMS.Config.Report.warn(
        "seo_egress",
        "SEO drafting is enabled against #{KilnCMS.Seo.provider()} (#{KilnCMS.Seo.model()}). " <>
          "Page title, excerpt and body text are sent to that provider when an editor asks " <>
          "for suggestions. Add it to your DPA's subprocessor list, or point SEO_MODEL at a " <>
          "local endpoint (e.g. ollama:llama3.1) to keep content in the deployment."
      )
    end
  end

  # The twin warning for block assist (#60). Separate from the SEO one because
  # the switches are separate and so is what gets sent: this ships the block's
  # prose *and the author's typed instruction*, which is a different disclosure
  # to put in front of an operator.
  defp warn_if_assist_egresses do
    if KilnCMS.Assist.enabled?() and KilnCMS.Assist.egress?() do
      KilnCMS.Config.Report.warn(
        "assist_egress",
        "Block AI assist is enabled against #{KilnCMS.Assist.provider()} " <>
          "(#{KilnCMS.Assist.model()}). Block text, page context and the editor's typed " <>
          "instruction are sent to that provider on each request. Add it to your DPA's " <>
          "subprocessor list, or point ASSIST_MODEL at a local endpoint " <>
          "(e.g. ollama:llama3.1) to keep content in the deployment."
      )
    end
  end

  # The third of the trio (#339). Distinct from both above in *who* triggers
  # the egress: nobody on staff does. `/api/ask` is public and anonymous, so an
  # operator enabling this against a hosted provider is agreeing that a stranger
  # on the internet can cause published passages to be sent there.
  defp warn_if_ask_egresses do
    if KilnCMS.Ask.enabled?() and KilnCMS.Ask.egress?() do
      KilnCMS.Config.Report.warn(
        "ask_egress",
        "Ask (/api/ask) generation is enabled against #{KilnCMS.Ask.provider()} " <>
          "(#{KilnCMS.Ask.model()}). Published passages retrieved for a question are sent to " <>
          "that provider, on an endpoint any anonymous caller can reach. Add it to your DPA's " <>
          "subprocessor list, or point ASK_MODEL at a local endpoint " <>
          "(e.g. ollama:llama3.1) to keep content in the deployment."
      )
    end
  end

  # Another boot check of the `warn_if_*` shape, and the one that is about the
  # *build* rather than the configuration (#1321). Semantic search needs Bumblebee and
  # Nx compiled in, which they are only with `KILN_ML=1`; without them a
  # `semantic: true` install starts no serving, every embed returns
  # `{:error, %KilnCMS.Search.ML.NotCompiledError{}}`, and search quietly falls
  # back to its keyword legs. That is a working site returning worse results —
  # exactly the failure an operator has no way to notice — so it is worth a
  # warning even though nothing is broken.
  #
  # Compiled to a no-op in an ML build rather than checked at runtime: that
  # keeps `KilnCMS.Search.ML.available?/0` a compile-time constant everywhere,
  # which is what lets every other call site branch in its module body.
  if KilnCMS.Search.ML.available?() do
    defp warn_if_semantic_without_ml, do: :ok
  else
    defp warn_if_semantic_without_ml do
      if KilnCMS.Search.semantic?() do
        KilnCMS.Config.Report.warn(
          "semantic_without_ml",
          "Semantic search is enabled (config :kiln_cms, KilnCMS.Search, semantic: true) but " <>
            "this build was compiled without the optional ML stack, so no embedding serving " <>
            "starts and every embed fails — search falls back to its keyword legs. Re-run " <>
            "`mix deps.get && mix compile` with KILN_ML=1 to include it."
        )
      end

      :ok
    end
  end

  # Phoenix's `:filter_parameters` for this boot (#2508). Kiln's own list is
  # `config :kiln_cms, :filter_parameters`, not Phoenix's key: Phoenix
  # compiles its key when it starts, before the plugins are loaded, so a
  # plugin provider's field could never be added to it. Here, with the
  # plugins loaded, the filter is compiled into Phoenix's key the way Phoenix
  # would have (`Phoenix.Logger.filter_values/2` reads the key on every call,
  # so it applies from the first request on). See `filter_parameters/3`.
  defp install_filter_parameters do
    {filter, warnings} =
      filter_parameters(
        Application.get_env(:phoenix, :filter_parameters),
        Application.get_env(:kiln_cms, :filter_parameters, []),
        KilnCMS.Challenge.Registry.response_fields()
      )

    Enum.each(warnings, fn {source, message} -> KilnCMS.Config.Report.warn(source, message) end)
    Application.put_env(:phoenix, :filter_parameters, filter)
  end

  @doc false
  # The compiled filter for Phoenix's `:filter_parameters`, and the
  # `{source, message}` warnings to report. Pure, so it is tested without
  # touching the application env every other test logs through.
  #
  # `phoenix` is what Phoenix's key holds at boot, `kiln` Kiln's own list,
  # `fields` every human-verification provider's response field
  # (`KilnCMS.Challenge.Registry.response_fields/0`). With `phoenix` unset,
  # the default, the filter is `kiln` with every field and every credential
  # key (`KilnCMS.Config.Redaction`) it misses appended. An operator who set
  # Phoenix's key keeps it: Phoenix compiled it at its start, and it is only
  # checked, a field, credential key or entry of Kiln's own list it misses
  # reported. `{:keep, _}` is never touched
  # either way.
  @spec filter_parameters(term(), term(), [String.t()]) :: {term(), [{String.t(), String.t()}]}
  def filter_parameters(phoenix, kiln, fields) do
    current = if is_nil(phoenix), do: kiln, else: phoenix
    # The list the operator edits: Kiln's on the default path, where a plain
    # list is appended to and a warning means it is a `{:keep, _}`.
    key = if is_nil(phoenix), do: "config :kiln_cms", else: "config :phoenix"

    {current, challenge} =
      case KilnCMS.Challenge.Registry.merge_filter_parameters(current, fields) do
        :unchanged ->
          {current, []}

        {:ok, filters} ->
          {filters, []}

        {:unfiltered, missing} ->
          {current,
           [
             {"challenge_response_fields",
              "A human-verification provider posts its token as #{Enum.join(missing, ", ")}, " <>
                "which the request log does not filter: add it to #{key}, :filter_parameters."}
           ]}
      end

    # The credential keys Kiln's sockets and routes take (`token`,
    # `api_key`, `Authorization`, …) must stay filtered, or a socket connect
    # or LiveView mount logs them.
    {current, credentials} =
      case KilnCMS.Config.Redaction.merge_filter_parameters(current) do
        :unchanged ->
          {current, []}

        {:ok, filters} ->
          {filters, []}

        {:unfiltered, keys} ->
          {current,
           [
             {"filter_parameters",
              "#{key}, :filter_parameters does not filter #{Enum.join(keys, ", ")}: " <>
                "socket and request logs can carry these credentials. Add them to the list."}
           ]}
      end

    {Phoenix.Logger.compile_filter(current), challenge ++ credentials ++ kiln_keys(phoenix, kiln)}
  end

  # An operator's own Phoenix list replaces Kiln's, so an entry Kiln added
  # since they copied it (`email`, #3843) would go unfiltered unreported:
  # the checks above know only credentials and provider fields.
  defp kiln_keys(nil, _kiln), do: []

  defp kiln_keys(phoenix, kiln) when is_list(kiln) do
    case KilnCMS.Challenge.Registry.merge_filter_parameters(phoenix, kiln) do
      {:unfiltered, missing} ->
        [
          {"filter_parameters_kiln",
           "config :phoenix, :filter_parameters replaces Kiln's own list and does not filter " <>
             "#{Enum.join(missing, ", ")}: request and LiveView logs can carry them. Move the " <>
             "list to config :kiln_cms, :filter_parameters, or add them to it."}
        ]

      _filtered_or_plain ->
        []
    end
  end

  defp kiln_keys(_phoenix, _kiln), do: []

  # With tracing on, `KilnCMSWeb.RedactingSpanProcessor` must run first.
  defp warn_if_trace_redaction_missing do
    enabled? = Application.get_env(:kiln_cms, :otel_enabled, false) == true

    if message =
         KilnCMS.Config.Redaction.otel_problem(enabled?, Application.get_all_env(:opentelemetry)) do
      KilnCMS.Config.Report.warn("opentelemetry_processors", message)
    end

    :ok
  end

  # CHALLENGE_PROVIDER names an id no installed provider answers to, or one
  # that fails the provider contract (#2249). Human verification is then off —
  # the safe direction, but the operator asked for it on — so say so at boot
  # rather than only when a page first asks.
  defp warn_if_challenge_provider_unusable do
    if message = KilnCMS.Challenge.provider_problem() do
      KilnCMS.Config.Report.warn("CHALLENGE_PROVIDER", message)
    end

    :ok
  end

  # CHALLENGE_API_SIGN_IN left unset with a usable provider: its default is
  # due to change in a later release, so the operator is asked to choose now.
  defp warn_if_challenge_api_sign_in_unset do
    if message = KilnCMS.Challenge.api_sign_in_boot_warning() do
      KilnCMS.Config.Report.warn("CHALLENGE_API_SIGN_IN", message)
    end

    :ok
  end

  # `test_keys` (Cloudflare's test keys, #2499) belongs in config/dev.exs only.
  # A release ignores it — the relaxation is off outside :dev and :test — but
  # an overlay or a copied config that sets it is worth a line.
  defp warn_if_challenge_test_keys_ignored do
    if message = KilnCMS.Challenge.test_keys_boot_warning() do
      KilnCMS.Config.Report.warn("challenge_test_keys", message)
    end

    :ok
  end

  # The kill switch is a recovery step, not a setting to leave on: while it is
  # set, no site's admin allowlist is enforced on this node (#2248).
  defp warn_if_admin_allowlist_disabled do
    if KilnCMS.Security.AdminAllowlist.disabled?() do
      KilnCMS.Config.Report.warn(
        "admin_allowlist_disabled",
        "KILN_ADMIN_ALLOWLIST_DISABLED is set, so this server is not enforcing any site's " <>
          "admin allowlist: the console and sign-in are open to every network. Unset it and " <>
          "restart once the lock-out is fixed (bin/kiln_cms rpc " <>
          "'KilnCMS.Release.admin_allowlist()' shows a site's list)."
      )
    end

    :ok
  end

  # The Local storage adapter's directories must be writable by the release's
  # user (`nobody` in the image). A PaaS volume mounted root-owned at
  # KILN_MEDIA_ROOT (#1529) is not, and without this every upload fails on its
  # own with a bare `:eacces` in the media UI. Prod only: in dev and test the
  # directories are the checkout's, and probing them at every boot is noise.
  defp warn_if_media_unwritable do
    if Application.get_env(:kiln_cms, :compile_env) == :prod and
         KilnCMS.Storage.adapter() == KilnCMS.Storage.Local do
      case KilnCMS.Storage.Local.check_writable() do
        :ok ->
          :ok

        {:error, dir, reason} ->
          KilnCMS.Config.Report.warn(
            "media_storage",
            "Media storage directory #{dir} is not writable (#{inspect(reason)}), so every " <>
              "upload will fail. If it is a mounted volume, make it writable by the app's " <>
              "user (uid 65534, `nobody`), or set S3_BUCKET to use object storage instead. " <>
              "See docs/deploy-platforms.md."
          )
      end
    end

    :ok
  end

  # GraphQL subscription resolution batches through this out-of-band worker in
  # prod. In test it is off: AshGraphql then falls back to resolving in the
  # publishing process, which keeps reads on the test's sandbox connection.
  #
  # (The two sentences about the embedding serving that used to open this
  # comment belonged to `embedding_children/0` below, and have moved there.)
  defp subscription_batcher do
    if Application.get_env(:kiln_cms, :start_subscription_batcher, true),
      do: [AshGraphql.Subscription.Batcher],
      else: []
  end

  # The embedding serving is only started when semantic search is enabled with
  # the local Bumblebee adapter — loading the model is expensive, so the default
  # install (and any deployment using a remote embedder) skips it entirely.
  #
  # A build without the optional ML stack (#1321) has no `Nx.Serving` to name at
  # all, so this function is compiled in one of two shapes — see
  # `KilnCMS.Search.ML`. The lean shape starts nothing;
  # `warn_if_semantic_without_ml/0` above is what tells an operator who did
  # configure `semantic: true` why nothing semantic will happen.
  if KilnCMS.Search.ML.available?() do
    defp embedding_children do
      if KilnCMS.Search.semantic?() and
           KilnCMS.Search.embedder() == KilnCMS.Search.Embedder.Bumblebee do
        [
          {Nx.Serving,
           serving: KilnCMS.Search.Serving.build(),
           name: KilnCMS.Search.Serving.name(),
           batch_timeout: 50}
        ]
      else
        []
      end
    end
  else
    defp embedding_children, do: []
  end

  # The reranker serving is only started when some scope reranks — every
  # surface (`KilnCMS.Search.rerank?/0`) or the ask path alone
  # (`KilnCMS.Ask.rerank?/0`, which already folds the global switch in) — with
  # the local Bumblebee adapter (same gating as the embedder). A default
  # install enables neither and loads nothing.
  #
  # Same two shapes as `embedding_children/0`, and no second warning in the lean
  # one: reranking is a refinement of a search that is already degraded, and the
  # embedder's warning above has already named the cause.
  if KilnCMS.Search.ML.available?() do
    defp reranker_children do
      if KilnCMS.Ask.rerank?() and
           KilnCMS.Search.reranker() == KilnCMS.Search.Reranker.Bumblebee do
        # A model that will not load is no child and a reported error, never a
        # crashed boot: search without a reranker keeps its fused order.
        KilnCMS.Search.RerankerServing.children(KilnCMS.Search.RerankerServing.load())
      else
        []
      end
    end
  else
    defp reranker_children, do: []
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    KilnCMSWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
