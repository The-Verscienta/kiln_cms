defmodule KilnCMS.Staging.Scrub do
  @moduledoc """
  Turns a production **clone** into a safe-to-share staging environment by
  removing personal data and outbound secrets. The one place that decides "this
  copy is safe to run somewhere less locked-down than production."

  It reuses the existing privacy work rather than re-deciding what counts as
  personal data: user accounts go through the GDPR-erasure `:anonymize` action
  (`docs/data-flows.md`), and the rest are whole-table purges / de-activations
  of the same data the retention jobs already treat as sensitive.

  Everything here is a purge or a de-activation — it never sends mail, fires a
  webhook, or contacts a subprocessor. See
  `KilnCMS.Staging.scrub!/1` for the guarded, operator-facing entry point and
  `docs/staging-environments.md` for the full flow.

  ## Which tables it handles

  `dispositions/0` names every table the scrub touches and what it does to
  it, derived from the same lists `run/1` works through. A test classifies
  every table in the schema against it (or against a reasoned keep-list), so a
  new table holding personal data cannot slip past the scrub unnoticed.

  ## Plugin tables

  A table an installed plugin's (or the overlay's) Ash domains own is scrubbed
  as the plugin declares in `c:Kiln.Plugin.staging_scrub/0`. That runs first,
  in one transaction: a constraint the checks could not foresee rolls every
  plugin table back, before any core table is touched. If a table is
  undeclared, or a declaration is unusable, `run/1` refuses before it changes
  anything: see `KilnCMS.Staging.PluginScrub`.

  ## Queued jobs

  `oban_jobs` is purged in every state, first and last. A cloned job is
  production's work: its args carry recipients, message bodies, form data and
  outbound URLs, and running it on the clone would mail, notify or call out on
  production's behalf. Cancelling is not enough (a cancelled row keeps its
  args), and the last pass catches whatever the scrub itself enqueued. The
  purge only helps if nothing executes jobs before it runs, which is why
  `mix kiln.staging.scrub` boots Oban inert and `KilnCMS.Staging.scrub!/1`
  refuses a node whose queues are live.

  One job is queued after the last purge, on purpose:
  `KilnCMS.Provenance.GenerateKeyWorker`, which gives the staging application a
  content-signing key of its own once it serves. It is queued on every run
  while provenance is on, whether or not this run removed a key: a run that
  stopped part-way has already removed production's. It carries no args, and
  does nothing where a key resolves. `KilnCMS.Provenance.GenerateMlDsaKeyWorker`
  is queued with it, for the ML-DSA-65 key (#3829).

  > This is destructive by design. It must only run against a throwaway clone,
  > never production — the guards live in `KilnCMS.Staging.scrub!/1`.
  """
  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Repo
  alias KilnCMS.Staging.PluginScrub

  @typedoc "What the scrub does to a table (see `dispositions/0`)."
  @type disposition ::
          :purged
          | :anonymized
          | :via_anonymization
          | :scrubbed
          | :deactivated
          | :paused

  @typedoc """
  What `run/1` did, by key. A plugin table's count is under
  `{:plugin, plugin_name, table}` (`t:KilnCMS.Staging.PluginScrub.key/0`).
  """
  @type summary :: %{
          optional(PluginScrub.key()) => non_neg_integer(),
          users_anonymized: non_neg_integer(),
          api_keys_purged: non_neg_integer(),
          tokens_purged: non_neg_integer(),
          webhooks_deactivated: non_neg_integer(),
          webhook_urls_replaced: non_neg_integer(),
          readback_targets_deactivated: non_neg_integer(),
          mail_settings_purged: non_neg_integer(),
          search_queries_purged: non_neg_integer(),
          missed_paths_purged: non_neg_integer(),
          billing_settings_purged: non_neg_integer(),
          billing_events_purged: non_neg_integer(),
          backup_runs_purged: non_neg_integer(),
          backup_schedules_disabled: non_neg_integer(),
          backup_destinations_purged: non_neg_integer(),
          security_events_purged: non_neg_integer(),
          instance_security_events_purged: non_neg_integer(),
          security_alert_dispatches_purged: non_neg_integer(),
          invitations_purged: non_neg_integer(),
          memberships_scrubbed: non_neg_integer(),
          tiers_deactivated: non_neg_integer(),
          newsletter_segment_memberships_purged: non_neg_integer(),
          newsletter_subscribers_purged: non_neg_integer(),
          form_files_purged: non_neg_integer(),
          form_submissions_purged: non_neg_integer(),
          form_notify_emails_cleared: non_neg_integer(),
          suppressed_recipients_purged: non_neg_integer(),
          site_suppressed_recipients_purged: non_neg_integer(),
          federation_deliveries_purged: non_neg_integer(),
          federation_followers_purged: non_neg_integer(),
          federation_sites_purged: non_neg_integer(),
          push_subscriptions_purged: non_neg_integer(),
          vapid_keys_purged: non_neg_integer(),
          social_accounts_deactivated: non_neg_integer(),
          automation_rules_disabled: non_neg_integer(),
          media_derivations_cleared: non_neg_integer(),
          comment_bodies_redacted: non_neg_integer(),
          task_notes_redacted: non_neg_integer(),
          content_consents_cleared: non_neg_integer(),
          storage_credentials_scrubbed: non_neg_integer(),
          site_storages_disabled: non_neg_integer(),
          provenance_key_removed: non_neg_integer(),
          provenance_signing_keys_removed: non_neg_integer(),
          webhook_deliveries_purged: non_neg_integer(),
          mail_relays_purged: non_neg_integer(),
          sso_providers_purged: non_neg_integer(),
          ai_providers_purged: non_neg_integer(),
          meilisearch_sites_purged: non_neg_integer(),
          challenge_settings_purged: non_neg_integer(),
          throttle_counters_purged: non_neg_integer(),
          crawler_sightings_purged: non_neg_integer(),
          idempotent_requests_purged: non_neg_integer(),
          backup_locks_purged: non_neg_integer(),
          backup_node_beats_purged: non_neg_integer(),
          backup_notices_purged: non_neg_integer(),
          backup_uploads_purged: non_neg_integer(),
          backup_operation_holds_purged: non_neg_integer(),
          upgrade_requests_purged: non_neg_integer(),
          upgrade_reports_purged: non_neg_integer(),
          updater_credentials_purged: non_neg_integer(),
          storage_markers_purged: non_neg_integer(),
          oban_jobs_purged: non_neg_integer(),
          admin_provisioned: String.t() | nil
        }

  # Payment credentials go FIRST of the core's tables, before anything else
  # touches billing rows (only plugin tables, which hold none, go earlier).
  # Nothing in this module contacts the provider today — GDPR erasure cancels
  # memberships locally only — but a clone that holds live API keys is one
  # careless change away from acting on a real payment account, so the keys are
  # removed before the rest of the scrub runs.
  @credentials_first {:billing_settings_purged, KilnCMS.Billing.Settings}

  # Then, for the same reason, the rest of what lets a clone act as production
  # on someone else's infrastructure: the keys to each site's own object
  # storage (#2973), where a clone could write or delete production's files,
  # and the content-signing keys (#2974, #3829), with which it signs as production.
  # Each has a `rewrite/1` clause below.
  @identities_next [
    {:storage_credentials_scrubbed, :scrubbed, KilnCMS.CMS.StorageProfile},
    {:site_storages_disabled, :deactivated, KilnCMS.CMS.SiteStorage},
    {:provenance_key_removed, :purged, KilnCMS.Provenance.Settings},
    {:provenance_signing_keys_removed, :purged, KilnCMS.Provenance.SigningKey}
  ]

  # Whole-table purges, in the order they run: a child before its parent, so
  # each count is the rows of that table rather than whatever a cascade took.
  #
  # They run at the repo level on purpose: they are system-level scrubs that
  # bypass policies (there is no acting user), and doing them as data-only
  # writes avoids per-row side effects. An Ash destroy would send a federation
  # `Undo`, record an audit or org-settings security event, or re-run a
  # webhook's SSRF/DNS validation; a scrub wants none of those.
  @purges [
    {:api_keys_purged, KilnCMS.Accounts.ApiKey},
    {:tokens_purged, KilnCMS.Accounts.Token},
    {:mail_settings_purged, KilnCMS.Mail.Settings},
    {:search_queries_purged, KilnCMS.Analytics.SearchQuery},
    # Recorded 404 paths (#472) are traffic data about the *production* site —
    # a staging clone has no business carrying them, and a path can be
    # incidentally identifying.
    {:missed_paths_purged, KilnCMS.CMS.MissedPath},
    # Recorded provider webhooks carry the full event payload — customer emails
    # and amounts — so they are personal data, not just diagnostics.
    {:billing_events_purged, KilnCMS.Billing.WebhookEvent},
    # Backup history (#2217) records where this instance's backups go
    # (rclone destinations, operator triggers, errors): a prod clone must not
    # carry it, and the staging host's own backups start a history of their own.
    {:backup_runs_purged, KilnCMS.Backups.Run},
    # Backup destinations (#2220) are deleted, not paused: their credentials
    # are production's (a clone would hold, and could test, the keys to
    # production's off-site copies), and their places are production's, where
    # a staging backup must never land or prune.
    {:backup_destinations_purged, KilnCMS.Backups.DestinationConfig},
    # The backup lock and node heartbeats (#2218) name production's nodes and
    # the step jobs this scrub deletes. An empty lock table is a free lock.
    {:backup_locks_purged, KilnCMS.Backups.Lock},
    {:backup_node_beats_purged, KilnCMS.Backups.NodeBeat},
    # Backup notices (#2487) name production's backup directories and
    # destinations, with their errors; the staging host's own backups report
    # their own.
    {:backup_notices_purged, KilnCMS.Backups.Notice},
    # Resumable uploads (#2223) are production's uploads to production's
    # destinations, which the purge above already took: a staging host must
    # never resume, nor abort, one of them.
    {:backup_uploads_purged, KilnCMS.Backups.Upload},
    # Backups held before an editor operation (#2228) are production's sets,
    # in production's directory, with the token of the `.keep` on each. A
    # clone must not hold one, and no sweep or Release there may remove one.
    # Deleted as rows, so no hold's own `.keep` removal runs; the jobs that
    # would do one go with `oban_jobs`.
    {:backup_operation_holds_purged, KilnCMS.Backups.OperationHold},
    # One-button upgrades (ADR 0121): production's open wish and what
    # production's updater reported. A clone has its own version and its own
    # updater, if any; an open request copied over would be claimed by it.
    {:upgrade_requests_purged, KilnCMS.Security.UpgradeRequest},
    {:upgrade_reports_purged, KilnCMS.Security.UpgradeReport},
    # Production's updater credentials: live secrets, as API keys are, and
    # production's updater must not be able to ask a clone anything.
    {:updater_credentials_purged, KilnCMS.Security.UpdaterCredential},
    # The security audit log (#2241) holds raw IPs, user agents and email
    # snapshots of the production sign-ins: personal data a clone must not carry.
    {:security_events_purged, KilnCMS.Security.Event},
    # And the instance log's (#2541): platform admins' addresses and IPs.
    {:instance_security_events_purged, KilnCMS.Security.InstanceEvent},
    # Pending security alerts (#2245) would mail and notify the production
    # admins' accounts from the clone, about production events.
    {:security_alert_dispatches_purged, KilnCMS.Security.AlertDispatch},
    # Pending site invitations (#2135) name production addresses, and each one's
    # link would set up an account on the clone for whoever holds the mail.
    {:invitations_purged, KilnCMS.Accounts.Invitation},
    # Newsletter subscribers (#2721) are readers' addresses and names, with
    # live confirm and unsubscribe tokens. Their segment memberships go first.
    {:newsletter_segment_memberships_purged, KilnCMS.Newsletter.SegmentMembership},
    {:newsletter_subscribers_purged, KilnCMS.Newsletter.Subscriber},
    # Files attached to form entries (part of #2263), before the entries they
    # belong to. The rows only: a clone given production's `S3_*` shares its
    # private bucket, so nothing here may delete a file. With no row left, the
    # clone's sweep has nothing to delete either.
    {:form_files_purged, KilnCMS.CMS.FormFile},
    # Form submissions are free-form visitor input: whatever a contact form
    # asked for, names and addresses included.
    {:form_submissions_purged, KilnCMS.CMS.FormSubmission},
    # Both suppression lists are recipients' addresses, nothing else.
    {:suppressed_recipients_purged, KilnCMS.Mail.SuppressedRecipient},
    {:site_suppressed_recipients_purged, KilnCMS.Mail.SiteSuppressedRecipient},
    # Federation: pending deliveries would post production's activities to
    # real inboxes, followers are remote people's actor and inbox URIs, and a
    # site's federation row holds the private key that signs as production's
    # actor.
    {:federation_deliveries_purged, KilnCMS.Federation.Delivery},
    {:federation_followers_purged, KilnCMS.Federation.Follower},
    {:federation_sites_purged, KilnCMS.Federation.SiteFederation},
    # Web Push: anonymization already deletes each account's subscriptions
    # (#2514); this is the backstop for any row it did not reach. The VAPID
    # keys are production's push identity.
    {:push_subscriptions_purged, KilnCMS.Accounts.PushSubscription},
    {:vapid_keys_purged, KilnCMS.CMS.SiteVapidKey},
    # The webhook delivery log keeps each payload, and a `form.submitted`
    # payload is the submission itself.
    {:webhook_deliveries_purged, KilnCMS.CMS.WebhookDelivery},
    # Per-site integrations hold production's secrets and point outward at
    # production's mail relay, identity provider, AI account and search index.
    # Deleting a row falls back to the staging host's own configuration, the
    # same way the mail settings purge above does.
    {:mail_relays_purged, KilnCMS.CMS.SiteMailRelay},
    {:sso_providers_purged, KilnCMS.CMS.SiteSsoProvider},
    {:ai_providers_purged, KilnCMS.CMS.SiteAiProvider},
    {:meilisearch_sites_purged, KilnCMS.CMS.SiteMeilisearch},
    # A site's own human-verification keys (#2505): production's account, whose
    # provider would refuse the staging host anyway.
    {:challenge_settings_purged, KilnCMS.CMS.SiteChallengeSettings},
    # Rate-limit counters and cached idempotent responses: keyed on hashed
    # client identifiers, and the cached bodies are production's responses.
    {:throttle_counters_purged, KilnCMS.Accounts.ThrottleCounter},
    # First sightings of crawler claims (#2852): keyed on hashed client
    # addresses, and production's traffic, not the clone's.
    {:crawler_sightings_purged, KilnCMS.Security.CrawlerSighting},
    # IndexNow (#2257): the key is production's identity with the search
    # engines, and a clone must not submit its own host's URLs under it, nor
    # send production's queue. Deleting the row turns IndexNow off.
    {:index_now_pending_purged, KilnCMS.CMS.IndexNowPending},
    {:index_now_settings_purged, KilnCMS.CMS.SiteIndexNow},
    {:idempotent_requests_purged, KilnCMS.Accounts.IdempotentRequest},
    # Which volume and bucket hold the media (#4021, #4024) are production's. A
    # clone with a directory of its own would refuse every upload over them.
    {:storage_markers_purged, KilnCMS.CMS.StorageMarker}
  ]

  # In-place rewrites: rows the clone keeps, with what reaches outward or names
  # a person switched off or cleared. Each key has a `rewrite/1` clause below.
  @rewrites [
    {:webhooks_deactivated, :deactivated, KilnCMS.CMS.WebhookEndpoint},
    # The same table again, so `dispositions/1` names this one: its URLs and
    # signing secrets are production's (#2794).
    {:webhook_urls_replaced, :scrubbed, KilnCMS.CMS.WebhookEndpoint},
    {:readback_targets_deactivated, :deactivated, KilnCMS.CMS.ReadbackTarget},
    {:backup_schedules_disabled, :paused, KilnCMS.Backups.Schedule},
    {:memberships_scrubbed, :scrubbed, KilnCMS.Billing.Membership},
    {:tiers_deactivated, :deactivated, KilnCMS.Billing.MembershipTier},
    {:form_notify_emails_cleared, :scrubbed, KilnCMS.CMS.Form},
    {:social_accounts_deactivated, :deactivated, KilnCMS.Social.Account},
    {:automation_rules_disabled, :deactivated, KilnCMS.Automation.Rule},
    {:media_derivations_cleared, :scrubbed, KilnCMS.CMS.MediaItem},
    {:comment_bodies_redacted, :scrubbed, KilnCMS.CMS.Comment},
    {:task_notes_redacted, :scrubbed, KilnCMS.CMS.Task},
    {:content_consents_cleared, :scrubbed, KilnCMS.CMS.Consent}
  ]

  # What a comment body or a task note reads on the clone (#2976). Stored data,
  # not interface text, so it is not translated.
  @redacted_text "[removed by the staging scrub]"

  # What a scrubbed storage profile's access key id reads (#2973). The column
  # is NOT NULL, and a tombstone says on the settings page why the profile
  # no longer connects.
  @scrubbed_access_key_id "scrubbed"

  # Tables the `:anonymize` action empties of the anonymized account's rows
  # (`KilnCMS.Accounts.Changes.AnonymizeUser`). Every account is anonymized,
  # so nothing personal survives in them.
  @via_anonymization [
    KilnCMS.Accounts.UserIdentity,
    KilnCMS.Accounts.Passkey,
    KilnCMS.Notifications.Notification
  ]

  @doc """
  Scrub the database the repo is currently connected to. Returns a summary map
  of what was removed.

  ## Options

    * `:admin_email` / `:admin_password` — provision one usable staging admin
      after anonymizing every real account. Both must be present or no admin is
      seeded (and you won't be able to sign in to staging).
    * `:plugins` / `:ash_domains` — the plugins and domains whose tables are
      checked and scrubbed (`KilnCMS.Staging.PluginScrub.plan!/1`). Default to
      the installed plugins and `config :kiln_cms, :ash_domains`.

  Raises, having changed nothing, when a plugin's or the overlay's table has
  no usable `c:Kiln.Plugin.staging_scrub/0` entry.

  Callers are responsible for the safety guards; use `KilnCMS.Staging.scrub!/1`
  unless you have already confirmed the target.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    # Every declaration is checked before the first row changes: a refusal
    # half-way would leave a clone neither production's nor scrubbed.
    plugin_steps = PluginScrub.plan!(Keyword.take(opts, [:plugins, :ash_domains]))

    # A release's `eval` starts no applications, and the vault's derived-key
    # cache is an ETS table `:plug_crypto` owns.
    {:ok, _} = Application.ensure_all_started(:plug_crypto)

    # The plugin tables go next, all or nothing. The checks above cannot see
    # every constraint (a CHECK, an expression index, a trigger), and one that
    # fails here rolls the plugin tables back with nothing else changed yet.
    # They also go before the core's purges and anonymization, so a plugin
    # row that references a core row the scrub empties is gone first.
    {:ok, plugin_counts} = Repo.transaction(fn -> PluginScrub.execute(plugin_steps) end)

    {credentials_key, credentials} = @credentials_first
    {credentials_purged, _} = Repo.delete_all(credentials)

    identities = Map.new(@identities_next, fn {key, _kind, _resource} -> {key, rewrite(key)} end)

    # Queued jobs go before anything else in the core runs, so none of
    # production's work is left to pick up while the scrub is under way.
    jobs_purged_first = purge_oban_jobs()

    users_anonymized = anonymize_users()

    purged = Map.new(@purges, fn {key, resource} -> {key, delete_all(resource)} end)
    rewritten = Map.new(@rewrites, fn {key, _kind, _resource} -> {key, rewrite(key)} end)

    admin_provisioned = maybe_provision_admin(opts[:admin_email], opts[:admin_password])

    # And last, for any job the scrub itself set off: anonymization runs each
    # account's erasure changes, and a job one of them queues (none does
    # today) would carry that account as production had it.
    jobs_purged_last = purge_oban_jobs()

    # After that last purge, or it would take this job too: staging generates
    # its own signing keys, under its own SECRET_KEY_BASE, once it serves. Not
    # only when this run removed a key: an earlier run may have removed it and
    # stopped before it got here. The worker does nothing if a key resolves.
    if identities.provenance_key_removed > 0 or KilnCMS.Provenance.enabled?(),
      do: enqueue_key_generation()

    plugin_counts
    |> Map.merge(identities)
    |> Map.merge(purged)
    |> Map.merge(rewritten)
    |> Map.merge(%{
      credentials_key => credentials_purged,
      oban_jobs_purged: jobs_purged_first + jobs_purged_last,
      users_anonymized: users_anonymized,
      admin_provisioned: admin_provisioned
    })
  end

  @doc """
  Every table the scrub handles, mapped to what it does there and the summary
  key that counts it: the core's tables (`core_dispositions/0`) and each
  plugin table a plugin purges (`:purged`) or rewrites (`:scrubbed`).

  Derived from the lists `run/1` works through, so the two cannot disagree.
  `test/kiln_cms/staging/scrub_coverage_test.exs` checks it against every table
  in the schema. Takes `run/1`'s `:plugins` and `:ash_domains`, and raises on
  a declaration `run/1` would refuse.
  """
  @spec dispositions(keyword()) :: %{
          String.t() => {disposition(), atom() | PluginScrub.key()}
        }
  def dispositions(opts \\ []) do
    {plugins, ash_domains} = plugin_opts(opts)

    plugin_tables =
      for step <- PluginScrub.steps!(plugins, ash_domains),
          kind = plugin_disposition(step.action),
          {:plugin, _name, table} = key = PluginScrub.key(step),
          into: %{},
          do: {table, {kind, key}}

    Map.merge(core_dispositions(), plugin_tables)
  end

  defp plugin_disposition(:purge), do: :purged
  defp plugin_disposition({:rewrite, _set}), do: :scrubbed
  defp plugin_disposition({:keep, _reason}), do: nil

  @doc """
  The plugin tables a scrubbed clone keeps, mapped to the reason: the
  `{:keep, Resource, reason}` entries, and content tables kept without one.
  Takes `run/1`'s `:plugins` and `:ash_domains`.
  """
  @spec plugin_kept(keyword()) :: %{String.t() => String.t()}
  def plugin_kept(opts \\ []) do
    {plugins, ash_domains} = plugin_opts(opts)
    PluginScrub.kept(plugins, ash_domains)
  end

  defp plugin_opts(opts) do
    {Keyword.get_lazy(opts, :plugins, &Kiln.Plugins.all/0),
     Keyword.get_lazy(opts, :ash_domains, fn ->
       Application.get_env(:kiln_cms, :ash_domains, [])
     end)}
  end

  @doc """
  Every count `run/1` returns, by its summary key: the key of each
  `dispositions/1` entry, and those of a table the scrub rewrites in more than
  one way, of which `dispositions/1` names one. Takes the same options.
  """
  @spec summary_keys(keyword()) :: MapSet.t(atom() | PluginScrub.key())
  def summary_keys(opts \\ []) do
    rewrites = MapSet.new(@identities_next ++ @rewrites, fn {key, _kind, _resource} -> key end)

    opts
    |> dispositions()
    |> Map.values()
    |> MapSet.new(fn {_kind, key} -> key end)
    |> MapSet.union(rewrites)
  end

  @doc "The core's own tables, as `dispositions/1` maps them."
  @spec core_dispositions() :: %{String.t() => {disposition(), atom()}}
  def core_dispositions do
    purges =
      Map.new([@credentials_first | @purges], fn {key, resource} ->
        {table(resource), {:purged, key}}
      end)

    rewrites =
      Map.new(@identities_next ++ @rewrites, fn {key, kind, resource} ->
        {table(resource), {kind, key}}
      end)

    anonymized =
      Map.new(@via_anonymization, &{table(&1), {:via_anonymization, :users_anonymized}})

    purges
    |> Map.merge(rewrites)
    |> Map.merge(anonymized)
    |> Map.put(table(User), {:anonymized, :users_anonymized})
    |> Map.put(Oban.Job.__schema__(:source), {:purged, :oban_jobs_purged})
  end

  # Whether the row was replaced: false when an earlier run did it.
  defp replace_webhook_url(%{id: id, url: legacy, encrypted: encrypted}) do
    address = "https://webhook-#{Ecto.UUID.load!(id)}.invalid/"

    if is_nil(legacy) and is_binary(encrypted) and Vault.decrypt(encrypted) == {:ok, address} do
      false
    else
      {1, _} =
        Repo.update_all(
          from(e in "webhook_endpoints", where: e.id == ^id),
          [
            set: [
              url: nil,
              url_encrypted: Vault.encrypt(address),
              secret_encrypted: KilnCMS.CMS.WebhookEndpoint.generate_encrypted_secret()
            ]
          ],
          log: false
        )

      true
    end
  end

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)

  defp delete_all(resource) do
    {count, _} = Repo.delete_all(resource)
    count
  end

  # Every state, not only the pending ones: a completed or cancelled job keeps
  # its args (recipients, bodies, form data) until the Pruner deletes the row a
  # week later. Repo-level, because the release path runs with no Oban at all.
  defp purge_oban_jobs do
    prefix = :kiln_cms |> Application.get_env(Oban, []) |> Keyword.get(:prefix, "public")
    {count, _} = Repo.delete_all(Oban.Job, prefix: prefix)
    count
  end

  defp rewrite(:webhooks_deactivated) do
    {count, _} =
      Repo.update_all(
        from(e in KilnCMS.CMS.WebhookEndpoint, where: e.active == true),
        set: [active: false, auto_disabled_at: DateTime.utc_now()]
      )

    count
  end

  # Every endpoint, the inactive ones too (#2794): its URL is production's
  # receiver, and for an incoming webhook the credential to post there; its
  # signing secret lets whoever holds it sign as production. The address is
  # under `.invalid` (RFC 2606), which never resolves.
  #
  # Repo-level, so nothing is recorded or checked against DNS. Both values are
  # encrypted under the SECRET_KEY_BASE the scrub runs with. A row that already
  # has its address was done by an earlier run; one that does not decrypt here
  # is done again.
  defp rewrite(:webhook_urls_replaced) do
    {:ok, count} =
      Repo.transaction(fn ->
        from(e in "webhook_endpoints",
          lock: "FOR UPDATE",
          select: %{id: e.id, url: e.url, encrypted: e.url_encrypted}
        )
        |> Repo.all(log: false)
        |> Enum.count(&replace_webhook_url/1)
      end)

    count
  end

  # Read-back targets (#3951) name production's own pages: a clone must not
  # fetch them, nor judge them by the clone's content.
  defp rewrite(:readback_targets_deactivated) do
    {count, _} =
      Repo.update_all(
        from(t in KilnCMS.CMS.ReadbackTarget, where: t.active == true),
        set: [active: false]
      )

    count
  end

  # In-app backup schedules (part of #2219) are paused, not deleted: a clone
  # must not run production's schedule against the staging host's backup
  # directory, but whoever runs staging can see them and resume one.
  #
  # Every schedule's ping URL (#2229) is cleared too, paused or not, with
  # what it last did: a clone resumed on staging must not ping production's
  # dead-man's-switch check, which would say production backed up when it
  # didn't. The count is the paused schedules', as before.
  defp rewrite(:backup_schedules_disabled) do
    {count, _} =
      Repo.update_all(
        from(s in KilnCMS.Backups.Schedule, where: s.enabled == true),
        set: [enabled: false]
      )

    {_cleared, _} =
      Repo.update_all(
        from(s in KilnCMS.Backups.Schedule, where: not is_nil(s.ping_url)),
        set: [ping_url: nil, last_ping_at: nil, last_ping_kind: nil, last_ping_error: nil]
      )

    count
  end

  # Memberships are SCRUBBED, not deleted: `billing_membership_events`
  # references them, and the entitlement trail should stay referentially intact
  # (the same audit-retention decision #219 made for content history). What
  # must go is the live external reference — a clone holding real provider
  # subscription ids is exactly what this module exists to prevent. Belt to the
  # per-user cascade in `AnonymizeUser`, which has already run; this catches
  # any row whose owner was already a tombstone, a comped one (no provider id)
  # included.
  #
  # The note, which staff wrote, goes from every row. Two updates, so that a
  # note alone never cancels a membership; no row is counted twice, since the
  # first clears the note of each row it takes.
  defp rewrite(:memberships_scrubbed) do
    erased = from(u in User, where: not is_nil(u.anonymized_at), select: u.id)

    {canceled, _} =
      Repo.update_all(
        from(m in KilnCMS.Billing.Membership,
          where:
            not is_nil(m.provider_customer_id) or not is_nil(m.provider_subscription_id) or
              (m.status != :canceled and m.user_id in subquery(erased))
        ),
        set: [
          provider_customer_id: nil,
          provider_subscription_id: nil,
          status: :canceled,
          note: nil
        ]
      )

    {notes_cleared, _} =
      Repo.update_all(
        from(m in KilnCMS.Billing.Membership, where: not is_nil(m.note)),
        set: [note: nil]
      )

    canceled + notes_cleared
  end

  # Tiers are DEACTIVATED rather than deleted (the `WebhookEndpoint` posture):
  # the catalogue shape keeps staging useful, while the price pointers that
  # could bill a real account are severed.
  #
  # The pointer is replaced with a per-row tombstone rather than nulled:
  # `provider_price_id` is NOT NULL and carries a unique index per org, so nil
  # violates the constraint and a shared placeholder collides between tiers.
  defp rewrite(:tiers_deactivated) do
    {count, _} =
      Repo.update_all(
        from(t in KilnCMS.Billing.MembershipTier,
          where: t.active == true,
          update: [set: [active: false, provider_price_id: fragment("'scrubbed_' || ?", t.id)]]
        ),
        []
      )

    count
  end

  # Forms stay (they are site content), but the address each submission is
  # mailed to is a production person's inbox.
  defp rewrite(:form_notify_emails_cleared) do
    {count, _} =
      Repo.update_all(
        from(f in KilnCMS.CMS.Form, where: not is_nil(f.notify_email)),
        set: [notify_email: nil]
      )

    count
  end

  # Social accounts are switched off and lose their credential rather than
  # being deleted: a delete cascades to the post history, which is content.
  defp rewrite(:social_accounts_deactivated) do
    {count, _} =
      Repo.update_all(
        from(a in KilnCMS.Social.Account,
          where: a.enabled == true or not is_nil(a.credential_encrypted)
        ),
        set: [enabled: false, credential_encrypted: nil]
      )

    count
  end

  # Automation rules are disabled, and a `send_email` rule loses its `"to"`:
  # the rule is useful to see on staging, its recipient is a production inbox.
  defp rewrite(:automation_rules_disabled) do
    {count, _} =
      Repo.update_all(
        from(r in KilnCMS.Automation.Rule,
          where:
            r.enabled == true or
              fragment("(? = 'send_email' AND jsonb_exists(?, 'to'))", r.action, r.config),
          update: [
            set: [
              enabled: false,
              config:
                fragment(
                  "CASE WHEN ? = 'send_email' THEN ? - 'to' ELSE ? END",
                  r.action,
                  r.config,
                  r.config
                )
            ]
          ]
        ),
        []
      )

    count
  end

  # Media files stay, but a poster or variants production still owes one of
  # them (#3295) is production's work, like a queued job: the clone's hourly
  # sweep would fetch each original and derive it again. Trashed rows too.
  #
  # A held upload (#3990) also loses its file's name. Its file is the operator
  # store's private copy, which a clone given production's `S3_*` shares: the
  # clone's sweep would strip and move it, and its reaper or trash delete it.
  # With no key neither touches storage, and the reaper drops the row.
  defp rewrite(:media_derivations_cleared) do
    {count, _} =
      Repo.update_all(
        from(m in KilnCMS.CMS.MediaItem,
          where:
            not is_nil(m.derive_pending_since) or not is_nil(m.derive_attempted_at) or
              m.derive_attempts != 0 or (m.quarantined and not is_nil(m.storage_key)),
          update: [
            set: [
              derive_pending_since: nil,
              derive_attempted_at: nil,
              derive_attempts: 0,
              storage_key:
                fragment("CASE WHEN ? THEN NULL ELSE ? END", m.quarantined, m.storage_key)
            ]
          ]
        ),
        []
      )

    count
  end

  # Staff free text (#2976) can name anyone, and anonymizing its author does
  # not reach into it. The rows stay, so a thread keeps its replies and its
  # resolved state, and a task its assignee and due date. What automation wrote
  # goes too: it is rendered from staff text. `updated_at` is left alone, here
  # and below: a scrub is not an edit.
  defp rewrite(:comment_bodies_redacted) do
    {count, _} =
      Repo.update_all(
        from(c in KilnCMS.CMS.Comment, where: c.body != ^@redacted_text),
        set: [body: @redacted_text]
      )

    count
  end

  # A task with no note keeps none (`NULL != '…'` is not true, so SQL skips it).
  defp rewrite(:task_notes_redacted) do
    {count, _} =
      Repo.update_all(
        from(t in KilnCMS.CMS.Task, where: t.note != ^@redacted_text),
        set: [note: @redacted_text]
      )

    count
  end

  # A consent keeps its row, kind, date and `reference`: the publish gate
  # (`KilnCMS.CMS.Validations.RequiredConsent`) looks for a consent of each
  # required kind, so content cleared on production stays publishable here.
  # Who granted it, and the note, are cleared.
  defp rewrite(:content_consents_cleared) do
    {count, _} =
      Repo.update_all(
        from(c in KilnCMS.CMS.Consent,
          where: not is_nil(c.grantor) or not is_nil(c.note)
        ),
        set: [grantor: nil, note: nil]
      )

    count
  end

  # A site's own object storage (#2973) keeps its profiles, minus what reaches
  # the bucket: the access key id becomes a tombstone and the encrypted secret
  # an empty value, which decrypts under no `SECRET_KEY_BASE`. Every operation
  # on a file in that bucket (a delete, a variant, a purge of the trash) then
  # refuses with `:credentials_unreadable` before it connects, so a clone
  # started with production's key base still cannot write to or delete from
  # production's bucket.
  #
  # Not deleted: the files already uploaded are served from the profile's
  # public base URL, which every media row stores and the site's CSP allows
  # from these rows (`KilnCMS.Storage.SiteProfiles.csp_origins/1`). Without
  # them a page would keep the image URL and the browser would refuse to load
  # it. The private bucket's files (gated documents) need the credentials and
  # stop downloading until the site configures storage of its own.
  defp rewrite(:storage_credentials_scrubbed) do
    {count, _} =
      Repo.update_all(
        from(p in KilnCMS.CMS.StorageProfile,
          where:
            p.access_key_id != ^@scrubbed_access_key_id or
              p.secret_access_key_encrypted != ^<<>>
        ),
        set: [access_key_id: @scrubbed_access_key_id, secret_access_key_encrypted: <<>>]
      )

    count
  end

  # And the switch that sends a site's new uploads to its own store is turned
  # off, so they go to the staging host's operator storage (the Local adapter
  # unless staging sets `S3_*`) until someone gives staging a bucket of its
  # own. Switched back on as it is, the scrubbed profile refuses the upload
  # rather than falling back (`KilnCMS.Storage.SiteProfiles`).
  defp rewrite(:site_storages_disabled) do
    {count, _} =
      Repo.update_all(
        from(s in KilnCMS.CMS.SiteStorage, where: s.enabled == true),
        set: [enabled: false]
      )

    count
  end

  # The content-signing key (#2974) is production's identity: a clone holding
  # it signs versions, anchors and manifests that verify as production's. The
  # row is deleted, and the clone gets a key of its own from
  # `KilnCMS.Provenance.GenerateKeyWorker`, queued at the end of `run/1`. Not
  # generated here: a key is sealed under the `SECRET_KEY_BASE` of the process
  # that generates it, and the scrub may run with production's, which the
  # staging application must not have, so staging could never read it.
  #
  # Everything production signed then verifies as `:unknown` / `:unverifiable`
  # on the clone, which is the truth: the clone cannot vouch for it.
  defp rewrite(:provenance_key_removed) do
    # The signer caches the decrypted key for the life of the VM (node-local).
    # Forgotten before, so nothing on this node signs with production's key
    # while the row goes, and after, so a signature made in between can't put
    # it back. Other nodes of a running cluster keep their cache until they
    # restart: a live scrub (`allow_live?`) needs every node restarted.
    KilnCMS.Provenance.forget_stored_key()
    {count, _} = Repo.delete_all(KilnCMS.Provenance.Settings)
    KilnCMS.Provenance.forget_stored_key()
    count
  end

  # The ML-DSA-65 keys (#3829), for the same reason: retired ones too, whose
  # public halves the clone would otherwise publish as its own. Nothing caches
  # these. `KilnCMS.Provenance.GenerateMlDsaKeyWorker` generates staging's own.
  defp rewrite(:provenance_signing_keys_removed) do
    {count, _} = Repo.delete_all(KilnCMS.Provenance.SigningKey)
    count
  end

  # Straight into the table, as the release path runs with no Oban at all;
  # the staging application's own Oban runs it once it serves.
  defp enqueue_key_generation do
    prefix = :kiln_cms |> Application.get_env(Oban, []) |> Keyword.get(:prefix, "public")

    for worker <- [
          KilnCMS.Provenance.GenerateKeyWorker,
          KilnCMS.Provenance.GenerateMlDsaKeyWorker
        ],
        do: %{} |> worker.new() |> Repo.insert!(prefix: prefix)

    :ok
  end

  # Anonymize every account that isn't already scrubbed, via the real GDPR
  # erasure action (scrambles credentials, revokes tokens, nulls audit actors —
  # `KilnCMS.Accounts.Changes.AnonymizeUser`). Runs as a system job (no actor),
  # so it bypasses the admin-only policy that guards the action at runtime.
  defp anonymize_users do
    # authorize?: false — operator scrub of a clone must see every account; no system User grant
    Accounts.list_users!(authorize?: false)
    |> Enum.reject(& &1.anonymized_at)
    # The one caller `NotLastAdmin` is written to exempt: a scrubbed clone must
    # hold no real operator's credentials, so erasing the last admin is the point.
    |> Enum.map(
      # authorize?: false — erasure is admin-only; a system grant would be a standing right to erase
      &Accounts.anonymize_user!(&1,
        authorize?: false,
        context: KilnCMS.Accounts.Validations.NotLastAdmin.exempt()
      )
    )
    |> length()
  end

  # Seed one pre-confirmed admin so the scrubbed environment is usable. Safe to
  # do as a plain `Ash.Seed` (mirroring priv/repo/seeds.exs): it runs *after*
  # anonymization, so every real email is already a tombstone and this address
  # is guaranteed free.
  defp maybe_provision_admin(email, password)
       when is_binary(email) and is_binary(password) and email != "" and password != "" do
    Ash.Seed.seed!(User, %{
      email: email,
      name: "Staging Admin",
      hashed_password: Bcrypt.hash_pwd_salt(password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    email
  end

  defp maybe_provision_admin(_email, _password), do: nil
end
