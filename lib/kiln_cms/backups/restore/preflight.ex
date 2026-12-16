defmodule KilnCMS.Backups.Restore.Preflight do
  @moduledoc """
  Checks one backup in this backup directory, and some facts about the app's
  database (part of #2226). It's designed not to change anything. It's behind
  `bin/backup preflight` and `mix kiln.backup.preflight`. It restores
  nothing, and nothing in Kiln restores yet: use `scripts/restore.sh`.

  Not for a web page, an API or `rpc`. It hashes whole backups, and the only
  check on who may run it is access to the host. The run's policy doesn't
  protect the files. Anything the app's users could start needs an action of
  its own, with its own policy.

  ## What it reads

    1. The run, as `KilnCMS.Backups.system/0` with `authorize_with: :error`.
       A refusal stops everything: it's never treated as "no such run", and
       the files never stand in for a run this couldn't read that way. If the
       database or the table can't be read, the stamp's files are checked on
       their own, and the result can't be ok.
    2. The backup lock. A backup that is still being written isn't read.
    3. The files: their names, checksums and sidecars
       (`KilnCMS.Backups.Restore.Set`, `KilnCMS.Backups.Verify`).
    4. A dump whose checks passed: its contents list and migration versions
       (`KilnCMS.Backups.Restore.Archive`).
    6. An encrypted component (#3824, ADR 0112), only with a key
       (`--identity-file`, else the configured key in key mode;
       `KilnCMS.Backups.Restore.Key`): each file is decrypted in full into
       nothing first, then a dump's plaintext is streamed into `pg_restore`'s
       standard input for the steps above
       (`KilnCMS.Backups.Restore.Decrypt`). Without a key it blocks, as
       before. A key on a node without ML-KEM-768 blocks too.
    5. The migration files this release ships, the database facts
       (`KilnCMS.Backups.Restore.DatabaseFacts`), and the host
       (`KilnCMS.Backups.Restore.LocalFacts`).

  `KilnCMS.Backups.Restore.Rules` makes every decision from those facts, and
  `KilnCMS.Backups.Restore.Report` puts them together.

  ## How it's designed not to change anything

    * Every database read, the run and lock included, is in a read-only
      transaction that is always rolled back.
    * Files are listed, `lstat`ed and read. Nothing is opened for writing.
      An encrypted file's plaintext exists only in this VM's memory and on
      the way into `pg_restore`'s standard input. The key file is read in
      the bounded process, after the crash file is off, and only its parsed
      identity is kept.
    * `pg_restore` and `df` get no connection settings or secrets, and the
      kernel refuses what they write to a regular file
      (`KilnCMS.Backups.Restore.Reader`). These are limits, not a sandbox.
    * This VM's crash file is off before anything is read, or nothing is read
      (`KilnCMS.Backups.Restore.CrashFiles`). `bin/backup preflight` also
      turns off core files, or doesn't start.
    * It starts no job, takes no lock and contacts no backup destination.

  `KilnCMS.Backups.Restore.BoundaryTest` follows the calls from here, and
  lists what it can't see.

  ## Remaining risks

  `KilnCMS.Backups.Restore.Report.risks/0` is what the help says:

    * A command it starts could still create an empty file.
    * What the operating system writes when it stops a process, such as a
      core file or a crash report, can hold part of a backup. Turning off
      core files doesn't stop every crash reporter. The Mix task doesn't turn
      them off at all, and neither does running the release's `eval` without
      `bin/backup`. Turn off crash files, core files and crash reporters on
      the server.

  All of this needs someone with access to the server to run the command.
  Nothing a remote user does starts it.

  ## Deadlines

  Everything runs in a process of its own with a deadline (3 hours, since a
  backup can take long to hash). It stops at the deadline, or when the caller
  does, and takes any command with it. Each database read, command and
  archive read has a shorter limit. An unexpected error becomes
  `{:error, :internal}`, and its text is dropped.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Chain, Crypt, DirId, Run, Verify}

  alias KilnCMS.Backups.Restore.{
    Archive,
    Bounded,
    CrashFiles,
    DatabaseFacts,
    Decrypt,
    Key,
    LocalFacts,
    Migrations,
    Reader,
    Report,
    Rules,
    Set
  }

  require Ash.Query

  @deadline_ms 3 * 60 * 60 * 1000
  @list_limits [max_bytes: 32 * 1024 * 1024, max_lines: 500_000, timeout: 120_000]
  # About 40 bytes a row: far more migrations than any site has.
  @versions_limits [max_bytes: 4 * 1024 * 1024, max_lines: 100_000, timeout: 120_000]
  # From standard input `pg_restore` can't seek: to find one table's data it
  # reads, and the reader decrypts, the dump up to it, often nearly all of
  # it. So a read of a decrypted dump gets a second for each
  # `@stdin_bytes_per_s` of plaintext on top of its timeout (a slow host's
  # decryption is still far faster). The command's deadline bounds the sum.
  @stdin_bytes_per_s 4 * 1024 * 1024

  @type target :: {:stamp, String.t()} | {:id, String.t()}

  @type error ::
          :identity_file_unreadable
          | :identity_file_invalid
          | :not_found
          | :not_found_here
          | :id_needs_database
          | :read_refused
          | :crash_files_on
          | :deadline
          | :internal

  @doc """
  Check `target`, a checked stamp or run id.

  Options: `:components` (default: what the backup has), `:database`
  (`:unavailable` when the repo couldn't be started: nothing then reads it)
  and `:identity_file` (the path of a key file to decrypt with; see
  `KilnCMS.Backups.Restore.Key`).

  Test seams, each defaulting to the real one: `:dir`, `:pg_restore`,
  `:deadline`, `:crash_files` (`&CrashFiles.turn_off/0`), `:read_runs`
  (`&Backups.list_runs/1`), `:held_stamp` (`&Chain.fetch_held_stamp/0`) and
  `:decryptor` (`&KilnCMS.Backups.Crypt.decrypt/2`).
  """
  @spec run(target(), keyword()) :: {:ok, Report.t()} | {:error, error()}
  def run(target, opts \\ []) do
    # First, and here, so that every way in has it: nothing is read unless
    # this VM's crash file is off.
    crash_files = Keyword.get(opts, :crash_files, &CrashFiles.turn_off/0)
    with :ok <- crash_files.(), do: bounded(target, opts)
  end

  defp bounded(target, opts) do
    # Read here, not in the process that does the work.
    actor = Backups.system()

    case Bounded.run(fn -> check(target, actor, opts) end, opts[:deadline] || @deadline_ms) do
      {:ok, result} -> result
      {:error, :timeout} -> {:error, :deadline}
      {:error, :crashed} -> {:error, :internal}
    end
  end

  defp check(target, actor, opts) do
    with {:ok, identity} <- identity(opts[:identity_file]) do
      check(target, actor, identity, opts)
    end
  end

  # Read here, in the bounded process, after the crash file is off. A key
  # file that was given and can't be used ends the command; a configured key
  # that can't be read only blocks an encrypted component.
  defp identity(path) do
    case Key.resolve(path) do
      {:error, code} when code in [:identity_file_unreadable, :identity_file_invalid] ->
        {:error, code}

      identity_none_or_unreadable_key ->
        {:ok, identity_none_or_unreadable_key}
    end
  end

  defp check(target, actor, identity, opts) do
    ctx = %{
      # `pg_restore` starts in another directory, so a relative one won't do.
      dir: opts |> Keyword.get_lazy(:dir, &Backups.dir/0) |> Path.expand(),
      actor: actor,
      components: opts[:components],
      pg_restore: Keyword.get(opts, :pg_restore, "pg_restore"),
      available?: opts[:database] != :unavailable,
      read_runs: Keyword.get(opts, :read_runs, &Backups.list_runs/1),
      held_stamp: Keyword.get(opts, :held_stamp, &Chain.fetch_held_stamp/0),
      identity: identity,
      decryptor: Keyword.get(opts, :decryptor, &Crypt.decrypt/2)
    }

    lookup = lookup(target, ctx)

    with {:ok, found} <- set(target, lookup, ctx) do
      {:ok, report(stamp(target, lookup), found, lookup, ctx)}
    end
  end

  ## The run and its files

  defp lookup(_target, %{available?: false}), do: {:error, :unreachable}

  defp lookup(target, ctx) do
    # Not used by any check, so not read.
    query =
      Run |> for_target(target) |> Ash.Query.limit(1) |> Ash.Query.deselect([:error, :log])

    DatabaseFacts.read_only(fn ->
      case ctx.read_runs.(query: query, actor: ctx.actor, authorize_with: :error) do
        {:ok, runs} -> List.first(runs)
        # `read_only/2` turns it into a code.
        {:error, error} when is_exception(error) -> raise error
      end
    end)
  end

  defp for_target(query, {:stamp, stamp}), do: Ash.Query.filter(query, stamp == ^stamp)
  defp for_target(query, {:id, id}), do: Ash.Query.filter(query, id == ^id)

  # `{:ok, {:ok, set}}`, `{:ok, {:refused, code}}` for a set that is reported
  # as refused, or an error that ends the command.
  defp set(_target, {:error, :refused}, _ctx), do: {:error, :read_refused}
  defp set({:id, _id}, {:error, _code}, _ctx), do: {:error, :id_needs_database}
  defp set({:id, _id}, {:ok, nil}, _ctx), do: {:error, :not_found}
  defp set(_target, {:ok, %Run{} = run}, ctx), do: found(Set.from_run(run, ctx.dir))

  defp set({:stamp, stamp}, unread_or_none, ctx) do
    case {Set.from_files(ctx.dir, stamp), unread_or_none} do
      {{:error, :not_found}, {:ok, nil}} -> {:error, :not_found}
      {{:error, :not_found}, {:error, _code}} -> {:error, :not_found_here}
      {result, _lookup} -> found(result)
    end
  end

  defp found({:ok, set}), do: {:ok, {:ok, set}}
  defp found({:error, code}), do: {:ok, {:refused, code}}

  defp stamp({:stamp, stamp}, _lookup), do: stamp
  defp stamp({:id, _id}, {:ok, %Run{stamp: stamp}}), do: stamp

  defp run_of({:ok, %Run{} = run}), do: run
  defp run_of(_none_or_unread), do: nil

  ## The checks

  defp report(stamp, found, lookup, ctx) do
    held = held(lookup, ctx)
    files = files(found, held, stamp, ctx)
    database = database(lookup)

    checks =
      files.checks ++
        Rules.run(run_summary(lookup), files.verified) ++
        directory(run_of(lookup), ctx.dir) ++
        [Rules.in_progress(held, stamp)] ++
        database_checks(files, database) ++
        runbook_and_media(files.kinds)

    Report.build(%{
      checks_finished: match?({:ok, _}, lookup) and match?({:ok, _}, database.server),
      stamp: stamp,
      set: files.set,
      run: run_of(lookup),
      components: files.kinds,
      checks: checks,
      facts: %{
        pg_restore: major(files.tool),
        archive: files.contents,
        database: database,
        free_bytes: LocalFacts.free_bytes(ctx.dir),
        media: LocalFacts.media()
      }
    })
  end

  # Only what the rules need: never the run's stored `verified`.
  defp run_summary({:ok, %Run{status: status}}), do: {:ok, %{status: status}}
  defp run_summary({:ok, nil}), do: {:ok, nil}
  defp run_summary({:error, code}), do: {:error, code}

  # With no database to ask, the lock is as unknown as the run.
  defp held({:error, code}, _ctx) when code in [:unreachable, :timeout], do: {:error, code}

  defp held(_lookup, ctx) do
    case DatabaseFacts.read_only(ctx.held_stamp) do
      {:ok, {:ok, stamp}} -> {:ok, stamp}
      {:ok, {:error, _reason}} -> {:error, :read_failed}
      {:error, code} -> {:error, code}
    end
  end

  defp database({:error, code}) when code in [:unreachable, :timeout],
    do: DatabaseFacts.unread(code)

  defp database(_lookup), do: DatabaseFacts.read()

  defp directory(nil, _dir), do: []
  defp directory(%Run{dir_id: nil}, _dir), do: [Rules.directory(:unpinned)]

  defp directory(%Run{dir_id: dir_id}, dir) do
    case DirId.current(dir) do
      {:ok, ^dir_id} -> [Rules.directory(:same)]
      {:ok, _other} -> [Rules.directory(:other)]
      {:error, _reason} -> [Rules.directory(:unknown)]
    end
  end

  ## The files and the archive

  # Nothing of a set that's refused, or that the lock says is being written,
  # is read.
  defp files({:refused, code}, _held, _stamp, ctx),
    do: unread(nil, ctx.components || [], [Rules.refused(nil, code)])

  defp files({:ok, set}, {:ok, stamp}, stamp, ctx) do
    {kinds, missing} = Rules.components(ctx.components, Set.kinds(set))
    unread(set, kinds, missing)
  end

  defp files({:ok, set}, _held, _stamp, ctx) do
    {kinds, missing} = Rules.components(ctx.components, Set.kinds(set))
    {refused, encrypted, usable} = components(set, kinds, ctx.identity)
    tool = if :db in kinds, do: Archive.tool(ctx.pg_restore), else: {:error, :not_needed}

    before = LocalFacts.files(set, usable)
    checked = checked(set, usable, tool, ctx)
    {contents, versions} = archive(set, :db in usable and all_ok?(checked, :db), tool, ctx)
    change = LocalFacts.compare(before, LocalFacts.files(set, usable))

    # What was checked may not be what is there now, so a change, or not
    # being able to rule one out, means nothing is called verified.
    verified =
      Map.new(kinds, &{&1, change == :same and &1 in usable and all_ok?(checked, &1)})

    unchanged = if usable == [], do: [], else: [Rules.unchanged(change)]
    found = for kind <- usable, do: Rules.check(:backup, :set, :ok, :set_found, component: kind)

    %{
      set: set,
      kinds: kinds,
      tool: tool,
      contents: contents,
      versions: versions,
      verified: verified,
      checks: missing ++ refused ++ encrypted ++ found ++ checked ++ unchanged
    }
  end

  # A block for each refused component, a block for each encrypted one there
  # is no key for, and the ones left to check: with a key, an encrypted
  # component is checked too.
  defp components(set, kinds, identity) do
    refused =
      for kind <- kinds, {:refused, code} <- [set.components[kind]], do: Rules.refused(kind, code)

    encrypted =
      for kind <- kinds, {:ok, component} <- [set.components[kind]], into: %{} do
        {kind, component.encrypted}
      end

    {blocked, usable} =
      case identity do
        {:ok, _identity} ->
          {[], Map.keys(encrypted)}

        :none ->
          {Rules.encrypted(encrypted), for({kind, false} <- encrypted, do: kind)}

        {:error, code} ->
          {Rules.encrypted(encrypted, code), for({kind, false} <- encrypted, do: kind)}
      end

    {refused, blocked, Enum.sort(usable)}
  end

  defp unread(set, kinds, checks) do
    %{
      set: set,
      kinds: kinds,
      tool: {:error, :not_needed},
      contents: {:error, :not_checked},
      versions: {:error, :not_checked},
      verified: %{},
      checks: checks
    }
  end

  defp all_ok?(checks, kind) do
    own = Enum.filter(checks, &(&1.component == kind))
    own != [] and Enum.all?(own, &(&1.result == :ok))
  end

  defp checked(_set, [], _tool, _ctx), do: []

  # The lock was read already, so `Verify` isn't asked to read it again.
  defp checked(set, usable, tool, ctx) do
    opts = [
      dir: ctx.dir,
      held_stamp: fn -> {:ok, nil} end,
      command: &list(tool, &1, &2, &3, &4),
      list_stdin: &list_stdin(tool, &1, &2, &3, &4),
      pg_restore_timeout: @list_limits[:timeout],
      identity: key(ctx),
      decryptor: ctx.decryptor
    ]

    case Verify.run(Set.to_run(set, usable), opts) do
      {:ok, report} -> Rules.verify(report.checks)
      {:error, _reason} -> [Rules.refused(nil, :in_progress)]
    end
  end

  # What `Verify` runs to list a dump: `Command.cmd/4`'s results, from the
  # bounded reader, with none of the output. `:timeout` stands for any limit,
  # and for a `pg_restore` that may not be asked.
  defp list({:ok, tool}, _name, args, _env, opts) do
    case Reader.read(tool.exe, args, Keyword.put(@list_limits, :timeout, opts[:timeout])) do
      {:ok, _listing} -> :ok
      {:error, :command_failed} -> {:error, {:exit_status, "pg_restore", 1, ""}}
      {:error, _limit} -> {:error, {:exit_status, "pg_restore", :timeout, ""}}
    end
  end

  defp list({:error, :pg_restore_missing}, _name, _args, _env, _opts),
    do: {:error, {"pg_restore", :enoent}}

  defp list({:error, _code}, _name, _args, _env, _opts),
    do: {:error, {:exit_status, "pg_restore", :timeout, ""}}

  # What `Verify` runs to list a decrypted dump from its standard input: the
  # `pg_restore` found above, never another.
  defp list_stdin({:ok, tool}, _name, args, input, opts),
    do: Verify.list_stdin(tool.exe, args, input, opts)

  defp list_stdin({:error, :pg_restore_missing}, _name, _args, _input, _opts),
    do: {:error, :pg_restore_missing}

  defp list_stdin({:error, _code}, _name, _args, _input, _opts), do: {:error, :stopped}

  defp key(%{identity: {:ok, identity}}), do: identity
  defp key(_ctx), do: nil

  # Only a dump that passed every file check: reading a changed one proves
  # nothing.
  # An encrypted one passed its full decryption among those checks, so its
  # plaintext is read from standard input, once for each read.
  defp archive(set, true, {:ok, tool}, ctx) do
    {:ok, %{files: [%{name: name}], encrypted: encrypted?}} = set.components[:db]
    path = Path.join([set.dir, "db", name])

    if encrypted? do
      case Decrypt.plaintext(path, key(ctx), ctx.decryptor) do
        {:ok, {length, _stream} = input} ->
          {Archive.contents(tool, {:stdin, input}, stdin_limits(@list_limits, length)),
           Archive.versions(tool, {:stdin, input}, stdin_limits(@versions_limits, length))}

        {:error, _reason} ->
          {{:error, :not_decrypted}, {:error, :not_decrypted}}
      end
    else
      {Archive.contents(tool, path, @list_limits), Archive.versions(tool, path, @versions_limits)}
    end
  end

  defp archive(_set, _verified?, _tool, _ctx),
    do: {{:error, :not_checked}, {:error, :not_checked}}

  @doc false
  # Public for its test: the limits of a read of `length` bytes of plaintext.
  @spec stdin_limits(keyword(), non_neg_integer()) :: keyword()
  def stdin_limits(limits, length),
    do: Keyword.update!(limits, :timeout, &(&1 + div(length, @stdin_bytes_per_s) * 1000))

  ## Everything else

  # Nothing here applies to media.
  defp database_checks(%{kinds: kinds} = files, database) do
    if :db in kinds do
      {source, extensions} =
        case files.contents do
          {:ok, %{source_major: :unknown, extensions: extensions}} -> {:unknown, extensions}
          {:ok, %{source_major: major, extensions: extensions}} -> {{:ok, major}, extensions}
          {:error, _code} -> {:unknown, :unknown}
        end

      tool_checks(files.tool) ++
        Rules.archive(files.contents) ++
        Rules.migrations(files.versions, Migrations.release(), database.migrations) ++
        Rules.versions(major(files.tool), source, major(database.server)) ++
        Rules.extensions(extensions, database.extensions_available) ++
        Rules.role(database.role) ++ Rules.replica(database.replica)
    else
      []
    end
  end

  # Not looked for when the set was refused.
  defp tool_checks({:error, :not_needed}), do: []
  defp tool_checks(tool), do: Rules.tool(tool)

  defp major({:ok, %{major: major}}), do: {:ok, major}
  defp major({:error, code}), do: {:error, code}

  defp runbook_and_media(kinds) do
    media = if :media in kinds, do: Rules.media(LocalFacts.media()), else: []
    Rules.host_tools(kinds, LocalFacts.host_tools()) ++ media ++ Rules.always(kinds)
  end
end
