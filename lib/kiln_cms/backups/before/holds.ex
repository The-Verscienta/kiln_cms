defmodule KilnCMS.Backups.Before.Holds do
  @moduledoc """
  The backup before an editor operation (#2228, ADR 0099), and the hold that
  keeps it out of retention until the operation has succeeded
  (`KilnCMS.Backups.OperationHold`). Called through `KilnCMS.Backups.Before`:
  `start/2`, `resolve/1`, `claim/2`, `succeed/1` and `fail/2`. Everything here writes as `KilnCMS.Backups.system/0`.

  ## Asking for the backup (`start/2`)

  A hold is opened (`:waiting`) and only then is a backup asked for, as the
  system actor, labeled with the operation's trigger
  (`KilnCMS.Backups.Before.label/1`). A backup that started is the hold's
  chain at once (`:adopt_chain`); one that queued or folded behind a running
  backup gets its chain when it starts (`resolve/1`). A request refused
  outright (no `pg_dump`, a queue of another kind) fails the hold's backup
  (`:backup_failed`) and answers as `Before.settle/2` does: an error, or an
  override when `BACKUP_BEFORE_ALLOW_FAILURE` names the operation.

  One hold has a stamp, ever (the row's `:unique_stamp`). With
  `:reuse_minutes`, a recent backup another hold ever had is skipped, and
  so is one whose directory is this node's when a claim would refuse it
  here: its `.keep` or the pre-migrate status is in the way, or its files
  aren't all there. Then one backup is asked for. Nothing else here asks
  for one: `resolve/1`, `claim/2` and the sweeper never do.

  ## Which run is the backup (`resolve/1`)

  With the chain known, the chain's run. Without it, the first in-app run
  that started after the hold was opened, of a chain other than the one its
  request queued behind (recorded as `behind_chain_id`): the lock runs one
  backup at a time, and the request the hold queued (or folded into) is the
  next one to start. The chain it queued behind can open its run after the
  hold, since a request only queues a chain's first step. A resume keeps its
  run's original `started_at`, so it is never taken for one.

  A known chain with no run may have had it moved to a resume's chain before
  it was ever seen. Only once the lock no longer names the chain, and a
  second look still finds no run of it, does that rule stand in for it.
  Known limit: both uses compare a run's `started_at` with the hold's
  `inserted_at`, which different nodes' clocks may have written, so with
  clocks that differ a run that started just before the hold can still be
  taken for its backup.

  The run qualifies when it succeeded, every component the hold asked for
  has a verified artifact, and its backup directory is known (`dir_id`); the
  hold is then `:ready`, with the run's stamp and directory. A run whose
  stamp another hold has (two holds' requests folded onto one backup) makes
  this one `:backup_failed` (`set_taken`). So does a chain that settled
  without a qualifying run (its run failed, was canceled, or never opened).
  A chain still running, or one the lock still names, leaves it `:waiting`.

  ## The operation (`claim/2`, `succeed/1`, `fail/2`)

  `claim/2` never trusts an earlier attempt: each one puts the `.keep` on the
  set, or finds its own there, and checks it. It runs outside any
  transaction (`{:error, :in_transaction}`), in this order:

    1. Save the file's token on the row (`:record_keep`). The first one
       saved is the hold's for good, so a retry after a crash knows its own
       file.
    2. On the node that has the set's directory (`pin_here/1`): refuse if
       the pre-migrate status file names the stamp and isn't done with it,
       or can't be read, and unless the set is there. Create the `.keep`
       (`Keep.publish/3`), or find this hold's own there. Any other file, an
       operator's included, is left alone and means `:set_taken`: a hold is
       protected only by a file it made. Then check the file, the status
       file, the row and the set again. If the status names the stamp by
       now, or the set isn't there, refuse and leave the file: another
       attempt may have passed on it and be about to start the operation.
       It goes when the hold ends. If the hold has ended already, its file
       goes, unless the status names the stamp or can't be read. If the row
       can't be read, the file stays.
    3. When that isn't this node, one job per attempt does step 2 there
       (`KilnCMS.Backups.OperationHoldKeepWorker`). Only that job's own
       recorded success counts. It is waited on for `:timeout` ms. Its
       failure is the one step 2 would have given here.
    4. Claim the hold (`:start_operation`, from `:ready` only, with its
       token saved). The operation starts only after that commits.

  The set is there when every file that the hold's run records for the
  components it asked for is (`KilnCMS.Backups.Before.SetFiles`). The run
  must have the hold's stamp and directory. Anything missing or different is
  `:set_missing`, and anything that can't be looked at `:set_unreadable`. The
  check that counts is the one with the `.keep` there, which keeps retention
  from deleting the set afterwards. Nothing keeps anyone else from it.

  Each of those leaves the hold `:ready` (it still holds) and blocks the
  operation: `{:error, {:keep, reason}}`, unless
  `BACKUP_BEFORE_ALLOW_FAILURE` names the operation, which then starts
  anyway, with a warning. The override covers nothing else: not a hold that
  isn't `:ready` any more, not a hold or run that couldn't be read, and not
  a job that crashed. A job that runs after its attempt gave up may still
  create the file, for a hold that is `:ready`, `:running` or
  `:operation_failed`.

  ## The end

  `succeed/1` ends the hold; `fail/2` keeps it and its `.keep` until a
  platform admin releases it. `refuse/2` ends a `:ready` hold whose operation
  is known not to have started (`:abandoned`, error `refused:<kind>`). The transition that ends a hold queues the
  file's removal in its own transaction. That job (`release_here/2`) reads
  the row again and deletes only exactly its file, and not while the
  pre-migrate status file names the stamp and isn't done with it, or can't
  be read. A boot can stay on a set whose `.keep` is a hold's
  (`KilnCMS.Backups.Before.Migrate`, "Whose `.keep`"), and then that file is
  all that keeps the set the boot would restore. The removal is tried again
  until the status clears. After a day it is given up, and the file stays.

  Known limit: the status is read just before the file is deleted, and a
  boot looks at the `.keep` just before it writes the status. A boot that
  finds the hold's file and has not written the status when it is read can
  still lose it. No dump comes between those two, so the gap is short. The
  boot never counts on the file: it warns that nothing of its own keeps the
  set, and says how to pin it. A set it is using is never replaced by a
  dump, whether its `.keep` is there or not.
  """

  alias KilnCMS.Backups

  alias KilnCMS.Backups.{
    Before,
    DirId,
    OperationHold,
    OperationHoldKeepWorker,
    Run,
    WorkState
  }

  alias KilnCMS.Backups.Before.{Keep, SetFiles}
  alias KilnCMS.Repo

  require Ash.Query
  require Logger

  # A directory's queue runs one job at a time, and a backup's steps share
  # it, so a pin there can wait behind a whole step. The `default`-queue
  # fallback snoozes 30 s at a time (`OperationHoldKeepWorker`), well inside
  # this.
  @default_timeout_ms 15 * 60_000
  @poll_ms 250

  # The statuses in which a hold's `.keep` may be created (a late job's
  # included), and the only ones in which it may be deleted.
  @pinnable [:ready, :running, :operation_failed]
  @ended [:succeeded, :abandoned, :released]

  # A marker that keeps appearing and disappearing under the create.
  @publish_tries 3

  # Above any status file: it lists a few hundred migration versions.
  @status_bytes 1_048_576

  @stamp_index "backup_operation_holds_unique_stamp_index"

  @type start_result ::
          {:ok, OperationHold.t()}
          | {:ok, {:skipped, Before.skip_reason()}}
          | {:ok, {:overridden, term()}}
          | {:error, term()}

  ## Asking for the backup

  @doc """
  Open a hold for `operation` and ask for its backup. Options: `:org_id`
  (the site whose operation it is), `:detail` (a count), `:operation_ref`
  (the editor operation it is a backup for), `:components` (what
  the backup must cover, default `[:db]`), and `:reuse_minutes` (default 0:
  always a new backup; above 0, a qualifying in-app run that finished this
  recently and that no other hold ever had is held instead, `reused: true`).

  `{:ok, hold}` (`:waiting`, or `:ready` when reused), `{:ok, {:skipped,
  reason}}` when backups aren't configured here (no hold is opened),
  `{:ok, {:overridden, reason}}` or `{:error, reason}` when the backup was
  refused (the hold is `:backup_failed`).
  """
  @spec start(atom(), keyword()) :: start_result()
  def start(operation, opts \\ []) when operation in [:empty_trash, :delete_form] do
    case Before.skip_reason(operation) do
      nil -> open_and_request(operation, opts)
      reason -> {:ok, {:skipped, reason}}
    end
  end

  defp open_and_request(operation, opts) do
    components = Keyword.get(opts, :components, [:db])

    input = %{
      operation: operation,
      org_id: opts[:org_id],
      detail: opts[:detail],
      components: components,
      operation_ref: opts[:operation_ref]
    }

    with {:ok, hold} <- Backups.open_backup_operation_hold(input, actor: Backups.system()) do
      case reuse(hold, Keyword.get(opts, :reuse_minutes, 0)) do
        :none -> request(hold, operation, components)
        reused_or_error -> reused_or_error
      end
    end
  end

  defp request(hold, operation, components) do
    case Backups.request(
           [trigger: Before.label(operation), components: components],
           Backups.system()
         ) do
      {:ok, %{status: :started, chain: chain}} ->
        Backups.adopt_backup_operation_hold_chain(hold, %{chain_id: chain},
          actor: Backups.system()
        )

      {:ok, %{status: status, chain: behind}} when status in [:queued, :folded] ->
        Backups.adopt_backup_operation_hold_chain(hold, %{behind_chain_id: behind},
          actor: Backups.system()
        )

      {:error, reason} ->
        case fail_backup(hold, reason) do
          {:ok, _failed} -> Before.settle(operation, {:error, reason})
          {:error, _} = error -> error
        end
    end
  end

  # The newest qualifying in-app run that finished within the last `minutes`
  # and isn't taken. Whether another hold ever had its stamp is decided by
  # the row's unique index as this one resolves to it.
  defp reuse(hold, minutes) do
    hold
    |> candidates(minutes)
    |> Enum.reject(&refused_here?(&1, hold))
    |> Enum.reduce_while(:none, fn run, :none ->
      case resolve_to(hold, run, true) do
        {:error, :set_taken} -> {:cont, :none}
        result -> {:halt, result}
      end
    end)
  end

  defp candidates(_hold, minutes) when not is_integer(minutes) or minutes <= 0, do: []

  defp candidates(hold, minutes) do
    since = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

    query =
      Run
      |> Ash.Query.filter(origin == :app and status == :succeeded and finished_at >= ^since)
      |> Ash.Query.sort(finished_at: :desc)
      |> Ash.Query.limit(5)

    case Backups.list_runs(query: query, actor: Backups.system(), authorize_with: :error) do
      {:ok, runs} -> Enum.filter(runs, &qualifies?(&1, hold))
      {:error, _} -> []
    end
  end

  # What a claim on this node would refuse. A set in another node's
  # directory is checked there, by the claim.
  defp refused_here?(%Run{stamp: stamp, dir_id: dir_id} = run, hold) do
    here?(dir_id) and
      (Keep.owner(Keep.path(Backups.dir(), stamp)) != :none or
         pre_migrate(Backups.dir(), stamp) != :clear or
         SetFiles.check(Backups.dir(), run, hold.components) != :ok)
  end

  ## Which run is the backup

  @doc """
  Look again at a `:waiting` hold's backup (see the moduledoc): `{:ok, hold}`
  as it is now, `:ready`, `:backup_failed` or still `:waiting`. A hold in any
  other status comes back as it is. `{:error, reason}` when the runs or the
  lock can't be read (nothing changed).
  """
  @spec resolve(OperationHold.t()) :: {:ok, OperationHold.t()} | {:error, term()}
  def resolve(%OperationHold{status: :waiting} = hold) do
    hold
    |> do_resolve()
    |> reread_if_stale(hold)
  end

  def resolve(%OperationHold{} = hold), do: {:ok, hold}

  defp do_resolve(hold) do
    with {:ok, hold} <- adopt(hold),
         {:ok, run} <- hold_run(hold),
         {:ok, hold} <- note_run(hold, run) do
      cond do
        is_nil(hold.chain_id) and is_nil(run) -> {:ok, hold}
        run && qualifies?(run, hold) -> hold |> resolve_to(run, false) |> lost_stamp(hold)
        run && run.status == :running -> {:ok, hold}
        true -> settled_without_backup(hold, run)
      end
    else
      {:starting, hold} -> {:ok, hold}
      {:error, _} = error -> error
    end
  end

  # Another hold has that backup. It isn't shared, and no second backup is
  # asked for here.
  defp lost_stamp({:error, :set_taken}, hold), do: fail_backup(hold, :set_taken)
  defp lost_stamp(result, _hold), do: result

  # A transition refused because the row moved meanwhile (another resolve,
  # the sweeper): the hold as it is now, as documented.
  defp reread_if_stale(
         {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}},
         hold
       ) do
    case Backups.get_backup_operation_hold(hold.id,
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, %OperationHold{} = fresh} -> {:ok, fresh}
      {:ok, nil} -> {:error, :no_such_hold}
      {:error, error} -> {:error, {:read_hold, error.__struct__}}
    end
  end

  defp reread_if_stale(result, _hold), do: result

  # A hold whose request queued or folded: the first in-app run that started
  # after it was opened, of a chain other than the one it waited behind
  # (whose run may open after the hold did: the request only queues the
  # chain's first step), once there is one.
  defp adopt(%OperationHold{chain_id: nil} = hold) do
    case first_run_after(hold) do
      {:ok, %Run{chain_id: chain, id: run_id}} when is_binary(chain) ->
        Backups.adopt_backup_operation_hold_chain(hold, %{chain_id: chain, run_id: run_id},
          actor: Backups.system()
        )

      {:ok, nil} ->
        {:ok, hold}

      {:error, _} = error ->
        error
    end
  end

  defp adopt(hold), do: {:ok, hold}

  defp first_run_after(hold) do
    query =
      Run
      |> Ash.Query.filter(
        origin == :app and started_at >= ^hold.inserted_at and not is_nil(chain_id)
      )
      |> then(fn query ->
        case hold.behind_chain_id do
          nil -> query
          behind -> Ash.Query.filter(query, chain_id != ^behind)
        end
      end)
      |> Ash.Query.sort(started_at: :asc, id: :asc)
      |> Ash.Query.limit(1)

    case Backups.list_runs(query: query, actor: Backups.system(), authorize_with: :error) do
      {:ok, runs} -> {:ok, List.first(runs)}
      {:error, error} -> {:error, {:read_runs, error.__struct__}}
    end
  end

  # The hold's run. Once seen, by its id: a resume or a re-send moves a run
  # to a chain of its own (`chain_id`), and the backup is still that run.
  # Before that, its chain's run. With none, the chain may still be opening
  # it (`:starting`, while the lock names the chain), or have opened it
  # between the two looks; only when the lock has let go and the second look
  # finds none either was it moved by a resume before it was ever seen, and
  # then it is the first in-app run started after the hold: a resume keeps
  # its run's start, and any backup that started after the request covers it.
  defp hold_run(%OperationHold{run_id: run_id}) when is_binary(run_id),
    do: read_one(filter: [id: run_id], limit: 1)

  defp hold_run(%OperationHold{chain_id: nil}), do: {:ok, nil}

  defp hold_run(%OperationHold{chain_id: chain} = hold) do
    with {:ok, nil} <- chain_run(chain),
         {:held, {:ok, false}} <- {:held, any_chain_held?([chain])},
         {:ok, nil} <- chain_run(chain) do
      first_run_after(hold)
    else
      {:held, {:ok, true}} -> {:starting, hold}
      {:held, {:error, _} = error} -> error
      found_or_error -> found_or_error
    end
  end

  defp chain_run(chain),
    do: read_one(filter: [chain_id: chain], sort: [started_at: :desc], limit: 1)

  defp read_one(query) do
    case Backups.list_runs(query: query, actor: Backups.system(), authorize_with: :error) do
      {:ok, runs} -> {:ok, List.first(runs)}
      {:error, error} -> {:error, {:read_runs, error.__struct__}}
    end
  end

  defp note_run(%OperationHold{run_id: nil} = hold, %Run{id: run_id}),
    do:
      Backups.adopt_backup_operation_hold_chain(hold, %{run_id: run_id}, actor: Backups.system())

  defp note_run(hold, _run), do: {:ok, hold}

  # The hold's backup ended without one, unless the lock still names its
  # chain or its run's current chain (its run is not open yet, it is past
  # its run's last write, or a resume is running it).
  defp settled_without_backup(hold, run) do
    chains = Enum.uniq(Enum.reject([hold.chain_id, run && run.chain_id], &is_nil/1))

    case any_chain_held?(chains) do
      {:ok, true} -> {:ok, hold}
      {:ok, false} -> fail_backup(hold, why_not(run))
      {:error, _} = error -> error
    end
  end

  defp any_chain_held?(chains) do
    case Backups.backup_lock(actor: Backups.system(), authorize_with: :error) do
      {:ok, %{chain_id: chain}} when not is_nil(chain) -> {:ok, chain in chains}
      {:ok, _free_or_none} -> {:ok, false}
      {:error, error} -> {:error, {:read_lock, error.__struct__}}
    end
  end

  @doc false
  # Whether anything may still be making `hold`'s backup: its run is
  # running, or the lock names its chain or its run's chain, or (no chain
  # yet) the lock is held at all, since its request may be queued there.
  # Unreadable is yes: a hold is failed only on evidence.
  @spec in_progress?(OperationHold.t()) :: boolean()
  def in_progress?(%OperationHold{chain_id: nil, run_id: nil}) do
    case Backups.backup_lock(actor: Backups.system(), authorize_with: :error) do
      {:ok, %{chain_id: chain}} when not is_nil(chain) -> true
      {:ok, _free_or_none} -> false
      {:error, _error} -> true
    end
  end

  def in_progress?(%OperationHold{} = hold) do
    case hold_run(hold) do
      {:ok, %Run{status: :running}} ->
        true

      {:ok, run} ->
        chains = Enum.uniq(Enum.reject([hold.chain_id, run && run.chain_id], &is_nil/1))
        any_chain_held?(chains) != {:ok, false}

      _starting_or_unreadable ->
        true
    end
  end

  defp why_not(nil), do: :no_run
  defp why_not(%Run{status: :succeeded, dir_id: nil}), do: :no_directory
  defp why_not(%Run{status: :succeeded}), do: :unverified
  defp why_not(%Run{status: status}), do: {:run, status}

  # Succeeded, in-app, in a known backup directory, and every component the
  # hold asked for verified (one this release doesn't know never is).
  defp qualifies?(%Run{status: :succeeded, origin: :app} = run, hold) do
    is_binary(run.stamp) and is_binary(run.dir_id) and
      Enum.all?(hold.components, fn kind ->
        Enum.any?(run.artifacts || [], &(&1.kind == kind and &1.verified == true))
      end)
  end

  defp qualifies?(_run, _hold), do: false

  # `{:error, :set_taken}` when another hold has (or ever had) that stamp.
  defp resolve_to(hold, run, reused?) do
    result =
      Backups.resolve_backup_operation_hold(
        hold,
        %{
          stamp: run.stamp,
          run_id: run.id,
          dir_id: run.dir_id,
          chain_id: hold.chain_id || run.chain_id,
          reused: reused?
        },
        actor: Backups.system()
      )

    case result do
      {:error, %Ash.Error.Invalid{errors: errors}} = error ->
        if Enum.any?(errors, &stamp_taken?/1), do: {:error, :set_taken}, else: error

      result ->
        result
    end
  end

  # By the constraint's name: a message can change under this, and any other
  # invalid attribute is not a taken stamp.
  defp stamp_taken?(%Ash.Error.Changes.InvalidAttribute{private_vars: vars}) when is_list(vars),
    do: vars[:constraint_type] == :unique and vars[:constraint] == @stamp_index

  defp stamp_taken?(_error), do: false

  defp fail_backup(hold, reason) do
    Backups.fail_backup_operation_hold_backup(hold, %{error: kind(reason)},
      actor: Backups.system()
    )
  end

  ## The operation

  @doc """
  Pin the set and claim a `:ready` hold for its operation (see the
  moduledoc): `{:ok, hold}` (`:running`), or `{:error, reason}` and the
  operation must not run: `:in_transaction` (called inside a transaction),
  `:not_ready` (not `:ready` any more: abandoned, swept, or claimed
  already), `{:read_hold, module}` or `{:read_runs, module}` (the hold or
  its run couldn't be read), `{:pin_job, how}` (the job on the directory's
  node ended without saying why), `{:keep, reason}` (the `.keep` couldn't be
  put on the set; something else has the set (`:set_taken`, `:pre_migrate`);
  its files aren't all there, or can't be looked at (`:set_missing`,
  `:set_unreadable`); or no node with its directory took the job
  (`:backup_dir_elsewhere`)), or `:keep_timeout` (the directory's node
  didn't answer within `:timeout` ms: by default `claim_timeout_ms:` under
  `config :kiln_cms, KilnCMS.Backups.Before`, else
  #{div(@default_timeout_ms, 60_000)} minutes). The hold stays `:ready`.
  With `BACKUP_BEFORE_ALLOW_FAILURE` naming the operation, those last two
  start it anyway, with a warning, and nothing else does.

  It can wait that long for another node, so call it from a job (PR 3's
  operations run in one), never from a LiveView process.
  """
  @spec claim(OperationHold.t(), keyword()) :: {:ok, OperationHold.t()} | {:error, term()}
  def claim(%OperationHold{} = hold, opts \\ []) do
    # The token must be committed before its file exists, and the hold
    # before its operation starts: a caller's transaction could undo both.
    if Repo.in_transaction?() do
      {:error, :in_transaction}
    else
      with {:ok, hold} <- ready(hold), do: pin_and_start(hold, opts)
    end
  end

  defp pin_and_start(hold, opts) do
    case save_token_and_pin(hold, opts) do
      :ok -> start_operation(hold, false)
      {:error, reason} -> unpinned(hold, reason)
    end
  end

  defp save_token_and_pin(%OperationHold{dir_id: nil}, _opts),
    do: {:error, {:keep, :no_directory}}

  defp save_token_and_pin(hold, opts) do
    with {:ok, hold} <- save_token(hold) do
      if here?(hold.dir_id),
        do: pin_here(hold.id),
        else: pin_elsewhere(hold, Keyword.get_lazy(opts, :timeout, &claim_timeout_ms/0))
    end
  end

  # The row keeps the first token it was given (`KeepTokenOnce`).
  defp save_token(hold) do
    input = %{
      keep_token: Keep.token(:hold),
      claim_started_at: DateTime.utc_now(),
      error: nil
    }

    case Backups.record_backup_operation_hold_keep(hold, input, actor: Backups.system()) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} ->
        {:error, :not_ready}

      {:error, error} ->
        {:error, {:record_keep, error.__struct__}}
    end
  end

  # No `.keep`: blocked, as a failed backup is, unless the override names
  # the operation. A hold that stopped being `:ready` meanwhile is not the
  # operation's any more either way.
  defp unpinned(hold, reason) do
    if keep_failure?(reason) and Before.allow_failure?(hold.operation) do
      Logger.warning(
        "Backup #{hold.stamp} couldn't be held with a .keep (#{inspect(reason)}); " <>
          "BACKUP_BEFORE_ALLOW_FAILURE lets #{hold.operation} go ahead anyway"
      )

      start_operation(hold, true)
    else
      {:error, reason}
    end
  end

  @doc false
  # How long `claim/2` waits by default.
  @spec claim_timeout_ms() :: pos_integer()
  def claim_timeout_ms do
    case :kiln_cms |> Application.get_env(Before, []) |> Keyword.get(:claim_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _default -> @default_timeout_ms
    end
  end

  # What the override covers. Only what is named here: a hold or run that
  # couldn't be read, or a hold that isn't `:ready`, never is.
  defp keep_failure?(:keep_timeout), do: true
  defp keep_failure?({:keep, _reason}), do: true
  defp keep_failure?(_reason), do: false

  defp ready(hold) do
    case Backups.get_open_backup_operation_hold(hold.id,
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, %OperationHold{status: :ready} = fresh} -> {:ok, fresh}
      {:ok, _other} -> {:error, :not_ready}
      {:error, error} -> {:error, {:read_hold, error.__struct__}}
    end
  end

  defp start_operation(hold, unpinned?) do
    case Backups.start_backup_operation_hold(hold, %{allow_unpinned: unpinned?},
           actor: Backups.system()
         ) do
      {:ok, hold} -> {:ok, hold}
      {:error, %Ash.Error.Invalid{}} -> {:error, :not_ready}
      {:error, error} -> {:error, {:start, error.__struct__}}
    end
  end

  @doc "The operation succeeded: the hold ends and its `.keep` goes."
  @spec succeed(OperationHold.t()) :: {:ok, OperationHold.t()} | {:error, term()}
  def succeed(%OperationHold{} = hold),
    do: Backups.succeed_backup_operation_hold(hold, actor: Backups.system())

  @doc """
  The operation is known not to have started, and won't: end a `:ready`
  hold without a platform admin (`:abandoned`, error `refused:<kind>`).
  Only the operation's own job calls this, after its own claim was refused
  or before it claimed at all: nothing else claims the hold, so a `:ready`
  hold's operation hasn't run. A `.keep` the refused claim made goes as for
  any end. `{:error, _}` for a hold that isn't `:ready` any more.
  """
  @spec refuse(OperationHold.t(), term()) :: {:ok, OperationHold.t()} | {:error, term()}
  def refuse(%OperationHold{} = hold, reason),
    do:
      Backups.refuse_backup_operation_hold(hold, %{error: refused_kind(reason)},
        actor: Backups.system()
      )

  @doc false
  # What `refuse/2` records: `refused:` and the reason's kind, within the
  # column's 120 characters.
  @spec refused_kind(term()) :: String.t()
  def refused_kind(reason), do: String.slice("refused:" <> kind(reason), 0, 120)

  @doc """
  The operation failed: the hold and its `.keep` stay until a platform admin
  releases it. `reason` is recorded as its kind only.
  """
  @spec fail(OperationHold.t(), term()) :: {:ok, OperationHold.t()} | {:error, term()}
  def fail(%OperationHold{} = hold, reason),
    do: Backups.fail_backup_operation_hold(hold, %{error: kind(reason)}, actor: Backups.system())

  ## The `.keep`, on its directory's node

  @doc false
  # Step 2 of a claim, on the node that has the set's directory: here, or in
  # an `OperationHoldKeepWorker` job. `:ok` only when the hold's own file is
  # there and the checks after it passed.
  @spec pin_here(String.t()) :: :ok | {:error, term()}
  def pin_here(hold_id) do
    with {:ok, hold} <- pinnable(hold_id) do
      case pin(hold, Keep.path(Backups.dir(), hold.stamp)) do
        {:error, {:keep, reason}} -> keep_failed(hold, reason)
        result -> result
      end
    end
  end

  # Read again here, never taken from the caller: the row decides the token.
  defp pinnable(hold_id) do
    case read_hold(hold_id) do
      {:ok, %OperationHold{status: status, keep_token: token} = hold}
      when status in @pinnable and is_binary(token) ->
        if WorkState.valid_stamp?(hold.stamp) and here?(hold.dir_id),
          do: {:ok, hold},
          else: {:error, {:keep, :not_here}}

      {:ok, _ended_missing_or_unclaimed} ->
        {:error, :not_ready}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_hold(hold_id) do
    case Backups.get_backup_operation_hold(hold_id,
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, hold_or_nil} -> {:ok, hold_or_nil}
      {:error, error} -> {:error, {:read_hold, error.__struct__}}
    end
  end

  # The set is looked at first only so that a claim that can't succeed makes
  # no file: `still_pinnable/2`'s look is the one that counts.
  defp pin(hold, keep) do
    with :clear <- pre_migrate(Backups.dir(), hold.stamp),
         {:set, :ok} <- {:set, set_here(hold)},
         :ok <- put_keep(keep, hold.keep_token, @publish_tries),
         {:ours, _stat} <- Keep.match(keep, hold.keep_token) do
      still_pinnable(hold, keep)
    else
      :missing -> {:error, {:keep, :vanished}}
      :other -> {:error, {:keep, :set_taken}}
      {:set, {:error, _} = error} -> error
      {:error, reason} -> {:error, {:keep, reason}}
      status when status in [:named, :unreadable] -> {:error, {:keep, :pre_migrate}}
    end
  end

  # Whether the hold's set is in this node's directory, as its own run
  # recorded it. A run that can't be read isn't a `.keep` failure.
  defp set_here(%OperationHold{run_id: nil}), do: {:error, {:keep, :set_missing}}

  defp set_here(%OperationHold{run_id: run_id, stamp: stamp, dir_id: dir_id} = hold) do
    with {:ok, %Run{stamp: ^stamp, dir_id: ^dir_id} = run} <-
           read_one(filter: [id: run_id], limit: 1),
         :ok <- SetFiles.check(Backups.dir(), run, hold.components) do
      :ok
    else
      {:ok, _gone_or_another} -> {:error, {:keep, :set_missing}}
      {:error, {:read_runs, _module}} = error -> error
      {:error, reason} -> {:error, {:keep, reason}}
    end
  end

  # `:ok`: this hold's own file, made by this call or there already.
  # Anything else there is left alone.
  defp put_keep(_keep, _token, 0), do: {:error, :unstable}

  defp put_keep(keep, token, tries) do
    case Keep.match(keep, token) do
      {:ours, _stat} -> :ok
      :other -> {:error, :set_taken}
      {:error, posix} -> {:error, posix}
      :missing -> publish(keep, token, tries)
    end
  end

  defp publish(keep, token, tries) do
    case Keep.publish(keep, token) do
      {:ok, _made} -> :ok
      {:error, :taken} -> put_keep(keep, token, tries - 1)
      {:error, {:link, posix}} -> {:error, posix}
      {:error, posix} -> {:error, posix}
    end
  end

  # With the file there, the status file, the row and the set once more, in
  # that order. When the set isn't there the file stays, as it does for the
  # status. For a hold that has ended, the status file again
  # (`undo_ended/2`).
  defp still_pinnable(hold, keep) do
    named = pre_migrate(Backups.dir(), hold.stamp)

    case {read_hold(hold.id), named} do
      {{:ok, %OperationHold{status: status}}, _named} when status in @ended ->
        undo_ended(hold, keep)
        {:error, :not_ready}

      {{:ok, %OperationHold{status: status} = row}, :clear} when status in @pinnable ->
        if row.keep_token == hold.keep_token, do: set_here(row), else: {:error, :not_ready}

      {{:ok, %OperationHold{status: status}}, _named_or_unreadable}
      when status in @pinnable ->
        # The file stays, `:ready` or not, whoever made it: another attempt
        # may have passed on it already, and then it is the operation's
        # protection.
        {:error, {:keep, :pre_migrate}}

      {{:ok, _missing_or_unknown}, _named} ->
        {:error, :not_ready}

      {{:error, reason}, _named} ->
        Logger.warning(
          "Left the .keep for backup #{hold.stamp} in place: couldn't read its hold " <>
            "(#{hold.id}) again"
        )

        {:error, reason}
    end
  end

  # As `release_here/2`, which may have come and gone already: the status
  # file is read last, right before the delete. A boot can have named the
  # set while the row was read.
  defp undo_ended(hold, keep) do
    if pre_migrate(Backups.dir(), hold.stamp) == :clear do
      undo(hold, keep)
    else
      Logger.warning(
        "Left the .keep for backup #{hold.stamp} in place: its hold (#{hold.id}) ended, " <>
          "but the pre-migrate status file names that backup or can't be read. It keeps " <>
          "that backup until it is deleted by hand"
      )
    end
  end

  defp undo(hold, keep) do
    with {:error, posix} <- Keep.remove(keep, hold.keep_token) do
      Logger.warning(
        "Couldn't remove the .keep for backup #{hold.stamp} (#{inspect(posix)}) although " <>
          "its hold ended meanwhile; it keeps that backup until it is deleted by hand"
      )
    end
  end

  defp keep_failed(hold, reason) do
    Logger.warning(
      "Couldn't hold backup #{hold.stamp} with a .keep before #{hold.operation} " <>
        "(#{inspect(reason)}); the hold stays in place"
    )

    _ =
      Backups.record_backup_operation_hold_keep(hold, %{error: "keep:#{kind(reason)}"},
        actor: Backups.system()
      )

    {:error, {:keep, reason}}
  end

  # The pre-migrate status file (ADR 0098) on `stamp`: `:named` unless it
  # says another stamp or that it is done with this one (`succeeded`),
  # `:unreadable` when it is there but can't be read as one, `:clear`
  # otherwise (a missing file included).
  defp pre_migrate(dir, stamp) do
    case Keep.read(Before.Migrate.status_path(dir), @status_bytes) do
      :missing -> :clear
      {:ok, text, _stat} -> text |> Jason.decode() |> named(stamp)
      _not_regular_or_unreadable -> :unreadable
    end
  end

  defp named({:ok, %{"version" => 1, "stamp" => stamp, "outcome" => "succeeded"}}, stamp),
    do: :clear

  defp named({:ok, %{"version" => 1, "stamp" => stamp}}, stamp), do: :named
  defp named({:ok, %{"version" => 1, "stamp" => other}}, _stamp) when is_binary(other), do: :clear
  defp named(_unreadable, _stamp), do: :unreadable

  # Through the directory's node: one job for this attempt, then waited on.
  defp pin_elsewhere(hold, timeout) do
    attempt = Ash.UUID.generate()

    case Oban.insert(OperationHoldKeepWorker.pin_job(hold, attempt)) do
      {:ok, job} ->
        await_pin(hold, job.id, attempt, System.monotonic_time(:millisecond) + timeout)

      {:error, reason} ->
        {:error, {:keep, {:not_queued, kind(reason)}}}
    end
  end

  defp await_pin(hold, job_id, attempt, deadline) do
    case OperationHoldKeepWorker.pin_result(job_id, hold.id, attempt) do
      :ok ->
        :ok

      {:error, reason} ->
        with {:ok, _ready} <- ready(hold), do: {:error, reason}

      :waiting ->
        with {:ok, _ready} <- ready(hold), :ok <- wait(deadline) do
          await_pin(hold, job_id, attempt, deadline)
        end
    end
  end

  defp wait(deadline) do
    if System.monotonic_time(:millisecond) >= deadline,
      do: {:error, :keep_timeout},
      else: Process.sleep(@poll_ms)
  end

  @doc false
  # The removal of an ended hold's `.keep`, in its `OperationHoldKeepWorker`
  # job on the node that has directory `dir_id`. The row decides, read now:
  # only `:succeeded`, `:abandoned` or `:released`, in this directory, with
  # its token, deletes anything, and then only exactly its file
  # (`Keep.remove/2`). `{:retry, reason}`: the row, the directory's id or
  # the file couldn't be read, so it isn't known yet, or the pre-migrate
  # status file names the stamp or can't be read (`:pre_migrate`, see
  # "The end").
  @spec release_here(String.t(), String.t()) ::
          :released | :gone | :kept | :not_ended | {:retry, term()}
  def release_here(hold_id, dir_id) do
    case read_hold(hold_id) do
      {:ok, %OperationHold{status: status, dir_id: ^dir_id, keep_token: token, stamp: stamp}}
      when status in @ended and is_binary(token) ->
        cond do
          not WorkState.valid_stamp?(stamp) -> :not_ended
          # The directory's id can't be read now, or changed since the job
          # looked.
          not here?(dir_id) -> {:retry, :elsewhere}
          pre_migrate(Backups.dir(), stamp) != :clear -> {:retry, :pre_migrate}
          true -> stamp |> remove(token) |> removed()
        end

      {:ok, _missing_active_or_other} ->
        :not_ended

      {:error, reason} ->
        {:retry, reason}
    end
  end

  defp remove(stamp, token), do: Backups.dir() |> Keep.path(stamp) |> Keep.remove(token)

  defp removed({:error, posix}), do: {:retry, posix}
  defp removed(result), do: result

  @doc false
  # Whether this node has backup directory `dir_id`. A hold without one is
  # nobody's: which directory holds its set isn't known.
  @spec here?(String.t() | nil) :: boolean()
  def here?(nil), do: false
  def here?(dir_id), do: DirId.current(Backups.dir()) == {:ok, dir_id}

  @doc """
  A reason as the hold records it: its kind, never message text (an atom's
  name, a tuple's first two atoms, an exception's module), capped. Any
  string is text, so it becomes `"error"`. So does anything that would come
  out as a `swept:` code, whatever its shape. `succeed/1` and
  `:fail_operation` act on those, so an operation's own failure must never be
  recorded as one. The sweeper writes them itself, without this.
  """
  @spec kind(term()) :: String.t()
  def kind(reason) do
    case reason |> do_kind() |> String.slice(0, 120) do
      "swept:" <> _code -> "error"
      kind -> kind
    end
  end

  defp do_kind(reason) when is_atom(reason), do: inspect_atom(reason)
  defp do_kind(reason) when is_binary(reason), do: "error"
  defp do_kind(%{__exception__: true, __struct__: module}), do: inspect(module)
  defp do_kind(%{__struct__: module}), do: inspect(module)

  defp do_kind(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      first when is_atom(first) -> first |> inspect_atom() |> with_second(reason)
      _other -> "error"
    end
  end

  defp do_kind(_reason), do: "error"

  defp with_second(first, reason) when tuple_size(reason) >= 2 do
    case elem(reason, 1) do
      second when is_atom(second) and not is_nil(second) -> "#{first}:#{inspect_atom(second)}"
      _other -> first
    end
  end

  defp with_second(first, _reason), do: first

  # A module by its name (`RuntimeError`), any other atom bare (`eacces`).
  defp inspect_atom(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> module -> module
      name -> name
    end
  end
end
