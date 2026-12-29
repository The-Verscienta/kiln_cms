defmodule KilnCMS.Security.InstanceEvent do
  @moduledoc """
  One entry of the **instance** security log (#2541): an event about the
  installation as a whole rather than one site, such as a platform admin
  canceling a backup or downloading one of its files.

  The per-site log (`KilnCMS.Security.Event`) is readable by each site's
  admins. An instance-wide event written there would have to pick a site (it
  used to be the default one), whose admins, who need not be platform admins,
  would then see a platform admin's email address and the instance's backup
  stamps. This log is readable by **platform admins only**.

  ## A table of its own, with no tenant

  Like `KilnCMS.Backups.Run`, there is no `multitenancy` block and the read
  gate is `KilnCMS.Accounts.Checks.PlatformAdmin`, never `OrgAdmin` (which
  resolves a tenant-less subject to the default org). A nullable `org_id` on
  `security_events` was rejected: Ash's attribute multitenancy cannot express
  "no tenant", so every site read would have to be audited never to reach those
  rows, and the site log's foreign key rules out a sentinel org. Here no site
  read can reach an instance row: they are different tables.

  ## Shape

  The site log's columns without `org_id`: `type` (one of `types/0`, or a
  `KilnCMS.Types.UnknownAtom` for a type a newer release recorded),
  `actor_id` / `actor_label`, `target_type` / `target_id`, `ip`,
  `user_agent`, and a typed `metadata` allowlist per type
  (`metadata_keys/1`), applied by `KilnCMS.Security.Changes.SanitizeMetadata`.

  Append-only: a `record` create and reads, plus the `:security` system actor's
  `anonymize_actor` (erasure) and `prune` (retention,
  `KilnCMS.Security.instance_retention_days/0`). No person, a platform admin
  included, can create, update or destroy an event. Two instance events
  raise a security alert, both no person's act:
  `backup_destination_host_key_mismatch`, an SFTP server presenting a key
  other than the one trusted, which may be an interception (#2222, ADR
  0079), whose alert is the platform kind `backup_host_key_changed`
  (`KilnCMS.Backups.Destination.Sftp.HostKeyAlert`); and
  `sign_in_velocity_exceeded`, failed password sign-ins on many different
  addresses across the installation in one window, whose alert is the
  platform kind `sign_in_velocity` (`KilnCMS.Security.SignInVelocityAlert`).

  Not an API surface: absent from JSON:API, GraphQL and MCP.
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @types [
    # A platform admin stopped a running in-app backup (#2218).
    :backup_canceled,
    # A platform admin created, changed or deleted an in-app backup schedule
    # (part of #2219). The target is the schedule; the keep fields are
    # recorded before part 3 makes them editable, so the keys stay put.
    :backup_schedule_created,
    :backup_schedule_changed,
    :backup_schedule_deleted,
    # A platform admin added, changed, deleted or tested a backup destination
    # (#2220). The target is the destination. Never a setting's value or a
    # secret: a change names the fields that changed and whether secrets were
    # given (`KilnCMS.Backups.DestinationConfig.Audit`).
    :backup_destination_created,
    :backup_destination_changed,
    :backup_destination_deleted,
    :backup_destination_tested,
    # A platform admin let retention on a destination delete another backup
    # directory's backups there, or stopped it (`:adopt_directories`).
    :backup_destination_adoptions_changed,
    # A platform admin trusted an SFTP destination's host key (#2222): its
    # type and fingerprint, the one it replaced, and whether a scan showed it
    # or the admin typed the fingerprint they expected.
    :backup_destination_host_key_trusted,
    # An SFTP server offered a host key other than the trusted one (#2222).
    # No actor: the server's act. Written at most once per destination per
    # hour, and raises the platform alert `backup_host_key_changed`.
    :backup_destination_host_key_mismatch,
    # A platform admin downloaded one local file of a backup (part of #2225):
    # recorded before any byte is sent. The target is the run.
    :backup_downloaded,
    # A rescan for backup sets that aren't in history (#3838), asked for by a
    # platform admin or on the server (no actor, `via: "release"`). One per
    # rescan, with counts only. No target.
    :backup_rescanned,
    # A platform admin released a pre-operation backup hold whose operation
    # failed (#2228): the set ages normally from then on. The target is the
    # hold.
    :backup_hold_released,
    # A platform admin saved the platform's security alert settings (#2245):
    # which platform alert kinds are off (`KilnCMS.Security.PlatformAlertSettings`).
    :platform_alerts_changed,
    # A platform admin signed everyone out on every site (#2491): every
    # session, app token, remember-me cookie and held two-factor sign-in.
    :all_sessions_revoked_everywhere,
    # A platform admin approved an account a database restore held
    # (`KilnCMS.Accounts.RestoreHold`). The target is the account.
    :restore_hold_approved,
    # A standing platform admin reset a person's two-step sign-in (#2536),
    # beside the same event in the site's log, or the operator did on the
    # server (#3844, no actor, `via: "release"`). The target is the account.
    :second_factor_reset,
    # Failed password sign-ins on many different submitted addresses, not
    # since resolved, or many failures in all, across the installation in
    # one window (`KilnCMS.Accounts.SignInVelocity`). No actor and no
    # address. At most once per window across the cluster; raises the
    # platform alert `sign_in_velocity`.
    :sign_in_velocity_exceeded,
    # A platform admin downloaded this log as CSV (#4042). A site log's
    # download is an event of the same name in that site's log.
    :security_log_exported,
    # One-button upgrades (ADR 0121). A platform admin asked for an upgrade
    # to a version, or withdrew the request; the target is the request
    # (`KilnCMS.Security.UpgradeRequest`).
    :upgrade_requested,
    :upgrade_request_cancelled,
    # The updater claimed the request, or a terminal report of its closed
    # it. No actor: the updater is not a person. Its credential is named.
    :upgrade_request_claimed,
    :upgrade_request_closed,
    # A request's time ran out. No actor.
    :upgrade_request_expired,
    # The updater reported what it did or refused. No actor; the target is
    # the report (`KilnCMS.Security.UpgradeReport`).
    :upgrade_report_received,
    # The updater's credential (`KilnCMS.Security.UpdaterCredential`): a
    # platform admin minted one or revoked one; the target is the credential.
    :updater_credential_minted,
    :updater_credential_revoked,
    # A live credential was presented from outside its own networks
    # (`KilnCMS.Security.UpdaterAuth`). No actor. At most once per credential
    # per alert window on each node.
    :updater_credential_network_refused,
    # A platform admin, or the operator on the server (no actor, `via:
    # "release"`), replaced the stored ML-DSA-65 provenance key, or deleted a
    # retired one that no secret opens (#3829). The target is the new key's
    # row, or the deleted one (`KilnCMS.Provenance.SigningKey`).
    :provenance_key_rotated,
    :provenance_key_forgotten,
    # The operator on the server had the stored RSA provenance key accepted, by
    # its id. No actor. The target is its row (`KilnCMS.Provenance.Settings`).
    :provenance_key_trusted
  ]

  @metadata_keys %{
    # `resume`: true when it was a resume canceled before it started (#2816).
    # `resend`: true when it was a re-send to the destinations a backup
    # missed (#2949).
    backup_canceled: ~w(stamp step resume resend),
    backup_schedule_created:
      ~w(components interval time_of_day time_zone starts_on enabled keep_count keep_days),
    backup_schedule_changed:
      ~w(changed components interval enabled keep_count_before keep_count_after keep_days_before keep_days_after),
    backup_schedule_deleted: ~w(components interval enabled keep_count keep_days),
    backup_destination_created: ~w(name kind enabled prune secrets_changed),
    backup_destination_changed: ~w(changed name kind enabled prune secrets_changed),
    backup_destination_deleted: ~w(name kind enabled),
    # `node`: the node the Test ran on (a Local destination is that node's disk).
    # `fingerprint`: the host key a passing SFTP Test verified (#3768).
    backup_destination_tested: ~w(name kind ok node fingerprint),
    # `adopted` / `removed`: backup-directory ids, comma-joined, or "none".
    backup_destination_adoptions_changed: ~w(name kind adopted removed),
    backup_destination_host_key_trusted:
      ~w(name kind algorithm fingerprint previous_fingerprint how),
    backup_destination_host_key_mismatch: ~w(name kind offered_fingerprint trusted_fingerprint),
    # `file`: the file's name; `node`: the node that served it (a backup
    # directory may be one node's disk).
    backup_downloaded: ~w(stamp file kind bytes node),
    # `outcome`: "ok", "partial" (the local import or a destination failed) or
    # "failed" (nothing was recorded). The rest are counts: destinations asked
    # and failed, local sets imported, and found sets recorded, already in
    # history, and found but not recorded (incomplete, or copies that differ).
    backup_rescanned:
      ~w(outcome destinations destinations_failed imported registered known not_recorded via),
    # `operation`: `empty_trash` or `delete_form`.
    backup_hold_released: ~w(stamp operation),
    # `disabled_kinds`: the platform kinds off after the save, comma-joined,
    # or "none".
    platform_alerts_changed: ~w(disabled_kinds),
    # `count`: the sessions and app tokens signed out; `except_self`: whether
    # the admin kept their own browser.
    all_sessions_revoked_everywhere: ~w(count except_self),
    # `held_since`: when the restore held the account (ISO 8601, UTC).
    restore_hold_approved: ~w(held_since),
    # How many of each factor the reset removed, as in the site's log, and
    # `via: "release"` when it was done on the server (#3844).
    second_factor_reset: ~w(totp recovery_codes passkeys via),
    # `failures`: credential failures in the window so far; `distinct`:
    # submitted addresses with an unresolved failure (absent when the
    # failure count alone crossed); `window_minutes`; `challenge`:
    # "enforced", "api_exempt" or "no_provider" (`SignInVelocityAlert`);
    # `installation_challenge`: whether browser sign-ins are now challenged
    # installation-wide.
    sign_in_velocity_exceeded:
      ~w(failures distinct window_minutes challenge installation_challenge),
    # As in a site's log (`KilnCMS.Security.Event`).
    security_log_exported: ~w(format type rows outcome),
    upgrade_requested: ~w(target_version),
    upgrade_request_cancelled: ~w(target_version),
    # `claim_id`: the id the updater sent; `credential_id`: its credential.
    upgrade_request_claimed: ~w(target_version claim_id credential_id),
    # `outcome`: the closing report's; `credential_id`: the reporting
    # credential; `was`: `pending` or `claimed`.
    upgrade_request_closed: ~w(target_version outcome credential_id was),
    upgrade_request_expired: ~w(target_version was reason),
    # `closed_request`: whether the report closed the request it names.
    upgrade_report_received:
      ~w(outcome reason from_version to_version trigger request_id credential_id closed_request),
    # `cidrs`: how many networks the credential is bound to, never which.
    updater_credential_minted: ~w(name cidrs),
    updater_credential_revoked: ~w(name),
    updater_credential_network_refused: ~w(name),
    # Key ids, which are public.
    provenance_key_rotated: ~w(old_key_id new_key_id via),
    provenance_key_forgotten: ~w(key_id via),
    provenance_key_trusted: ~w(key_id via)
  }

  # Alerts: `backup_destination_host_key_mismatch` and
  # `sign_in_velocity_exceeded` raise one, claimed by `Sftp.HostKeyAlert` and
  # `SignInVelocityAlert` in the event's transaction, naming no event (the
  # alert's delivery reads the site log, not this one).

  @doc "Every instance event type."
  @spec types() :: [atom()]
  def types, do: @types

  @doc "The metadata keys `type` may carry (strings). None for an unknown type."
  @spec metadata_keys(atom() | KilnCMS.Types.UnknownAtom.t() | nil) :: [String.t()]
  def metadata_keys(type), do: Map.get(@metadata_keys, type, [])

  @doc false
  def max_metadata_keys, do: KilnCMS.Security.Event.max_metadata_keys()
  @doc false
  def max_metadata_value, do: KilnCMS.Security.Event.max_metadata_value()

  @default_org KilnCMS.Accounts.Organization.default_id()
  @columns "id, type, actor_id, actor_label, target_type, target_id, ip, user_agent, metadata, inserted_at"

  postgres do
    table "instance_security_events"
    repo KilnCMS.Repo

    # The `backup_canceled` events recorded before this log existed sat in the
    # default site's log, where that site's admins could read them (#2541).
    # Moved, not copied or deleted: the audit trail survives, and only platform
    # admins can read it. The down migration moves them back (the default org
    # has a fixed id) before the table is dropped; with no default org the
    # foreign key fails the rollback rather than dropping the rows.
    custom_statements do
      statement :move_backup_canceled do
        up "WITH moved AS (DELETE FROM security_events WHERE type = 'backup_canceled' " <>
             "RETURNING #{@columns}) " <>
             "INSERT INTO instance_security_events (#{@columns}) SELECT #{@columns} FROM moved"

        down "WITH moved AS (DELETE FROM instance_security_events WHERE type = 'backup_canceled' " <>
               "RETURNING #{@columns}) " <>
               "INSERT INTO security_events (org_id, #{@columns}) " <>
               "SELECT '#{@default_org}', #{@columns} FROM moved"

        after_tables ["security_events"]
      end
    end

    custom_indexes do
      index [:inserted_at]
      index [:type, :inserted_at]
      index [:actor_id]
      index [:target_id]
    end
  end

  actions do
    defaults [:read]

    # The instance log page's list: filterable, newest first, keyset-paged.
    read :list do
      argument :type, :atom, constraints: [one_of: @types]
      argument :actor_id, :uuid
      argument :since, :utc_datetime_usec
      argument :until, :utc_datetime_usec

      filter expr(is_nil(^arg(:type)) or type == ^arg(:type))
      filter expr(is_nil(^arg(:actor_id)) or actor_id == ^arg(:actor_id))
      filter expr(is_nil(^arg(:since)) or inserted_at >= ^arg(:since))
      filter expr(is_nil(^arg(:until)) or inserted_at <= ^arg(:until))

      prepare build(sort: [inserted_at: :desc, id: :desc])
      pagination keyset?: true, offset?: false, required?: false, default_limit: 50
    end

    # The erasure sweep's read (`KilnCMS.Security.anonymize_actor/1`).
    read :by_actor do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(actor_id == ^arg(:user_id) or target_id == ^arg(:user_id))
      pagination keyset?: true, required?: false
    end

    # The retention prune's read: events strictly older than the cutoff.
    read :older_than do
      argument :cutoff, :utc_datetime_usec, allow_nil?: false
      filter expr(inserted_at < ^arg(:cutoff))
    end

    create :record do
      primary? true

      accept [
        :type,
        :actor_id,
        :actor_label,
        :target_type,
        :target_id,
        :ip,
        :user_agent,
        :metadata
      ]

      change KilnCMS.Security.Changes.SanitizeMetadata
    end

    update :anonymize_actor do
      description "Scrub a user's identity from an event (erasure), keeping the event."
      accept []
      require_atomic? false
      argument :user_id, :uuid, allow_nil?: false
      change KilnCMS.Security.Changes.ScrubUser
    end

    destroy :prune do
      description "Retention: delete an event past its window."
      require_atomic? false
    end
  end

  policies do
    # Reading is a platform admin's act (the effective role, so a temporary
    # platform grant reads until it expires). A site admin, the default site's
    # included, is refused. The `:security` system actor is admitted to the
    # two reads erasure and retention make, never to `read` / `list`.
    policy action_type(:read) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      forbid_unless action([:by_actor, :older_than])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :security}
    end

    # Writes are the `:security` system actor's, by action name. No person,
    # platform admin included, records, rewrites or deletes an event.
    policy action_type(:create) do
      forbid_unless action(:record)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :security}
    end

    policy action_type(:update) do
      forbid_unless action(:anonymize_actor)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :security}
    end

    policy action_type(:destroy) do
      forbid_unless action(:prune)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :security}
    end
  end

  attributes do
    uuid_primary_key :id

    # `KnownAtom`, as on the site log (#2509): a type a newer release added
    # loads as `KilnCMS.Types.UnknownAtom` instead of failing every read.
    attribute :type, KilnCMS.Types.KnownAtom do
      allow_nil? false
      constraints one_of: @types
      public? true
    end

    # No foreign key: erasure nils it and an account's removal must not touch
    # the log.
    attribute :actor_id, :uuid, public?: true

    attribute :actor_label, :string,
      public?: true,
      constraints: [max_length: 254, trim?: true, allow_empty?: false]

    attribute :target_type, :string,
      public?: true,
      constraints: [max_length: 64, trim?: true, allow_empty?: false]

    attribute :target_id, :uuid, public?: true

    attribute :ip, :string,
      public?: true,
      constraints: [max_length: 45, trim?: true, allow_empty?: false]

    attribute :user_agent, :string,
      public?: true,
      constraints: [max_length: 512, trim?: true, allow_empty?: false]

    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, public?: true, type: :utc_datetime_usec
  end
end
