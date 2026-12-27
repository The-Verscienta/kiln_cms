defmodule KilnCMS.Backups.Before do
  @moduledoc """
  Backups taken before a risky operation (#2228): the operation waits for a
  verified backup, and a backup that fails blocks it.

  ## Operations

  Each operation has a name (what `BACKUP_BEFORE_ALLOW_FAILURE` lists), the
  trigger its backup is labeled with, and the module that takes it:

  | Operation | Trigger | Taken by |
  |---|---|---|
  | `migrate` (release migrations at boot) | `pre-migrate` | `KilnCMS.Backups.Before.Migrate` |
  | `empty_trash` (the editor's Empty trash) | `pre-empty-trash` | an in-app backup, held (`start/2`) |
  | `delete_form` (deleting a form that has submissions) | `pre-delete-form` | an in-app backup, held (`start/2`) |

  The two editor operations take an ordinary in-app backup, asked for as
  the system actor, and hold it out of retention until they succeed
  (`KilnCMS.Backups.OperationHold`, ADR 0099): `start/2` opens the hold and
  asks for the backup, `resolve/1` follows it until it is `:ready`,
  `claim/2` checks that the set's files are there, pins it with a `.keep`
  and claims it for the operation,
  and `succeed/1` or `fail/2` settles it (`KilnCMS.Backups.Before.Holds`).
  `KilnCMS.Backups.Before.Operations` asks for an operation, and its job
  (`KilnCMS.Backups.Before.OperationWorker`) calls them.

  ## Not configured, failed, overridden

  `before/2` answers one of:

    * `{:ok, info}`: the backup was taken (or reused); the operation goes ahead.
    * `{:ok, {:skipped, reason}}`: backups are not configured for it here
      (`BACKUP_ENABLED=false`, or the operation's own setting, such as
      `BACKUP_BEFORE_MIGRATE=false`). The operation goes ahead with a warning.
      Nothing else counts as not configured: a missing `pg_dump`, an
      unwritable `BACKUP_DIR` or a full disk is a failure.
    * `{:ok, {:overridden, reason}}`: the backup failed, and
      `BACKUP_BEFORE_ALLOW_FAILURE` names the operation (or is `all`). The
      operation goes ahead with a warning. The override never skips the
      attempt: the backup is still tried first.
    * `{:error, reason}`: the backup failed. The operation must not run.

  `describe/1` turns a reason into one sentence for an operator. It never
  includes a path or a URL: it names variables only.

  ## Settings

  Environment only, read by `config/runtime/prod/backups.exs` into
  `config :kiln_cms, KilnCMS.Backups.Before`:

    * `BACKUP_BEFORE_MIGRATE` (`migrate:`, default true).
    * `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` (`migrate_reuse_minutes:`, 0 to
      1440, default 10): a verified backup finished this recently is used
      instead of a new one; 0 always takes a new one.
    * `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` (`migrate_timeout_ms:`, 1 to
      1440 minutes, default 60): how long the backup may take, `pg_dump` and
      the check of its output together, and how long a boot waits for another
      server's.
    * `BACKUP_BEFORE_EMPTY_TRASH` (`empty_trash:`) and
      `BACKUP_BEFORE_DELETE_FORM` (`delete_form:`), default true: whether
      Empty trash, and deleting a form that has submissions, back up first.
      False runs the operation at once, with a warning.
    * `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` (`empty_trash_reuse_minutes:`)
      and `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES`
      (`delete_form_reuse_minutes:`), 0 to 1440, default 10: as the migrate
      one, a verified in-app backup this recent is held instead of a new one.
    * `BACKUP_BEFORE_ALLOW_FAILURE` (`allow_failure:`): comma-separated
      operation names, or `all`. A value naming anything else is refused
      whole at boot with a warning, so no operation is overridden; it is
      never read as `all`.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before.Holds
  alias KilnCMS.Backups.Redact

  @operations %{
    migrate: "pre-migrate",
    empty_trash: "pre-empty-trash",
    delete_form: "pre-delete-form"
  }

  # Every name `BACKUP_BEFORE_ALLOW_FAILURE` accepts, mapped through this
  # literal table so nothing an operator types becomes an atom.
  @names %{"migrate" => :migrate, "empty_trash" => :empty_trash, "delete_form" => :delete_form}

  @default_reuse_minutes 10
  @default_timeout_ms 60 * 60_000

  @type operation :: :migrate | :empty_trash | :delete_form
  @type skip_reason :: :disabled | :operation_off
  @type result ::
          {:ok, map()}
          | {:ok, {:skipped, skip_reason()}}
          | {:ok, {:overridden, term()}}
          | {:error, term()}

  @doc "The operations this release backs up before, by name."
  @spec operations() :: [operation()]
  def operations, do: Map.keys(@operations)

  @doc "The trigger an operation's backup is labeled with (`\"pre-migrate\"`)."
  @spec label(operation()) :: String.t()
  def label(operation), do: Map.fetch!(@operations, operation)

  @doc """
  The names `BACKUP_BEFORE_ALLOW_FAILURE` accepts, `all` included, for
  `KilnCMS.Config.Env.list_of/3`.
  """
  @spec allow_failure_names() :: [String.t()]
  def allow_failure_names, do: Map.keys(@names) ++ ["all"]

  @doc """
  `KilnCMS.Config.Env.list_of/3`'s names as the operations they cover: every
  one for `all`, else each name's.
  """
  @spec parse_allow_failure([String.t()]) :: [atom()]
  def parse_allow_failure(names) when is_list(names) do
    if "all" in names,
      do: Map.values(@names),
      else: for(name <- names, {:ok, op} <- [Map.fetch(@names, name)], uniq: true, do: op)
  end

  @doc """
  Why the backup before `operation` is not configured here, or `nil` when it
  is: `:disabled` (`BACKUP_ENABLED=false`) or `:operation_off` (its own
  setting is false; only `migrate` has one).
  """
  @spec skip_reason(operation()) :: skip_reason() | nil
  def skip_reason(:migrate) do
    cond do
      not Backups.enabled?() -> :disabled
      config(:migrate, true) == false -> :operation_off
      true -> nil
    end
  end

  def skip_reason(operation) when operation in [:empty_trash, :delete_form] do
    cond do
      not Backups.enabled?() -> :disabled
      not editor_operation?(operation) -> :operation_off
      true -> nil
    end
  end

  @doc """
  Whether an editor operation backs up first: `BACKUP_BEFORE_EMPTY_TRASH` or
  `BACKUP_BEFORE_DELETE_FORM` (default true). `skip_reason/1` also asks
  `BACKUP_ENABLED`; this doesn't.
  """
  @spec editor_operation?(:empty_trash | :delete_form) :: boolean()
  def editor_operation?(operation) when operation in [:empty_trash, :delete_form],
    do: config(operation, true) != false

  @doc """
  How recent a verified in-app backup an editor operation holds instead of
  taking a new one, in minutes (0: always a new one).
  `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` or
  `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES`, default 10.
  """
  @spec reuse_minutes(:empty_trash | :delete_form) :: non_neg_integer()
  def reuse_minutes(operation) when operation in [:empty_trash, :delete_form] do
    case config(reuse_key(operation), @default_reuse_minutes) do
      minutes when is_integer(minutes) and minutes >= 0 -> minutes
      _other -> @default_reuse_minutes
    end
  end

  defp reuse_key(:empty_trash), do: :empty_trash_reuse_minutes
  defp reuse_key(:delete_form), do: :delete_form_reuse_minutes

  @doc """
  Whether the boot backs up before release migrations (`BACKUP_BEFORE_MIGRATE`,
  default true). `skip_reason/1` also asks `BACKUP_ENABLED`; this doesn't.
  """
  @spec migrate?() :: boolean()
  def migrate?, do: config(:migrate, true) != false

  @doc "The operations whose failed backup does not block them (`BACKUP_BEFORE_ALLOW_FAILURE`)."
  @spec allow_failure() :: [atom()]
  def allow_failure do
    case config(:allow_failure, []) do
      list when is_list(list) -> Enum.filter(list, &(&1 in Map.values(@names)))
      _other -> []
    end
  end

  @doc "Whether a failed backup lets `operation` go ahead anyway."
  @spec allow_failure?(operation()) :: boolean()
  def allow_failure?(operation), do: operation in allow_failure()

  @doc "How recent a verified backup the pre-migrate backup reuses, in minutes (0: none)."
  @spec migrate_reuse_minutes() :: non_neg_integer()
  def migrate_reuse_minutes do
    case config(:migrate_reuse_minutes, @default_reuse_minutes) do
      minutes when is_integer(minutes) and minutes >= 0 -> minutes
      _other -> @default_reuse_minutes
    end
  end

  @doc "The pre-migrate backup's time limit, in milliseconds."
  @spec migrate_timeout_ms() :: pos_integer()
  def migrate_timeout_ms do
    case config(:migrate_timeout_ms, @default_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _other -> @default_timeout_ms
    end
  end

  @doc """
  Back up before `operation`: skip when it is not configured (`skip_reason/1`),
  else run `take` (which returns `{:ok, info}` or `{:error, reason}`) and
  settle its answer (`settle/2`). See the moduledoc for the answers.
  """
  @spec before(operation(), (-> {:ok, map()} | {:error, term()})) :: result()
  def before(operation, take) when is_function(take, 0) do
    case skip_reason(operation) do
      nil -> settle(operation, take.())
      reason -> {:ok, {:skipped, reason}}
    end
  end

  @doc """
  A backup's answer as `before/2` returns it: a failure is `{:ok,
  {:overridden, reason}}` when `BACKUP_BEFORE_ALLOW_FAILURE` covers
  `operation`, else `{:error, reason}`.
  """
  @spec settle(operation(), {:ok, map()} | {:error, term()}) :: result()
  def settle(_operation, {:ok, _info} = ok), do: ok

  def settle(operation, {:error, reason}) do
    if allow_failure?(operation), do: {:ok, {:overridden, reason}}, else: {:error, reason}
  end

  ## Editor operations (#2228 PR 2)

  @doc "Open a hold for `operation` and ask for its backup (`KilnCMS.Backups.Before.Holds.start/2`)."
  @spec start(:empty_trash | :delete_form, keyword()) :: Holds.start_result()
  defdelegate start(operation, opts \\ []), to: Holds

  @doc "Follow a `:waiting` hold's backup (`KilnCMS.Backups.Before.Holds.resolve/1`)."
  defdelegate resolve(hold), to: Holds

  @doc "Pin a `:ready` hold's set and claim it (`KilnCMS.Backups.Before.Holds.claim/2`)."
  defdelegate claim(hold, opts \\ []), to: Holds

  @doc "The operation succeeded (`KilnCMS.Backups.Before.Holds.succeed/1`)."
  defdelegate succeed(hold), to: Holds

  @doc "The operation failed (`KilnCMS.Backups.Before.Holds.fail/2`)."
  defdelegate fail(hold, reason), to: Holds

  @doc "End a `:ready` hold whose operation won't start (`KilnCMS.Backups.Before.Holds.refuse/2`)."
  defdelegate refuse(hold, reason), to: Holds

  @doc """
  One sentence for an operator: why the backup was skipped or failed. Names
  variables, never their values, and no paths.
  """
  @spec describe(term()) :: String.t()
  def describe(:disabled),
    do: "In-app backups are turned off (BACKUP_ENABLED=false), so none was taken."

  def describe(:operation_off),
    do: "BACKUP_BEFORE_MIGRATE=false, so no backup was taken before the migrations."

  def describe({:operation_off, :empty_trash}),
    do: "BACKUP_BEFORE_EMPTY_TRASH=false, so no backup was taken before emptying the trash."

  def describe({:operation_off, :delete_form}),
    do: "BACKUP_BEFORE_DELETE_FORM=false, so no backup was taken before deleting the form."

  # Holds (`KilnCMS.Backups.Before.Holds`): the backup was taken, and holding
  # it for the operation failed.
  def describe({:keep, reason}), do: describe_keep(reason)
  def describe(:keep_timeout), do: describe_keep(:keep_timeout)
  def describe(:no_directory), do: describe_keep(:no_directory)
  def describe(:not_here), do: describe_keep(:not_here)
  def describe(:not_queued), do: describe_keep(:not_queued)

  def describe(:set_taken) do
    "The backup was taken for another operation at the same time, so it can't be held " <>
      "for this one."
  end

  def describe(:not_ready) do
    "The backup's hold ended before the operation could start (it waited too long, or a " <>
      "platform admin or the sweeper moved it)."
  end

  def describe(:busy) do
    "Three operations are already waiting for or running after a backup. Try again once " <>
      "one of them has finished."
  end

  def describe(:too_many_backups),
    do: "Three backups were tried for this operation, and none could be held for it."

  def describe(:backup_timeout),
    do: "The backup did not finish within 2 hours, so the operation was not started."

  def describe(:expired) do
    "The operation's job started more than 10 minutes after it was asked for (it was " <>
      "restored from a backup, or waited too long), so it did nothing. Ask again."
  end

  # The sweep found the operation's job killed (#3840, `Before.Orphans`).
  def describe(:killed) do
    "The operation's job was stopped (a deploy, or its time limit) before it deleted " <>
      "anything, so nothing was deleted. Ask again."
  end

  def describe(:not_recorded) do
    "Kiln couldn't record that the operation was starting, so it deleted nothing. " <>
      "Ask again."
  end

  def describe(:killed_running) do
    "The operation's job was stopped (a deploy, or its time limit) while it was " <>
      "deleting, so part of it may have been deleted. Check what is left before you ask again."
  end

  def describe(:retried),
    do: "The operation's job was started a second time, so it did nothing. Ask again."

  def describe(reason) when reason in [:no_actor, :no_account, :erased, :held, :not_an_admin] do
    "The account that asked for the operation can no longer run it on this site, so " <>
      "nothing was deleted."
  end

  def describe(:not_covered) do
    "The form received submissions after its backup was taken, three times over, so it " <>
      "was not deleted."
  end

  def describe(:no_site), do: "The site the operation was asked for no longer exists."
  def describe(:forbidden), do: "Only an admin of this site can do that."

  def describe(:in_flight),
    do: "The same operation is already waiting for its backup. It runs once the backup is ready."

  def describe(reason) when reason in [:malformed, :no_cutoff, :no_form],
    do: "The operation's job was missing what it needed, so it did nothing. Ask again."

  def describe({:enqueue, _kind}), do: "The operation couldn't be queued. Try again."

  def describe({what, _kind}) when what in [:read_actor, :read_site, :read_holds, :read_jobs] do
    "The database couldn't be read when the operation was about to start, so nothing was " <>
      "deleted. Try again."
  end

  def describe({:backup_failed, kind}) when is_binary(kind),
    do: "The backup failed (#{kind}), so the operation was not started."

  def describe(:no_database_url) do
    "There is no database URL to back up: DATABASE_URL does not name the database being " <>
      "migrated, and the Repo's connection can't be written as one (a Unix-socket connection)."
  end

  def describe(:no_pg_dump), do: "pg_dump is not installed here (or not on PATH)."
  def describe(:no_pg_restore), do: "pg_restore is not installed here (or not on PATH)."

  def describe({:refused, refusal}), do: Backups.describe_refusal(refusal)

  def describe({:insufficient_space, %{free: free, needed: needed}}) do
    "Not enough free space in BACKUP_DIR for the database dump: " <>
      "#{Backups.Preflight.human(free, :down)} free, about " <>
      "#{Backups.Preflight.human(needed, :up)} needed. Free up space there, point BACKUP_DIR " <>
      "at a larger disk, or set BACKUP_FREE_SPACE_CHECK=false to skip the check."
  end

  def describe({:exit_status, "pg_dump", :timeout, _output}) do
    "pg_dump did not finish within BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES " <>
      "(#{minutes(migrate_timeout_ms())}) and was stopped."
  end

  def describe({:exit_status, "pg_dump", status, output}) do
    if Backups.lock_timeout?(output),
      do:
        "pg_dump waited longer than BACKUP_LOCK_WAIT_SECONDS for a table lock and gave up: " <>
          "another session held a conflicting lock.",
      else: "pg_dump failed (exit status #{status})."
  end

  def describe({:exit_status, "pg_restore", :timeout, _output}) do
    "pg_restore --list did not finish checking the dump within " <>
      "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES (#{minutes(migrate_timeout_ms())})."
  end

  def describe({:exit_status, "pg_restore", status, _output}),
    do:
      "pg_restore --list could not read the new dump (exit status #{status}), so it is no backup."

  def describe(:database_mismatch) do
    "BACKUP_DATABASE_URL reaches a different database from the one being migrated (the " <>
      "Repo's connection, DATABASE_URL), so a backup through it would not be of this " <>
      "database. Point BACKUP_DATABASE_URL at the same database, or unset it."
  end

  def describe(:database_unconfirmed) do
    "BACKUP_DATABASE_URL names the database being migrated, but on a server that started " <>
      "at another time (a replica, most likely), and pg_control_system() is not readable on " <>
      "both connections, so it can't be confirmed to be the same cluster. GRANT pg_monitor " <>
      "to the database role (both BACKUP_DATABASE_URL's and the Repo's) so a replica is " <>
      "recognized, or set BACKUP_BEFORE_ALLOW_FAILURE=migrate for this deploy."
  end

  def describe({:exit_status, "psql", :timeout, _output}),
    do: "psql did not answer through BACKUP_DATABASE_URL within a minute."

  def describe({:exit_status, "psql", status, _output}) do
    "psql could not check which database BACKUP_DATABASE_URL reaches " <>
      "(exit status #{status}), so the backup was not taken through it."
  end

  def describe({:identity, :unreadable}),
    do: "Could not read which database BACKUP_DATABASE_URL reaches."

  def describe({:enoent_tool, "psql"}) do
    "psql is not installed here (or not on PATH); it checks that BACKUP_DATABASE_URL " <>
      "reaches the database being migrated."
  end

  def describe({:enoent_tool, tool}), do: "#{tool} is not installed here (or not on PATH)."

  def describe({:lock_wait, ms}) do
    "Another server's pre-migrate backup held the lock for longer than " <>
      "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES (#{minutes(ms)})."
  end

  def describe(:no_stamp),
    do: "No free backup stamp: the 60 seconds from now are all in use in BACKUP_DIR."

  def describe({:file, what, posix}),
    do: "Could not write #{what} (#{format_posix(posix)})."

  # Backup encryption (#3824): configured but not usable here, or a dump that
  # could not be sealed. Neither falls back to a plaintext backup.
  def describe({:encryption, message}) when is_binary(message), do: message
  def describe({:seal, _name, _why} = reason), do: Backups.Seal.describe(reason)

  def describe(:seal_timeout) do
    "Encrypting the dump did not finish within BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES " <>
      "(#{minutes(migrate_timeout_ms())}) and was stopped. It was not kept in plaintext instead."
  end

  # Its kind only (`Holds.kind/1`): a reason can be a whole error, and this
  # sentence reaches a site admin's page.
  def describe(other), do: unknown(other)

  defp unknown(reason), do: "The backup failed (#{Holds.kind(reason)})."

  @doc """
  `describe/1`'s sentence for the operator reading the boot log (#3842):
  for a reason none of its clauses knows, which `describe/1` gives as its
  kind only, the reason itself follows, `inspect/2`ed (bounded) and passed
  through `KilnCMS.Backups.Redact.term/2`, so a credential in it is `***`. A known
  reason gets its sentence alone: what a tool said is printed on its own
  line already.

  Only for the pre-migrate log (`KilnCMS.Backups.Before.Migrate`). A site
  admin's page keeps `describe/1`: the detail can name a path or a row.
  """
  @spec describe_for_operator(term()) :: String.t()
  def describe_for_operator(reason) do
    sentence = describe(reason)

    if sentence in unknown_sentences(reason),
      do: sentence <> " Detail: " <> detail(reason),
      else: sentence
  end

  @detail_chars 1_000

  # What `describe/1` says of a reason no clause knows: its own fallback,
  # or the `.keep` sentences' (`{:keep, reason}`).
  defp unknown_sentences({:keep, inner} = reason), do: [unknown(reason), keep_unknown(inner)]
  defp unknown_sentences(reason), do: [unknown(reason)]

  defp detail(reason), do: Redact.term(reason, @detail_chars)

  defp describe_keep(:keep_timeout) do
    "The server that has the backup's directory didn't answer within " <>
      "#{minutes(Holds.claim_timeout_ms())}, so the backup couldn't be held for the operation."
  end

  defp describe_keep(:no_directory) do
    "Which backup directory holds the backup isn't known (its .kiln-dir-id couldn't be " <>
      "read when it was taken), so it couldn't be held for the operation."
  end

  defp describe_keep(:not_here) do
    "This server doesn't have the backup's directory (BACKUP_DIR names another one now), " <>
      "so the backup couldn't be held for the operation."
  end

  defp describe_keep(:backup_dir_elsewhere) do
    "No server that has the backup's directory took the job that holds it, so the backup " <>
      "couldn't be held for the operation."
  end

  defp describe_keep(:not_queued), do: describe_keep({:not_queued, nil})

  defp describe_keep({:not_queued, _kind}) do
    "The job that holds the backup on the server with its directory couldn't be queued, " <>
      "so the backup couldn't be held for the operation."
  end

  defp describe_keep(:set_taken) do
    "Another .keep marker is already on the backup, so this operation can't hold it with " <>
      "one of its own."
  end

  defp describe_keep(:pre_migrate) do
    "A boot's pre-migrate backup is using the same backup (or its status file can't be " <>
      "read), so it couldn't be held for the operation."
  end

  defp describe_keep(:set_missing),
    do: "Some of the backup's files are not in BACKUP_DIR, so it can't be held for the operation."

  defp describe_keep(:set_unreadable) do
    "The backup's files in BACKUP_DIR couldn't be looked at, so it can't be held for the " <>
      "operation."
  end

  defp describe_keep(reason), do: keep_unknown(reason)

  defp keep_unknown(reason) do
    "The backup couldn't be held for the operation with a .keep marker " <>
      "(#{Holds.kind(reason)})."
  end

  defp format_posix(posix) when is_atom(posix), do: List.to_string(:file.format_error(posix))
  defp format_posix(other), do: inspect(other)

  defp minutes(ms) when rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} min"
  defp minutes(ms), do: "#{ms} ms"

  defp config(key, default),
    do: :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
