defmodule KilnCMSWeb.Telemetry do
  @moduledoc """
  The `Telemetry.Metrics` definitions for the whole app, and the supervisor that
  starts whatever consumes them.

  `metrics/0` has two consumers:

    * **LiveDashboard** (`/dev/dashboard/metrics`), in development only — the
      route is compiled out with `dev_routes`.
    * **`KilnCMSWeb.Metrics`**, the Prometheus exporter, in any environment but
      only when `KILN_METRICS_ENABLED` is on (#1362). Off is the default, and
      then nothing records these: `:telemetry.execute/3` dispatches to an empty
      handler list, exactly as before the exporter existed.

  So a definition here is not, on its own, a signal an operator can see. A stock
  install scrapes nothing. Anything that must reach *every* operator goes
  through `Logger` or Sentry as well (`KilnCMSWeb.TenantRefusalAlert`,
  `KilnCMS.CMS.CalendarRequeryMonitor`) — see `docs/observability.md`.

  ## Shapes, for the exporter

  Durations are `distribution`s, never `summary`: no Prometheus reporter
  exports a summary (Peep drops them with a warning), and a p95 needs the
  histogram anyway. Point-in-time readings (VM memory, run queues) are
  `last_value` gauges. LiveDashboard renders both.

  ## Tags, for cardinality

  Every tag is bounded, because each distinct combination is its own series in
  Prometheus and a multi-tenant deployment multiplies anything per-org. No
  metric carries an org id, a content id, a user or a slug. The one tag that
  could grow with tenants is the content type — admin-defined types are
  per-org — so `type` and `kind` keep a compiled type's name and fold every
  admin-defined type into `"dynamic"` (see `bound_content_type/3`).
  """
  use Supervisor
  import Telemetry.Metrics

  alias KilnCMS.CMS.ContentTypes

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    # The exporter's children first, so its handlers are attached before the
    # poller's first sample. An empty list unless KILN_METRICS_ENABLED is on.
    children =
      KilnCMSWeb.Metrics.children() ++
        [
          # Telemetry poller will execute the given period measurements
          # every 10_000ms. Learn more here: https://telemetry-metrics.hexdocs.pm
          {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
          # Its own, slower poller: a GROUP BY over every published artifact
          # is not a ten-second measurement (#1929).
          {:telemetry_poller,
           name: :kiln_provenance_coverage_poller,
           measurements: [{KilnCMS.Provenance, :emit_coverage, []}],
           period: :timer.minutes(5)}
        ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    compiled_types = compiled_type_names()
    kind = &bound_content_type(&1, :kind, compiled_types)
    type = &bound_content_type(&1, :type, compiled_types)

    [
      # Phoenix Metrics
      # Neither duration counts `GET /api/feed` (#2275): an SSE stream's
      # "request" lasts as long as the client stays, hours at a time, and
      # would swamp the latency histograms the SLOs are read from. Its own
      # `[:kiln_cms, :delivery, :feed, :sse, …]` events count streams.
      distribution("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond},
        drop: &feed_stream_request?/1,
        description: "Time to serve a request through the endpoint"
      ),
      # `route` is the router's pattern (`/api/content/:type/:slug`), never the
      # request path, so it is bounded by the route table. This is the series
      # the headless-API p95 in docs/performance.md is read from.
      distribution("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond},
        drop: &feed_stream_request?/1,
        description: "Time to serve a request, by matched route"
      ),
      distribution("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond},
        description: "Time to a request that raised, by matched route"
      ),
      distribution("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      distribution("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      distribution("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      distribution("kiln_cms.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      distribution("kiln_cms.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      distribution("kiln_cms.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      distribution("kiln_cms.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      distribution("kiln_cms.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # Editor Action Metrics (emitted by KilnCMSWeb.EditorTelemetry)
      distribution("kiln_cms.editor.save.duration",
        unit: {:native, :millisecond},
        tags: [:kind, :result],
        tag_values: kind,
        description: "Time to persist an explicit editor Save"
      ),
      counter("kiln_cms.editor.save.count",
        tags: [:kind, :result],
        tag_values: kind,
        description: "Number of explicit editor Saves"
      ),
      distribution("kiln_cms.editor.autosave.duration",
        unit: {:native, :millisecond},
        tags: [:kind, :result],
        tag_values: kind,
        description: "Time to persist a debounced draft autosave"
      ),
      counter("kiln_cms.editor.autosave.count",
        tags: [:kind, :result],
        tag_values: kind,
        description: "Number of draft autosaves"
      ),
      distribution("kiln_cms.editor.publish.duration",
        unit: {:native, :millisecond},
        tags: [:kind, :result],
        tag_values: kind,
        description: "Time to run the publish workflow transition"
      ),
      counter("kiln_cms.editor.publish.count",
        tags: [:kind, :result],
        tag_values: kind,
        description: "Number of publish transitions"
      ),
      distribution("kiln_cms.editor.workflow.duration",
        unit: {:native, :millisecond},
        tags: [:kind, :action, :result],
        tag_values: kind,
        description: "Time to run a non-publish workflow transition"
      ),
      counter("kiln_cms.editor.workflow.count",
        tags: [:kind, :action, :result],
        tag_values: kind,
        description: "Number of non-publish workflow transitions"
      ),
      # Breached-password lookups (#2240). Every tag is a small closed set
      # (`result` clean|breached|error, `action` register|change|reset|
      # bootstrap|invite|sign_in, `enforcement` allowed|warned|blocked); the
      # event carries no org, account, password or hash, so none can become a
      # label. `action=sign_in` is an administrator's sign-in on a site that
      # checks at sign-in (#2407); its `blocked` means sent to reset.
      counter("kiln_cms.password.breach_check.count",
        tags: [:result, :action, :enforcement],
        description:
          "Breached-password lookups by outcome; a rising result=error share means " <>
            "api.pwnedpasswords.com is unreachable and passwords are accepted unchecked"
      ),
      # Malware scans (#2263). `result` is clean|infected|error and `reason` one
      # of `KilnCMS.AntiVirus.reasons/0`, or none. No file or signature name.
      counter("kiln_cms.antivirus.scan.count",
        tags: [:result, :reason],
        description:
          "Files scanned for malware by outcome; every result=error is a file refused " <>
            "because the scanner could not vouch for it"
      ),
      distribution("kiln_cms.antivirus.scan.duration",
        unit: {:native, :millisecond},
        tags: [:result],
        description: "Time to scan a file for malware, waiting for a slot included"
      ),
      # Files sent with a form (#2263), by how each ended
      # (`KilnCMS.Forms.Uploads`). No file name, size, form or site.
      counter("kiln_cms.forms.upload.count",
        tags: [:result],
        description:
          "Files sent with a form by outcome; not_scanned means the scanner could not " <>
            "vouch for the file and it was refused"
      ),
      # Untagged on purpose: the event's `org_id` is metadata for
      # KilnCMS.CMS.CalendarRequeryMonitor's per-org log line, not a label.
      distribution("kiln_cms.calendar.requery.messages",
        description:
          "How many :calendar_changed messages each calendar re-query coalesced " <>
            "(1 = a lone change; consistently 1 under bursty writes = coalescing is broken)"
      ),

      # Propagation (#1927): a publish or withdrawal reaching every webhook
      # endpoint and the CDN, one event per transition once it settles. The
      # number the path forward publishes is the `withdraw` endpoint latency's
      # p95 (`mix kiln.propagation`). A latency absent from an event (no
      # endpoints, one given up on, no purge) is left out, not reported as 0.
      distribution("kiln_cms.propagation.complete.endpoint_latency_ms",
        unit: :millisecond,
        tags: [:kind],
        description: "Transition to the last webhook endpoint's 2xx"
      ),
      distribution("kiln_cms.propagation.complete.cdn_latency_ms",
        unit: :millisecond,
        tags: [:kind],
        description: "Transition to the CDN purge's acknowledgement"
      ),
      sum("kiln_cms.propagation.complete.endpoints_failed",
        tags: [:kind],
        description: "Webhook deliveries of a transition that were given up on"
      ),

      # Read-back checks (#3951): what consumers' pages showed after a webhook
      # was acknowledged, one event per check when it settles. `elapsed_ms` is
      # on the verified ones only, and an upper bound (see
      # `KilnCMS.Readback.summary/2`). Not tagged by site: that is unbounded.
      counter("kiln_cms.readback.settled.count",
        tags: [:kind, :state],
        description:
          "Read-back checks settled, by how they ended (no_answer = before any look was finished)"
      ),
      distribution("kiln_cms.readback.settled.elapsed_ms",
        unit: :millisecond,
        tags: [:kind],
        description: "Transition to the look that saw it on the consumer's page"
      ),

      # Delivery / cache / firing Metrics (#206)
      counter("kiln_cms.cache.content.count",
        tags: [:result],
        description:
          "Public content cache lookups, tagged hit / miss / coalesced (deduplicated " <>
            "into another caller's in-flight read, #1377) / error (the fetch failed and " <>
            "the caller recomputed outside the stampede guard, #1376)"
      ),
      counter("kiln_cms.cache.fill_discarded.count",
        tags: [:cache, :reason],
        description:
          "Cache fills served but not stored because a bust landed while they ran " <>
            "(reason busted) or they ran longer than the guard's window (too_old), #2972"
      ),
      counter("kiln_cms.cache.bust_unmarked.count",
        tags: [:cache, :reason],
        description:
          "Cache busts that deleted but could not record their mark (mark_failed / " <>
            "queue_unavailable), so a fill already in flight may still store, #2972"
      ),
      distribution("kiln_cms.firing.fire.duration",
        unit: {:native, :millisecond},
        tags: [:type, :mode],
        tag_values: type,
        description: "Time to render+persist a document's per-surface artifacts"
      ),
      distribution("kiln_cms.delivery.render.duration",
        unit: {:native, :millisecond},
        tags: [:type, :status],
        tag_values: type,
        description: "Time to build a public HTML delivery response"
      ),
      counter("kiln_cms.analytics.view.count",
        tags: [:type, :surface],
        tag_values: type,
        description:
          "Public content views recorded, by content type and delivery surface " <>
            "(\"html\" for the rendered site, otherwise the fired surface a " <>
            "headless client fetched). Aggregate only — the event's content_id " <>
            "metadata is deliberately not a tag (it would be an unbounded " <>
            "series); `surface` is safe because KilnCMSWeb.ViewTracking bounds " <>
            "it to the known surface names."
      ),
      counter("kiln_cms.ip_block.refused.count",
        tags: [:surface, :source],
        description:
          "Requests and socket connects refused by an operator's IP block list " <>
            "(#2242), tagged http / live / gql / collab / bridge and by the matched " <>
            "rule's source (admin / scanner_guard, #3499). The address is " <>
            "deliberately not a tag or a log field."
      ),
      counter("kiln_cms.security.api_key_trip.count",
        tags: [:result, :bucket],
        description:
          "Rate-limit refusals of a request that presented a credential (#2245), by " <>
            "result (unverified: not a key this node verified, so nothing is recorded; " <>
            "debounced: already noted this window; noted: recorded for the platform " <>
            "alert) and bucket. No key, user or address is a tag."
      ),
      # Stale bearer tokens on the API (#2161, #2635): the count that gates
      # removing KILN_API_REJECT_INVALID_BEARER (ADR 0017). The event's
      # `read?` is exported as `read`: Peep writes a tag's name into the
      # scrape as is, and `read?` is not a valid Prometheus label name, so it
      # would break the whole scrape. `surface` and `reason` are closed sets
      # set by KilnCMSWeb.Plugs.ApiKeyAuth.
      counter("kiln_cms.api.invalid_bearer.count",
        tags: [:enforced, :surface, :read, :reason],
        tag_values: &Map.put(&1, :read, &1[:read?]),
        description:
          "Requests, GraphQL socket connects and visual-editing bridge connects " <>
            "presenting a bearer token (or non-kiln_ api_key) that does not verify " <>
            "(#2635, #2870), by enforced (refused 401/403, or served as anonymous " <>
            "under KILN_API_REJECT_INVALID_BEARER=false), surface (json_api / graphql / " <>
            "media / bridge / other), read (a GET/HEAD, anything GraphQL, every bridge " <>
            "connect) and reason " <>
            "(expired / malformed / invalid). No token, user or address is a tag."
      ),
      # Account-recovery requests dropped because their task supervisor was
      # full (#2511). Each was already answered with the usual sentence (or a
      # headless 202), so a drop is invisible to the requester; this is the
      # only place it shows. Neither event carries an address.
      counter("kiln_cms.accounts.sign_in_unlock_shed.count",
        description:
          "Sign-in unlock requests dropped because KilnCMS.Accounts.SignInUnlock." <>
            "TaskSupervisor was full or restarting (#2250, #2511). No address is a tag."
      ),
      counter("kiln_cms.accounts.recovery_request_shed.count",
        tags: [:kind],
        description:
          "Headless password-reset and magic-link requests (POST /api/auth/recovery) " <>
            "dropped because KilnCMS.Accounts.RecoveryRequest.TaskSupervisor was full " <>
            "or restarting (#2511), by kind (password_reset / magic_link). No address is a tag."
      ),
      counter("kiln_cms.admin_allowlist.refused.count",
        tags: [:surface, :reason],
        description:
          "Requests, LiveView joins and collab connects refused by a site's admin " <>
            "allowlist (#2248), tagged surface (http / api / live / collab) and reason " <>
            "(not_listed / unavailable). The address is deliberately not a tag."
      ),
      # Human verification (#2249). `decision` is not_required | passed |
      # missing | failed | fail_open | fail_closed | overloaded and `action`
      # sign_in | register; for `action` form, what happened to the submission
      # (passed | failed | missing | wrong_host | unavailable). `result` is the
      # verification's class (passed, invalid, expired, timeout, …), or why this
      # node could not run it (busy, too_many_outbound_requests,
      # lookup_unavailable, no_socket). No address, account or token is ever a
      # tag.
      counter("kiln_cms.challenge.decision.count",
        tags: [:action, :decision],
        description:
          "Sign-ins, registrations and form submissions by human-verification " <>
            "decision; a rising fail_open share means checks count as the provider being " <>
            "unavailable and are being waived, and overloaded means this node could not " <>
            "run a check and refused the attempt"
      ),
      counter("kiln_cms.challenge.verify.stop.count",
        tags: [:provider, :action, :result],
        description:
          "Human-verification token checks by provider, action and result; busy, " <>
            "too_many_outbound_requests, lookup_unavailable and no_socket mean this node " <>
            "could not run the check, and do not count as the provider failing"
      ),
      distribution("kiln_cms.challenge.verify.stop.duration",
        unit: {:native, :millisecond},
        tags: [:provider],
        description: "Time to verify a human-verification token, deadline included"
      ),
      # The outage probe (#2499): `result` is healthy, the unavailable class
      # (timeout, transport, http_status, malformed_response, not_configured,
      # which arm the outage window; crashed, which does not), or why this node
      # could not run it (busy, too_many_outbound_requests, lookup_unavailable,
      # no_socket, which do not either).
      counter("kiln_cms.challenge.probe.stop.count",
        tags: [:provider, :result],
        description:
          "Outage probes sent for tokenless required sign-ins and registrations, " <>
            "by provider and result; timeout, transport, http_status, malformed_response " <>
            "or not_configured means challenges are being waived"
      ),
      distribution("kiln_cms.challenge.probe.stop.duration",
        unit: {:native, :millisecond},
        tags: [:provider],
        description: "Time an outage probe took, deadline included"
      ),
      counter("kiln_cms.scanner_guard.blocked.count",
        tags: [:reason],
        description:
          "Addresses temporarily blocked by the scanner guard (#2253), tagged " <>
            "miss_threshold / bait_path. The address is deliberately not a tag."
      ),
      counter("kiln_cms.delivery.client_class.count",
        tags: [:class, :result],
        description:
          "Public delivery requests by the client class their user agent claims " <>
            "(#2243: browser / search_engine / ai_crawler / declared_bot / empty) " <>
            "and whether the class's ceiling allowed or throttled them. At most " <>
            "ten series; the user agent, address and org are deliberately not tags. " <>
            "The class is the one charged: since #2254 a search-engine claim proven " <>
            "false by DNS, or (#2852) a DuckDuckBot claim outside DuckDuckGo's list, " <>
            "is counted as empty."
      ),
      counter("kiln_cms.delivery.unverified_crawler.count",
        tags: [:engine, :reason],
        description:
          "Delivery requests naming a search engine whose address was not verified " <>
            "by DNS or a published IP range list (#2254, #2586), by engine and reason " <>
            "(failed / not_listed / pending / error / forward_error / skipped / " <>
            "unverifiable / not_public). Only failed and not_listed (#2852: outside " <>
            "the engine's list, for an engine DNS cannot check) are charged as empty."
      ),
      counter("kiln_cms.crawler_verification.lookup.count",
        tags: [:engine, :result],
        description:
          "Reverse-DNS crawler verification lookups (#2254) by the engine claimed " <>
            "and result (verified / rejected / timeout / error)"
      ),
      distribution("kiln_cms.crawler_verification.lookup.duration",
        unit: {:native, :millisecond},
        tags: [:result],
        description: "Time for one crawler verification lookup, deadline included"
      ),
      counter("kiln_cms.crawler_verification.skipped.count",
        tags: [:reason],
        description:
          "Crawler verification lookups not started (#2254): busy (concurrency " <>
            "limit) or rate_limited (per-network or per-node budget)"
      ),
      counter("kiln_cms.crawler_verification.sighting_unavailable.count",
        tags: [:reason],
        description:
          "First-sighting questions the database could not answer (#2852), by reason " <>
            "(connection / ownership / postgres / other). While this rises, list-only " <>
            "search-engine claims are not counted as overdue except from a node's copy."
      ),
      counter("kiln_cms.crawler_verification.ranges_fetch.count",
        tags: [:engine, :result],
        description:
          "Fetches of a search engine's published crawler IP range list (#2586), by " <>
            "engine and result (ok / http_error / transport_error / too_large / " <>
            "blocked / invalid / no_prefixes / too_many / too_broad / not_public / " <>
            "other). Anything but ok keeps the list held before until it goes stale."
      ),

      # Search sweeps the query budget cut (#2614). `returned` counts sections
      # that stopped on their own after the deadline, inside the grace;
      # `killed` the ones still running after it, each a dropped and reopened
      # database connection if it was mid-query.
      sum("kiln_cms.search.budget.cut.returned",
        description:
          "Search sections that returned on their own after the query budget's " <>
            "deadline, inside the cut grace (#2614)"
      ),
      sum("kiln_cms.search.budget.cut.killed",
        description:
          "Search sections killed after the query budget's deadline and grace (#2614); " <>
            "one killed mid-query costs a database reconnect"
      ),

      # Backup retention (#2487). The events carry the reason and, on a
      # destination, its key: neither is a tag (unbounded). `scope` is local
      # or destination.
      counter("kiln_cms.backups.retention.skipped.count",
        tags: [:scope],
        description:
          "Backup retention passes that deleted nothing because they could not start " <>
            "(history, policy or directory unreadable), by scope (local / destination). " <>
            "Backups keep building up while this rises."
      ),
      counter("kiln_cms.backups.retention.stopped.count",
        tags: [:scope],
        description:
          "Backup retention passes that stopped part-way through deleting, by scope " <>
            "(local / destination)"
      ),
      sum("kiln_cms.backups.retention.store_kept.count",
        tags: [:scope],
        description:
          "Old backups retention chose that an S3 destination would not delete (a version " <>
            "under Object Lock, a key that may not delete), by scope. They stay in the " <>
            "bucket and are tried again; not a failed pass (#3918)"
      ),
      sum("kiln_cms.backups.hold.deleted_outside.count",
        tags: [:scope],
        description:
          "Backups a schedule or an editor operation keeps (a .hold marker) found deleted outside the app, " <>
            "usually by a host scripts/backup.sh older than this release (#2931)"
      ),
      counter("kiln_cms.backups.notice.failed.count",
        tags: [:kind],
        description:
          "Backup notices (retention / held_deleted) that could not be recorded, so the " <>
            "Backups page and Home don't show them; the log line and the events above still fire"
      ),

      # Oban job Metrics (emitted by Oban) — queue throughput, latency, failures
      distribution("oban.job.stop.duration",
        unit: {:native, :millisecond},
        tags: [:queue, :worker],
        description: "Time to execute an Oban job"
      ),
      counter("oban.job.stop.count",
        tags: [:queue, :worker],
        description: "Completed Oban jobs"
      ),
      counter("oban.job.exception.count",
        tags: [:queue, :worker],
        description: "Failed Oban jobs"
      ),

      # VM Metrics (from telemetry_poller's default poller)
      # Provenance coverage (#1929): the share of published artifacts carrying
      # a manifest this instance can verify, and the counts behind it.
      last_value("kiln_cms.provenance.coverage.share",
        description: "Share of published artifacts carrying a verifiable manifest"
      ),
      last_value("kiln_cms.provenance.coverage.verifiable",
        description: "Published artifacts carrying a verifiable manifest"
      ),
      # What `verifiable` would be with both signatures required (#3829).
      last_value("kiln_cms.provenance.coverage.both_signed",
        description: "Published artifacts whose manifest has both signatures"
      ),
      last_value("kiln_cms.provenance.coverage.total",
        description: "Published artifacts (one per document)"
      ),
      last_value("vm.memory.total", unit: {:byte, :kilobyte}),
      last_value("vm.total_run_queue_lengths.total"),
      last_value("vm.total_run_queue_lengths.cpu"),
      last_value("vm.total_run_queue_lengths.io")
    ]
  end

  @doc """
  Bounds a content-type tag in `metadata` for export.

  A compiled type keeps its name. An admin-defined type is folded into
  `"dynamic"`: those are per-org, so on a multi-tenant deployment one series
  per type name has no ceiling. Compiled types arrive as atoms from some
  emitters and as strings from others (`to_string(ct.type)`); dynamic types are
  always strings, and never atoms (D17) — so an atom is compiled by
  construction, and a string is compiled only when `compiled` names it.

      iex> compiled = MapSet.new(["page"])
      iex> KilnCMSWeb.Telemetry.bound_content_type(%{type: "page"}, :type, compiled)
      %{type: "page"}
      iex> KilnCMSWeb.Telemetry.bound_content_type(%{kind: :page}, :kind, compiled)
      %{kind: :page}
      iex> KilnCMSWeb.Telemetry.bound_content_type(%{type: "acme_recipe"}, :type, compiled)
      %{type: "dynamic"}
  """
  @spec bound_content_type(map(), atom(), MapSet.t(String.t())) :: map()
  def bound_content_type(metadata, key, compiled) do
    case metadata do
      %{^key => name} when is_binary(name) ->
        if MapSet.member?(compiled, name),
          do: metadata,
          else: Map.put(metadata, key, "dynamic")

      _atom_or_absent ->
        metadata
    end
  end

  # The compiled content types' names. Not `ContentTypes.types/0`: that filters
  # with `function_exported?/3`, which is false for a module not yet loaded — and
  # this runs as the application's first child, before anything has touched the
  # resources in dev/test's interactive code mode. `type_name/1` loads each one.
  defp compiled_type_names do
    ContentTypes.content_domains()
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.flat_map(&List.wrap(ContentTypes.type_name(&1)))
    |> MapSet.new()
  end

  defp periodic_measurements do
    [
      # A module, function and arguments to be invoked periodically.
      # This function must call :telemetry.execute/3 and a metric must be added above.
      # {KilnCMSWeb, :count_users, []}
    ]
  end

  @doc false
  # The change feed's SSE route (see the request-duration metrics above).
  def feed_stream_request?(%{route: "/api/feed"}), do: true
  def feed_stream_request?(%{conn: %Plug.Conn{path_info: ["api", "feed"]}}), do: true
  def feed_stream_request?(_metadata), do: false
end
