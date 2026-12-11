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
  The editor screens that call them come later; nothing calls them yet.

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
    * `BACKUP_BEFORE_ALLOW_FAILURE` (`allow_failure:`): comma-separated
      operation names, or `all`. A value naming anything else is refused
      whole at boot with a warning, so no operation is overridden; it is
      never read as `all`.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before.Holds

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

  def skip_reason(operation) when operation in [:empty_trash, :delete_form],
    do: if(Backups.enabled?(), do: nil, else: :disabled)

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

  @doc """
  One sentence for an operator: why the backup was skipped or failed. Names
  variables, never their values, and no paths.
  """
  @spec describe(term()) :: String.t()
  def describe(:disabled),
    do: "In-app backups are turned off (BACKUP_ENABLED=false), so none was taken."

  def describe(:operation_off),
    do: "BACKUP_BEFORE_MIGRATE=false, so no backup was taken before the migrations."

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

  def describe(other), do: "The backup failed (#{inspect(other)})."

  defp format_posix(posix) when is_atom(posix), do: List.to_string(:file.format_error(posix))
  defp format_posix(other), do: inspect(other)

  defp minutes(ms) when rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} min"
  defp minutes(ms), do: "#{ms} ms"

  defp config(key, default),
    do: :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
