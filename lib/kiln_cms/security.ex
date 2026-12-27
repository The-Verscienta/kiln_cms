defmodule KilnCMS.Security do
  @moduledoc """
  The security audit log domain (#2241): an append-only, org-scoped record of
  security-sensitive events (sign-ins and lockouts, second factors, passkeys,
  role and elevation grants, API keys, SSO and org-setting changes).

  Reading is an org-admin act. Writing is not a person's act at all: events are
  recorded, anonymized and pruned as `system/0`, a `KilnCMS.SystemActor`
  labelled `:security`, admitted by action name on `KilnCMS.Security.Event`
  (see `docs/policy-matrix.md`, "The system actor"). No person, admin
  included, can create, edit or delete an event.

  It also holds `KilnCMS.Security.PostureReport` (#2252): the Security
  posture page's action and monitoring's detail-free snapshot of it (#2521),
  which read settings and store nothing, and
  `KilnCMS.Security.PluginHealthReport` (#2571): the installed plugins'
  cached health for monitoring, and the trigger that fills a node's cache
  (#3136), platform administrators only.

  And one-button upgrades (ADR 0121): `KilnCMS.Security.UpgradeRequest`, a
  platform admin's wish that the installation be upgraded, and
  `KilnCMS.Security.UpgradeReport`, what the updater outside the app says it
  did, and `KilnCMS.Security.UpdaterCredential`, what the updater presents
  (`KilnCMS.Security.UpdaterAuth` turns it into the
  `KilnCMS.Security.Updater` actor). They live here, not in a domain of their own, because a new domain
  would have to be added to every overlay project's `:ash_domains` list.

  `KilnCMS.Security.IpBlocklist` and `KilnCMS.Security.Cidr` live in the same
  namespace but are unrelated to this domain.

  ## Erasure and retention fail closed

  `anonymize_actor/1` and `prune/1` run as bulk operations whose queries are
  authorized as filters by default, so a lost grant would match nothing and
  report success: an erasure that erased nothing, a retention that kept
  everything. Both pass `authorize_query_with: :error` (and read their chunks
  with `authorize_with: :error`), turning that into a raise.
  """
  use Ash.Domain

  require Ash.Query

  alias KilnCMS.ErrorSummary
  alias KilnCMS.Security.Event
  alias KilnCMS.Security.InstanceEvent

  resources do
    resource Event do
      # The admin console reads `list`; everything that writes is the
      # `:security` system actor's.
      define :record, action: :record
      define :list_events, action: :list
      define :events_by_actor, action: :by_actor, args: [:user_id]
      define :events_older_than, action: :older_than, args: [:cutoff]
      define :sign_in_events_from_ip, action: :sign_in_from_ip, args: [:ip, :since]
      # The once-per-form check of a wrong-host hold (#2503), as `system/0`.
      define :form_wrong_host_hold_events, action: :form_wrong_host_hold, args: [:form_id]
      # The once-per-save check of a site whose human-verification settings
      # can't be used (#4017), as `system/0`.
      define :form_check_unusable_events, action: :form_check_unusable_since, args: [:since]
      define :get_event, action: :read, get_by: [:id]
      # Security alerts (#2245), read as `alerts_system/0`.
      define :get_event_for_alert, action: :for_alert, get_by: [:id]

      define :alert_window_events,
        action: :alert_window,
        args: [:types, :since, :until]
    end

    # The instance log (#2541): events about the installation, not a site.
    # Platform admins read `list`; everything that writes is `:security`'s.
    resource KilnCMS.Security.InstanceEvent do
      define :record_instance_event, action: :record
      define :list_instance_events, action: :list
      define :instance_events_by_actor, action: :by_actor, args: [:user_id]
      define :instance_events_older_than, action: :older_than, args: [:cutoff]
      define :get_instance_event, action: :read, get_by: [:id]
    end

    # Security alerts (#2245): claimed in raw SQL by `AlertGate`, delivered by
    # its own AshOban triggers. Nothing here is a person's to call; the
    # `:operator` system actor's pre-rollback drain (#3509) reads and
    # delivers pending platform notices.
    resource KilnCMS.Security.AlertDispatch do
      define :list_alert_dispatches, action: :read
      define :list_undelivered_platform_notices, action: :undelivered_platform_notices
      define :deliver_alert_dispatch, action: :deliver_alert
      define :deliver_alert_summary, action: :deliver_summary
      define :mark_alert_dispatch_failed, action: :mark_failed
      define :prune_alert_dispatches, action: :prune
    end

    # Which platform alert kinds a platform admin turned off (#2245): one
    # tenant-less row, platform admins only; delivery reads it as
    # `alerts_system/0`.
    resource KilnCMS.Security.PlatformAlertSettings do
      define :list_platform_alert_settings, action: :read
      define :save_platform_alert_settings, action: :save
    end

    # First sightings of crawler claims outside a published list (#2852).
    # Recorded by `KilnCMS.Security.CrawlerSightingStore` in raw SQL — see
    # its moduledoc — so the only actions are the forbidden read and the
    # system-only prune.
    resource KilnCMS.Security.CrawlerSighting do
      define :list_crawler_sightings, action: :read
      define :prune_crawler_sightings, action: :prune
    end

    # The Security posture page (#2252), and its detail-free snapshot for
    # `GET /api/security/posture` (#2521, cached 30 s per site and scope set).
    resource KilnCMS.Security.PostureReport do
      define :run_posture, action: :run
      define :posture_snapshot, action: :snapshot
    end

    # The installed plugins' cached health for `GET /api/security/plugin-health`
    # (#2571): platform admins only, never makes a request. `POST
    # /api/security/plugin-health/check` (#3136) starts a forced check on the
    # node, floored at once a minute, and does not wait for it.
    resource KilnCMS.Security.PluginHealthReport do
      define :cached_plugin_health, action: :cached
      define :check_plugin_health, action: :check
    end

    # One-button upgrades (ADR 0121): a platform admin's wish that the
    # installation be upgraded. The updater reads `open` and claims it;
    # expiring and closing are the `:upgrades` system actor's.
    resource KilnCMS.Security.UpgradeRequest do
      define :list_upgrade_requests, action: :list
      define :get_upgrade_request, action: :read, get_by: [:id]
      define :open_upgrade_request, action: :open, not_found_error?: false
      define :request_upgrade, action: :request
      define :claim_upgrade_request, action: :claim
      define :cancel_upgrade_request, action: :cancel
      # As `upgrades_system/0`.
      define :list_upgrade_requests_holding_slot, action: :slot_for_update
      define :get_upgrade_request_for_update, action: :for_update, args: [:id]
      define :list_timed_out_upgrade_requests, action: :timed_out
      define :expire_upgrade_request, action: :expire
      define :release_upgrade_request, action: :release
      define :close_upgrade_request, action: :close
    end

    # What the updater reports (ADR 0121): append-only, written by the
    # updater's credential, read by platform admins.
    resource KilnCMS.Security.UpgradeReport do
      define :list_upgrade_reports, action: :list
      define :get_upgrade_report, action: :read, get_by: [:id]
      define :report_upgrade, action: :report
    end

    # The updater's credential (ADR 0121): minted, listed and revoked by a
    # platform admin. `KilnCMS.Security.UpdaterAuth` looks a presented one up
    # and notes its use as `upgrades_system/0`.
    resource KilnCMS.Security.UpdaterCredential do
      define :mint_updater_credential, action: :mint
      define :list_updater_credentials, action: :list
      define :get_updater_credential, action: :read, get_by: [:id]
      define :revoke_updater_credential, action: :revoke
      # As `upgrades_system/0`.
      define :live_updater_credential_by_token_hash,
        action: :live_by_token_hash,
        args: [:token_hash],
        not_found_error?: false

      define :live_updater_credential,
        action: :live_by_id,
        args: [:id],
        not_found_error?: false

      define :touch_updater_credential_last_used, action: :touch_last_used
    end
  end

  @doc """
  The actor the audit log is written as: a `KilnCMS.SystemActor` labelled
  `:security`. Honours `with_actor/2`.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system, do: KilnCMS.SystemActor.resolve(:security)

  @doc false
  # Test seam: run `fun` with `system/0` answering `actor`, so a test can take
  # the grant away and prove erasure and pruning fail CLOSED.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun), do: KilnCMS.SystemActor.with_override(:security, actor, fun)

  @doc """
  The actor security alerts (#2245) read and deliver as: a
  `KilnCMS.SystemActor` labelled `:security_alerts`. Separate from `system/0`
  so the alert path can read the event an alert names, but cannot record,
  rewrite or prune the log. Honours `with_alerts_actor/2`.
  """
  @spec alerts_system() :: KilnCMS.SystemActor.t() | nil
  def alerts_system, do: KilnCMS.SystemActor.resolve(:security_alerts)

  @doc false
  # Test seam: run `fun` with `alerts_system/0` answering `actor`, so a test can
  # take the grant away and prove a delivery fails closed.
  @spec with_alerts_actor(term(), (-> result)) :: result when result: term()
  def with_alerts_actor(actor, fun),
    do: KilnCMS.SystemActor.with_override(:security_alerts, actor, fun)

  @doc """
  The actor upgrade requests (ADR 0121) are expired and closed as, and the
  one a presented `KilnCMS.Security.UpdaterCredential` is looked up and
  noted as used as: a `KilnCMS.SystemActor` labelled `:upgrades`. Separate from `system/0`, so
  the code that moves a request cannot record, rewrite or prune the log, and
  the log's writer cannot move a request. Honours `with_upgrades_actor/2`.
  """
  @spec upgrades_system() :: KilnCMS.SystemActor.t() | nil
  def upgrades_system, do: KilnCMS.SystemActor.resolve(:upgrades)

  @doc false
  # Test seam: run `fun` with `upgrades_system/0` answering `actor`, so a test
  # can take the grant away and prove a request or a report fails closed.
  @spec with_upgrades_actor(term(), (-> result)) :: result when result: term()
  def with_upgrades_actor(actor, fun),
    do: KilnCMS.SystemActor.with_override(:upgrades, actor, fun)

  @doc """
  Scrub every event a now-erased user is the actor or the target of, across all
  orgs and the instance log (#2541), retaining the events themselves (GDPR
  erasure, #2241). Runs as `system/0`.

  Per event: `actor_id` / `target_id` naming the user are nilled, and for an
  event the user acted in `actor_label`, `ip` and `user_agent` are cleared too.
  `metadata` is emptied on every touched event. Idempotent.

  **Fails closed**, and per org (the instance log counts as one): one org's
  failure is logged and the sweep continues, then raises at the end so the caller retries (a partial erasure is
  a compliance gap). Same shape as `KilnCMS.History.anonymize_actor/1`.
  """
  @spec anonymize_actor(Ecto.UUID.t()) :: :ok
  def anonymize_actor(user_id) when is_binary(user_id) do
    failures =
      Enum.reduce(KilnCMS.Accounts.list_org_ids(), [], fn org_id, failed ->
        try do
          Event
          |> Ash.Query.for_read(:by_actor, %{user_id: user_id},
            actor: system(),
            tenant: org_id
          )
          |> Ash.bulk_update!(:anonymize_actor, %{user_id: user_id},
            actor: system(),
            # The stream reads its chunks under `authorize_with`, not
            # `authorize_query_with` (ash 3.42): without it a lost grant
            # filters every row out and the sweep "succeeds".
            authorize_with: :error,
            authorize_query_with: :error,
            authorize_changeset_with: :error,
            tenant: org_id,
            strategy: :stream,
            return_records?: false,
            return_errors?: true
          )

          failed
        rescue
          error ->
            require Logger

            Logger.error(
              "security anonymize_actor failed for org #{org_id}: " <>
                ErrorSummary.describe(error)
            )

            [org_id | failed]
        end
      end)

    failures = failures ++ anonymize_instance_actor(user_id)

    unless failures == [] do
      raise "security anonymize_actor incomplete for orgs #{inspect(failures)} — retry the erasure"
    end

    :ok
  end

  # The instance log (#2541) has no tenant: one sweep, reported as `:instance`
  # among the failures so the erasure retries it like a site's.
  defp anonymize_instance_actor(user_id) do
    InstanceEvent
    |> Ash.Query.for_read(:by_actor, %{user_id: user_id}, actor: system())
    |> Ash.bulk_update!(:anonymize_actor, %{user_id: user_id},
      actor: system(),
      # See `anonymize_actor/1`: the stream's chunk reads need `authorize_with`.
      authorize_with: :error,
      authorize_query_with: :error,
      authorize_changeset_with: :error,
      strategy: :stream,
      return_records?: false,
      return_errors?: true
    )

    []
  rescue
    error ->
      require Logger

      Logger.error(
        "security anonymize_actor failed for the instance log: " <> ErrorSummary.describe(error)
      )

      [:instance]
  end

  @doc """
  The retention window, in days, for an org's security log (#2241): its
  `KilnCMS.CMS.SiteSecurityLog` row, else #{KilnCMS.CMS.SiteSecurityLog.default_days()},
  never below the floor (`KilnCMS.CMS.SiteSecurityLog.effective_days/1`). `0`
  means keep forever. A row stored below the floor reads as the floor; see
  `stored_retention_days/1` for the value as saved.

  `org` is an org id, an `Organization` or `nil` (the default org). Read as
  `KilnCMS.OrgSettings.system(:security)` with `authorize_with: :error`, and
  **fails closed to "keep"**: an unreadable row returns `0`, so a pruner never
  deletes on a window it could not confirm. Not cached; the prune worker reads
  it once per org per day.
  """
  @spec retention_days(KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          non_neg_integer()
  def retention_days(org) do
    case stored_retention_days(org) do
      nil ->
        0

      :default ->
        KilnCMS.CMS.SiteSecurityLog.effective_days(KilnCMS.CMS.SiteSecurityLog.default_days())

      days ->
        KilnCMS.CMS.SiteSecurityLog.effective_days(days)
    end
  end

  @doc """
  The retention window as the org's row stores it, with no floor applied:
  what the console shows a site whose saved value is below the floor.
  `:default` when the org has no row (it gets
  #{KilnCMS.CMS.SiteSecurityLog.default_days()}), `nil` when the row could not
  be read. Read as `retention_days/1` reads it.
  """
  @spec stored_retention_days(KilnCMS.Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          non_neg_integer() | :default | nil
  def stored_retention_days(org) do
    actor = KilnCMS.OrgSettings.system(:security)

    KilnCMS.OrgSettings.resolve_uncached(KilnCMS.Accounts.org_id(org),
      read:
        &KilnCMS.CMS.list_site_security_log(
          tenant: &1,
          actor: actor,
          authorize_with: :error
        ),
      # `nil` is reserved for "could not read", so "no row" is its own value.
      build: fn
        nil -> :default
        row -> row.security_log_retention_days
      end,
      label: "security log retention"
    )
  end

  @doc """
  Set an org's retention window (admin only). `days` is `0` (keep forever)
  or a whole number from `KilnCMS.CMS.SiteSecurityLog.min_days/0` to
  #{KilnCMS.CMS.SiteSecurityLog.max_days()}; anything else is an
  `{:error, %Ash.Error.Invalid{}}`, whoever the actor. Pass `actor:` (an org admin;
  editors, viewers and anonymous callers are refused) and `tenant:` as for any
  Ash call.
  """
  @spec set_retention_days(non_neg_integer(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def set_retention_days(days, opts) do
    KilnCMS.CMS.save_site_security_log(%{security_log_retention_days: days}, opts)
  end

  @default_chunk 500

  @doc """
  Delete events past their retention window (#2241). Runs as `system/0`.

  Options:

    * `:org_id` - prune one org (default: every org).
    * `:retention_days` - delete events older than this many days. `0` (or
      `nil`) means keep forever and deletes nothing.
    * `:older_than` - an explicit `DateTime` cutoff instead of `:retention_days`.
    * `:chunk_size` - rows per delete (default #{@default_chunk}).

  Either way, no event younger than the floor
  (`KilnCMS.CMS.SiteSecurityLog.min_days/0`) is deleted: a cutoff inside it is
  moved back to it, with a warning. `prune_instance/1` has no floor; the
  instance log's window is the operator's own.

  Deletes in keyset-ordered chunks (by `id`, resuming after the last chunk's
  last id) so a large backlog is never one transaction and a chunk that cannot
  be deleted cannot spin the loop. Returns `{:ok, deleted_count}`. **Fails
  closed**: a lost grant or a failed delete raises.
  """
  @spec prune(keyword()) :: {:ok, non_neg_integer()}
  def prune(opts \\ []) do
    case cutoff(opts) do
      nil ->
        {:ok, 0}

      cutoff ->
        cutoff = site_cutoff(cutoff)
        org_ids = if org_id = opts[:org_id], do: [org_id], else: KilnCMS.Accounts.list_org_ids()
        chunk = Keyword.get(opts, :chunk_size, @default_chunk)
        {:ok, Enum.reduce(org_ids, 0, &(&2 + prune_org(&1, cutoff, chunk, nil, 0)))}
    end
  end

  defp cutoff(opts) do
    cond do
      at = opts[:older_than] ->
        at

      days = opts[:retention_days] ->
        if days > 0, do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

      true ->
        nil
    end
  end

  # The floor, as a backstop under whatever window or cutoff the caller passed.
  defp site_cutoff(cutoff) do
    floor =
      DateTime.add(
        DateTime.utc_now(),
        -KilnCMS.CMS.SiteSecurityLog.min_days() * 86_400,
        :second
      )

    if DateTime.after?(cutoff, floor) do
      require Logger

      Logger.warning(
        "security log prune: a cutoff inside the minimum retention " <>
          "(#{KilnCMS.CMS.SiteSecurityLog.min_days()} days) was moved back to it"
      )

      floor
    else
      cutoff
    end
  end

  @doc """
  The instance log's retention window, in days (#2541):
  `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS`, else
  #{KilnCMS.CMS.SiteSecurityLog.default_days()}. `0` means keep forever.
  The instance log has no site, so no site admin's setting decides it.
  """
  @spec instance_retention_days() :: non_neg_integer()
  def instance_retention_days do
    Application.get_env(
      :kiln_cms,
      :instance_security_log_retention_days,
      KilnCMS.CMS.SiteSecurityLog.default_days()
    )
  end

  @doc """
  Delete instance log events (#2541) past their window. Runs as `system/0`.
  Takes `:retention_days`, `:older_than` and `:chunk_size` as `prune/1`
  does, and fails closed the same way. Returns `{:ok, deleted_count}`.
  """
  @spec prune_instance(keyword()) :: {:ok, non_neg_integer()}
  def prune_instance(opts \\ []) do
    case cutoff(opts) do
      nil ->
        {:ok, 0}

      cutoff ->
        chunk = Keyword.get(opts, :chunk_size, @default_chunk)
        {:ok, prune_chunks(InstanceEvent, nil, cutoff, chunk, nil, 0)}
    end
  end

  defp prune_org(org_id, cutoff, chunk, after_id, deleted),
    do: prune_chunks(Event, org_id, cutoff, chunk, after_id, deleted)

  # `tenant` is nil for the instance log, which has none.
  defp prune_chunks(resource, tenant, cutoff, chunk, after_id, deleted) do
    page =
      resource
      |> Ash.Query.for_read(:older_than, %{cutoff: cutoff}, actor: system(), tenant: tenant)
      |> then(&if after_id, do: Ash.Query.filter(&1, id > ^after_id), else: &1)
      |> Ash.Query.sort([id: :asc], prepend?: true)
      |> Ash.Query.limit(chunk)
      |> Ash.Query.select([:id])
      |> Ash.read!(authorize_with: :error)

    case page do
      [] ->
        deleted

      page ->
        Ash.bulk_destroy!(page, :prune, %{},
          actor: system(),
          authorize_changeset_with: :error,
          tenant: tenant,
          strategy: :stream,
          return_errors?: true
        )

        prune_chunks(resource, tenant, cutoff, chunk, List.last(page).id, deleted + length(page))
    end
  end
end
