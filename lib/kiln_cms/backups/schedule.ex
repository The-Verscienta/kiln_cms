defmodule KilnCMS.Backups.Schedule do
  @moduledoc """
  An in-app backup schedule (part of #2219): which components to back up,
  how often, at what local time in which time zone, and from which date.

  `KilnCMS.Backups.Scheduler` ticks every minute (one static Oban cron entry,
  `KILN_BACKUP_SCHEDULER_CRON`) and asks for a backup of every schedule whose
  latest **window** (`KilnCMS.Backups.Schedule.Window`) is due and not yet
  claimed (`KilnCMS.Backups.request_scheduled/3`).

  ## Windows and the claim

  A window is one occurrence of the schedule, identified by its UTC instant.
  `last_window_at` is the newest window this schedule has claimed (or
  refused). The claim (`:claim_window`) is a guarded update that matches zero
  rows when the window is already claimed, the schedule is paused, or it was
  rebaselined after the window; it runs inside the backup lock transaction
  together with the Lock write and the `Oban.insert/2` it decides on, so a
  window fires at most once however many nodes tick
  (`KilnCMS.Backups.Chain.request/1`).

  `baseline_at` is when the schedule's timing last changed (creation, an edit
  of its interval, time, zone, start date or components, a resume), taken from
  the node clock that also computes the windows. No window before it fires,
  so editing a schedule never fires a window it did not have before the edit.

  `last_outcome` is what the last window's request did: `:started`, `:queued`,
  `:folded`, `:deferred` (another kind of request was queued, #2540, or the
  node that ticked can't run backups; retried each minute and noted once per
  window in `last_deferred_window_at`) or `:refused` (`BACKUP_ENABLED=false`,
  or a media-only schedule with no media directory; the window is claimed so
  nothing retries it).

  ## Instance-wide, platform admins only

  The backup directory belongs to the instance, so there is no `multitenancy`
  block, and people are gated on the global role
  (`KilnCMS.Accounts.Checks.PlatformAdmin`), never `OrgAdmin`. A platform admin
  reads, creates, updates and destroys schedules (audited in the instance
  security log). The window writes are the `:backups` system actor's alone:
  no person can claim, refuse or defer a window, and `:create`/`:update`
  accept neither `baseline_at` nor the `last_*` fields. Not exposed through
  JSON:API, GraphQL or MCP.

  ## Atoms

  `components`, `interval` and `last_outcome` are `KilnCMS.Types.KnownAtom`.
  For `interval` and `components` that is a deliberate exception to that
  type's rule (written only by code): a platform admin chooses them. A value a
  newer release wrote loads as `KilnCMS.Types.UnknownAtom`; the window
  computation treats such a schedule as invalid (skipped and reported), and an
  edit form must handle it.

  ## Intervals

  Every 2, 4, 8 or 12 hours, daily, weekly, fortnightly or monthly. A
  sub-daily schedule must set its own `keep_days`
  (`Validations.SubDailyKeepsDays`, #2219): every run is a full set, so a
  two-hourly schedule kept by age alone would keep about
  `12 × BACKUP_KEEP_DAYS` sets of each component. Required on a create, a
  switch to a sub-daily interval and any edit of a sub-daily row; never for
  a pause, a resume or a destroy. A sub-daily row without it (written from a
  console past the action) keeps firing, its backups kept for
  `BACKUP_KEEP_DAYS`, until someone sets it.

  ## Keep fields

  `keep_count` (1 to 1000) keeps the newest N backups of each component the
  schedule backs up, however old; `keep_days` (1 to 3650) is how long the
  schedule's own backups are kept, which may be shorter or longer than
  `BACKUP_KEEP_DAYS` (the default when it is not set). Both are optional and
  a platform admin's to set; `KilnCMS.Backups.Retention.Policy` turns them
  into retention's keep rules, paused schedules included. A `keep_days`
  shorter than the interval needs a `keep_count`
  (`Validations.KeepCoversInterval`), and a sub-daily schedule needs a
  `keep_days` (see "Intervals"). Changing them never rebaselines the
  schedule; every create, update and destroy queues a marker sync
  (`Changes.SyncHolds`) so `scripts/backup.sh prune` learns the new holds.

  ## Ping URL

  `ping_url` (#2229) is a dead-man's-switch check (healthchecks.io and the
  like) that this schedule's runs ping, so an outside service notices when
  its backups stop. A platform admin sets it; it is checked as a webhook URL
  is (`Validations.PingUrl`, `KilnCMS.Webhooks.SafeUrl`), with no user info,
  and `KilnCMS.Backups.PingWorker` checks and pins it again on every request
  (ADR 0069), through `KilnCMS.SafeFetch`.

  A scheduled run that succeeds, fully off-site or with no destinations,
  pings the URL; one that fails, or succeeds only partly off-site, pings
  `<url>/fail`. Manual, skipped and canceled runs ping nothing
  (`KilnCMS.Backups.Run.Changes.EnqueuePings` has the rules). The env
  `BACKUP_PING_URL` is cron's (`scripts/backup.sh`); the app never pings it.

  The URL is a credential (ADR 0028): `sensitive?`, never in job args, logs,
  audit metadata (a change records the field's name only) or a form value
  sent back to the browser, and shown through `KilnCMS.Webhooks.display_url/1`.
  Changing or clearing it clears the last ping (`Changes.ResetPing`).
  `:record_ping` is the `:backups` system actor's alone: `PingWorker` claims
  the check with it before each request and records the outcome after, both
  guarded by the run's `finished_at` (`last_ping_run_finished_at`).
  """
  use Ash.Resource,
    domain: KilnCMS.Backups,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Backups.Schedule.{Audit, Changes, Validations}

  @intervals [
    :every_2h,
    :every_4h,
    :every_8h,
    :every_12h,
    :daily,
    :weekly,
    :fortnightly,
    :monthly
  ]

  @sub_daily [:every_2h, :every_4h, :every_8h, :every_12h]

  @outcomes [:started, :queued, :folded, :deferred, :refused]

  @editable [
    :components,
    :interval,
    :time_of_day,
    :starts_on,
    :time_zone,
    :enabled,
    :keep_count,
    :keep_days,
    :ping_url
  ]

  @ping_kinds [:success, :fail]

  postgres do
    table "backup_schedules"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept @editable

      change Changes.Normalize
      change Changes.SetBaseline
      validate Validations.KnownZone
      validate Validations.SubDailyKeepsDays
      validate Validations.MediaAvailable
      validate Validations.KeepCoversInterval
      validate Validations.PingUrl
      change Changes.SyncHolds

      change {KilnCMS.Security.Changes.Record,
              type: :backup_schedule_created,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.created/2}
    end

    # The timing fields compared by value: an edit that resubmits them
    # unchanged neither rebaselines nor records a `changed` event.
    update :update do
      primary? true
      accept @editable
      require_atomic? false

      change Changes.Normalize
      change Changes.Rebaseline
      validate Validations.KnownZone
      validate Validations.SubDailyKeepsDays
      validate Validations.MediaAvailable
      validate Validations.KeepCoversInterval
      validate Validations.PingUrl
      change Changes.ResetPing
      change Changes.SyncHolds

      change {KilnCMS.Security.Changes.Record,
              type: :backup_schedule_changed,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.changed/2,
              when: &Audit.changed?/2}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change Changes.SyncHolds

      change {KilnCMS.Security.Changes.Record,
              type: :backup_schedule_deleted,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.deleted/2}
    end

    # The window claim, inside the backup lock transaction. Zero rows (the
    # window taken by another node, the schedule paused or rebaselined
    # meanwhile) is a `StaleRecord` error the caller turns into a rollback.
    update :claim_window do
      accept []
      require_atomic? true

      argument :window_at, :utc_datetime_usec, allow_nil?: false

      argument :outcome, :atom do
        allow_nil? false
        constraints one_of: [:started, :queued, :folded]
      end

      change filter(
               expr(
                 enabled == true and baseline_at <= ^arg(:window_at) and
                   (is_nil(last_window_at) or last_window_at < ^arg(:window_at))
               )
             )

      change atomic_update(:last_window_at, expr(^arg(:window_at)))
      change set_attribute(:last_outcome, arg(:outcome))
      change set_attribute(:last_error, nil)
      change set_attribute(:last_outcome_at, &DateTime.utc_now/0)
    end

    # A window that can't run here (backups disabled, no media directory):
    # claimed as refused, so no tick asks again until the next window.
    update :refuse_window do
      accept []
      require_atomic? true

      argument :window_at, :utc_datetime_usec, allow_nil?: false
      argument :reason, :string, allow_nil?: false

      change filter(
               expr(
                 enabled == true and baseline_at <= ^arg(:window_at) and
                   (is_nil(last_window_at) or last_window_at < ^arg(:window_at))
               )
             )

      change atomic_update(:last_window_at, expr(^arg(:window_at)))
      change set_attribute(:last_outcome, :refused)
      change set_attribute(:last_outcome_at, &DateTime.utc_now/0)
      change Changes.SetLastError
    end

    # A window whose request was refused for now (a queued Resume, #2540, or a
    # node without `pg_dump`, `pg_restore` or a database URL): it
    # stays due, and is asked for again on the next tick. Zero rows means it
    # was already noted for this window (or claimed meanwhile): the caller
    # logs only the first. Never touches `last_window_at`.
    update :note_deferred do
      accept []
      require_atomic? true

      argument :window_at, :utc_datetime_usec, allow_nil?: false
      argument :reason, :string, allow_nil?: false

      change filter(
               expr(
                 enabled == true and baseline_at <= ^arg(:window_at) and
                   (is_nil(last_window_at) or last_window_at < ^arg(:window_at)) and
                   (is_nil(last_deferred_window_at) or
                      last_deferred_window_at < ^arg(:window_at))
               )
             )

      change atomic_update(:last_deferred_window_at, expr(^arg(:window_at)))
      change set_attribute(:last_outcome, :deferred)
      change set_attribute(:last_outcome_at, &DateTime.utc_now/0)
      change Changes.SetLastError
    end

    # What `KilnCMS.Backups.PingWorker` made of a ping (#2229): on a 2xx,
    # `last_ping_at` and `last_ping_kind` with the error cleared; otherwise
    # `last_ping_error` alone, Kiln's own sentence. Only for the outcome of a
    # run that finished no earlier than the one recorded last
    # (`last_ping_run_finished_at`), and only while a URL is set: a job that
    # runs late, or after the URL was cleared, matches zero rows (a
    # `StaleRecord` error the worker takes as done).
    update :record_ping do
      accept [:last_ping_at, :last_ping_kind, :last_ping_error]
      require_atomic? false

      argument :run_finished_at, :utc_datetime_usec, allow_nil?: false

      change filter(
               expr(
                 not is_nil(ping_url) and
                   (is_nil(last_ping_run_finished_at) or
                      last_ping_run_finished_at <= ^arg(:run_finished_at))
               )
             )

      change set_attribute(:last_ping_run_finished_at, arg(:run_finished_at))
    end
  end

  policies do
    # Instance-wide and tenant-less: the global role, never `OrgAdmin`. The
    # scheduler and the backup status read as the `:backups` system actor.
    policy action_type(:read) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # A platform admin manages schedules; the pipeline never does.
    policy action([:create, :update, :destroy]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # The window writes: the `:backups` system actor alone, so no person (a
    # platform admin included) can mark a window claimed, refused or waiting.
    policy action([:claim_window, :refuse_window, :note_deferred]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # A ping's outcome (#2229): the `:backups` system actor alone, so no
    # person can mark a check as pinged.
    policy action(:record_ping) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end
  end

  attributes do
    uuid_primary_key :id

    # What each window backs up; de-duplicated and in
    # `KilnCMS.Backups.Lock.components/0` order (`Changes.Normalize`).
    attribute :components, {:array, KilnCMS.Types.KnownAtom} do
      allow_nil? false
      constraints items: [one_of: [:db, :media]], min_length: 1
      public? true
    end

    attribute :interval, KilnCMS.Types.KnownAtom do
      allow_nil? false
      constraints one_of: @intervals
      public? true
    end

    # Local wall time in `time_zone`, to the minute. A sub-daily interval's
    # slots are this time plus multiples of the interval, modulo a day.
    attribute :time_of_day, :time do
      allow_nil? false
      public? true
    end

    # A local date in `time_zone`. Nothing fires before it; weekly and
    # fortnightly take their weekday (and fortnightly its week parity) from
    # it, monthly its day of the month (clamped to the month's end).
    attribute :starts_on, :date do
      allow_nil? false
      public? true
    end

    attribute :time_zone, :string do
      allow_nil? false
      default "Etc/UTC"
      constraints max_length: KilnCMS.Limits.identifier()
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    # Retention's keep rules for this schedule's backups (#2219); see "Keep
    # fields". nil is "not set".
    attribute :keep_count, :integer do
      constraints min: 1, max: 1000
      public? true
    end

    attribute :keep_days, :integer do
      constraints min: 1, max: 3650
      public? true
    end

    # Node clock (the clock windows are computed with), never SQL `now()`.
    attribute :baseline_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :last_window_at, :utc_datetime_usec, public?: true

    attribute :last_outcome, KilnCMS.Types.KnownAtom do
      constraints one_of: @outcomes
      public? true
    end

    attribute :last_outcome_at, :utc_datetime_usec, public?: true

    # Redacted and capped by `Changes.SetLastError` on every write.
    attribute :last_error, :string do
      constraints max_length: KilnCMS.Limits.line()
      public? true
    end

    attribute :last_deferred_window_at, :utc_datetime_usec, public?: true

    # The dead-man's-switch check this schedule's runs ping (#2229, see
    # "Ping URL"). A credential, like a webhook URL (ADR 0028): sensitive, so
    # it stays out of `inspect`, changeset logs and errors, and shown only
    # through `KilnCMS.Webhooks.display_url/1`.
    attribute :ping_url, :string do
      sensitive? true
      constraints max_length: KilnCMS.Limits.url()
      public? true
    end

    # The last ping that got a 2xx, and which (`:success` or `:fail`). Both
    # cleared when the URL changes (`Changes.ResetPing`).
    attribute :last_ping_at, :utc_datetime_usec, public?: true

    attribute :last_ping_kind, KilnCMS.Types.KnownAtom do
      constraints one_of: @ping_kinds
      public? true
    end

    # Why the last ping didn't get a 2xx: Kiln's own sentence, never the
    # check's answer. Cleared by the next ping that does.
    attribute :last_ping_error, :string do
      constraints max_length: KilnCMS.Limits.line()
      public? true
    end

    # The `finished_at` of the run whose ping was recorded last, so a job
    # that runs late never records over a newer run's (`:record_ping`).
    attribute :last_ping_run_finished_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  @doc "Every interval a schedule may have, shortest first."
  @spec intervals() :: [atom()]
  def intervals, do: @intervals

  @doc "The sub-daily intervals, which need their own `keep_days` (`Validations.SubDailyKeepsDays`)."
  @spec sub_daily_intervals() :: [atom()]
  def sub_daily_intervals, do: @sub_daily

  @doc "Every `last_outcome`."
  @spec outcomes() :: [atom()]
  def outcomes, do: @outcomes

  @doc "Every `last_ping_kind`."
  @spec ping_kinds() :: [atom()]
  def ping_kinds, do: @ping_kinds
end
