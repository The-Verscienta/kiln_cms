defmodule KilnCMS.Backups.OperationHold do
  @moduledoc """
  A backup taken before a risky editor operation, held out of retention until
  the operation has succeeded (#2228, ADR 0099). The operations are Empty
  trash and deleting a form that has submissions. Their job
  (`KilnCMS.Backups.Before.OperationWorker`) opens and settles these rows
  through `KilnCMS.Backups.Before.start/2` and the functions beside it.

  ## The lifecycle

      waiting ──resolve──▶ ready ──start_operation──▶ running ──succeed──▶ succeeded
         │                   │                          │
         └─fail_backup─▶ backup_failed                  └─fail_operation─▶ operation_failed
                             └─abandon / refuse─▶ abandoned                     └─release─▶ released

    * `:waiting`: the backup is asked for (`:open`, then `:adopt_chain` once
      its chain is known).
    * `:ready`: a verified backup covers it (`:resolve`: its `stamp`, run
      and backup directory). The operation may start.
    * `:running`: the operation claimed the hold (`:start_operation`, from
      `:ready` only) after its `.keep` was written on the set and the set's
      files were seen to be there. The claim
      first saves the file's token (`:record_keep`); from then on only a
      success or a platform admin ends the hold. A claim that was
      interrupted is moved to `:operation_failed` by the sweeper, with the
      error `swept:claim`.
    * `:operation_failed`: the operation raised or returned an error, or the
      sweeper gave up on it (`swept:stuck`), found its job killed
      mid-operation (`swept:killed`, #3840) or gave up on its claim
      (`swept:claim`).
      Never released automatically: a platform admin releases it
      (`:release`).
    * `:abandoned`: never claimed, or refused. The sweeper abandons a `:ready`
      hold with no token saved after an hour. The operation's own job
      refuses one (`:refuse`, error `refused:<kind>`) whose operation is
      known not to have started: its claim was refused (the `.keep`
      couldn't be made, say), or the account that asked can no longer run
      it. A token may be saved; no admin is needed.
    * `:succeeded`, `:backup_failed`, `:abandoned`, `:released`: ended.

  Every transition locks the row (`get_and_lock_for_update()`) and checks
  its status as locked (`Changes.From`), so two callers holding one struct
  can't both move it, and a release racing `:fail_operation` is decided by
  the row.

  ## What it holds

  **Holding** statuses are `:ready`, `:running`, `:operation_failed`, and
  any status this release doesn't know (`KilnCMS.Types.UnknownAtom`): the
  column decides what retention may delete, so a value a later release adds
  keeps the set (`docs/releasing.md`, "A column that decides what may be
  deleted"). No transition moves such a hold, `:release` included: it holds
  until a release that knows the status ends it. `:held_stamps` and
  `:for_stamp` therefore name the statuses that do NOT hold, never the ones
  that do.

  A held stamp keeps every unit of that stamp, in every backup directory and
  on every destination (`KilnCMS.Backups.Retention`, `:pre_operation`), and
  the marker sync names it in a `.hold` (a move into or out of a holding
  status queues one, after commit). `:running` and `:operation_failed` also
  have a `db/kiln-<stamp>.keep` of the hold's own
  (`KilnCMS.Backups.Before.Keep`) in the set's own directory, unless the
  override let the operation start without one or the claim stopped before
  making it. So the hold survives restoring the held dump (which has this
  row back at `:waiting`, or no row), a rollback past this release, and a
  `backup.sh` that predates `.hold`. The file has one
  owner for its whole life: one hold per stamp, ever (`:unique_stamp`), and
  one token per hold, never replaced. A `.keep` already on the set, whoever
  made it, is left alone and never counts as this hold's. Ending the hold
  queues the file's removal in the same transaction (`QueueKeepRelease`),
  which deletes it only while it is exactly the file the hold wrote, and
  not while the pre-migrate backup's status file isn't done with the set.

  ## Instance-wide

  Like `KilnCMS.Backups.Run`: no `multitenancy` block, and the person gate is
  the global role (`KilnCMS.Accounts.Checks.PlatformAdmin`), never `OrgAdmin`.
  `org_id` names the site whose operation it was, for display and for the
  editor's own read (`:org_holds`). That read gives an admin of the site its
  holds' id, status, stamp and operation, and no more. It filters by
  `org_id` and sorts by time, but gives neither, so it can't load the
  `organization`. The field policies hold a later `Ash.load` to the same
  fields. `detail` is a count (the items emptied, the submissions deleted),
  never a name. `error` is a kind or a module name, never message text.

  ## Who writes

  The `:backups` system actor (`KilnCMS.Backups.system/0`), through exactly
  the transitions above. The one person's write is `:release`, a platform
  admin's alone, audited as `backup_hold_released` in the instance log in
  the same transaction: a failed audit write rolls the release back. There
  is no destroy.
  """
  use Ash.Resource,
    domain: KilnCMS.Backups,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Backups.OperationHold.Changes.{
    From,
    KeepTokenOnce,
    QueueKeepRelease,
    RecordRelease
  }

  alias KilnCMS.Backups.OperationHold.Preparations.SelectOnly
  alias KilnCMS.Backups.Schedule.Changes.SyncHolds

  @operations [:empty_trash, :delete_form]

  @statuses [
    :waiting,
    :ready,
    :running,
    :succeeded,
    :operation_failed,
    :backup_failed,
    :abandoned,
    :released
  ]

  # The statuses that hold NOTHING. A query for what holds names these, so a
  # status this release doesn't know holds (the fail-safe direction).
  @not_holding [:waiting, :succeeded, :backup_failed, :abandoned, :released]

  # The statuses that hold, among the known ones.
  @holding @statuses -- @not_holding

  postgres do
    table "backup_operation_holds"
    repo KilnCMS.Repo

    references do
      reference :organization, on_delete: :nilify
    end

    custom_indexes do
      index [:status], name: "backup_operation_holds_status_index"
      index [:operation_ref], name: "backup_operation_holds_operation_ref_index"
    end
  end

  # What an admin of a site sees of its holds (`:org_holds`), however the
  # field is asked for: the read's select can't limit an `Ash.load` on a row
  # it gave. Private fields too (`:include`; the default shows them to
  # everyone), since `keep_token` is one.
  field_policies do
    private_fields :include

    field_policy [:status, :stamp, :operation] do
      authorize_if always()
    end

    field_policy [
      :org_id,
      :inserted_at,
      :components,
      :run_id,
      :chain_id,
      :behind_chain_id,
      :dir_id,
      :reused,
      :detail,
      :error,
      :claim_started_at,
      :operation_ref,
      :resolved_at,
      :operation_started_at,
      :finished_at,
      :updated_at
    ] do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # No person's, platform admin included. Besides a read, an update loads a
    # field its result lacks when the actor may see it, so this also keeps the
    # token out of what `:release` returns.
    field_policy :keep_token do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end
  end

  actions do
    defaults [:read]

    # Retention's read (`Retention.Policy.current/0`): every hold that holds
    # a stamp. Names the statuses that don't hold (see "What it holds").
    read :held_stamps do
      filter expr(not is_nil(stamp) and status not in ^@not_holding)
      prepare build(select: [:id, :stamp, :status])
    end

    # The same, for one stamp: retention's last look before a unit goes
    # (`Retention.recheck/2`).
    read :for_stamp do
      argument :stamp, :string, allow_nil?: false
      filter expr(stamp == ^arg(:stamp) and status not in ^@not_holding)

      prepare build(select: [:id, :stamp, :status])
    end

    # One hold by id, whatever its status: `Before` re-reading the row a
    # transition it attempted was refused on.
    read :by_id

    # The holds still on their way (the sweeper, and `Before` re-reading one).
    # Names its statuses: an unknown one is no transition's to make.
    read :open_holds do
      filter expr(status in [:waiting, :ready, :running])
    end

    # The holds of one editor operation (`KilnCMS.Backups.Before.Operations`):
    # how many backups it has had, saved across its attempts.
    read :by_operation do
      argument :operation_ref, :uuid, allow_nil?: false
      filter expr(operation_ref == ^arg(:operation_ref))
    end

    # The editor's own read (#2228 PR 3): an admin of `organization_id` sees
    # its site's holds, the status, stamp and operation only (and the id).
    read :org_holds do
      argument :organization_id, :uuid, allow_nil?: false
      filter expr(org_id == ^arg(:organization_id))
      prepare {SelectOnly, fields: [:id, :status, :stamp, :operation]}
      prepare build(sort: [inserted_at: :desc, id: :desc], limit: 50)
    end

    create :open do
      accept [:operation, :org_id, :detail, :components, :operation_ref]
      change set_attribute(:status, :waiting)
    end

    # The chain whose run will be the backup, once it is known: at once for
    # a request that started one, later for one that queued or folded (which
    # records first the chain it waits behind).
    update :adopt_chain do
      accept [:chain_id, :behind_chain_id, :run_id]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:waiting]}
    end

    update :resolve do
      accept [:stamp, :run_id, :dir_id, :chain_id, :reused]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:waiting]}
      change set_attribute(:status, :ready)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
      change {SyncHolds, what: "a pre-operation backup was held"}
    end

    update :fail_backup do
      accept [:error]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:waiting]}
      change set_attribute(:status, :backup_failed)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
    end

    # A claim begins: the token its `.keep` will hold, saved before the file
    # exists and never replaced (`KeepTokenOnce`), and when; or why the
    # set couldn't be held with one. The status stays `:ready`.
    update :record_keep do
      accept [:keep_token, :claim_started_at, :error]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:ready]}
      change KeepTokenOnce
    end

    # The operation claims its hold. From `:ready` only: a hold the sweeper
    # moved meanwhile is not the operation's any more. With its token saved,
    # unless the operator's override (`allow_unpinned`) follows a `.keep`
    # failure.
    update :start_operation do
      accept []
      argument :allow_unpinned, :boolean, allow_nil?: false, default: false
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:ready], token: :saved}
      change set_attribute(:status, :running)
      change set_attribute(:operation_started_at, &DateTime.utc_now/0)
    end

    update :succeed do
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      # Also from an `:operation_failed` the sweeper set on a hold that ran
      # too long (`swept:stuck`), or whose job it judged killed
      # (`swept:killed`, #3840): a late success still ends it.
      # Never from `swept:claim`: that row was never `:running`, so a success
      # can't be its own.
      change {From,
              from: [:running],
              also: [operation_failed: "swept:stuck", operation_failed: "swept:killed"]}

      change set_attribute(:status, :succeeded)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
      change {SyncHolds, what: "a pre-operation hold ended"}
      change QueueKeepRelease
    end

    # Also from `:ready`, for the sweeper alone: a claim that saved its token
    # and was interrupted (`swept:claim`).
    update :fail_operation do
      accept [:error]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:running], claimed: [ready: "swept:claim"]}
      change set_attribute(:status, :operation_failed)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
    end

    # Only while no token is saved, judged on the locked row: once one is, its
    # `.keep` may exist and its operation may have run, so only a success or a
    # platform admin ends the hold.
    update :abandon do
      accept [:error]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:ready], token: :none}
      change set_attribute(:status, :abandoned)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
      change {SyncHolds, what: "a pre-operation hold ended"}
      change QueueKeepRelease
    end

    # The operation is known not to have started, and won't: its own job's
    # claim was refused (or the job stopped before claiming), and only that
    # job claims the hold. From `:ready` only, token saved or not, judged on
    # the locked row: a hold that is `:running` may have run its operation.
    # Ends it as `:abandoned`, which every release since the table knows as
    # ended (its `.keep` release included), keeping why in `error`
    # (`refused:<kind>`), with no platform admin needed. A `.keep` the refused
    # claim made goes as for any end.
    update :refuse do
      accept [:error]
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:ready]}
      change set_attribute(:status, :abandoned)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
      change {SyncHolds, what: "a pre-operation hold ended"}
      change QueueKeepRelease
    end

    # A platform admin releases a failed operation's hold: from
    # `:operation_failed` only. In a status this release doesn't know, what
    # became of the operation (or whether it is running) isn't known either,
    # so that hold stays for a release that knows it.
    update :release do
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      change {From, from: [:operation_failed]}
      change set_attribute(:status, :released)
      change set_attribute(:finished_at, &DateTime.utc_now/0)
      change RecordRelease
      change {SyncHolds, what: "a pre-operation hold was released"}
      change {QueueKeepRelease, hide_token?: true}
    end
  end

  policies do
    # Instance-wide, tenant-less: the global-role check, NOT `OrgAdmin`.
    policy action(:read) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Retention's, the sweeper's and `Before`'s reads: the system actor's
    # alone, platform admin refused.
    policy action([:held_stamps, :for_stamp, :open_holds, :by_id, :by_operation]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # The editor's read: an admin of the organization the argument names,
    # judged by the effective tier, never by the request's tenant.
    policy action(:org_holds) do
      authorize_if KilnCMS.Accounts.Checks.AdminOfMembershipOrg
    end

    # The transitions: closed to every person, platform admin included.
    policy action([
             :open,
             :adopt_chain,
             :resolve,
             :fail_backup,
             :record_keep,
             :start_operation,
             :succeed,
             :fail_operation,
             :abandon,
             :refuse
           ]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # The one write a person makes: a platform admin, so a person is on every
    # `backup_hold_released` event. Not the system actor.
    policy action(:release) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Any action not named above matches no policy and is forbidden.
  end

  attributes do
    uuid_primary_key :id

    # A `KnownAtom` from the first release: the list grows.
    attribute :operation, KilnCMS.Types.KnownAtom do
      allow_nil? false
      constraints one_of: @operations
      public? true
    end

    # Decides what retention may delete: see "What it holds".
    attribute :status, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :waiting
      constraints one_of: @statuses
      public? true
    end

    # What the backup must cover. Default: the database. A `KnownAtom`: a
    # component of a later release mustn't fail retention's read of the
    # holds, and never counts as verified or there (`Before.Holds`,
    # `Before.SetFiles`).
    attribute :components, {:array, KilnCMS.Types.KnownAtom} do
      allow_nil? false
      default [:db]
      constraints items: [one_of: [:db, :media]], min_length: 1
      public? true
    end

    # The held set's stamp, once resolved.
    attribute :stamp, :string do
      constraints match: ~r/\A\d{8}-\d{6}\z/, max_length: KilnCMS.Limits.identifier()
      public? true
    end

    attribute :run_id, :uuid, public?: true
    attribute :chain_id, :uuid, public?: true

    # The chain a request that queued or folded waited behind: never the
    # hold's backup, though its run may open after the hold did.
    attribute :behind_chain_id, :uuid, public?: true

    # The `.kiln-dir-id` of the directory holding the set (the run's).
    attribute :dir_id, :uuid, public?: true

    # Whether an earlier verified backup was used instead of a new one.
    attribute :reused, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :org_id, :uuid, public?: true

    # The editor operation this hold is a backup for (one Empty trash, one
    # form delete): an operation may take up to three backups, one hold
    # each. Nil on holds opened by nothing but `Before.start/2`.
    attribute :operation_ref, :uuid, public?: true

    # A count (items emptied, submissions deleted), never a name.
    attribute :detail, :integer do
      constraints min: 0
      public? true
    end

    # A kind or a module name, never message text.
    attribute :error, :string do
      constraints max_length: 120
      public? true
    end

    # What this hold's own `.keep` holds (`KilnCMS.Backups.Before.Keep`):
    # saved before the file is created, and never replaced. Enough to delete
    # that file, so it is never shown, logged or put in a job.
    attribute :keep_token, :string do
      constraints match: ~r/\Akiln-keep:v1:hold:[0-9a-f]{32}\z/,
                  max_length: KilnCMS.Limits.identifier()

      sensitive? true
      public? false
    end

    # When the latest claim began: what the sweeper times an interrupted one
    # from (`updated_at` also moves on a recorded error).
    attribute :claim_started_at, :utc_datetime_usec, public?: true

    attribute :resolved_at, :utc_datetime_usec, public?: true
    attribute :operation_started_at, :utc_datetime_usec, public?: true
    attribute :finished_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end

  identities do
    # One hold per backup set, ever, whatever became of it (nil until
    # resolved): two holds never share a `.keep`.
    identity :unique_stamp, [:stamp]
  end

  @doc "Every operation a hold may be for."
  @spec operations() :: [atom()]
  def operations, do: @operations

  @doc "Every status."
  @spec statuses() :: [atom()]
  def statuses, do: @statuses

  @doc "The known statuses that hold a stamp."
  @spec holding_statuses() :: [atom()]
  def holding_statuses, do: @holding

  @doc """
  Whether `status` holds its stamp: a holding status, or one this release
  doesn't know.
  """
  @spec holding?(term()) :: boolean()
  def holding?(%KilnCMS.Types.UnknownAtom{}), do: true
  def holding?(status), do: status in @holding

  @doc """
  Whether a platform admin may release a hold in `status`. Never in one this
  release doesn't know, though that one holds (`holding?/1`).
  """
  @spec releasable?(term()) :: boolean()
  def releasable?(status), do: status == :operation_failed
end
