defmodule KilnCMS.Security.Event do
  @moduledoc """
  One entry of an org's security audit log (#2241).

  Append-only: there is a `record` create and reads, plus two system-actor
  maintenance actions (`anonymize_actor`, `prune`). No person, admin included,
  can create, update or destroy an event. Reading is org-admin only; editors,
  viewers and anonymous callers are refused, and another org's admin sees
  nothing (tenant-scoped).

  ## Shape

    * `type` - one of `types/0`, or a `KilnCMS.Types.UnknownAtom` for a type
      a newer release recorded (#2509).
    * `actor_id` / `actor_label` - who did it. `actor_id` is a plain uuid (no
      foreign key: erasure nils it, and a deleted account must not cascade into
      the log). `actor_label` is an email snapshot, recorded only for known
      users; an unknown-account sign-in failure stores none, so the log is not
      an account-enumeration oracle.
    * `target_type` / `target_id` - what was acted on (a user, an API key...).
    * `ip`, `user_agent` - raw, kept until retention or erasure removes them.
    * `metadata` - a typed allowlist per event type (`metadata_keys/1`), scalar
      values, length-capped, applied by `Changes.SanitizeMetadata`.

  Not an API surface: absent from JSON:API, GraphQL and MCP.
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @types [
    :sign_in,
    :sign_in_failed,
    :sign_in_locked,
    :second_factor_enrolled,
    :second_factor_removed,
    :recovery_code_used,
    :passkey_added,
    :passkey_removed,
    :role_granted,
    :role_revoked,
    :member_invited,
    :invitation_revoked,
    :elevation_granted,
    :api_key_created,
    :api_key_revoked,
    :sso_config_changed,
    :org_setting_changed,
    :ip_auto_blocked,
    :session_idle_expired,
    :all_sessions_revoked,
    # A platform admin's "Sign out everyone on every site" reached this site
    # (#3487): written after it commits, one per site it reached. It names
    # nobody: who ran it is in the instance log, which only platform admins
    # read.
    :all_sessions_revoked_by_platform,
    :admin_access_refused,
    :admin_allowlist_changed,
    :admin_allowlist_overridden,
    # A pending admin allowlist applied (#2494): an org admin confirmed it from
    # an address the new list admits. The actor is the confirming admin, the
    # target the settings row. Counts only, never entries.
    :admin_allowlist_confirmed,
    :sign_in_unlock_requested,
    :sign_in_unlocked,
    :sign_in_unlock_refused,
    # A platform admin lifted a member's sign-in pause from the console
    # (#2511). The actor is the admin, the target the account.
    :sign_in_pause_lifted,
    :registration_queued,
    :registration_approved,
    :registration_rejected,
    # `:backup_canceled` lived here until #2541; it is an instance event now
    # (`KilnCMS.Security.InstanceEvent`), and the migration moved its rows.
    # A drafts-only API key presented again after it was rotated (#2245):
    # two parties held one secret, and the whole lineage was revoked.
    :api_key_reuse_detected,
    # A request from an address on the site's block list refused (#2245).
    # Sampled: one per client network per alert window.
    :ip_block_refused,
    # A verified API key over a rate limit (#2245). Sampled: one per key and
    # bucket per alert window.
    :api_key_rate_limited,
    # A key bound to its own networks used from outside them (#2494), and
    # refused as an invalid key. Sampled: once per key per alert window.
    # No actor (the presenter is not known to be the owner); the target is
    # the key.
    :api_key_network_refused,
    # A site's two-step sign-in requirement saved by an admin, or turned off
    # from the server (#2247).
    :second_factor_policy_changed,
    # An account held until it sets up the second factor its site requires
    # (#2247). Recorded at the sign-in doors only, once per sign-in.
    :second_factor_required,
    # A socket re-check closed a signed-in socket because its sign-in had
    # ended — revoked, deleted or expired — with no idle timeout involved
    # (#3519). Sampled: anyone can trigger it by reconnecting with a dead
    # token. No jti and no target id.
    :socket_session_ended,
    # An admin replaced a webhook endpoint's signing secret (#2383). The
    # target is the endpoint; never the secret or the URL.
    :webhook_secret_rotated,
    # A webhook endpoint added or deleted (#3800), or given another URL,
    # switched on or off or subscribed to other events (#4031): where the
    # site's content is sent, and which of it. The target is the endpoint;
    # never the URL, old or new, nor the secret.
    :webhook_endpoint_changed,
    # A custom role's per-field grants changed (#3800): on the Team page, by a
    # grants import, or by making or deleting a role that carries some. The
    # target is the role. Never written for a write that left both maps as
    # they were, nor for a field rename that moves the entry naming it.
    :role_field_grants_changed,
    # One person's own per-field grants changed (#4031), on their membership
    # of the site or on their account. The target is the account. Never
    # written for a write that left both maps as they were, nor for a field
    # rename that moves the entry naming it.
    :member_field_grants_changed,
    # The custom role of a membership changed (#4042): assigned, replaced or
    # taken away, by any write of the membership or by deleting the role. The
    # target is the account. Ids only, never the role's name.
    :member_custom_role_changed,
    # A content-list download (#2377), `GET /editor/content/export.csv|json`:
    # written when the stream ends, finished or not. What was asked for and
    # how far it got; never a cell value or the filter text.
    :content_exported,
    # A form's entries downloaded as CSV (#3816): written when the download
    # ends, finished or not. The target is the form; never an entry's data.
    :form_entries_exported,
    # A content item's governance trail downloaded, or the site's content
    # health list (#3816). The target is the item for a trail, none for the
    # list.
    :governance_exported,
    # Content downloaded for translation as XLIFF (#4042), unpublished text
    # included. The target is the item when there was one, none for a batch;
    # never the text or a file name.
    :translations_exported,
    # This log downloaded as CSV (#4042): written when the download ends,
    # finished or not. The instance log's own download is an instance event of
    # the same name.
    :security_log_exported,
    # Form entries deleted in bulk (#2265): by the daily retention prune, one
    # per form that lost any (no person), or by an admin's erasure request,
    # one per request even when nothing matched. Never the address asked
    # for, never an entry's data.
    :form_entries_deleted,
    # An invitation accepted (#2575), whatever it changed: recorded beside
    # the `role_granted` or `registration_approved` of the membership, and on
    # its own when the invitee already held the tier. The person is the
    # invitee; the target is the invitation.
    :invitation_accepted,
    # A standing platform admin reset a person's two-step sign-in (#2536):
    # authenticator app, recovery codes and passkeys removed, every session
    # ended. The actor is the admin, the target the person. Also written to
    # the instance log.
    :second_factor_reset,
    # A membership's audiences changed (#3395): gated access granted or taken
    # away on a site, by an admin's save, a membership edit or create, or the
    # billing recompute. Never written for a write that left the set as it
    # was, nor by erasure. The target is the account.
    :audiences_changed,
    # The site's own security log retention window saved or reset, by an
    # admin or with no actor (the server). Every write, unchanged ones
    # included; one that shortens the window also raises notices
    # (`KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange`). The target is
    # the settings row.
    :security_log_retention_changed,
    # A write made with an API key that changes the public site at once: a
    # tag, category or tag group created or changed, or a payload link
    # created, changed or removed. Recorded in the write's transaction, for
    # every key and surface (`KilnCMS.CMS.Changes.RecordApiKeyLiveWrite`).
    # The actor is the key's owner; the target is the record written.
    :api_key_live_write,
    # A form entry held because its human-verification check was completed on
    # a host this deployment does not serve (#2503): once per form, on the
    # first such hold (`KilnCMS.Forms.WrongHostHold`). No person, no address:
    # the target is the form.
    :form_entry_held_wrong_host,
    # An applicant whose registration waits on this site confirmed their
    # address (#2515): the moment an admin has something to decide. Written
    # after the confirmation commits, one per site where they wait. The
    # person and the target are the applicant. Raises the site's
    # `registration_pending` alert.
    :registration_confirmed,
    # Someone signed up on a site that needs no approval, or an account with
    # no membership there came in through the site's own single sign-on (ADR
    # 0118, `OrgMembership.:register_member`). They are a viewer on the site.
    # Not a `role_granted`: nobody granted anything. Raises no alert.
    :member_registered,
    # A file attached to a form entry downloaded by an admin (part of #2263).
    # The target is the file's row; never its name, nor the entry's data.
    :form_file_downloaded,
    # A form submission that couldn't be checked (so held, or refused when it
    # has a file), because the site's own human-verification settings can't be
    # used (#4017): once per site since
    # those settings were last saved (`KilnCMS.Challenge.UnusableSettings`).
    # No person, no address: the target is the form it was noticed on.
    :form_check_unusable
  ]

  # The only metadata keys each type may carry. None names a person: who is in
  # `actor_*` / `target_*`, which erasure knows how to scrub.
  @metadata_keys %{
    # `second_factor` (#2826): which second factor the sign-in passed —
    # "totp", "passkey" or "recovery", or "sso" when the operator's provider's
    # second step stood in for the prompt (ADR 0125). Absent for a one-factor
    # sign-in.
    sign_in: ~w(method second_factor),
    # `second_factor` (#2826): which channel the refused step came through —
    # "totp" (the code form, recovery codes included) or "passkey". Absent
    # when the failure was not at the second-factor prompt.
    sign_in_failed: ~w(method reason second_factor),
    sign_in_locked: ~w(method scope),
    # `proof` (#2247): how an enrolment that the site required was vouched
    # for — "email", "email_skipped_no_relay", "not_required" or
    # "magic_link_session".
    second_factor_enrolled: ~w(kind proof),
    second_factor_removed: ~w(kind via),
    recovery_code_used: ~w(remaining),
    passkey_added: ~w(name proof),
    passkey_removed: ~w(name via),
    # `level` is "site" (a membership) or "platform" (the account's own role);
    # `via` is "legacy_carry" when a legacy account's standing role was copied
    # onto its first membership, which grants nothing new (#2245).
    role_granted: ~w(role previous_role level via),
    # `change`: "removed" (membership deleted), "demoted" (role lowered) or
    # "grant_revoked" (a temporary role cleared early).
    role_revoked: ~w(role level change),
    member_invited: ~w(role resent),
    invitation_revoked: ~w(role),
    elevation_granted: ~w(role minutes level via),
    # `via` is "rotate" for a key minted by rotating the previous one.
    # `live_writes`: whether the key may make MCP writes that go live at once.
    # `cidrs` (#2494): how many networks the key is bound to, never which.
    api_key_created: ~w(name scope via live_writes cidrs),
    api_key_revoked: ~w(name),
    sso_config_changed: ~w(provider change),
    # `created` / `updated` / `deleted` / `prune` / `data_loss` only for the
    # field-definition import screen (#2438): how many rows it wrote, and
    # whether the admin confirmed pruning or a change that drops values.
    # `from` / `to` only for a form entry key rename (#3800): the form field's
    # old and new machine name.
    org_setting_changed: ~w(setting created updated deleted prune data_loss from to),
    # `fetch_metadata`: true when the tripping request carried browser Fetch
    # Metadata, a client claim (`KilnCMS.Security.ScannerGuard`).
    ip_auto_blocked: ~w(reason count window_minutes block_minutes fetch_metadata),
    session_idle_expired: ~w(timeout_minutes tier surface),
    all_sessions_revoked: ~w(count except_self),
    # `count`: this site's browser sessions and app tokens signed out.
    all_sessions_revoked_by_platform: ~w(count),
    admin_access_refused: ~w(surface),
    admin_allowlist_changed: ~w(state count added removed sign_in),
    admin_allowlist_overridden: ~w(change count),
    # `state` is "on" (#2494): the confirmed list is the active one now.
    admin_allowlist_confirmed: ~w(state count added removed sign_in),
    sign_in_unlock_requested: ~w(surface),
    sign_in_unlocked: ~w(was_locked),
    # `reason`: "invalid", "expired", "used", "wrong_site", "account_changed"
    # or "unavailable" (#2511: the counters could not be cleared; not spent).
    sign_in_unlock_refused: ~w(reason),
    sign_in_pause_lifted: ~w(was_locked),
    # `requeued`: true when a registration the expiry turned away waits again
    # because the applicant confirmed their address (#2515,
    # `OrgMembership.:requeue_expired_registration`); such an event carries
    # no `method`, so it raises no `registration_pending` alert of its own.
    registration_queued: ~w(method requeued),
    registration_approved: ~w(role via),
    # `bulk`: true on each row of a bulk rejection (#2515); absent otherwise.
    # `expired`: true when the site's expiry turned an unconfirmed applicant
    # away (#2515, `OrgMembership.:expire_registration`); absent otherwise.
    registration_rejected: ~w(outcome bulk expired),
    registration_confirmed: [],
    # `method`: "password" or "site_sso".
    member_registered: ~w(method),
    # `revoked`: how many keys of the lineage the detection revoked.
    api_key_reuse_detected: ~w(name revoked),
    # `rule`: the block rule that matched, as stored (full; an alert masks it,
    # `KilnCMS.Security.Alerts.display_metadata/3`). `surface`: "http",
    # "live", "gql", "collab" or "bridge". `source`: "scanner_guard" when a
    # temporary rule the scanner guard added matched (#2810), and then no
    # alert is raised; absent for an admin's rule.
    ip_block_refused: ~w(rule surface source),
    # `name`: the key's name. `bucket`: the rate limit it went over.
    api_key_rate_limited: ~w(name bucket),
    # `surface` (#2494): "api" (any HTTP key surface: /api, /gql, the feed,
    # the API docs, /mcp), "rotate" or "bridge".
    api_key_network_refused: ~w(name surface),
    # `change`: "strengthened", "weakened" or "unchanged". `via`: "admin" (a
    # person's save) or "console" (`KilnCMS.Release.second_factor_requirement_off/1`).
    second_factor_policy_changed: ~w(required_for grace_days previous_required_for change via),
    # `surface`: "browser", "api", "live" or "socket". `reason`: "not_enrolled",
    # "passkey_host" or "headless_passkey".
    second_factor_required: ~w(tier surface reason),
    # `surface`: which socket re-check closed it — "gql" today.
    socket_session_ended: ~w(surface),
    # `format`: the endpoint's delivery format, "kiln" or "slack".
    webhook_secret_rotated: ~w(format),
    # `change`: "created", "repointed" (another URL), "updated" (the switch or
    # the events, same URL) or "removed". `format`: as above. `added` /
    # `removed`: how many events, only when the set changed. `enabled`: only
    # when an update switched it. `unpublished_events`: names of the events
    # carrying unpublished content its URL receives now and did not before
    # `form_events`: likewise, the events carrying what visitors typed into a
    # form (`KilnCMS.Security.Changes.RecordWebhookEndpointChange`).
    webhook_endpoint_changed:
      ~w(change format added removed enabled unpublished_events form_events),
    # Counts, never a field, type or role name. `change`: "created", "updated"
    # or "deleted" (the role). `added` / `removed`: grant entries.
    # `write_types` / `read_types`: types whose write or read grant changed.
    # `widened`: whether the role allows anything it did not before
    # (`KilnCMS.Security.Changes.RecordRoleFieldGrants`).
    role_field_grants_changed: ~w(change added removed write_types read_types widened),
    # As above, for one person's own grants. `change` is what was done to the
    # membership ("updated" for an account). `level`: "site" (a membership) or
    # "platform" (the account). `widened`: whether the grants allow anything
    # they did not before; absent for a removed membership
    # (`KilnCMS.Security.Changes.RecordMemberFieldGrants`).
    member_field_grants_changed: ~w(change added removed write_types read_types widened level),
    # `change`: "assigned", "changed" or "removed". `role_id` /
    # `previous_role_id`: the custom role held after and before, absent for
    # none; never its name. `via`: "membership_removed" or "role_deleted";
    # absent otherwise (`KilnCMS.Security.Changes.RecordMemberCustomRole`).
    member_custom_role_changed: ~w(change role_id previous_role_id via),
    # `type`: the export's type scope ("all" or a type's identifier).
    # `format`: "csv" or "json". `rows`: rows written. `columns`: the field
    # column names, comma-joined, whole names only up to the value cap;
    # `column_count` is the full count. `include_private`: whether private
    # fields were among the columns written. `outcome`: "complete", "disconnected",
    # "time_limit", "row_limit" or "failed". `selected`: how many ids an
    # `ids=` selection named; absent for a filtered export.
    content_exported: ~w(type format rows columns column_count include_private outcome selected),
    # `rows`: entries written. `outcome`: "complete" or "disconnected".
    # `state`: the status the download was filtered by; absent for all.
    form_entries_exported: ~w(form_id form_slug rows outcome state),
    # `kind`: "trail" (one content item) or "health" (the site's unhealthy
    # content). `format`: "csv" or "json". `type`: the item's content type, for
    # a trail. `rows`: items listed, for the health list.
    governance_exported: ~w(kind format type rows),
    # `format`: "xliff". `type`: the content types in the file, comma-joined.
    # `rows`: how many content items. `target_locale`: the language they were
    # exported to be translated into.
    translations_exported: ~w(format type rows target_locale),
    # `format`: "csv". `type`: the event type the download was filtered by;
    # absent for all. `rows`: events written. `outcome`: "complete",
    # "disconnected", "row_limit" or "failed". That it was filtered by a
    # person is not kept: metadata names nobody.
    security_log_exported: ~w(format type rows outcome),
    # `reason`: "retention" or "erasure". `form_id`/`form_slug`: the form a
    # retention prune deleted from; absent for an erasure, which spans the
    # site's forms.
    form_entries_deleted: ~w(deleted form_id form_slug reason),
    # `outcome`: "joined", "raised" or "already_member". `role`: the tier the
    # invitee now holds on the site. `via`: how the address was proved,
    # "link" (the mailed token) or "sso". `custom_role`: "not_applied" when the
    # invitation named a custom role and changed nothing (#3180); absent
    # otherwise.
    invitation_accepted: ~w(outcome role via custom_role),
    # How many of each factor the reset removed: `totp` (0 or 1),
    # `recovery_codes` and `passkeys`. `via`: "release" when it was done on
    # the server (`KilnCMS.Release.reset_second_factor/2`, #3844); absent
    # when a platform admin did it from the console.
    second_factor_reset: ~w(totp recovery_codes passkeys via),
    # Audience names, comma-joined and sorted; an empty set is left out.
    # `via`: "console" (the audiences panel), "edit" (a membership edit),
    # "create" (a new membership), "billing" (the entitlement recompute) or
    # "legacy_carry" (a legacy account's first membership).
    audiences_changed: ~w(added removed audiences previous_audiences via),
    # `days` / `previous_days`: the window as stored after and before the
    # write (the default, 365, with no row; after a reset, the default).
    # `effective_days` / `previous_effective_days`: what each gave once the
    # floor applied, `0` being forever. `change`: "lowered", "raised" or
    # "unchanged", from the effective windows. `via`: "admin" (a person's
    # write) or "server" (no actor).
    security_log_retention_changed:
      ~w(days previous_days effective_days previous_effective_days change via),
    # `key_id` / `key_name`: the key the write came through. `surface`: "mcp"
    # or "api". `action`: "created", "updated" or "deleted". A taxonomy write
    # carries `from_name` / `from_slug` (an update) and `to_name` / `to_slug`;
    # a link carries `source_state` (its source record's state) and
    # `from_label` / `to_label`. Values are cut at the usual length: a long
    # label, a description or link metadata is not kept here. At most eight
    # of these are ever set on one event.
    api_key_live_write:
      ~w(key_id key_name surface action from_name to_name from_slug to_slug source_state from_label to_label),
    # `form_id` / `form_slug`: the form the entry was held on. Never the
    # submitter's address, the entry's values, or the host the provider
    # reported (anyone can solve a check on a site of their own choosing).
    form_entry_held_wrong_host: ~w(form_id form_slug),
    # Ids only: a file's name can be a person's.
    form_file_downloaded: ~w(form_id entry_id file_id),
    # `reason`: "secret_unreadable", "secret_refused" or "provider_gone".
    # `form_id` / `form_slug`: the form it was noticed on; every form on the
    # site that asks for the check is affected. Never the keys or the provider's
    # answer, nor anything of the submission.
    form_check_unusable: ~w(reason form_id form_slug)
  }

  @max_metadata_keys 8
  @max_metadata_value 200

  @doc "Every event type."
  @spec types() :: [atom()]
  def types, do: @types

  @doc "The metadata keys `type` may carry (strings). None for an unknown type."
  @spec metadata_keys(atom() | KilnCMS.Types.UnknownAtom.t() | nil) :: [String.t()]
  def metadata_keys(type), do: Map.get(@metadata_keys, type, [])

  @doc false
  def max_metadata_keys, do: @max_metadata_keys
  @doc false
  def max_metadata_value, do: @max_metadata_value

  postgres do
    table "security_events"
    repo KilnCMS.Repo

    custom_indexes do
      index [:org_id, :inserted_at]
      index [:org_id, :type, :inserted_at]
      index [:org_id, :actor_id]
      index [:org_id, :target_id]
    end
  end

  actions do
    defaults [:read]

    # The admin console's list: filterable, newest first, keyset-paged.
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

    # Every event one user acted in or is the target of: the rows the erasure
    # sweep (`KilnCMS.Security.anonymize_actor/1`) scrubs. A bulk update
    # authorizes its query as a read, so the sweep needs a read of its own for
    # the system actor to be admitted to.
    read :by_actor do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(actor_id == ^arg(:user_id) or target_id == ^arg(:user_id))
      # Lets the bulk update stream the matches in keyset chunks.
      pagination keyset?: true, required?: false
    end

    # Has this address signed in on this site since `since`? The scanner guard's
    # one read (#2253), so it never blocks an address a person signed in from.
    read :sign_in_from_ip do
      argument :ip, :string, allow_nil?: false
      argument :since, :utc_datetime_usec, allow_nil?: false
      filter expr(type == :sign_in and ip == ^arg(:ip) and inserted_at >= ^arg(:since))
    end

    # One event by id, for the security alert that names it (#2245): the
    # delivery reads it as the `:security_alerts` system actor, which is not
    # admitted to the plain `read`.
    # (Fetched by id through the domain's `get_event_for_alert`.)
    read :for_alert

    # The events of some types in `[since, until)`, oldest first: a security
    # alert's summary re-classifies them to count a closed window (#2245).
    # Capped, so a flood cannot make a summary unbounded.
    read :alert_window do
      argument :types, {:array, :atom}, allow_nil?: false, constraints: [items: [one_of: @types]]
      argument :since, :utc_datetime_usec, allow_nil?: false
      argument :until, :utc_datetime_usec, allow_nil?: false

      filter expr(
               type in ^arg(:types) and inserted_at >= ^arg(:since) and
                 inserted_at < ^arg(:until)
             )

      prepare build(sort: [inserted_at: :asc, id: :asc], limit: 10_000)
    end

    # Whether `form_id` already has its `:form_entry_held_wrong_host` event
    # (#2503): the once-per-form check before recording one. At most one row.
    read :form_wrong_host_hold do
      argument :form_id, :uuid, allow_nil?: false

      filter expr(type == :form_entry_held_wrong_host and target_id == ^arg(:form_id))

      prepare build(limit: 1)
    end

    # Whether the site has a `:form_check_unusable` event since `since`, when
    # its human-verification settings were last saved (#4017): the once-per-save
    # check before recording one. At most one row.
    read :form_check_unusable_since do
      argument :since, :utc_datetime_usec, allow_nil?: false

      filter expr(type == :form_check_unusable and inserted_at >= ^arg(:since))

      prepare build(limit: 1)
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
      # Last: classifies the sanitized event and claims its alerts (#2245) in
      # the same transaction.
      change KilnCMS.Security.Changes.RaiseAlert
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
    # Reading is an org-admin act (a platform admin is admin on every org via
    # `Scoping.effective_tier/2`). System actors are admitted to the named
    # reads their subsystem needs, never to the plain `read` / `list`.
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      forbid_unless action([
                      :by_actor,
                      :older_than,
                      :sign_in_from_ip,
                      :for_alert,
                      :alert_window,
                      :form_wrong_host_hold,
                      :form_check_unusable_since
                    ])

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :security,
                    action: [
                      :by_actor,
                      :older_than,
                      :form_wrong_host_hold,
                      :form_check_unusable_since
                    ]}

      # Security alerts (#2245): the event an alert names, and a closed
      # window's events for its summary.
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :security_alerts, action: [:for_alert, :alert_window]}

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :scanner_guard, action: :sign_in_from_ip}
    end

    # Writes are the `:security` system actor's, by action name. No person,
    # admin included, records, rewrites or deletes an event.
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

  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # Set from the tenant, never accepted from input.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # `KnownAtom`, not `:atom`: a type a newer release added loads as
    # `KilnCMS.Types.UnknownAtom` instead of failing every read of the log
    # (#2509). Writes stay limited to `@types`.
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

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end
end
