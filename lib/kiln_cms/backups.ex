defmodule KilnCMS.Backups do
  @moduledoc """
  In-app backups (#484): what the last one was, and running a new one.

  Kiln's backups have always been `scripts/backup.sh` on cron — solid for a
  self-hoster with shell access, and completely invisible to everyone else.
  Two ecosystems say that isn't enough (Akeeba is Joomla's most-installed
  extension outright, UpdraftPlus is top-10 on WordPress), and the thing they
  are really selling is not a novel dump format. It is *knowing*.

  So the shape here is visibility first:

    * `status/0` reads a **manifest** written by whichever path last ran, so
      the console can say when the last backup was, how big it was, and
      whether it verified — including for a cron run this application never
      saw. Since #2219 it says so per component (database, media), from the
      run history and the manifest together.
    * `request/2` asks for one, from the app: a chain of Oban jobs, one per
      step, behind a cluster-wide lock (#2218; `KilnCMS.Backups.Chain`).

  ## Starting a backup

  Every entry point goes through `request/2` with an actor: the Backups page's
  "Back up now" and "Resume" buttons (as the platform admin), a legacy
  `KilnCMS.Backups.Worker` job and the console's `Worker.run/3` (as
  `system/0`). In-app schedules (part of #2219) go through
  `request_scheduled/3` instead, as `system/0` (`KilnCMS.Backups.Scheduler`),
  which claims each schedule's window with the request. A request while a backup runs
  queues behind it; at most one waits, and later requests of the same kind fold
  into that one (a different kind is refused: `KilnCMS.Backups.Chain.request/1`).
  `scripts/backup.sh` runs outside the application and does not take the lock.

  A partly off-site run is sent again to the destinations it missed with
  `resend_offsite/2` (#2949; `KilnCMS.Backups.Resend`), which takes the same
  lock and is refused while it is held.

  A request may cover only some components (#2219):
  `request([components: [:db]], actor)` backs up the database alone. A
  request folding into a queued one widens it to both requests' components.

  ## The shell scripts stay canonical

  `scripts/backup.sh` and `scripts/restore.sh` remain the documented ops path,
  and this module produces the same format: the same
  `pg_dump --format=custom --no-owner --no-privileges` dump named
  `kiln-db-<stamp>.dump`, media archives named `kiln-media-<stamp>.tar.gz`
  under the same `db/` and `media/` directories, the same
  `.partial`-then-rename discipline, the same `pg_restore --list` verification.
  Media too (#2218): a library bigger than one part is written, by this module
  (`KilnCMS.Backups.MediaArchive`) and by `backup.sh` alike, as independent
  `kiln-media-<stamp>.partNN.tar.gz` parts, with the same membership, names,
  sidecar and manifest entries. Both are read by `scripts/restore.sh` and by
  this module.

  That constraint is why `run/1` shells out to `pg_dump` rather than
  implementing a dump in Elixir. A hand-rolled logical export would be a
  second format with a second restore procedure, and the restore path is
  exactly where a backup system earns its keep.

  ## Restore is not here

  Deliberately. In-app restore is where Akeeba-class complexity and risk live:
  it means taking the application down, replacing the database underneath a
  running BEAM, and having a credible answer when it fails halfway. Restoring
  is done on the host with `scripts/restore.sh`; `docs/backups.md` has the
  steps and the drill.

  `bin/backup preflight` (`KilnCMS.Backups.Restore.Preflight`, part of
  #2226) checks one backup first. Given a stamp, it works without a run or a
  database; a run id needs the database. It restores nothing and is designed
  not to change anything. A good result doesn't mean a restore will work.

  ## Downloading a backup's files (part of #2225)

  A platform admin may download a run's local files, one at a time:
  `check_download/3` checks (the History page's click) and `download/4`
  checks again and records `backup_downloaded` in the instance log before it
  hands back the path to send. Never while the console shares an origin with
  several organizations' sites (`download_refusal/0`).

  ## While the console shares an origin (threat model, residual 16)

  With `KILN_CONSOLE_HOST` unset and more than one organization, a site's
  injected head/footer HTML runs on the console's origin, with the session
  of any platform admin who visits that site. So everything a browser can
  ask for that sends a backup somewhere, or changes where one goes, is
  refused server-side then, failing closed on an org count that can't be
  read (`console_origin_refusal/1`): downloads, a person's backup, resume
  and re-send, and adding, changing, testing or trusting a destination.
  Scheduled backups, the step chain, a release console and `bin/backup` run
  as `system/0` and are never refused.
  """

  use Ash.Domain

  alias KilnCMS.Backups.{
    Artifact,
    Chain,
    Checksum,
    Destination,
    DestinationConfig,
    DirId,
    Heartbeat,
    Lock,
    Manifest,
    PgUrl,
    Recorder,
    Redact,
    Refused,
    Run,
    Schedule,
    Scheduler,
    StepWorker,
    WorkState
  }

  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.Backups.Schedule.Window

  require Ash.Expr
  require Ash.Query
  require Logger

  resources do
    resource KilnCMS.Backups.Run do
      # Every write but `cancel_run` is the `:backups` system actor's
      # (`system/0`): the worker, the importer, retention and
      # `reconcile_stale_runs/0`. The history page reads `run_history` and
      # calls `cancel_run` as a platform admin.
      define :start_run, action: :start
      define :skip_run, action: :skip
      define :record_run_progress, action: :record_progress
      define :finish_run, action: :finish
      define :fail_run, action: :fail
      define :record_run_interrupted, action: :record_interrupted
      define :resume_run, action: :resume
      define :note_run_resume_refused, action: :note_resume_refused, args: [:reason]
      define :import_run, action: :import
      define :register_found_run, action: :register_found
      define :rescan_backups, action: :rescan
      define :list_runs, action: :read
      define :run_history, action: :history
      define :get_run, action: :read, get_by: [:id]
      define :get_run_by_stamp, action: :by_stamp, args: [:stamp], not_found_error?: false
      define :list_runs_sent_to_destination, action: :sent_to_destination, args: [:key]
      define :list_run_prune_windows, action: :prune_windows, args: [:after]
      define :newest_imported_run, action: :newest_import, not_found_error?: false
      define :list_running_runs, action: :running
      define :mark_run_pruned, action: :mark_pruned
      define :list_interrupted_imports, action: :interrupted_imports
      define :reevaluate_interrupted_run, action: :reevaluate_interrupted
      define :cancel_run, action: :cancel
      define :cancel_run_resume, action: :cancel_resume
      define :begin_run_resend, action: :begin_resend
      define :record_run_resend, action: :record_resend
      define :cancel_run_resend, action: :cancel_resend
      define :check_backup_download, action: :check_download, args: [:run_id, :file]
      define :download_backup_file, action: :download, args: [:run_id, :file]
    end

    resource KilnCMS.Backups.Lock do
      # `request_backup` is every entry point that starts a backup; the
      # platform admin reads `backup_lock` for the in-flight strip. The rest
      # are the step chain's, as `system/0`, inside the lock transaction.
      define :request_backup, action: :request
      define :request_scheduled_backup, action: :request_scheduled
      define :request_backup_resend, action: :request_resend, args: [:stamp]
      define :backup_lock, action: :read, get?: true, not_found_error?: false
      define :ensure_backup_lock, action: :ensure
      define :hold_backup_lock, action: :hold
      define :hold_backup_lock_for_resend, action: :hold_resend
      define :move_backup_lock, action: :move
      define :mark_backup_lock_executing, action: :mark_executing
      define :mark_backup_lock_finishing, action: :finishing
      define :clear_backup_lock, action: :clear
      define :queue_backup_request, action: :queue_waiting
      define :fold_backup_request, action: :fold
      define :reclaim_stale_backups, action: :reclaim_stale
    end

    resource KilnCMS.Backups.Schedule do
      # A platform admin lists and manages schedules (part of #2219); the
      # window writes are the scheduler's, as `system/0`, inside the lock
      # transaction (`request_scheduled/3`).
      define :list_backup_schedules, action: :read
      define :get_backup_schedule, action: :read, get_by: [:id], not_found_error?: false
      define :create_backup_schedule, action: :create
      define :update_backup_schedule, action: :update
      define :destroy_backup_schedule, action: :destroy
      define :claim_backup_schedule_window, action: :claim_window
      define :refuse_backup_schedule_window, action: :refuse_window
      define :note_backup_schedule_deferred, action: :note_deferred
      # What a ping did (#2229), as `system/0`, by `KilnCMS.Backups.PingWorker`.
      define :record_backup_schedule_ping, action: :record_ping
    end

    resource KilnCMS.Backups.DestinationConfig do
      # A platform admin lists and manages destinations (#2220); the step
      # chain reads the enabled ones as `system/0`, and `test_destination/2`
      # records a Test's result as `system/0` after reading the row as the
      # admin.
      define :list_backup_destinations, action: :read
      define :get_backup_destination, action: :read, get_by: [:id], not_found_error?: false
      define :create_backup_destination, action: :create
      define :update_backup_destination, action: :update
      define :reorder_backup_destination, action: :reorder
      define :destroy_backup_destination, action: :destroy
      define :list_enabled_backup_destinations, action: :enabled
      define :record_backup_destination_test, action: :record_test_result
      define :adopt_backup_directories, action: :adopt_directories

      # A platform admin trusting an SFTP server's host key (#2222), with
      # what `scan_destination_host_key/2` read.
      define :trust_backup_destination_host_key,
        action: :trust_host_key,
        args: [:algorithm, :fingerprint, :how]

      # An SFTP contact refused for another host key (#3427), as `system/0`,
      # by `Destination.Sftp.HostKeyAlert.refused/2`.
      define :record_backup_destination_host_key_refused,
        action: :record_host_key_refused,
        args: [:fingerprint]
    end

    resource KilnCMS.Backups.NodeBeat do
      # The heartbeat's, as `system/0`.
      define :beat_node, action: :beat
      define :list_node_beats, action: :read
      define :list_live_node_beats, action: :live, args: [:within_s]
      define :get_node_beat, action: :read, get_by: [:node], not_found_error?: false
      define :prune_node_beats, action: :prune, require_reference?: false
    end

    resource KilnCMS.Backups.Notice do
      # System-only (#2487): `KilnCMS.Backups.Notices` writes, `status/0` reads.
      define :list_backup_notices, action: :read
      define :report_backup_notice, action: :report

      define :clear_backup_notices,
        action: :clear,
        args: [:kind, :scope],
        require_reference?: false
    end

    resource KilnCMS.Backups.Upload do
      # System-only (#2223): `KilnCMS.Backups.Uploads` reads and writes.
      define :list_backup_uploads, action: :read
      define :open_backup_upload, action: :open

      define :get_open_backup_upload,
        action: :open_for,
        args: [:destination_key, :subdir, :name],
        not_found_error?: false

      define :list_owed_backup_uploads, action: :owed, args: [:destination_key, :idle_before]
      define :claim_backup_upload, action: :claim, args: [:job_id, :attempt]
      define :save_backup_upload_checkpoint, action: :save_checkpoint
      define :note_backup_upload_error, action: :note_error
      define :complete_backup_upload, action: :complete, args: [:job_id, :attempt]
      define :abandon_backup_upload, action: :abandon
      define :mark_backup_upload_aborted, action: :mark_aborted
      define :purge_backup_uploads, action: :purge, args: [:before], require_reference?: false
    end

    resource KilnCMS.Backups.OperationHold do
      # A backup held out of retention until its operation succeeds (#2228).
      # Every write but `release_backup_operation_hold` (a platform admin's)
      # is the `:backups` system actor's (`KilnCMS.Backups.Before`, the
      # sweeper); retention reads `list_held_backup_stamps`.
      define :list_backup_operation_holds, action: :read
      define :list_held_backup_stamps, action: :held_stamps
      define :list_backup_operation_holds_for_stamp, action: :for_stamp, args: [:stamp]
      define :list_open_backup_operation_holds, action: :open_holds

      define :get_open_backup_operation_hold,
        action: :open_holds,
        get_by: [:id],
        not_found_error?: false

      define :get_backup_operation_hold,
        action: :by_id,
        get_by: [:id],
        not_found_error?: false

      define :list_org_backup_operation_holds, action: :org_holds, args: [:organization_id]
      define :open_backup_operation_hold, action: :open
      define :adopt_backup_operation_hold_chain, action: :adopt_chain
      define :resolve_backup_operation_hold, action: :resolve
      define :fail_backup_operation_hold_backup, action: :fail_backup
      define :record_backup_operation_hold_keep, action: :record_keep
      define :start_backup_operation_hold, action: :start_operation
      define :succeed_backup_operation_hold, action: :succeed
      define :fail_backup_operation_hold, action: :fail_operation
      define :abandon_backup_operation_hold, action: :abandon
      define :refuse_backup_operation_hold, action: :refuse

      define :list_backup_operation_holds_for_operation,
        action: :by_operation,
        args: [:operation_ref]

      define :release_backup_operation_hold, action: :release
    end
  end

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor the backup pipeline runs as (#2217): the worker that records a run,
  the importer that turns cron-made backups into rows, and
  `reconcile_stale_runs/0`.

  A `KilnCMS.SystemActor` labelled `:backups`, admitted by name on
  `KilnCMS.Backups.Run` for exactly the actions those callers use (see
  `docs/policy-matrix.md`, "The system actor") rather than `authorize?: false`.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:backups)
      actor -> actor
    end
  end

  @doc false
  # Test seam, as `KilnCMS.Billing.with_actor/2`: run `fun` with `system/0`
  # answering `actor` in this process, so a test can take the grant away and
  # prove the importer and the stale sweep fail CLOSED. Process-local; nothing
  # on a request path calls it.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  # Test seam (#2225): `config/test.exs` sets `:backup_freshness_test_seam`,
  # and only then is this compiled in, so a release build carries no seam. A
  # test calls `fail_freshness_runs/0` and the freshness read of the run
  # history answers `{:error, _}` in that process alone (async-safe), which
  # an unloadable row used to do before `Run.origin` became a `KnownAtom`.
  if Application.compile_env(:kiln_cms, :backup_freshness_test_seam, false) do
    @freshness_fault {__MODULE__, :freshness_fault}

    @doc false
    @spec fail_freshness_runs() :: :ok
    def fail_freshness_runs do
      Process.put(@freshness_fault, true)
      :ok
    end

    defp freshness_fault do
      if Process.get(@freshness_fault),
        do: {:error, %RuntimeError{message: "freshness read failed (test seam)"}},
        else: :ok
    end
  else
    defp freshness_fault, do: :ok
  end

  # A Test waits this long for the destination at most.
  @destination_test_timeout :timer.seconds(30)

  @doc """
  How long a Test waits for the destination at most, in milliseconds
  (`test_destination/2`'s default `:timeout`). Retention reads it to date a
  Test recorded before `last_tested_at` meant its start (#3427).
  """
  @spec destination_test_timeout() :: pos_integer()
  def destination_test_timeout, do: @destination_test_timeout

  @doc """
  Tests the stored destination `id` (#2220), behind the Destinations tab's
  **Test** button: the adapter's `test/1` (write a probe file, read it back,
  remove it), then the outcome recorded on the row.

    1. The row is read as `opts[:actor]` with `authorize_with: :error`, so
       anyone but a platform admin is refused before any file or network I/O.
    2. `test/1` runs through `KilnCMS.Backups.Destination.call/4`, bounded to
       30 seconds (`opts[:timeout]` overrides it), its error scrubbed of the
       destination's secrets. Nothing here opens a transaction: call it
       outside one, so a slow destination holds no database connection.
    3. The outcome (ok or the error, and the node it ran on) is recorded as
       `system/0` through `:record_test_result`, audited as
       `backup_destination_tested` with the admin as its actor. Its time is
       when the call began, taken before the row is read, and a passing
       SFTP Test records the host key fingerprint it connected under, the
       one trusted when the row was read (#3427).

  Credentials no key decrypts, or an uninstalled adapter, are a failed Test
  with that reason, recorded like any other.

  Once the row is read (so a non-admin is still refused as forbidden), and
  before the adapter is called, `{:error, :console_shares_origin}` while
  the console shares an origin with several organizations' sites
  (`console_origin_refusal/1`).

  Returns `{:ok, destination}`: this Test's own outcome (`last_test_ok`,
  `last_test_error`, `last_test_node`, `last_test_fingerprint` and
  `last_tested_at`) on the row as it is after the Test, read again as the
  admin, so an edit, a key trusted or a refusal recorded while it ran is in
  it (#3768). When that read fails, the rest is as it was when the Test
  began. `{:error, :not_found}` for no
  such row; `{:error, %Ash.Error.Forbidden{}}` for an actor who may not read
  it; or the record write's error.
  """
  @spec test_destination(String.t(), keyword()) ::
          {:ok, KilnCMS.Backups.DestinationConfig.t()} | {:error, term()}
  def test_destination(id, opts) do
    actor = Keyword.fetch!(opts, :actor)
    timeout = Keyword.get(opts, :timeout, @destination_test_timeout)
    # Before the read: a key trusted after it is one this Test never saw.
    started_at = DateTime.utc_now()

    with {:ok, %DestinationConfig{} = destination} <-
           found(get_backup_destination(id, actor: actor, authorize_with: :error)),
         :ok <- origin_ok(actor) do
      result =
        destination
        |> run_destination_test(timeout)
        |> Map.put(:started_at, started_at)

      with {:ok, tested} <-
             record_backup_destination_test(destination, result,
               actor: system(),
               context: %{tested_by: actor}
             ),
           do: {:ok, as_it_is_now(tested, actor)}
    end
  end

  @test_fields [
    :last_test_ok,
    :last_test_error,
    :last_test_node,
    :last_test_fingerprint,
    :last_tested_at
  ]

  # The update answers the row read before the Test with the result merged
  # in. The outcome stays this Test's: another may have been recorded since.
  defp as_it_is_now(tested, actor) do
    case get_backup_destination(tested.id, actor: actor, authorize_with: :error) do
      {:ok, %DestinationConfig{} = now} -> Map.merge(now, Map.take(tested, @test_fields))
      _gone_or_unreadable -> tested
    end
  end

  defp found({:ok, nil}), do: {:error, :not_found}
  defp found(other), do: other

  @doc """
  Tests the env destination, `BACKUP_RCLONE_REMOTE` (#2952), behind the
  **Test** button on its read-only row: the same check as a stored Rclone
  destination's (`test/1`: write a probe file, read it back, remove it),
  bounded and scrubbed the same way.

    1. Only someone who may add a destination may test it
       (`can_create_backup_destination?/2`: a platform admin); anyone else
       is refused with `Ash.Error.Forbidden` before any file or network I/O.
       Not the read's helper: a refused read is an empty one, so it always
       answers yes.
    2. The remote is read from the environment now, its connection-string
       credentials split out as secrets, so `Destination.call/4` scrubs them
       from the error (`Destination.resolve/1`). The remote itself is never
       returned, only its redacted label.
    3. Nothing is recorded: the env destination has no row. Call it outside
       a transaction.

  Returns `{:ok, %{ok: boolean, error: text | nil, node: text, label: text,
  at: DateTime}}`, `{:error, :not_set}` when `BACKUP_RCLONE_REMOTE` is
  unset, or `{:error, :console_shares_origin}` (`console_origin_refusal/1`),
  checked after step 1 and before the remote is read.
  """
  @spec test_env_destination(keyword()) ::
          {:ok,
           %{
             ok: boolean(),
             error: String.t() | nil,
             node: String.t(),
             label: String.t(),
             at: DateTime.t()
           }}
          | {:error, :not_set | :console_shares_origin | Ash.Error.Forbidden.t()}
  def test_env_destination(opts) do
    actor = Keyword.fetch!(opts, :actor)
    timeout = Keyword.get(opts, :timeout, @destination_test_timeout)

    with :ok <- may_test_env(actor),
         :ok <- origin_ok(actor),
         %{} = entry <- Destination.env_destination() || {:error, :not_set} do
      outcome =
        case Destination.resolve(entry) do
          {:ok, config} -> Destination.call(config, :test, [], timeout: timeout)
          {:error, :removed} -> {:error, :not_set}
          {:error, _reason} = error -> error
        end

      env_test_result(entry, outcome)
    end
  end

  defp may_test_env(actor) do
    if can_create_backup_destination?(actor, %{}),
      do: :ok,
      else: {:error, forbidden_error(actor)}
  end

  # The remote changed between reading the entry and resolving it.
  defp env_test_result(_entry, {:error, :not_set}), do: {:error, :not_set}

  defp env_test_result(entry, outcome) do
    {ok?, error} =
      case outcome do
        :ok -> {true, nil}
        {:ok, _value} -> {true, nil}
        {:error, reason} -> {false, reason |> Destination.format_reason() |> Redact.text([], 500)}
      end

    {:ok,
     %{
       ok: ok?,
       error: error,
       node: to_string(node()),
       label: entry["label"],
       at: DateTime.utc_now()
     }}
  end

  # A scan connects this long at most per host key type, and as long as
  # every type a pasted fingerprint is looked for under takes, in all.
  @host_key_connect_timeout :timer.seconds(10)
  @host_key_scan_timeout :timer.seconds(30)
  @host_key_match_timeout :timer.seconds(90)

  @doc """
  Reads the host key the SFTP destination `id`'s server offers (#2222, ADR
  0079), behind the Destinations tab's **Check host key**: connects, records
  the key the server signs with, and refuses it, so no password or key is
  ever sent.

    1. The row is read as `opts[:actor]` with `authorize_with: :error`, and
       the actor must be allowed to trust a key
       (`can_trust_backup_destination_host_key?/2`, a platform admin): anyone
       else is refused before any network I/O.
    2. Without `opts[:fingerprint]` it reads the key the server prefers;
       with one (what the admin expects, from `ssh-keygen -lf`), it asks for
       each type Kiln trusts in turn until one matches, and answers
       `{:error, :no_match}` when none does.
    3. Bounded through `KilnCMS.Backups.Destination.call/4` (30 s, or 90 s
       for a fingerprint: six types at 10 s each). Nothing is written: the
       admin trusts what this answered with
       `trust_backup_destination_host_key/5`.

  Returns `{:ok, %{algorithm: type, fingerprint: fingerprint,
  previous_fingerprint: stored_or_nil, scanned_for: server}}`, where
  `scanned_for` is the server and login the key was read from
  (`Sftp.Target.server/1`), which trusting it must pass back;
  `{:error, :console_shares_origin}` (`console_origin_refusal/1`, checked
  after step 1 and before any network I/O), `{:error, :not_found}`,
  `{:error, :not_sftp}`,
  `{:error, %Ash.Error.Forbidden{}}`, or the scan's error.
  """
  @spec scan_destination_host_key(String.t(), keyword()) ::
          {:ok,
           %{
             algorithm: String.t(),
             fingerprint: String.t(),
             previous_fingerprint: String.t() | nil,
             scanned_for: map()
           }}
          | {:error, term()}
  def scan_destination_host_key(id, opts) do
    actor = Keyword.fetch!(opts, :actor)

    with {:ok, %DestinationConfig{} = row} <-
           found(get_backup_destination(id, actor: actor, authorize_with: :error)),
         :ok <- may_trust(actor, row),
         :ok <- origin_ok(actor),
         :ok <- sftp(row),
         {:ok, {algorithm, fingerprint}} <- scan_host_key(row, Keyword.get(opts, :fingerprint)) do
      {:ok,
       %{
         algorithm: algorithm,
         fingerprint: fingerprint,
         previous_fingerprint: (row.host_key || %{})["fingerprint"],
         scanned_for: KilnCMS.Backups.Destination.Sftp.Target.server(row.settings)
       }}
    end
  end

  defp may_trust(actor, row) do
    # The policy reads no argument: any well-formed ones ask the question.
    if can_trust_backup_destination_host_key?(
         actor,
         row,
         "ssh-ed25519",
         "SHA256:" <> String.duplicate("A", 43),
         :scanned,
         %{scanned_for: %{}}
       ),
       do: :ok,
       else: {:error, forbidden_error(actor)}
  end

  defp forbidden_error(actor) do
    if ConsoleOrigin.withholds?(actor),
      do: :console_shares_origin,
      else: Ash.Error.Forbidden.exception([])
  end

  defp sftp(%DestinationConfig{kind: "sftp"}), do: :ok
  defp sftp(_row), do: {:error, :not_sftp}

  # Settings only: a scan sends no credential, so none is decrypted.
  defp scan_host_key(row, nil) do
    config = %Kiln.BackupDestination.Config{id: row.id, kind: row.kind, settings: row.settings}

    Destination.call(config, :scan, [nil, [timeout: @host_key_connect_timeout]],
      timeout: @host_key_scan_timeout
    )
  end

  defp scan_host_key(row, expected) do
    config = %Kiln.BackupDestination.Config{id: row.id, kind: row.kind, settings: row.settings}

    Destination.call(config, :match, [expected, [timeout: @host_key_connect_timeout]],
      timeout: @host_key_match_timeout
    )
  end

  defp run_destination_test(destination, timeout) do
    node = to_string(node())

    config = DestinationConfig.to_config(destination)

    outcome =
      with {:ok, config} <- config do
        Destination.call(config, :test, [], timeout: timeout)
      end

    case outcome do
      :ok ->
        %{ok: true, error: nil, node: node, fingerprint: tested_fingerprint(config)}

      {:ok, _value} ->
        %{ok: true, error: nil, node: node, fingerprint: tested_fingerprint(config)}

      {:error, reason} ->
        %{ok: false, error: Destination.format_reason(reason), node: node}
    end
  end

  # The SFTP key the Test ran under: the adapter connects only to a server
  # offering exactly it (#3427). `nil` for any other kind.
  defp tested_fingerprint(
         {:ok, %Kiln.BackupDestination.Config{kind: "sftp", settings: settings}}
       ),
       do: settings[Destination.Sftp.fingerprint_key()]

  defp tested_fingerprint(_config), do: nil

  @boot_id_key {__MODULE__, :boot_id}

  @doc """
  This boot of this node: a random id set once when the application starts
  (`init_boot_id/0`). A step job stamps it on the lock when it begins, so a
  node that restarted under the same name is told apart from one still running
  the step (`KilnCMS.Backups.Chain.reclaim_stale/0`).
  """
  @spec boot_id() :: String.t()
  def boot_id do
    case :persistent_term.get(@boot_id_key, nil) do
      nil -> init_boot_id()
      id -> id
    end
  end

  @doc false
  # Called from `KilnCMS.Application.start/2`, before any job can run.
  @spec init_boot_id() :: String.t()
  def init_boot_id do
    id = Ash.UUID.generate()
    :persistent_term.put(@boot_id_key, id)
    id
  end

  # How long past the worker's own timeout a `running` run may sit before it is
  # presumed dead: slack for a slow final write, and for a node whose clock
  # lags the one that started the run.
  @stale_grace_minutes 15

  @doc """
  Fail every `running` run that can no longer be running (#2217), and return how
  many.

  **Time-based, not Oban-state-based**: a run is stale when nothing has touched
  it for longer than a step's timeout (`StepWorker.timeout/1`) plus
  #{@stale_grace_minutes} minutes before `now`, whatever Oban says (see
  `run_stale?/2`). The job was killed or the node stopped; the run says so. The
  run the backup lock holds is never touched: its chain is alive, however long
  a step takes, until the lock says otherwise.

  Reads and writes as `system/0` and fails closed: a revoked grant raises
  instead of reporting "nothing stale". Callers on a request or job tail wrap it.
  """
  @spec reconcile_stale_runs(DateTime.t()) :: non_neg_integer()
  def reconcile_stale_runs(now \\ DateTime.utc_now()) do
    held = Chain.held_stamp()

    # One stale row failing to update must not strand the rest as `running`.
    for run <- list_running_runs!(actor: system(), authorize_with: :error),
        run.stamp != held,
        run_stale?(run, now),
        match?(
          {:ok, _},
          fail_run(
            run,
            %{error: "Interrupted: the job was killed or the node stopped"},
            actor: system()
          )
        ) do
      run
    end
    |> length()
  end

  @doc """
  Whether a `running` run has shown no sign of life for longer than the worker's
  timeout plus grace.

  Measured from the LATER of `started_at` and `updated_at`. A resumed run keeps
  the original attempt's `started_at` (possibly days old) and every progress
  write bumps `updated_at`, so going by `started_at` alone would fail a resumed
  run that is working, seconds after it began.
  """
  @spec run_stale?(Run.t(), DateTime.t()) :: boolean()
  def run_stale?(%Run{} = run, now \\ DateTime.utc_now()) do
    %{stale: cutoff} = resume_cutoffs(now)

    # No timestamp at all (a bare struct) is not evidence of anything: not stale.
    case Enum.filter([run.started_at, run.updated_at], &match?(%DateTime{}, &1)) do
      [] -> false
      times -> DateTime.compare(Enum.max(times, DateTime), cutoff) == :lt
    end
  end

  # How long a `running` run may go without a write before it counts as
  # stale: the worker's timeout plus grace.
  @doc false
  @spec stale_after_ms() :: pos_integer()
  def stale_after_ms do
    StepWorker.timeout(nil) + :timer.minutes(@stale_grace_minutes)
  end

  # The instants a resume is judged against, one definition for the early
  # check (`run_resumable?/2`) and the `:resume` action's UPDATE filter:
  # `stale`, before which a `running` run's last write makes it stale, and
  # `canceled`, before which a Cancel has settled (`Heartbeat.settled_after_ms/0`).
  @doc false
  @spec resume_cutoffs(DateTime.t()) :: %{stale: DateTime.t(), canceled: DateTime.t()}
  def resume_cutoffs(%DateTime{} = now) do
    %{
      stale: DateTime.add(now, -stale_after_ms(), :millisecond),
      canceled: DateTime.add(now, -Heartbeat.settled_after_ms(), :millisecond)
    }
  end

  @doc """
  Whether `run` is one a resume may re-open (#2218): an in-app run that `failed`
  or was `canceled`, or one that is `running` and `run_stale?/2`. Succeeded, skipped and imported
  runs, and a `running` one that is still being written to, are not.
  """
  @spec run_resumable?(Run.t(), DateTime.t()) :: boolean()
  def run_resumable?(run, now \\ DateTime.utc_now())

  def run_resumable?(%Run{origin: :app, status: :failed}, _now), do: true
  def run_resumable?(%Run{origin: :app, status: :canceled}, _now), do: true
  def run_resumable?(%Run{origin: :app, status: :running} = run, now), do: run_stale?(run, now)
  def run_resumable?(_run, _now), do: false

  @doc """
  The run a resume of `stamp` would re-open, or why there is none (#2218).

  Order matters and is the point: the stamp is checked against
  `\\A\\d{8}-\\d{6}\\z` BEFORE a path is built or a row is read, then a run for
  that stamp must exist and be resumable (`run_resumable?/2`), and only then is
  the filesystem consulted for `.work/<stamp>/state.json`. Every refusal is an
  `{:error, reason}`; nothing falls back to a fresh backup.

  Reasons: `:invalid_stamp`, `:in_flight` (the running backup is that stamp's,
  or a resume of it is about to start), `:no_such_run`,
  `{:not_resumable, status}` (a succeeded run, or one still running),
  `{:canceled_recently, seconds}` (#2538: canceled less than
  `Heartbeat.settled_after_ms/0` ago, so a step on a node that lost the
  database may still be stopping; `seconds` is how long is left, rounded up),
  `:no_state`.

  `lock: false` skips the `:in_flight` check: for the resume's own start step,
  which holds the lock on that stamp.
  """
  @spec resumable_run(term(), DateTime.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def resumable_run(stamp, now \\ DateTime.utc_now(), opts \\ []) do
    with :ok <- check_stamp(stamp),
         :ok <- check_not_held(stamp, Keyword.get(opts, :lock, true)),
         {:ok, run} <- fetch_run(stamp),
         :ok <- check_resumable(run, now),
         :ok <- check_settled(run, now),
         :ok <- check_state(stamp) do
      {:ok, run}
    end
  end

  defp check_stamp(stamp),
    do: if(WorkState.valid_stamp?(stamp), do: :ok, else: {:error, :invalid_stamp})

  defp check_not_held(_stamp, false), do: :ok

  defp check_not_held(stamp, true),
    do: if(Chain.held_stamp() == stamp, do: {:error, :in_flight}, else: :ok)

  defp fetch_run(stamp) do
    case get_run_by_stamp(stamp, actor: system()) do
      {:ok, %Run{} = run} -> {:ok, run}
      {:ok, nil} -> {:error, :no_such_run}
      {:error, _} = error -> error
    end
  end

  defp check_resumable(run, now),
    do: if(run_resumable?(run, now), do: :ok, else: {:error, {:not_resumable, run.status}})

  # A Cancel reaches the step's node through Oban's notifier, which a node cut
  # off from the database misses; that node stops the step itself, by its
  # heartbeat, within `Heartbeat.settled_after_ms/0` (#2538). Its file writes,
  # its prune and each upload it starts are fenced (#2818, #2819, #3041), but
  # an upload already under way is not, so a resume waits until then. A nil
  # `finished_at` (a row
  # canceled before it was recorded) is not evidence of a recent Cancel.
  defp check_settled(%Run{status: :canceled, finished_at: %DateTime{} = at}, now) do
    %{canceled: cutoff} = resume_cutoffs(now)

    case DateTime.diff(at, cutoff, :millisecond) do
      left when left > 0 -> {:error, {:canceled_recently, ceil(left / 1000)}}
      _settled -> :ok
    end
  end

  defp check_settled(_run, _now), do: :ok

  defp check_state(stamp),
    do: if(work_state?(stamp), do: :ok, else: {:error, :no_state})

  @doc """
  Whether `<dir>/.work/<stamp>/state.json` exists - the files a resume would
  build on. `false` for a stamp that is not a real stamp.
  """
  @spec work_state?(term()) :: boolean()
  def work_state?(stamp) do
    WorkState.valid_stamp?(stamp) and stamp |> work_dir() |> WorkState.exists?()
  end

  @doc false
  # The backup directory a resume of `stamp` must run in (#2539): the run's
  # `dir_id`, nil when the run has none (imported, from before #2539) or
  # doesn't exist. Fails closed on a refused read, so the caller can tell
  # "unpinned" from "unknown".
  @spec resume_dir_id(String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def resume_dir_id(stamp) do
    case get_run_by_stamp(stamp, actor: system(), authorize_with: :error) do
      {:ok, %Run{dir_id: dir_id}} -> {:ok, dir_id}
      {:ok, nil} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  @doc false
  # Whether a resume of `stamp` could build on files here (#2817): a
  # `.work/<stamp>/state.json` this node can read and parse. A corrupt,
  # partial or unreadable one is no match. `work_state?/1` (the file exists)
  # stays the check for the Resume button and the request.
  @spec local_resume_state?(term()) :: boolean()
  def local_resume_state?(stamp) do
    WorkState.valid_stamp?(stamp) and match?({:ok, _}, stamp |> work_dir() |> WorkState.read())
  end

  @doc false
  # Whether a live node, one whose beat is under `within_s` seconds old on the
  # database's clock, reports backup directory `dir_id` (#2817): as the id it
  # read this beat, or as the last one it read while its read is held up
  # (`last_dir_id`). Fails closed: a refused or failed read is an error,
  # never "no".
  @spec dir_id_live?(String.t(), pos_integer()) :: {:ok, boolean()} | {:error, term()}
  def dir_id_live?(dir_id, within_s) do
    with {:ok, beats} <- live_beats(within_s) do
      {:ok, Enum.any?(beats, &(dir_id in [&1.dir_id, &1.last_dir_id]))}
    end
  end

  @doc false
  # The backup directories in use now: every one a node that beat within
  # `Chain.stale_after_s/0` reports (its `dir_id`, or `last_dir_id` while its
  # read is held up), and this node's own `.kiln-dir-id`. What an adoption is
  # bound to, and what the Destinations tab never offers to adopt. Fails
  # closed, as `live_beats/1`.
  @spec live_dir_ids() :: {:ok, [String.t()]} | {:error, term()}
  def live_dir_ids do
    with {:ok, beats} <- live_beats(Chain.stale_after_s()) do
      own =
        case DirId.current(dir()) do
          {:ok, id} -> [id]
          {:error, _reason} -> []
        end

      ids =
        beats
        |> Enum.flat_map(&[&1.dir_id, &1.last_dir_id])
        |> Enum.concat(own)
        |> Enum.filter(&DirId.valid?/1)
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, ids}
    end
  end

  # At most this many of a destination's runs are read for
  # `other_backup_directories/2`.
  @other_dirs_runs 10_000

  @doc """
  The other backup directories whose in-app backups reached `destination`:
  `%{dir_id: id, count: runs, last_at: started_at}` for each, newest first,
  leaving out every directory in use now (`live_dir_ids/0`). What the
  Destinations tab offers to adopt. Read as `actor`; fails closed.
  """
  @spec other_backup_directories(DestinationConfig.t(), keyword()) ::
          {:ok, [%{dir_id: String.t(), count: pos_integer(), last_at: DateTime.t()}]}
          | {:error, term()}
  def other_backup_directories(%DestinationConfig{} = destination, opts) do
    query =
      Run
      |> Ash.Query.select([:id, :dir_id, :started_at])
      |> Ash.Query.limit(@other_dirs_runs)

    with {:ok, live} <- live_dir_ids(),
         {:ok, runs} <-
           list_runs_sent_to_destination(
             DestinationConfig.key(destination),
             Keyword.merge(opts, query: query, authorize_with: :error)
           ) do
      dirs =
        runs
        |> Enum.reject(&(&1.dir_id in live))
        |> Enum.group_by(& &1.dir_id)
        |> Enum.map(fn {dir_id, runs} ->
          %{
            dir_id: dir_id,
            count: length(runs),
            last_at: runs |> Enum.map(& &1.started_at) |> Enum.max(DateTime)
          }
        end)
        |> Enum.sort_by(& &1.last_at, {:desc, DateTime})

      {:ok, dirs}
    end
  end

  @doc false
  # The beats under `within_s` seconds old, on the database's clock, failing
  # closed (`DirQueues`). `config :kiln_cms, KilnCMS.Backups,
  # live_beats_reader:` (a one-argument function of `within_s`) stands in for
  # the read in tests.
  @spec live_beats(pos_integer()) :: {:ok, [struct()]} | {:error, term()}
  def live_beats(within_s) do
    case config(:live_beats_reader) do
      reader when is_function(reader, 1) ->
        reader.(within_s)

      nil ->
        list_live_node_beats(within_s, actor: system(), authorize_with: :error)
    end
  end

  @doc "The work directory of a (valid) stamp. Raises for any other."
  @spec work_dir(String.t()) :: Path.t()
  def work_dir(stamp), do: WorkState.path(dir(), stamp)

  @type component :: :db | :media

  @type component_status :: %{
          last_good:
            %{
              at: DateTime.t(),
              stamp: String.t() | nil,
              source: :run | :manifest,
              bytes: non_neg_integer()
            }
            | nil,
          last_attempt:
            %{at: DateTime.t(), ok?: boolean(), stamp: String.t() | nil, source: :run | :manifest}
            | nil,
          failed?: boolean(),
          stale?: boolean(),
          never?: boolean(),
          stale_after_hours: pos_integer(),
          stale_source: {:env, String.t()} | {:cron, String.t()} | {:schedule, String.t()},
          next_at: DateTime.t() | nil
        }

  @type schedule_entry :: %{schedule: Schedule.t(), next_at: DateTime.t() | nil}

  @type status :: %{
          configured?: boolean(),
          available?: boolean(),
          manifest: Manifest.t() | nil,
          stale?: boolean(),
          failed?: boolean(),
          expected: [component()],
          components: %{optional(component()) => component_status()},
          source: :runs | :manifest,
          reason: atom() | nil,
          rclone_missing?: boolean(),
          scheduler_enabled?: boolean(),
          scheduler_cron: :on | :off | :invalid | :never_matches,
          schedules: :none | :unreadable | [schedule_entry()],
          next_at: DateTime.t() | nil,
          offsite: offsite_status(),
          destinations_stale: [destination_stale()],
          retention: [retention_notice()],
          held_deleted: [held_deleted_notice()]
        }

  @typedoc """
  Retention that was skipped or stopped part-way over one place (#2487), as
  `status/0`'s `retention` lists it: the app's own prune of a backup
  directory (`:local`), the host's `backup.sh prune` of one (`:cron`,
  #3003, `KilnCMS.Backups.PruneStatus`), or a destination. See
  `KilnCMS.Backups.Notice`.
  """
  @type retention_notice :: %{
          scope: :local | :cron | {:destination, String.t()},
          label: String.t() | nil,
          outcome: :skipped | :stopped,
          reason: String.t() | nil,
          deleted: non_neg_integer() | nil,
          stamp: String.t() | nil,
          at: DateTime.t(),
          dir_id: String.t() | nil
        }

  @typedoc """
  Backups a schedule or an editor operation keeps that were found deleted
  outside the app (#2931, #2228),
  as `status/0`'s `held_deleted` lists them: up to ten `"<kind>:<stamp>"`
  units, and how many in all.
  """
  @type held_deleted_notice :: %{
          dir_id: String.t() | nil,
          units: [String.t()],
          total: non_neg_integer(),
          at: DateTime.t()
        }

  @typedoc """
  A configured destination no backup has reached lately (#2229), as
  `status/0`'s `destinations_stale` lists it. See `status/0`.
  """
  @type destination_stale :: %{
          key: String.t(),
          label: String.t(),
          components: [component()],
          last_at: DateTime.t() | nil,
          hours: pos_integer(),
          lookback_days: pos_integer()
        }

  @typedoc """
  How the newest finished in-app backup that had off-site destinations fared
  there (#2220), as `status/0`'s `offsite` says it. See `status/0`.
  """
  @type offsite_status :: %{
          state: :none | :complete | :partial | :failed | :unknown,
          succeeded?: boolean(),
          configured?: boolean(),
          stamp: String.t() | nil,
          at: DateTime.t() | nil,
          ok: non_neg_integer(),
          total: non_neg_integer(),
          failed: [%{key: String.t(), label: String.t(), error: String.t() | nil}],
          gone: [%{key: String.t(), label: String.t(), error: String.t() | nil}],
          destinations: [
            %{key: String.t(), label: String.t(), status: term(), error: String.t() | nil}
          ]
        }

  @doc """
  Where backups are written. Mirrors `scripts/backup.sh`'s `BACKUP_DIR`,
  including its default, so both paths land in the same place without an
  operator configuring anything twice.
  """
  @spec dir() :: Path.t()
  def dir, do: config(:dir, "/var/backups/kiln")

  @doc """
  The uploads root to archive, or `nil`.

  `nil` is the correct answer on an S3 deployment: the bucket is backed up
  provider-side, and tarring a directory that doesn't hold the media would
  produce an archive that looks like a backup and isn't. Mirrors the script's
  `MEDIA_DIR`, which is unset for the same reason.
  """
  @spec media_dir() :: Path.t() | nil
  def media_dir, do: config(:media_dir, nil)

  @doc """
  What a backup here covers (#2219): the database, and the media when there is
  a `media_dir/0` to archive.
  """
  @spec expected_components() :: [component()]
  def expected_components, do: if(media_dir(), do: [:db, :media], else: [:db])

  @doc """
  The rclone remote to copy each backup to, or `nil` — the script's
  `BACKUP_RCLONE_REMOTE`.

  Not optional in spirit: a backup that only exists on the machine being
  backed up is not a backup of that machine. It is `nil`-able only because
  plenty of deployments handle off-siting outside Kiln entirely.
  """
  @spec rclone_remote() :: String.t() | nil
  def rclone_remote, do: config(:rclone_remote, nil)

  @doc """
  Whether in-app backups prune `rclone_remote/0` (`BACKUP_RCLONE_REMOTE_PRUNE`,
  default false, #2950): only the backups this backup directory's in-app
  runs sent there, by the same keep rules as `BACKUP_DIR`, and never while a
  stored destination could overlap it (`KilnCMS.Backups.Retention`, "On an
  off-site destination"). `scripts/backup.sh` never reads it: cron never
  prunes the remote.
  """
  @spec rclone_remote_prune?() :: boolean()
  def rclone_remote_prune?, do: config(:rclone_remote_prune, false) == true

  @doc """
  Local retention in days — the script's `BACKUP_KEEP_DAYS`. A backup older
  than this may be deleted unless a keep rule holds it (the newest verified and
  newest complete backup of each component, a recovery point, one in flight);
  see `KilnCMS.Backups.Retention`.
  """
  @spec keep_days() :: pos_integer()
  def keep_days, do: config(:keep_days, 14)

  @doc """
  Whether in-app backups are on (`BACKUP_ENABLED`, default true): the first
  thing `availability/0` checks. A re-send (#2949) is gated on this alone,
  since it runs neither `pg_dump` nor `pg_restore`.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: config(:enabled, true) not in [false, nil]

  @doc """
  How old the newest backup may be before the console calls it stale.

  Deliberately longer than a daily cadence: a warning that fires because a
  nightly job ran at 03:20 instead of 03:17 is one an admin learns to ignore.
  """
  @spec stale_after_hours() :: pos_integer()
  def stale_after_hours, do: config(:stale_after_hours, 36)

  @doc """
  The target ceiling, in **bytes**, on the input size of one media part
  (`BACKUP_MEDIA_PART_MB`, default 400 MB; #2218). `scripts/backup.sh` reads
  the same variable the same way.

  Bytes internally so tests can use a few KiB. A target, not an exact size: a
  part closes when the next file would push it over, and one file larger than
  the cap becomes its own oversize part.
  """
  @spec media_part_bytes() :: pos_integer()
  def media_part_bytes, do: config(:media_part_bytes, 400 * 1_048_576)

  @doc """
  Glob patterns (relative to `media_dir/0`) the media archive leaves out
  (`BACKUP_MEDIA_EXCLUDE`; #2218). `[]` — the default — excludes nothing.
  `scripts/backup.sh` reads the same variable and applies the same globs.
  """
  @spec media_exclude() :: [String.t()]
  def media_exclude, do: config(:media_exclude, [])

  @doc """
  How long, in **milliseconds**, `pg_dump` waits for each table lock before it
  gives up (`BACKUP_LOCK_WAIT_SECONDS`, default 600 s; #2844), passed as
  `--lock-wait-timeout`. `scripts/backup.sh` reads the same variable the same
  way.

  Without it a dump that starts behind a migration or a `VACUUM FULL` waits
  for as long as that lock is held. The bound applies to each `LOCK TABLE`
  separately, so a dump blocked on several tables can wait several times over.
  Milliseconds internally so a test can use a fraction of a second.
  """
  @spec lock_wait_ms() :: pos_integer()
  def lock_wait_ms, do: config(:lock_wait_ms, 600_000)

  @doc """
  The TLS option the database tools follow (#2830): the Repo's effective
  `:ssl` (after Ecto merged the URL's `ssl=` into it). A test sets `:ssl` in
  this module's config to stand in for a production Repo.
  """
  @spec pg_ssl() :: term()
  def pg_ssl do
    case config(:ssl, :repo) do
      :repo -> KilnCMS.Repo.config()[:ssl]
      ssl -> ssl
    end
  end

  @doc """
  What `pg_dump`, `pg_restore` and `psql` connect to `url` with
  (default: `database_url/0`): `{:ok, {url, env}}`, the URL for argv and the
  environment for the child alone.

  The password moves from the URL to `PGPASSWORD`
  (`KilnCMS.Backups.PgUrl.split/1`), and the TLS settings follow the app's own
  connection (`KilnCMS.Backups.PgUrl.tls_env/3`): with `DATABASE_SSL` on (the
  default) the tools require TLS, or verify the server against
  `DATABASE_SSL_CACERTFILE` when one is set, unless the URL or the
  operator's `PGSSLMODE`/`PGSSLROOTCERT` already decides.

  `{:error, :refused_conninfo}` when the string is not a URL libpq reads as
  one and would leave a password in argv (#2831), and
  `{:error, :refused_sslpassword}` when the URL carries `sslpassword`, which
  libpq can only read from argv, or `{:error, :refused_password_case}` when
  its query spells `password` in another case (#3049).
  """
  @spec pg_connection(String.t() | nil) ::
          {:ok, {String.t() | nil, [{String.t(), String.t()}]}} | {:error, PgUrl.refusal()}
  def pg_connection(url \\ database_url()) do
    with {:ok, {url, password_env}} <- PgUrl.split(url) do
      ambient = Map.new(["PGSSLMODE", "PGSSLROOTCERT"], &{&1, System.get_env(&1)})
      {url, tls_env} = PgUrl.tls_env(url, pg_ssl(), ambient)
      {:ok, {url, password_env ++ tls_env}}
    end
  end

  @doc """
  What to tell an operator when `pg_connection/1` refused the string, for
  either refusal. The scripts print the same sentence after their own
  variable's name (`pg_conn_split`).
  """
  @spec describe_refusal(PgUrl.refusal()) :: String.t()
  def describe_refusal(:refused_conninfo), do: describe_refused_conninfo()

  def describe_refusal(:refused_password_case) do
    "BACKUP_DATABASE_URL (or DATABASE_URL) carries PASSWORD (or another spelling of " <>
      "password) in its query, which libpq does not read and which would sit in the tools' " <>
      "command line; write it as lower-case password, which Kiln moves out of the command " <>
      "line, or drop it."
  end

  def describe_refusal(:refused_sslpassword) do
    "BACKUP_DATABASE_URL (or DATABASE_URL) carries sslpassword, the passphrase of an " <>
      "encrypted client key, which would sit in the command line of pg_dump, pg_restore and " <>
      "psql for every process on the host to read (libpq has no environment variable for " <>
      "it). Use a client key file that is not encrypted, readable only by its owner " <>
      "(chmod 0600), or decrypt the one you have (openssl pkey -in client.key -out " <>
      "client.key.plain), and drop sslpassword from the URL."
  end

  @doc "What to tell an operator when `pg_connection/1` refused a `key=value` string."
  @spec describe_refused_conninfo() :: String.t()
  def describe_refused_conninfo do
    "BACKUP_DATABASE_URL (or DATABASE_URL) is not a postgres:// URL and holds a password " <>
      "or another URL, which would sit in the command line of pg_dump, pg_restore and psql " <>
      "for every process on the host to read. Write it as a postgres:// URL, password " <>
      "included (postgres:///database?host=/socket/dir for a Unix socket), or put the " <>
      "password in PGPASSWORD or ~/.pgpass."
  end

  @doc """
  Whether `pg_dump`'s output is its lock-wait timeout (#2844). pg_dump
  implements `--lock-wait-timeout` as a `statement_timeout` around each
  `LOCK TABLE`, so that is the error it reports.
  """
  @spec lock_timeout?(String.t()) :: boolean()
  def lock_timeout?(output) when is_binary(output),
    do: output =~ ~r/statement timeout/i and output =~ "LOCK TABLE"

  @doc """
  `pg_dump`'s lock-wait timeout as a sentence an operator can act on, with
  pg_dump's own (already redacted) `output` after it.
  """
  @spec describe_lock_timeout(String.t()) :: String.t()
  def describe_lock_timeout(output) when is_binary(output) do
    "pg_dump waited longer than BACKUP_LOCK_WAIT_SECONDS (#{wait_label(lock_wait_ms())}) " <>
      "for a table lock and gave up: another session held a conflicting lock (a migration, " <>
      "VACUUM FULL, a long transaction). pg_dump said: #{String.trim(output)}"
  end

  defp wait_label(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp wait_label(ms), do: "#{ms} ms"

  @doc """
  Whether running a backup **from the app** is possible here.

  Three things have to be true, and they fail independently, so the reason is
  returned rather than a bare boolean — "backups are off" and "pg_dump isn't
  installed in this image" need completely different responses from an admin.
  """
  @spec availability() :: :ok | {:error, atom()}
  def availability do
    cond do
      not config(:enabled, true) -> {:error, :disabled}
      is_nil(database_url()) -> {:error, :no_database_url}
      is_nil(System.find_executable("pg_dump")) -> {:error, :no_pg_dump}
      is_nil(System.find_executable("pg_restore")) -> {:error, :no_pg_restore}
      true -> :ok
    end
  end

  @doc """
  Everything the console needs to render the backup panel.

  Never raises and never returns `nil` for the whole thing: an unreadable or
  absent manifest is a *state* worth showing ("no backup has ever run here"),
  not an error page.

  ## Per component (#2219)

  A backup may cover only the database or only the media, so the manifest (the
  LAST backup) can't say how each is doing: a database-only run would hide the
  media's state. `components` has one entry per `expected_components/0`:

    * `last_good`: the newest succeeded run that covered it and has a verified
      artifact of that kind, or the manifest when it is newer (or the only
      source); `nil` when there is none. Its `bytes` is the size of that
      backup's files of the component (every part of a media set), what the
      Schedule tab's disk warning multiplies (#2984). The manifest doesn't
      count for a component whose checksum sidecar is empty or malformed
      (#4099), nor
      while the history still has that backup as failed over one:
      `scripts/restore.sh` refuses it.
    * `last_attempt`: the newest run that covered it and succeeded or failed,
      or the manifest, whichever is newer. A failed manifest that doesn't say
      what it covered counts against every component, and so does a failed
      imported (cron) run or one that names no component: those list only
      the kinds of the files they left.
    * `failed?` (the last attempt failed), `stale?` (no last good, or older
      than `stale_after_hours`), `never?` (no attempt at all),
      `stale_after_hours` and where that came from (`stale_source`), and
      `next_at`, when an in-app schedule backs it up next.

  `stale?` and `failed?` at the top are any component's. The runs are read as
  `system/0`, a few rows per component; when that read fails, the status comes
  from the manifest alone (`source: :manifest`) rather than raising or
  calling anything healthy.

  ## In-app schedules (part of #2219)

  `schedules` lists every schedule with `next_at`, its next window (a past
  one when it is due and waiting), or nil when it can't fire here: it is
  paused, `scheduler_enabled?` is false (`KILN_BACKUP_SCHEDULER_CRON`;
  `scheduler_cron` says why, `KilnCMS.Backups.Scheduler.cron_state/1`), backups
  are unavailable, or it backs up only media and there is no media directory.
  `:none` when there are none, `:unreadable` when they can't be read (then
  every threshold is the environment's, and a warning is logged now and
  then). `next_at` at the top is the soonest of any component's.

  A component's staleness threshold follows a schedule only while that
  schedule is known to run: backups are available, the scheduler is on, the
  schedule is enabled, its last window was not refused, and at least one of
  its windows has come since its baseline and start date. Then the threshold
  is the shortest such schedule's interval plus half of it, at least six
  hours (`Schedule.Window.stale_after_hours/1`; `stale_source:
  {:schedule, id}`), or, when host cron backed the component up in the last
  eight days as well, the lower of that and `BACKUP_STALE_AFTER_HOURS` (the
  environment's winning is `{:cron, "BACKUP_STALE_AFTER_HOURS"}`).
  Otherwise it is `BACKUP_STALE_AFTER_HOURS` (`{:env, ...}`).

  ## Off-site destinations (#2220)

  `offsite` says how the newest finished in-app run that had off-site
  destinations fared there: the newest app run with any `destinations` that
  succeeded, or that failed with its `offsite_status` settled (a run that
  failed before its off-site step says nothing about the destinations, and
  doesn't hide the outcome before it). Its `state`:

    * `:none` — no such run, or every destination of it was skipped;
    * `:complete` — every destination was reached;
    * `:partial` — some were, some weren't: the backup succeeded, partly
      off-site, and the panels raise the backup alarm for it;
    * `:failed` — none was: the run itself failed, or it succeeded with only
      the "unreadable" entry (the stored destinations couldn't be read and
      `BACKUP_RCLONE_REMOTE` was unset, #2951), which raises the alarm too;
    * `:unknown` — the run succeeded but recorded no outcome (a node of an
      older release finished it), recorded one this release doesn't know, or
      the history couldn't be read.

  The state is derived from the run's destinations
  (`run_offsite_state/1`), not from the `offsite_status` it stored, so an
  older run stored `:partial` with only the "unreadable" entry reads
  `:failed`. `succeeded?` says whether that run succeeded.

  `stamp` and `at` are that run's; `ok` and `total` count the destinations
  reached and tried (skipped ones left out); `destinations` lists each with
  its redacted `label`, `status` and `error`, and `failed` those that failed.
  Read as `system/0`; a read that fails is `:unknown`, never a crash.

  For a succeeded run that is `:partial` or `:failed` (#2951), `failed`
  keeps only the destinations still configured now (the env destination
  and the enabled stored ones, `KilnCMS.Backups.Destination.configured/0`;
  the "unreadable" entry counts while any stored destination is enabled),
  and the rest move to `gone`: a failed destination that was removed since
  no longer holds the alarm up. With no destination configured at all,
  `configured?` is false (it is true otherwise). When the destinations
  can't be read nothing is moved (the alarm stays). That read is shared
  with the destinations' freshness (below), and while it fails every status
  read counts it once as
  `[:kiln_cms, :backups, :status, :destinations_unreadable]`, logged now
  and then.

  ## Destination freshness (#2229)

  `destinations_stale` lists, in `KilnCMS.Backups.Destination.configured/0`
  order (the env destination first, then the enabled stored ones), each
  destination that some expected component hasn't reached within that
  component's `stale_after_hours` (the threshold `components` already
  reports): "no backup has reached X in N hours". Each entry has:

    * `key` — the destination's key (never shown: an env key can carry the
      remote's text);
    * `label` — its redacted name, what the panels show;
    * `components` — the components that are stale on it;
    * `last_at` — the newest time any of those reached it, or nil when none
      did in the read (then the panels say "in the last `lookback_days`
      days");
    * `hours` — the lowest threshold among them, so "not in `hours` hours"
      holds for each;
    * `lookback_days` — how far back the read covered.

  The read is one query through the `started_at` index: the runs of the
  last eight days, or of the longest component threshold when that is
  longer, but at most 31 days and the newest 2000 runs. Past 31 days a
  destination nothing reached is listed as "not in the last 31 days"; when
  the 2000-run cap cuts the read short of a threshold, a component that
  read shows nothing for is not listed (it can't be told). The files and
  entries are read as plain fields, not cast, so one row of a newer
  release's file kind doesn't fail the read.

  A destination got a component when a run with status `succeeded` (a
  partly off-site success counts for the destinations it reached) and a
  verified file of that kind reached it: for an in-app run, its Run-level
  entry for the key is `ok`; for an imported (cron) one, the file's
  `destinations` carry the key with status `ok` (the importer writes it only
  for an ok manifest that names the remote). Failed, canceled and skipped
  runs never count, and neither do `failed` or `pending` entries. The time
  is the run's `started_at`, never the entry's `at`, so a re-send counts as
  data of its own time.

  Never listed:

    * anything while backups are not available here, or while the
      destinations can't be read (counted as `destinations_unreadable`,
      above);
    * a stored destination, for a component, while it was created less than
      that component's threshold ago. Its first `inserted_at` counts, so one
      that is disabled and enabled again alarms at once;
    * the env destination (`BACKUP_RCLONE_REMOTE`) while no run of any age,
      the app's or cron's, has an entry for its key: host cron owns it until
      then. When the read has none, an `EXISTS` probe of the whole history
      (`LIMIT 1`, no index) decides. Which env destination there is follows
      the environment of the node serving the status, so in a cluster whose
      nodes set different remotes each node's panels speak of its own.

  Failures are counted as
  `[:kiln_cms, :backups, :status, :destination_freshness_unreadable]`, with
  `read:` in the metadata, and each is logged now and then in its own
  words: `:runs` (nothing is listed), `:env_probe` (the env destination is
  judged as tried) and `:grace` (the list is returned without the grace
  period).

  ## Notices (#2487, #2931)

  `retention` lists each place where retention was skipped or stopped
  part-way on its last pass (`KilnCMS.Backups.Notice`): the local backup
  directory first, then destinations, newest first. Each says its `scope`
  (`:local` or `{:destination, key}`), `label` (the destination's current
  name), `outcome`, `reason` (English), `deleted` (a stop's count), `stamp`
  (the backup whose prune it was) and `at`. A notice that would pin the alarm
  on a place nobody backs up to any more is left out: a local one whose
  directory id no live node (heartbeat in the last day, or this node) reports,
  and a destination's that is gone, disabled or no longer pruned. When those
  can't be read, the notices are shown.

  `held_deleted` lists, per backup directory, the backups a schedule or an
  editor operation keeps that were found deleted outside the app in the last eight days: `units`
  (at most ten `"<kind>:<stamp>"`), `total` and `at`, newest first.

  Both are `[]` when the notices can't be read: counted
  (`[:kiln_cms, :backups, :status, :notices_unreadable]`) and logged now and
  then.
  """
  @spec status() :: status()
  def status do
    availability = availability()
    manifest = Manifest.read(dir())
    expected = expected_components()
    {source, runs} = status_runs(expected)
    now = DateTime.utc_now()
    scheduler_cron = Scheduler.cron_state()
    scheduler? = scheduler_cron == :on
    schedules = status_schedules()
    firing? = availability == :ok and scheduler?

    components =
      Map.new(expected, fn component ->
        rule = schedule_rule(component, schedules, firing?, now)
        {component, component_status(component, Map.get(runs, component), manifest, rule, now)}
      end)

    # Read once for the off-site outcome and the destinations' freshness
    # (#2229), so a failure is one event, not one per reader.
    configured = Destination.configured()

    case configured do
      {:ok, _entries} -> :ok
      {:error, error} -> destinations_unreadable(error)
    end

    %{
      configured?: not match?({:error, :disabled}, availability),
      available?: availability == :ok,
      # NOT `with({:error, r} <- availability, do: r)` — `with` returns the
      # non-matching value, so a healthy deployment would report its reason as
      # `:ok` and the panel would render "ok" as though it were a fault.
      reason: reason(availability),
      manifest: manifest,
      expected: expected,
      components: components,
      source: source,
      stale?: Enum.any?(components, fn {_c, cs} -> cs.stale? end),
      failed?: Enum.any?(components, fn {_c, cs} -> cs.failed? end),
      rclone_missing?: rclone_missing?(),
      scheduler_enabled?: scheduler?,
      scheduler_cron: scheduler_cron,
      schedules: schedule_entries(schedules, firing?, now),
      next_at: components |> Enum.map(fn {_c, cs} -> cs.next_at end) |> earliest(),
      offsite: status_offsite(configured),
      destinations_stale: destinations_stale(configured, components, availability, now)
    }
    |> Map.merge(status_notices(now))
  end

  # The notices (#2487, #2931) as `status/0` says them: `retention` and
  # `held_deleted`, both `[]` when the notices can't be read (counted, and
  # logged now and then).
  defp status_notices(now) do
    case list_backup_notices(actor: system(), authorize_with: :error) do
      {:ok, notices} ->
        %{
          retention:
            notices
            |> Enum.filter(&(&1.kind == :retention and &1.outcome in [:skipped, :stopped]))
            |> retention_entries(),
          held_deleted:
            notices
            |> Enum.filter(&(&1.kind == :held_deleted))
            |> held_deleted_entries(now)
        }

      {:error, error} ->
        notices_unreadable(error)
        %{retention: [], held_deleted: []}
    end
  end

  # A notice for a place nobody backs up to any more must not pin the alarm:
  # a local one whose directory no live node reports (a directory with no id
  # is always shown), and a destination's that is gone, disabled or no longer
  # pruned. Each check reads its table only when there is something to check,
  # and a read that fails shows the notices rather than hiding a problem.
  defp retention_entries([]), do: []

  defp retention_entries(notices) do
    {local, destination} = Enum.split_with(notices, &(dir_scope(&1.scope) != nil))
    # The env destination's notices carry a directory too (#2950).
    live_dirs = live_dir_ids(notices)
    destinations = pruned_destinations(destination)

    # The app's own lines first, then cron's.
    local =
      for n <- Enum.sort_by(local, &(dir_scope(&1.scope) == :cron)),
          live_dir?(n, live_dirs) do
        retention_entry(n, dir_scope(n.scope), nil)
      end

    # An env notice is `"<key>@<dir id>"` (#2950): the key decides whether it
    # is still pruned, the directory whether a live node still has it.
    destination =
      for n <- destination,
          key = KilnCMS.Backups.Notices.env_key_of(n.scope),
          still_pruned?(key, destinations),
          live_dir?(n, live_dirs) do
        label = if destinations, do: Map.fetch!(destinations, key), else: n.label
        retention_entry(n, {:destination, key}, label || n.label || key)
      end

    local ++ Enum.sort_by(destination, & &1.at, {:desc, DateTime})
  end

  # A notice with no directory is always shown, as is every one when the
  # live directories (or the pruned destinations) couldn't be read.
  defp live_dir?(notice, live_dirs),
    do: is_nil(notice.dir_id) or is_nil(live_dirs) or notice.dir_id in live_dirs

  defp still_pruned?(_key, nil), do: true
  defp still_pruned?(key, destinations), do: Map.has_key?(destinations, key)

  # A backup directory's scope: the app's own prune, or the host's cron prune
  # (#3003); nil for a destination's.
  defp dir_scope("local"), do: :local
  defp dir_scope("local:" <> _id), do: :local
  defp dir_scope("cron"), do: :cron
  defp dir_scope("cron:" <> _id), do: :cron
  defp dir_scope(_other), do: nil

  defp retention_entry(notice, scope, label) do
    %{
      scope: scope,
      label: label,
      outcome: notice.outcome,
      reason: notice.reason,
      deleted: notice.deleted,
      stamp: notice.stamp,
      at: notice.at,
      dir_id: notice.dir_id
    }
  end

  # The directory ids live nodes report in their heartbeats over the last
  # day, and this node's own; nil (show everything) when they can't be read
  # or nothing needs them.
  defp live_dir_ids(notices) do
    if Enum.any?(notices, & &1.dir_id) do
      case list_live_node_beats(86_400, actor: system(), authorize_with: :error) do
        {:ok, beats} ->
          own =
            case KilnCMS.Backups.DirId.current(dir()) do
              {:ok, id} -> [id]
              {:error, _none} -> []
            end

          MapSet.new(Enum.map(beats, & &1.dir_id) ++ own)

        {:error, error} ->
          notices_unreadable(error)
          nil
      end
    end
  end

  # `%{key => label}` of the destinations retention still runs on, the env
  # remote included while BACKUP_RCLONE_REMOTE_PRUNE is on (#2950); nil when
  # they can't be read or nothing needs them.
  defp pruned_destinations([]), do: nil

  defp pruned_destinations(_notices) do
    case list_backup_destinations(actor: system(), authorize_with: :error) do
      {:ok, rows} ->
        for row <- rows,
            row.enabled and row.prune,
            into: pruned_env(),
            do: {DestinationConfig.key(row), KilnCMS.Backups.Redact.text(row.name)}

      {:error, error} ->
        notices_unreadable(error)
        nil
    end
  end

  defp pruned_env do
    case rclone_remote_prune?() && KilnCMS.Backups.Destination.env_destination() do
      %{"key" => key, "label" => label} -> %{key => label}
      _off_or_unset -> %{}
    end
  end

  defp held_deleted_entries(notices, now) do
    since = DateTime.add(now, -KilnCMS.Backups.Notices.held_deleted_days() * 86_400, :second)

    for n <- notices, DateTime.compare(n.at, since) != :lt do
      %{dir_id: n.dir_id, units: n.units, total: n.total || length(n.units), at: n.at}
    end
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
  end

  @notices_warned {__MODULE__, :notices_warned_at}
  @notices_warn_every_ms :timer.minutes(15)

  defp notices_unreadable(error) do
    :telemetry.execute([:kiln_cms, :backups, :status, :notices_unreadable], %{count: 1}, %{
      error: error.__struct__
    })

    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(@notices_warned, nil)

    if is_nil(last) or now - last >= @notices_warn_every_ms do
      :persistent_term.put(@notices_warned, now)

      Logger.warning(
        "Backup status may leave out a retention or held-backup notice: a read failed " <>
          "(#{inspect(error.__struct__)})"
      )
    end

    :ok
  end

  @offsite_none %{
    state: :none,
    succeeded?: false,
    configured?: true,
    stamp: nil,
    at: nil,
    ok: 0,
    total: 0,
    failed: [],
    gone: [],
    destinations: []
  }

  # The off-site outcome of the newest finished in-app run that had
  # destinations (see `status/0`). A read that fails is `:unknown`: the same
  # telemetry and occasional warning as the rest of the history.
  defp status_offsite(configured) do
    query =
      Run
      |> Ash.Query.filter(
        origin == :app and fragment("cardinality(?) > 0", destinations) and
          (status == :succeeded or (status == :failed and not is_nil(offsite_status)))
      )
      |> Ash.Query.sort(started_at: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.Query.select([
        :stamp,
        :status,
        :started_at,
        :finished_at,
        :destinations,
        :offsite_status
      ])

    case list_runs(query: query, actor: system(), authorize_with: :error) do
      {:ok, [run]} ->
        offsite_of(run, configured)

      {:ok, []} ->
        @offsite_none

      {:error, error} ->
        history_unreadable(error)
        %{@offsite_none | state: :unknown}
    end
  end

  defp offsite_of(run, configured) do
    counted = Enum.reject(run.destinations, &(&1.status == :skipped))

    destinations =
      for d <- counted do
        %{key: d.key, label: d.label || d.key, status: d.status, error: d.error}
      end

    state = run_offsite_state(run)
    succeeded? = run.status == :succeeded
    failed = for d <- destinations, d.status == :failed, do: Map.take(d, [:key, :label, :error])

    %{
      state: state,
      succeeded?: succeeded?,
      configured?: true,
      stamp: run.stamp,
      at: run.finished_at || run.started_at,
      ok: Enum.count(counted, &(&1.status == :ok)),
      total: length(counted),
      failed: failed,
      gone: [],
      destinations: destinations
    }
    |> still_configured(configured, state == :partial or (state == :failed and succeeded?))
  end

  # The broad alarm rule (#2951): a failed destination that is no longer
  # configured (removed, disabled, `BACKUP_RCLONE_REMOTE` unset) can't be
  # fixed by anyone, so it moves from `failed` to `gone` and no longer raises
  # the alarm; with nothing configured at all, `configured?` is false. Only a
  # succeeded backup's outcome is filtered: a failed one is the run's own
  # alarm. A read that fails filters nothing (fails closed: the alarm stays);
  # `status/0` has already counted it.
  defp still_configured(offsite, _configured, false = _check?), do: offsite

  defp still_configured(offsite, configured, true) do
    case configured do
      {:ok, []} ->
        %{offsite | configured?: false, failed: [], gone: offsite.failed}

      {:ok, entries} ->
        keys = Destination.configured_keys(entries)
        {failed, gone} = Enum.split_with(offsite.failed, &MapSet.member?(keys, &1.key))
        %{offsite | failed: failed, gone: gone}

      {:error, _error} ->
        offsite
    end
  end

  @doc """
  A run's off-site outcome as the status and History say it (#2220, #2951):
  derived from its `destinations` (`Recorder.offsite_outcome/1`) rather than
  the `offsite_status` it stored, so a run a release before #2951 stored as
  `:partial` with only the unreadable entry reads `:failed`, without
  rewriting it. A run that stored no outcome (finished by an older node), or
  one this release doesn't know, is `:unknown`, and one whose destinations
  were all skipped is `:none`.
  """
  @spec run_offsite_state(Run.t()) :: :none | :complete | :partial | :failed | :unknown
  def run_offsite_state(%Run{offsite_status: stored, destinations: destinations}) do
    cond do
      Enum.all?(destinations, &(&1.status == :skipped)) -> :none
      stored in [:none, :complete, :partial, :failed] -> Recorder.offsite_outcome(destinations)
      true -> :unknown
    end
  end

  @destinations_warned {__MODULE__, :destinations_warned_at}

  defp destinations_unreadable(error) do
    :telemetry.execute(
      [:kiln_cms, :backups, :status, :destinations_unreadable],
      %{count: 1},
      %{error: error.__struct__}
    )

    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(@destinations_warned, nil)

    if is_nil(last) or now - last >= @notices_warn_every_ms do
      :persistent_term.put(@destinations_warned, now)

      Logger.warning(
        "Backup status can't tell which off-site destinations are still configured: " <>
          "a read failed (#{inspect(error.__struct__)}); the off-site alarm is left as it is, " <>
          "and no destination's freshness is checked"
      )
    end

    :ok
  end

  # How far back the destinations' freshness looks (#2229): the eight days
  # the rest of the status reads, or the longest component threshold when
  # that is longer, but never more than 31 days, nor more than the newest
  # 2000 runs. What that read covers is what the panels say ("in the last N
  # days").
  @freshness_min_days 8
  @freshness_max_days 31
  @freshness_max_runs 2000

  # The configured destinations no backup has reached lately (#2229), as
  # `status/0`'s `destinations_stale` says them. Nothing while backups can't
  # run here or the destinations couldn't be read.
  defp destinations_stale({:ok, [_ | _] = entries}, components, :ok, now) do
    hours = Map.new(components, fn {component, cs} -> {component, cs.stale_after_hours} end)

    lookback =
      hours
      |> Map.values()
      |> Enum.max(fn -> 0 end)
      |> Kernel.max(@freshness_min_days * 24)
      |> Kernel.min(@freshness_max_days * 24)

    case freshness_runs(DateTime.add(now, -lookback * 3600, :second)) do
      {:ok, runs} ->
        covered = covered_hours(runs, lookback, now)
        reach = {covered, lookback}

        entries
        |> Enum.map(&stale_components(&1, runs, hours, reach, now))
        |> Enum.reject(fn {_entry, stale} -> stale == [] end)
        |> in_grace(hours, now)
        |> Enum.map(&stale_entry(&1, hours, div(covered, 24)))

      {:error, error} ->
        freshness_unreadable(error, :runs)
        []
    end
  end

  defp destinations_stale(_configured, _components, _availability, _now), do: []

  # The newest runs in the lookback, through the `started_at` index, folded
  # over every destination here. Only what freshness judges by is read, and
  # the files and entries come back as plain maps narrowed in SQL rather
  # than cast as `Artifact`s: one row of a newer release's file kind doesn't
  # fail the whole read (it just never matches a component). Only the
  # origins this release knows, as `status/0` reads them (#2225): a foreign
  # set a later release recorded never counts as a backup reaching a
  # destination, and takes no place under the row cap.
  defp freshness_runs(since) do
    query =
      Run
      |> Ash.Query.filter(started_at > ^since and origin in [:app, :imported])
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(@freshness_max_runs)
      |> Ash.Query.select([:origin, :status, :started_at])
      |> Ash.Query.calculate(
        :freshness_files,
        {:array, :map},
        Ash.Expr.expr(
          fragment(
            "ARRAY(SELECT jsonb_build_object('kind', a->>'kind', 'verified', a->'verified', 'destinations', a->'destinations') FROM unnest(?) AS a)",
            artifacts
          )
        )
      )
      |> Ash.Query.calculate(
        :freshness_entries,
        {:array, :map},
        Ash.Expr.expr(
          fragment(
            "ARRAY(SELECT jsonb_build_object('key', d->>'key', 'status', d->>'status') FROM unnest(?) AS d)",
            destinations
          )
        )
      )

    with :ok <- freshness_fault(),
         {:ok, runs} <- list_runs(query: query, actor: system(), authorize_with: :error) do
      {:ok, Enum.map(runs, &freshness_facts/1)}
    end
  end

  defp freshness_facts(run) do
    %{
      origin: run.origin,
      status: run.status,
      started_at: run.started_at,
      files: run.calculations[:freshness_files] || [],
      entries: run.calculations[:freshness_entries] || []
    }
  end

  # The hours the read covers: the whole lookback, unless it stopped at the
  # row cap, then back to the oldest run it got.
  defp covered_hours(runs, lookback, now) do
    if length(runs) < @freshness_max_runs,
      do: lookback,
      else: DateTime.diff(now, List.last(runs).started_at, :hour)
  end

  # `{entry, [{component, last_at | nil}]}`: the components no succeeded run
  # brought to this destination within their threshold. The env destination
  # is cron's until something has tried it: nothing is stale on it while no
  # run of any age, the app's or cron's, has an entry for its key.
  defp stale_components(%{"key" => key} = entry, runs, hours, reach, now) do
    stale =
      if entry["source"] == "env" and not env_attempted?(runs, key) do
        []
      else
        for {component, threshold} <- hours,
            stale = stale_on(runs, key, component, threshold, reach, now),
            do: stale
      end

    {entry, stale}
  end

  # `{component, last_at | nil}` when `component` didn't reach `key` within
  # `threshold` hours; nil (not stale) otherwise. Nothing in the read is
  # stale when the read covers the threshold, or the whole (capped)
  # lookback: a threshold past 31 days alarms on "not in the last 31 days".
  # A read the row cap cut short below the threshold can't say what came
  # before it, so it alarms on nothing it didn't see.
  defp stale_on(runs, key, component, threshold, {covered, lookback}, now) do
    case last_reached(runs, key, component) do
      nil ->
        if covered >= threshold or covered >= lookback, do: {component, nil}

      last_at ->
        if DateTime.diff(now, last_at, :hour) >= threshold, do: {component, last_at}
    end
  end

  # When the destination last got a backup of `component`: the start of the
  # newest succeeded run that reached it with a verified file of that kind.
  # The run's start, not the entry's `at`, so a re-send counts as the data of
  # its own time.
  defp last_reached(runs, key, component) do
    kind = Atom.to_string(component)

    runs
    |> Enum.filter(&(&1.status == :succeeded and reached?(&1, key, kind)))
    |> Enum.map(& &1.started_at)
    |> Enum.max(DateTime, fn -> nil end)
  end

  # An in-app run says so in its Run-level entry; an imported (cron) one in
  # its files' destinations, which carry the env key when cron sent them.
  defp reached?(%{origin: :app} = run, key, kind) do
    Enum.any?(run.entries, &(&1["key"] == key and &1["status"] == "ok")) and
      Enum.any?(run.files, &(&1["kind"] == kind and &1["verified"] == true))
  end

  defp reached?(%{origin: :imported} = run, key, kind) do
    Enum.any?(run.files, fn file ->
      file["kind"] == kind and file["verified"] == true and
        match?(%{^key => %{"status" => "ok"}}, file["destinations"])
    end)
  end

  defp reached?(_run, _key, _kind), do: false

  # Whether any run has tried the env destination: one in the read, or,
  # when none of those did, any older one (a bounded probe). A probe that
  # fails counts as tried, so the destination is judged rather than exempt.
  defp env_attempted?(runs, key) do
    Enum.any?(runs, &attempted?(&1, key)) or
      case ever_attempted(key) do
        {:ok, attempted?} ->
          attempted?

        {:error, error} ->
          freshness_unreadable(error, :env_probe)
          true
      end
  end

  defp attempted?(run, key) do
    Enum.any?(run.entries, &(&1["key"] == key and &1["status"] != "skipped")) or
      Enum.any?(run.files, &is_map_key(&1["destinations"] || %{}, key))
  end

  # The origins this release knows only, as `freshness_runs/1` reads them.
  defp ever_attempted(key) do
    query =
      Run
      |> Ash.Query.filter(origin in [:app, :imported])
      |> Ash.Query.filter(
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) AS d WHERE d->>'key' = ? AND d->>'status' <> 'skipped')",
          destinations,
          ^key
        ) or
          fragment(
            "EXISTS (SELECT 1 FROM unnest(?) AS a WHERE jsonb_exists(a->'destinations', ?))",
            artifacts,
            ^key
          )
      )
      |> Ash.Query.limit(1)
      |> Ash.Query.select([:id])

    with {:ok, rows} <- list_runs(query: query, actor: system(), authorize_with: :error) do
      {:ok, rows != []}
    end
  end

  # A stored destination added less than a component's threshold ago has had
  # no chance to get that component yet. Its `inserted_at` is read here, for
  # the stale ones only (not kept in `Destination`'s entries, which go into
  # `state.json`); a read that fails gives no grace, so the alarm stays. A
  # destination disabled and enabled again keeps its first `inserted_at`,
  # so it alarms at once.
  defp in_grace(stale, hours, now) do
    ids = for {%{"source" => "db", "id" => id}, _components} <- stale, do: id

    case inserted_ats(ids) do
      {:ok, inserted} ->
        stale
        |> Enum.map(fn {entry, components} ->
          {entry, Enum.reject(components, &new_for?(inserted[entry["id"]], &1, hours, now))}
        end)
        |> Enum.reject(fn {_entry, components} -> components == [] end)

      {:error, error} ->
        freshness_unreadable(error, :grace)
        stale
    end
  end

  defp inserted_ats([]), do: {:ok, %{}}

  defp inserted_ats(ids) do
    query =
      DestinationConfig
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :inserted_at])

    with {:ok, rows} <-
           list_backup_destinations(query: query, actor: system(), authorize_with: :error) do
      {:ok, Map.new(rows, &{&1.id, &1.inserted_at})}
    end
  end

  defp new_for?(nil, _component, _hours, _now), do: false

  defp new_for?(inserted_at, {component, _last_at}, hours, now),
    do: DateTime.diff(now, inserted_at, :hour) < Map.fetch!(hours, component)

  # The entry as `status/0` lists it: `last_at` is the newest the stale
  # components reached it (nil only when none did in the read), `hours` the
  # lowest of their thresholds, so "no backup has reached it in `hours`
  # hours" holds for each.
  defp stale_entry({entry, stale}, hours, lookback_days) do
    components = stale |> Enum.map(&elem(&1, 0)) |> Enum.sort_by(&(&1 != :db))

    last_at =
      stale
      |> Enum.map(&elem(&1, 1))
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> nil end)

    %{
      key: entry["key"],
      label: entry["label"],
      components: components,
      last_at: last_at,
      hours: components |> Enum.map(&Map.fetch!(hours, &1)) |> Enum.min(),
      lookback_days: lookback_days
    }
  end

  # Every failure is a telemetry event (`read:` says which); each read's
  # warning is logged at most once per 15 minutes, in its own words.
  defp freshness_unreadable(error, read) do
    :telemetry.execute(
      [:kiln_cms, :backups, :status, :destination_freshness_unreadable],
      %{count: 1},
      %{error: error.__struct__, read: read}
    )

    key = {__MODULE__, :freshness_warned_at, read}
    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(key, nil)

    if is_nil(last) or now - last >= @notices_warn_every_ms do
      :persistent_term.put(key, now)
      Logger.warning(freshness_warning(read) <> " (#{inspect(error.__struct__)})")
    end

    :ok
  end

  defp freshness_warning(:runs),
    do:
      "Backup status can't tell when each off-site destination was last reached: " <>
        "the run history could not be read, so none is listed"

  defp freshness_warning(:env_probe),
    do:
      "Backup status can't tell whether any backup ever tried BACKUP_RCLONE_REMOTE: " <>
        "the run history could not be read, so it is judged as tried"

  defp freshness_warning(:grace),
    do:
      "Backup status can't tell when the stored destinations were added: " <>
        "a read failed, so a new destination no backup has reached yet is listed without its grace period"

  # Every schedule, read as `system/0`; `:unreadable` (logged now and then)
  # when that fails, so the thresholds fall back to the environment's.
  defp status_schedules do
    query = Ash.Query.sort(Schedule, id: :asc)

    case list_backup_schedules(query: query, actor: system(), authorize_with: :error) do
      {:ok, schedules} ->
        {:ok, schedules}

      {:error, error} ->
        schedules_unreadable(error)
        :unreadable
    end
  end

  defp schedule_entries(:unreadable, _firing?, _now), do: :unreadable
  defp schedule_entries({:ok, []}, _firing?, _now), do: :none

  defp schedule_entries({:ok, schedules}, firing?, now) do
    expected = expected_components()

    for s <- schedules do
      can_fire? = firing? and s.enabled and Enum.any?(s.components, &(&1 in expected))
      %{schedule: s, next_at: if(can_fire?, do: next_window(s, now))}
    end
  end

  # How a component's staleness is judged, and when a schedule backs it up
  # next: `%{hours, source, next_at}`.
  defp schedule_rule(component, {:ok, schedules}, true = _firing?, now) do
    covering = Enum.filter(schedules, &(&1.enabled and component in &1.components))
    next_at = covering |> Enum.map(&next_window(&1, now)) |> earliest()

    counting =
      Enum.filter(covering, &(&1.last_outcome != :refused and window_passed?(&1, now)))

    counting
    |> Enum.map(&{Window.stale_after_hours(&1.interval), &1.id})
    |> Enum.reject(&is_nil(elem(&1, 0)))
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> threshold(component, next_at)
  end

  defp schedule_rule(_component, _schedules, _firing?, _now), do: env_rule(nil)

  defp threshold(nil, _component, next_at), do: env_rule(next_at)

  defp threshold({hours, id}, component, next_at) do
    env = stale_after_hours()

    if env < hours and cron_backs_up?(component),
      do: %{hours: env, source: {:cron, "BACKUP_STALE_AFTER_HOURS"}, next_at: next_at},
      else: %{hours: hours, source: {:schedule, id}, next_at: next_at}
  end

  defp env_rule(next_at),
    do: %{
      hours: stale_after_hours(),
      source: {:env, "BACKUP_STALE_AFTER_HOURS"},
      next_at: next_at
    }

  # The schedule's due window (waiting, so "now") or its next one.
  defp next_window(s, now) do
    case Window.due(s, now) do
      {:ok, %DateTime{} = w} ->
        w

      {:ok, nil} ->
        case Window.next(s, now) do
          {:ok, next} -> next
          {:error, :invalid} -> nil
        end

      {:error, :invalid} ->
        nil
    end
  end

  # At least one of the schedule's windows came since its baseline (and its
  # start date): until then nothing says it runs.
  defp window_passed?(s, now) do
    case Window.latest(s, now) do
      {:ok, %DateTime{} = w} -> DateTime.compare(w, s.baseline_at) != :lt
      _none_or_invalid -> false
    end
  end

  @cron_evidence_days 8

  @doc """
  Whether host cron backed `component` up here in the last eight days (an
  imported run with the cron trigger). A read that fails counts as yes: the
  staleness threshold then alarms sooner, never later, and the Schedule tab
  asks the admin to check the host's `scripts/backup.sh` rather than not.
  """
  @spec cron_backs_up?(component()) :: boolean()
  def cron_backs_up?(component) do
    case cron_backup_seen(component) do
      {:ok, seen?} -> seen?
      {:error, _} -> true
    end
  end

  @doc """
  Whether host cron backed `component` up here in the last eight days, as
  `cron_backs_up?/1` reads it, but with a read that fails as
  `{:error, error}` rather than a yes: for a caller that must not say "done"
  on a guess (the setup page, `KilnCMS.Backups.Setup`).
  """
  @spec cron_backup_seen(component()) :: {:ok, boolean()} | {:error, term()}
  def cron_backup_seen(component) do
    name = Atom.to_string(component)
    since = DateTime.add(DateTime.utc_now(), -@cron_evidence_days * 86_400, :second)

    query =
      Run
      |> Ash.Query.filter(
        origin == :imported and trigger == "cron" and started_at >= ^since and
          fragment("? = ANY(?)", ^name, components)
      )
      |> Ash.Query.limit(1)
      |> Ash.Query.select([:id])

    case list_runs(query: query, actor: system(), authorize_with: :error) do
      {:ok, runs} -> {:ok, runs != []}
      {:error, error} -> {:error, error}
    end
  end

  defp earliest(times) do
    case Enum.reject(times, &is_nil/1) do
      [] -> nil
      list -> Enum.min(list, DateTime)
    end
  end

  @schedules_warned {__MODULE__, :schedules_warned_at}
  @schedules_warn_every_ms :timer.minutes(15)

  defp schedules_unreadable(error) do
    :telemetry.execute([:kiln_cms, :backups, :status, :schedules_unreadable], %{count: 1}, %{
      error: error.__struct__
    })

    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(@schedules_warned, nil)

    if is_nil(last) or now - last >= @schedules_warn_every_ms do
      :persistent_term.put(@schedules_warned, now)

      Logger.warning(
        "Backup status ignores the in-app schedules: they could not be read " <>
          "(#{inspect(error.__struct__)})"
      )
    end

    :ok
  end

  # The run history's say on each component: `{:runs, %{c => %{good, attempt}}}`,
  # or `{:manifest, %{}}` when it can't be read.
  defp status_runs(expected) do
    Enum.reduce_while(expected, {:runs, %{}}, fn component, {:runs, acc} ->
      with {:ok, good} <- newest_good_run(component),
           {:ok, attempt} <- newest_attempt(component) do
        {:cont, {:runs, Map.put(acc, component, %{good: good, attempt: attempt})}}
      else
        {:error, error} ->
          history_unreadable(error)
          {:halt, {:manifest, %{}}}
      end
    end)
  end

  @history_warned {__MODULE__, :history_warned_at}
  @history_warn_every_ms :timer.minutes(15)

  # Every occurrence is a telemetry event; the warning is logged at most once
  # per 15 minutes, since the Backups page asks every few seconds while a
  # backup runs.
  defp history_unreadable(error) do
    :telemetry.execute([:kiln_cms, :backups, :status, :history_unreadable], %{count: 1}, %{
      error: error.__struct__
    })

    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(@history_warned, nil)

    if is_nil(last) or now - last >= @history_warn_every_ms do
      :persistent_term.put(@history_warned, now)

      Logger.warning(
        "Backup status from the manifest alone: the run history could not be read " <>
          "(#{inspect(error.__struct__)})"
      )
    end

    :ok
  end

  # A succeeded run's artifact can be missing for a component it named (a
  # media directory gone mid-way), so a few rows are read, not one.
  defp newest_good_run(component) do
    with {:ok, runs} <- read_status_runs(component, [:succeeded], 5) do
      {:ok, Enum.find(runs, &good_artifact?(&1, component))}
    end
  end

  # A failed run that doesn't say what it covered counts against every
  # component, as a failed manifest does: an imported (cron) run lists only
  # the kinds of the files it left, or none at all. That holds for an
  # "Interrupted" import too (#2478), whose components come from its partials
  # as well: a cron `all` killed in its db phase would have done media next.
  defp newest_attempt(component) do
    name = Atom.to_string(component)

    query =
      Ash.Query.filter(
        Run,
        (status in [:succeeded, :failed] and fragment("? = ANY(?)", ^name, components)) or
          (status == :failed and
             (origin == :imported or fragment("cardinality(?) = 0", components)))
      )

    with {:ok, runs} <- read_status_runs(query, 1), do: {:ok, List.first(runs)}
  end

  defp read_status_runs(component, statuses, limit) do
    name = Atom.to_string(component)

    Run
    |> Ash.Query.filter(status in ^statuses and fragment("? = ANY(?)", ^name, components))
    |> read_status_runs(limit)
  end

  # Only the origins this release knows (#2225): a run a later release
  # recorded with another (a foreign set Rescan found) is not a backup this
  # installation made or cron made here, so it is neither the last good
  # backup nor the last attempt. The values are named, not excluded, so an
  # origin added later is left out until a release knows it.
  defp read_status_runs(query, limit) do
    query =
      query
      |> Ash.Query.filter(origin in [:app, :imported])
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(limit)
      |> Ash.Query.select([
        :stamp,
        :status,
        :origin,
        :components,
        :artifacts,
        :started_at,
        :finished_at
      ])

    list_runs(query: query, actor: system(), authorize_with: :error)
  end

  defp good_artifact?(%{origin: origin} = run, component) when origin in [:app, :imported] do
    Enum.any?(run.artifacts, fn artifact ->
      artifact.kind == component and artifact.verified and
        get_in(artifact.destinations, ["local", "status"]) != "pruned"
    end)
  end

  defp good_artifact?(_foreign, _component), do: false

  defp component_status(component, runs, manifest, rule, now) do
    name = Atom.to_string(component)
    runs = runs || %{good: nil, attempt: nil}

    last_good =
      newer(good_point(runs.good, component), manifest_good(manifest, name))

    last_attempt = newer(run_point(runs.attempt), manifest_attempt(manifest, name))
    hours = rule.hours

    %{
      last_good: last_good && Map.delete(last_good, :ok?),
      last_attempt: last_attempt,
      failed?: last_attempt != nil and not last_attempt.ok?,
      stale?: last_good == nil or DateTime.diff(now, last_good.at, :hour) >= hours,
      never?: last_good == nil and last_attempt == nil,
      stale_after_hours: hours,
      stale_source: rule.source,
      next_at: rule.next_at
    }
  end

  defp run_point(nil), do: nil

  defp run_point(run) do
    %{
      at: run.finished_at || run.started_at,
      ok?: run.status == :succeeded,
      stamp: run.stamp,
      source: :run
    }
  end

  # The newest good run, with the size of its files of `component`.
  defp good_point(nil, _component), do: nil

  defp good_point(run, component) do
    bytes =
      run.artifacts
      |> Enum.filter(&(&1.kind == component))
      |> Enum.map(& &1.bytes)
      |> Enum.sum()

    run |> run_point() |> Map.put(:bytes, bytes)
  end

  # An ok manifest vouches for a component it covered with a verified file of
  # that kind, unless `restore.sh` refuses that kind's checksum sidecar as it is
  # now (empty or malformed) or the importer failed the backup over one and hasn't judged it repaired (#4099): that row
  # must not be answered with the manifest.
  defp manifest_good(%Manifest{ok: true, finished_at: %DateTime{} = at} = manifest, name) do
    covered? =
      name in Manifest.components(manifest) and
        Enum.any?(manifest.artifacts, &(&1.kind == name and &1.verified)) and
        not refused_over_sidecar?(manifest, name)

    if covered?,
      do: %{at: at, ok?: true, stamp: nil, source: :manifest, bytes: kind_bytes(manifest, name)}
  end

  defp manifest_good(_manifest, _name), do: nil

  # Everything is read by the parsed stamp, never by the manifest's text. The
  # sidecar must list the files the manifest does.
  defp refused_over_sidecar?(%Manifest{artifacts: artifacts}, name) do
    artifacts
    |> Enum.filter(&(&1.kind == name))
    |> Enum.map(&Path.basename(&1.path))
    |> Enum.flat_map(fn file ->
      case Artifact.parse_file(file) do
        {:ok, %{kind: kind, stamp: stamp}} -> [{{kind, stamp}, file}]
        _other -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.any?(fn {{kind, stamp}, files} ->
      refused_sidecar?(kind, stamp, files) or failed_over_sidecar?(stamp)
    end)
  end

  defp refused_sidecar?(kind, stamp, files) do
    path = Path.join([dir(), Artifact.subdir(kind), Artifact.sidecar_name(kind, stamp)])
    Checksum.judge_sidecar(path, kind, [files]) in [:empty, :malformed]
  end

  # A history that can't be read says nothing: the manifest answers alone, as
  # it does for the rest of the status.
  defp failed_over_sidecar?(stamp) do
    case get_run_by_stamp(stamp, actor: system(), authorize_with: :error) do
      {:ok, %{origin: :imported, status: :failed, error: error}} ->
        error in Run.refused_sidecar_errors()

      _other ->
        false
    end
  end

  defp kind_bytes(%Manifest{artifacts: artifacts}, name),
    do: artifacts |> Enum.filter(&(&1.kind == name)) |> Enum.map(& &1.bytes) |> Enum.sum()

  # A failed manifest that doesn't say what it covered (cron's, or one with no
  # artifacts) counts against every component: failing closed.
  defp manifest_attempt(%Manifest{finished_at: %DateTime{} = at} = manifest, name) do
    covered =
      case {manifest.ok, manifest.components} do
        {false, nil} -> [name]
        _ -> Manifest.components(manifest)
      end

    if name in covered, do: %{at: at, ok?: manifest.ok, stamp: nil, source: :manifest}
  end

  defp manifest_attempt(_manifest, _name), do: nil

  # The later of two points; on a tie (the manifest of the run itself) the
  # run's, which carries its stamp.
  defp newer(nil, other), do: other
  defp newer(one, nil), do: one

  defp newer(run, manifest) do
    if DateTime.compare(manifest.at, run.at) == :gt, do: manifest, else: run
  end

  @doc """
  Whether `rclone_remote/0` is set but this image has no `rclone` (#2218).

  The official image ships rclone, so this is a custom image without it. A
  backup taken from the app then fails at its off-site step (#2482), which the
  panel says ahead of time. Not a reason to refuse to start one: its local
  files are kept and can be resumed once rclone is installed.
  """
  @spec rclone_missing?() :: boolean()
  def rclone_missing?,
    do: is_binary(rclone_remote()) and is_nil(System.find_executable("rclone"))

  defp reason({:error, reason}), do: reason
  defp reason(_ok), do: nil

  @doc """
  Whether the newest backup is older than `stale_after_hours/0`.

  A missing manifest is **stale**, not fine. "Nothing has ever run" is the
  most alarming state this can be in, and defaulting it to green is how a
  deployment goes a year without a backup and nobody notices.
  """
  @spec stale?(Manifest.t() | nil) :: boolean()
  def stale?(nil), do: true

  def stale?(%Manifest{finished_at: nil}), do: true

  def stale?(%Manifest{finished_at: finished_at}) do
    DateTime.diff(DateTime.utc_now(), finished_at, :hour) >= stale_after_hours()
  end

  @doc """
  Ask for a backup, as `actor` (#2218). The one entry point: see the moduledoc.

  From a release console, as the backup system actor, then waiting for it:

      {:ok, %{status: :started, chain: chain}} =
        KilnCMS.Backups.request([trigger: "console"], KilnCMS.Backups.system())

      KilnCMS.Backups.await(chain)
      #=> :ok

  Options: `:trigger` (default `"manual"`), `:resume`, a stamp whose failed,
  interrupted or canceled backup to continue, and `:components` (#2219), what a
  fresh backup covers: `[:db]`, `[:media]` or both (absent or nil:
  everything). A `:resume` that is present is always a resume: a malformed one
  is refused (`:invalid_stamp`), never a fresh backup. `:components` is refused
  as `:invalid_components` unless it is a non-empty list of distinct
  components, as `:components_with_resume` beside a `:resume` (a resume backs
  up what its run did), and as `:no_media_dir` when it names `:media` on a
  deployment with no media directory.

    * `{:ok, %{status: :started, chain: chain}}`: it is running.
    * `{:ok, %{status: :queued, chain: running}}`: it starts when the running
      chain finishes.
    * `{:ok, %{status: :folded, chain: running}}`: one of the same kind is
      already queued (a fresh backup, or a resume of the same stamp); that one
      covers this request (logged).
    * `{:error, {:queue_busy, queued}}`: one of another kind is queued
      (`queued` is `:backup` or `{:resume, stamp}`). Nothing changed; ask again
      once the queue clears (#2540).
    * `{:error, reason}`: `availability/0`'s reason, a resume refusal
      (`resumable_run/2`: `:invalid_stamp`, `:in_flight`, `:no_such_run`,
      `{:not_resumable, status}`, `{:canceled_recently, seconds}`,
      `:no_state`), a `:components` refusal,
      `:console_shares_origin` for a person while the console shares an
      origin with several organizations' sites (`console_origin_refusal/1`),
      or `:forbidden` for an actor the policy refuses (only a platform admin
      and `system/0` may ask).
  """
  @spec request(keyword(), term()) :: {:ok, map()} | {:error, term()}
  def request(opts \\ [], actor) do
    input = %{trigger: to_string(Keyword.get(opts, :trigger, "manual"))}

    with {:ok, input} <- put_resume(input, opts),
         {:ok, input} <- put_components(input, opts) do
      case request_backup(input, actor: actor) do
        {:ok, result} -> {:ok, result}
        {:error, error} -> {:error, refusal(error, actor)}
      end
    end
  end

  @doc """
  Re-send the partly off-site run of `stamp` to the destinations it missed,
  as `actor` (#2949; `KilnCMS.Backups.Resend`). A platform admin (the
  Backups page's "Re-send") or `system/0` (a release console) may ask:

      KilnCMS.Backups.resend_offsite("20261118-031700", KilnCMS.Backups.system())

  `{:ok, %{status: :started, chain: chain, targets: labels, skipped:
  labels}}`: the re-send holds the backup lock and sends to `targets`, in
  order; `skipped` are the destinations the run missed that are removed or
  disabled now. `KilnCMS.Backups.await/2` doesn't follow a re-send (it never
  changes the run's status); its chain settles with
  `[:kiln_cms, :backups, :chain, :settled]` like a backup's.

  `{:error, reason}`: `:disabled` (`BACKUP_ENABLED=false`), `:invalid_stamp`,
  `:no_such_run`, a `KilnCMS.Backups.Resend.eligible/2` refusal
  (`:not_partial`, `:no_dir_id`, `:unverified`, `:pruned`,
  `{:canceled_recently, seconds}`), `:destinations_unreadable`,
  `:nothing_to_send` (every destination the run missed is gone), `:in_flight`
  (this run is being re-sent), `:busy` (a backup or another re-send holds the
  lock; a re-send is never queued), `:console_shares_origin` for a person
  (`console_origin_refusal/1`, checked before the rest), or `:forbidden`.
  """
  @spec resend_offsite(String.t(), term()) :: {:ok, map()} | {:error, term()}
  def resend_offsite(stamp, actor) do
    if WorkState.valid_stamp?(stamp) do
      case request_backup_resend(stamp, actor: actor) do
        {:ok, result} -> {:ok, result}
        {:error, error} -> {:error, refusal(error, actor)}
      end
    else
      {:error, :invalid_stamp}
    end
  end

  @doc """
  Ask for the backups the schedules `schedule_ids` are due for at `at` (part
  of #2219), claiming each due window in the transaction that starts, queues
  or folds the backup. What `KilnCMS.Backups.Scheduler` calls every minute,
  as `system/0`; only that actor may (a platform admin is refused:
  `:forbidden`). From a release console:

      KilnCMS.Backups.request_scheduled(ids, KilnCMS.Backups.system())

  Every schedule due at once makes **one** backup covering all of them. See
  `KilnCMS.Backups.Lock.Actions.RequestScheduled` for the steps.

  `{:ok, result}`, where `result` has:

    * `status`: `:started`, `:queued` or `:folded` (the backup asked for, as
      in `request/2`), `:deferred` (refused for now, e.g. a Resume is
      queued, #2540, or this node can't run backups: no `pg_dump`,
      `pg_restore` or database URL; nothing claimed, asked again next tick),
      `:refused` (`BACKUP_ENABLED=false`, or a media-only schedule on a node
      with no media directory: the windows are claimed as refused) or
      `:nothing_due`;
    * `chain`: as in `request/2`, or nil;
    * `claimed`: `[{schedule_id, window}]`;
    * `refused` and `deferred`: `[{schedule_id, window, reason, first?}]`,
      where `first?` says whether this call recorded it (a deferred window is
      noted once per window);
    * `narrowed`: ids backed up without their media (no media directory);
    * `missed`: ids whose earlier windows were skipped (only the latest
      fires);
    * `invalid`: ids whose windows can't be computed (skipped).

  `{:error, reason}`: `:future_at` (`at` more than a minute ahead),
  `{:schedules, error}` (the schedules could not be read; nothing written),
  or `:forbidden`.
  """
  @spec request_scheduled([String.t()], DateTime.t(), term()) ::
          {:ok, map()} | {:error, term()}
  def request_scheduled(schedule_ids, at \\ DateTime.utc_now(), actor) do
    case request_scheduled_backup(%{schedule_ids: schedule_ids, at: at}, actor: actor) do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, refusal(error, actor)}
    end
  end

  @doc """
  The newest run each schedule in `schedule_ids` took part in (part of
  #2219): what its backup actually did, which a window's claim
  (`last_outcome: :started`) can't say. A run records the schedules it ran
  for in `schedule_ids`.

  Read as `actor` (a platform admin; the `Run` read policy decides), one
  `limit 1` query per schedule, newest `started_at` first, so a schedule that
  runs often never crowds out one that runs rarely. `{:ok, %{id => run | nil}}`,
  or the first read's error.
  """
  @spec last_scheduled_runs([String.t()], term()) ::
          {:ok, %{optional(String.t()) => Run.t() | nil}} | {:error, term()}
  def last_scheduled_runs(schedule_ids, actor) do
    Enum.reduce_while(schedule_ids, {:ok, %{}}, fn id, {:ok, acc} ->
      query =
        Run
        |> Ash.Query.filter(fragment("? = ANY(?)", type(^id, :uuid), schedule_ids))
        |> Ash.Query.sort(started_at: :desc)
        |> Ash.Query.limit(1)

      case list_runs(query: query, actor: actor, authorize_with: :error) do
        {:ok, runs} -> {:cont, {:ok, Map.put(acc, id, List.first(runs))}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  @doc """
  The page of the history (`run_history/1`, `per_page` rows a page) that
  holds the run `run_id` (#2875): what the Schedule tab's "Last scheduled
  run" link opens. `{:ok, page}`, or `{:error, error}` for a run that doesn't
  exist (`:not_found`), an id that isn't one, or an actor who may not read the
  history.

  Read as `actor` through the history's own read, in two steps: the run
  itself, then how many rows come before it in the history's order
  (`started_at` newest first, then `id`). The first is the probe: it refuses
  rather than filters (`authorize_with: :error`), and only an actor it lets
  through is counted for, since a count of a refused read is 0, which would
  answer page 1 for any run. The count goes through `KilnCMS.CountedRead`,
  so a refusal there is still `Forbidden` and not a raise (#2934).
  """
  @spec history_page_of(String.t(), term(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, term()}
  def history_page_of(run_id, actor, per_page) when is_integer(per_page) and per_page > 0 do
    with {:ok, run} <- history_run(run_id, actor),
         {:ok, %{count: before}} when is_integer(before) <-
           KilnCMS.CountedRead.read(fn count? ->
             run_history(
               query: before_in_history(run),
               actor: actor,
               authorize_with: :error,
               page: [limit: 1, count: count?]
             )
           end) do
      {:ok, div(before, per_page) + 1}
    end
  end

  defp history_run(run_id, actor) do
    query = Run |> Ash.Query.filter(id == ^run_id) |> Ash.Query.limit(1)

    case run_history(query: query, actor: actor, authorize_with: :error) do
      {:ok, [%Run{} = run]} -> {:ok, run}
      {:ok, []} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  # The rows `run_history`'s sort puts ahead of `run`.
  defp before_in_history(%Run{started_at: started_at, id: id}) do
    Ash.Query.filter(
      Run,
      started_at > ^started_at or (started_at == ^started_at and id > ^id)
    )
  end

  defp put_resume(input, opts) do
    if Keyword.has_key?(opts, :resume) do
      resume = Keyword.get(opts, :resume)

      if WorkState.valid_stamp?(resume),
        do: {:ok, Map.put(input, :resume, resume)},
        else: {:error, :invalid_stamp}
    else
      {:ok, input}
    end
  end

  # nil (or absent) is everything. Atoms or their names; the action refuses a
  # repeat, and the rest (`Lock.Actions.Request`).
  defp put_components(input, opts) do
    case Keyword.get(opts, :components) do
      nil ->
        {:ok, input}

      list when is_list(list) and list != [] ->
        components = Enum.map(list, &component/1)

        if Enum.all?(components, &(&1 in Lock.components())) and
             Enum.uniq(components) == components,
           do: {:ok, Map.put(input, :components, components)},
           else: {:error, :invalid_components}

      _other ->
        {:error, :invalid_components}
    end
  end

  defp component(name) when is_atom(name), do: name

  defp component(name) when is_binary(name),
    do: Enum.find(Lock.components(), :unknown, &(Atom.to_string(&1) == name))

  defp component(_other), do: :unknown

  # A platform admin the policy refused because the console shares an origin
  # (`KilnCMS.Accounts.ConsoleOrigin`, ADR 0093) is told so, as the origin
  # checks below the policy always told them; anyone else learns nothing of
  # the origin.
  defp refusal(%Ash.Error.Forbidden{}, actor), do: forbidden_reason(actor)
  defp refusal(error, _actor), do: refusal(error)

  defp forbidden_reason(actor) do
    if ConsoleOrigin.withholds?(actor),
      do: :console_shares_origin,
      else: :forbidden
  end

  defp refusal(%{errors: errors} = error) do
    case Enum.find(errors, &match?(%Refused{}, &1)) do
      %Refused{reason: reason} -> reason
      nil -> error
    end
  end

  defp refusal(error), do: error

  @doc """
  Look for backup sets that aren't in history, and record each once, as
  `actor` (#3838; `KilnCMS.Backups.Rescan`): a platform admin (the Backups
  page's **Rescan**) or `system/0` (`bin/backup rescan`, a release console).

  Always this server's backup directory; `destinations: false` leaves the
  destinations out. `context:` is the request's security context
  (`KilnCMS.Security.Recorder.context/1`), for the `backup_rescanned` event.

  `{:ok, result}` (`t:KilnCMS.Backups.Rescan.result/0`) also when a
  destination or the local import failed: each says so in the result.
  `{:error, reason}`: `:forbidden`, `:console_shares_origin`,
  `:already_running`, `:crashed`, `:audit_failed`, `:register_failed` or `{:read_runs, module}`; no found set
  was recorded, though the local import commits its own rows first.

  It runs in a task of its own, so a caller that goes away (a closed browser
  tab) doesn't stop it, and its event is recorded.
  """
  @spec rescan(term(), keyword()) ::
          {:ok, KilnCMS.Backups.Rescan.result()} | {:error, term()}
  def rescan(actor, opts \\ []) do
    input = %{destinations: Keyword.get(opts, :destinations, true)}

    context = Keyword.get(opts, :context, %{})

    KilnCMS.Backups.RescanTasks
    |> Task.Supervisor.async_nolink(fn ->
      rescan_backups(input, actor: actor, context: context)
    end)
    |> Task.yield(:infinity)
    |> case do
      {:ok, {:ok, result}} -> {:ok, result}
      {:ok, {:error, error}} -> {:error, refusal(error, actor)}
      {:exit, _reason} -> {:error, :crashed}
    end
  end

  @doc """
  Whether `actor` may download `file`, a local file of the run `run_id`
  (part of #2225), and where it is: the History page's click, which writes
  nothing. `KilnCMS.Backups.Run.Actions.Download` lists the checks.

  `{:ok, %{path, name, kind, bytes, stamp, dir_id, identity}}`, where `dir_id` is
  this node's backup-directory id (nil when it has none) and `identity` the
  file's `lstat` identity
  (`KilnCMS.Backups.Run.Actions.Download.identity/1`), or `{:error, reason}`:
  `:forbidden` (only a platform admin may), `:console_shares_origin`,
  `:not_found` (no such run or file of it, an origin that isn't served, or a
  name that isn't one of the row's), `:in_progress`, `{:lock_unreadable,
  reason}`, `:pruned`, `{:other_directory, dir_id}`, `{:dir_id_unreadable,
  reason}`, `:missing`, `:not_regular` or `:unreadable`.
  """
  @spec check_download(term(), term(), term()) :: {:ok, map()} | {:error, term()}
  def check_download(run_id, file, actor) do
    with {:ok, run_id} <- download_run_id(run_id) do
      case check_backup_download(run_id, file, actor: actor) do
        {:ok, download} -> {:ok, download}
        {:error, error} -> {:error, download_refusal(error, actor)}
      end
    end
  end

  @doc """
  `check_download/3`, then the `backup_downloaded` instance event, as
  `actor`, with the request context in `context` (`KilnCMS.Security.Recorder.context/1`).
  The path comes back only once the event is written: `{:error, :audit_failed}`
  otherwise. What the download request calls immediately before it sends the
  file (`KilnCMSWeb.BackupDownloadController`).
  """
  @spec download(term(), term(), term(), map()) :: {:ok, map()} | {:error, term()}
  def download(run_id, file, actor, context \\ %{}) do
    with {:ok, run_id} <- download_run_id(run_id) do
      case download_backup_file(run_id, file, actor: actor, context: context) do
        {:ok, download} -> {:ok, download}
        {:error, error} -> {:error, download_refusal(error, actor)}
      end
    end
  end

  @doc """
  Why downloads are refused on this node right now, or nil (part of #2225):
  `:console_shares_origin` while the console shares an origin with several
  organizations' sites, or that can't be told
  (`KilnCMSWeb.Tenant.console_origin_refusal/0`). What the History page
  shows in place of its Download controls, and in its note that the console
  requests are off too (`console_origin_refusal/1`).
  """
  @spec download_refusal() :: :console_shares_origin | nil
  def download_refusal, do: KilnCMS.Backups.Run.Actions.Download.origin_refusal()

  @doc """
  Why `download_refusal/0` refuses, from the same reads, for the History
  page's note: `:several_orgs` when there is known to be more than one
  organization, `:org_count_unknown` when that can't be told yet, or nil
  when downloads are allowed (#3473). It decides nothing:
  `download_refusal/0` is non-nil exactly when this is.
  """
  @spec download_refusal_reason() :: :several_orgs | :org_count_unknown | nil
  def download_refusal_reason,
    do: KilnCMS.Backups.Run.Actions.Download.origin_refusal_reason()

  @doc """
  Why `actor` is refused a browser-reachable backup write on this node right
  now, or nil (threat model, residual 16): `:console_shares_origin` while
  the console shares an origin with several organizations' sites, or that
  can't be told (`KilnCMSWeb.Tenant.console_origin_refusal/0`, fail-closed).

  Checked server-side by a person's `request/2` (Back up now, Resume) and
  `resend_offsite/2` (Re-send), `test_destination/2`,
  `test_env_destination/1`, `scan_destination_host_key/2`, and the
  destination's `:create`, `:update`, `:trust_host_key` and
  `:adopt_directories` actions.

  Always nil for the `:backups` system actor (`system/0`): the scheduler,
  the step chain, a release console and `bin/backup` are not browsers, so
  no site's injected code can act as them. Any other actor, another
  subsystem's system actor included, is asked.

  Under the same rule a person's platform-admin power authorizes no write
  outside `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0` (ADR 0093), so
  the schedules' create, update and destroy are refused too, by their
  policy. Canceling a backup, a resume or a re-send, and deleting or
  reordering a destination, are on that list and are not refused: none of
  them sends a backup anywhere, and a Cancel is how an admin stops one that
  shouldn't run. Where the policy refuses a platform admin for this reason,
  the functions here answer `:console_shares_origin` rather than a bare
  forbidden (`ConsoleOrigin.withholds?/1`).
  """
  @spec console_origin_refusal(term()) :: :console_shares_origin | nil
  def console_origin_refusal(%KilnCMS.SystemActor{subsystem: :backups}), do: nil
  def console_origin_refusal(_person), do: KilnCMSWeb.Tenant.console_origin_refusal()

  defp origin_ok(actor) do
    case console_origin_refusal(actor) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  @doc "This node's backup-directory id, or nil (what a download link carries)."
  @spec download_dir_id() :: String.t() | nil
  def download_dir_id, do: KilnCMS.Backups.Run.Actions.Download.current_dir_id()

  defp download_run_id(run_id) do
    case Ecto.UUID.cast(run_id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  # A name the argument's own constraints refuse (too long, not a string) is
  # a file of no run: `:not_found`, as the action's own checks say.
  defp download_refusal(%Ash.Error.Invalid{errors: errors} = error, _actor) do
    case Enum.find(errors, &match?(%Refused{}, &1)) do
      %Refused{reason: reason} -> reason
      nil -> if invalid_argument?(errors), do: :not_found, else: error
    end
  end

  defp download_refusal(error, actor), do: refusal(error, actor)

  defp invalid_argument?(errors) do
    errors != [] and
      Enum.all?(
        errors,
        &(match?(%Ash.Error.Action.InvalidArgument{}, &1) or
            match?(%Ash.Error.Changes.InvalidArgument{}, &1) or
            match?(%Ash.Error.Changes.Required{}, &1))
      )
  end

  @doc """
  Enqueue a backup as `system/0` (deprecated: use `request/2` with the actor
  asking). Same options and results as `request/2`; before #2218 it returned
  the `Oban.Job`.
  """
  @spec enqueue(keyword()) :: {:ok, map()} | {:error, term()}
  def enqueue(opts \\ []), do: request(opts, system())

  @doc """
  What the backup lock holds right now, or `nil` when no backup runs: the chain,
  its stamp, trigger, step and part, `parts_total` (the archive step's part
  count, when this node has the chain's backup directory; else nil),
  `destinations_total` and `destination_label` (#2220; during the `offsite`
  step, how many destinations the backup sends to and the redacted label of
  the one `part` names, when this node has the chain's backup directory;
  else nil),
  `components` (#2219; what the backup covers, from its `state.json` when this
  node has the chain's backup directory; else nil), phase (`:running`, or
  `:finishing` once Cancel is refused), when it took the lock, and the queued
  request (`%{trigger, resume, components, requested_at, folds}`, where nil
  `components` is everything) or `nil`. `resume` (#2816) is the stamp a
  resume chain resumes, or nil for a fresh backup.

  `details: true` (the Backups page) adds `waiting_for` (#2816): what a
  resume's start step waits for before it re-opens its run, `:files_server`
  (the server that has the run's files), `:run_unreadable` (#3091: the run's
  row, which says where its files are, couldn't be read), `:cancel_settle`
  (the run's Cancel to settle) or nil. It reads the start job and the run, so the
  `await/2` poll leaves it out.
  """
  @spec in_flight(keyword()) :: map() | nil
  def in_flight(opts \\ []), do: Chain.in_flight(opts)

  @doc """
  Wait for the chain `chain` to settle: `:ok` when its run succeeded, else
  `{:error, reason}` (the run's error, `:canceled`, `{:skipped, error}`,
  `:no_run` when it ended without one, as a resume chain does when it was
  refused or canceled before it re-opened its run (#2539, #2816), or
  `:timeout`). Polls the database, so it
  works from any node. Options: `:timeout` (ms, default 3 hours), `:interval`
  (ms, default 2 s).
  """
  @spec await(String.t(), keyword()) :: :ok | {:error, term()}
  def await(chain, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, :timer.hours(3))
    interval = Keyword.get(opts, :interval, 2_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(chain, interval, deadline)
  end

  defp poll(chain, interval, deadline) do
    case settled(chain) do
      :running ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :timeout}
        else
          Process.sleep(interval)
          poll(chain, interval, deadline)
        end

      outcome ->
        outcome
    end
  end

  defp settled(chain) do
    held? = match?(%{chain: ^chain}, in_flight())

    case list_runs(query: [filter: [chain_id: chain]], actor: system()) do
      {:ok, [%Run{status: :running} | _]} -> :running
      {:ok, _} when held? -> :running
      {:ok, [%Run{status: :succeeded} | _]} -> :ok
      {:ok, [%Run{status: :canceled} | _]} -> {:error, :canceled}
      {:ok, [%Run{status: :skipped, error: error} | _]} -> {:error, {:skipped, error}}
      {:ok, [%Run{error: error} | _]} -> {:error, error}
      {:ok, []} -> {:error, :no_run}
      {:error, _} = error -> error
    end
  end

  @doc """
  The connection string this deployment backs up. `nil` when none can be
  determined, which `availability/0` reports rather than guessing.

  Three sources, in order of trustworthiness:

    1. an explicit `:database_url` config (the escape hatch for anything the
       other two get wrong);
    2. `DATABASE_URL` from the environment — what production actually sets,
       and the *original* string, complete with its query parameters;
    3. a URL rebuilt from `KilnCMS.Repo.config/0`.

  The environment is consulted before the Repo deliberately.
  Ecto's repo supervisor **pops** `:url` and merges the parsed fields back, so
  `Repo.config/0` never contains it — the original string is simply not
  recoverable from there, and rebuilding one is lossy: it drops the query
  string (`?sslmode=require`) and has to re-encode a password Ecto already
  decoded. Rebuilding is the fallback, not the plan.

  Always a URI libpq reads as one (#2719): whichever source wins, a leading
  `ecto://` (the form `DATABASE_URL` is documented in) becomes `postgres://`,
  and the query parameters only Ecto reads are translated (`ssl=false`
  becomes `sslmode=disable`, `pool_size`, `timeout` and `idle_interval` go;
  #2833). Nothing else about the string changes
  (`KilnCMS.Backups.PgUrl.normalize/1`). The password is still in it: connect
  through `pg_connection/1`, which moves it out of argv.
  """
  @spec database_url() :: String.t() | nil
  def database_url do
    PgUrl.normalize(presence(config(:database_url)) || matching_env_url() || repo_url())
  end

  @doc """
  `database_url/0` without its `BACKUP_DATABASE_URL` override: `DATABASE_URL`
  when it names the database the Repo connects to, else the URL rebuilt from
  the Repo's config, normalized for libpq. `nil` for a Unix-socket Repo,
  which has no URL to rebuild.

  The pre-migrate backup (#2228, `KilnCMS.Backups.Before.Migrate`) dumps
  this when `BACKUP_DATABASE_URL` is unset. With it set, the backup goes
  through `backup_database_url/0` instead, once a check has shown that it
  reaches the database the migrator is about to change.
  """
  @spec repo_database_url() :: String.t() | nil
  def repo_database_url, do: PgUrl.normalize(matching_env_url() || repo_url())

  @doc """
  `BACKUP_DATABASE_URL` alone, normalized for libpq, or `nil` when it is not
  set. The pre-migrate backup dumps through it when it is set, after
  checking that it reaches the database the Repo connects to.
  """
  @spec backup_database_url() :: String.t() | nil
  def backup_database_url, do: PgUrl.normalize(presence(config(:database_url)))

  # `DATABASE_URL` is preferred over a rebuild — but ONLY when it describes the
  # database this application is actually connected to.
  #
  # In production the two are the same string (`runtime.exs` sets the Repo's
  # `url:` from it), and the env var is the better source: it is the original,
  # complete with the query parameters a rebuild drops. Elsewhere they can
  # disagree — `config/test.exs` configures discrete fields while a stale
  # `DATABASE_URL` lingers in the shell — and backing up whatever that stale
  # value points at, rather than the database being served, is the worst
  # possible way to be wrong about a backup.
  defp matching_env_url do
    with url when is_binary(url) <- presence(System.get_env("DATABASE_URL")),
         %URI{path: "/" <> database} <- URI.parse(url),
         ^database <- to_string(KilnCMS.Repo.config()[:database]) do
      url
    else
      _ -> nil
    end
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_value), do: nil

  defp repo_url do
    config = KilnCMS.Repo.config()

    with database when is_binary(database) <- Keyword.get(config, :database),
         host when is_binary(host) <- Keyword.get(config, :hostname) do
      "postgres://#{userinfo(config)}#{host}:#{Keyword.get(config, :port, 5432)}/#{database}"
    else
      # No hostname means a unix-socket repo, which has no TCP URL to build —
      # and inventing `localhost` would point `pg_dump` at a different server
      # that may not exist, or none. An honest `nil`: `availability/0` reports
      # `:no_database_url` and the operator sets `BACKUP_DATABASE_URL`.
      #
      # A missing USERNAME is fine by contrast — `userinfo/1` omits it and
      # libpq falls back to `PGUSER`/the current user, which is exactly what a
      # peer-auth deployment wants.
      _ -> nil
    end
  end

  # Percent-encoding, NOT form encoding. `URI.encode_www_form/1` turns a space
  # into `+`, which libpq reads literally — so a password containing a space
  # authenticates as `p+ss` and every backup fails on a deployment that is
  # otherwise working perfectly.
  defp userinfo(config) do
    case Keyword.get(config, :username) do
      username when is_binary(username) ->
        case Keyword.get(config, :password) do
          password when is_binary(password) -> "#{encode(username)}:#{encode(password)}@"
          _ -> "#{encode(username)}@"
        end

      _ ->
        ""
    end
  end

  defp encode(value), do: URI.encode(to_string(value), &URI.char_unreserved?/1)

  defp config(key, default \\ nil) do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end
end
