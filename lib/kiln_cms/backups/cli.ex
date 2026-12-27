defmodule KilnCMS.Backups.CLI do
  @moduledoc """
  The backup command line (#2234): `bin/backup` in a release
  (`KilnCMS.Release.backup/1`) and `mix kiln.backup.*` in a checkout.

      bin/backup list [--limit N] [--json]
      bin/backup run [--components db,media] [--wait [--timeout SECONDS]] [--json]
      bin/backup verify <stamp|id> [--identity-file PATH] [--json]
      bin/backup preflight <stamp|id> [--components db,media] [--identity-file PATH] [--json]
      bin/backup prune [--dry-run] [--json]
      bin/backup rescan [--destinations] [--json]
      bin/backup help

  Every command goes through the `KilnCMS.Backups` code interfaces as
  `KilnCMS.Backups.system/0`, with the grants it already has (the Run and
  destination reads, the lock's `:request`, the Run's `:rescan`): no
  `authorize?: false`.

    * `prune` only reports. It is `KilnCMS.Backups.Retention.run/2` with
      `dry_run: true`, which plans and deletes nothing; a real prune is the
      prune step of every backup's chain, fenced by its lease (ADR 0067), so
      `bin/backup run` is how to prune now.
    * `rescan` imports cron-made backups in this node's backup directory
      (`KilnCMS.Backups.Importer.retry_failed/0`), clearing its import
      backoff first (`"scope": "local"`). With `--destinations` it then looks
      on every backup destination for sets that aren't in history
      (`"scope": "destinations"`; `KilnCMS.Backups.Rescan`, #3838). Either way
      it is `KilnCMS.Backups.rescan/2`, which records one
      `backup_rescanned` event with no actor.
    * `verify` re-checks files and never records anything
      (`KilnCMS.Backups.Verify`).
    * `verify` and `preflight` decrypt an encrypted backup (#3824) with
      `--identity-file PATH` (an absolute path to an age post-quantum key
      file), or else with the configured key in key mode
      (`KilnCMS.Backups.Restore.Key`). The plaintext goes only into
      `pg_restore`'s standard input, never to disk. When `verify` decrypts,
      it first turns off this VM's crash file, runs in a process that logs
      nothing, and `bin/backup` turns off core files, as for `preflight`.
    * `preflight` checks one backup in this backup directory, and facts about
      the app's database (part of #2226). It restores nothing and is designed
      not to change anything (`KilnCMS.Backups.Restore.Preflight`, which also
      lists the remaining risks). It reads the run and the lock as
      above. A set with no run, such as a pre-migrate backup, is checked from
      its files, which only host access protects.

  ## Where each command runs

  `list`, `verify` and `preflight` run beside the serving node (`bin/kiln_cms
  eval`, with only the repo started). `verify` and `preflight` hash
  gigabytes, which must not happen on the serving node, so they are refused
  under `:rpc`. `preflight` still checks the files when the repo can't
  start. `run`, `rescan` and `prune` need the serving node (its job queue,
  its importer backoff), so they are refused under `:eval`. `:mix` allows
  everything. `mix kiln.backup.preflight` starts only the repo, because
  starting the whole application writes files.

  ## Output and exit codes

  `main/2` never prints, never halts and never writes to `:stderr` (under
  `rpc` that is the server's): it returns `{exit_code, output}` and the
  caller prints. Exit `0` on success, `1` when the command failed, `2` on a
  usage error. With `--json` the output is one JSON object and a newline:
  `schema` (1), `command`, `ok`, `exit_code`, `error` (`null` or `%{code,
  message}`) and the command's own keys. Keys are only ever added.

  `preflight` sets `error` only when there is no report, such as for an
  unknown backup. Otherwise what it found is in `checks`, and `ok` means only
  what `KilnCMS.Backups.Restore.Report.exit_meaning/0` says.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Destination, DestinationConfig, DiskView}
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig
  alias KilnCMS.Backups.Destination.Answers
  alias KilnCMS.Backups.{Lock, Presence, Retention, Run, Verify, WorkState}
  alias KilnCMS.Backups.Restore.{Bounded, CrashFiles, Key, Preflight, Report}

  require Ash.Query

  @schema 1

  @commands %{
    "list" => :list,
    "run" => :run,
    "verify" => :verify,
    "preflight" => :preflight,
    "prune" => :prune,
    "rescan" => :rescan,
    "help" => :help
  }

  @switches %{
    list: [json: :boolean, limit: :integer, help: :boolean],
    run: [json: :boolean, components: :string, wait: :boolean, timeout: :integer, help: :boolean],
    verify: [json: :boolean, identity_file: :string, help: :boolean],
    preflight: [json: :boolean, components: :string, identity_file: :string, help: :boolean],
    prune: [json: :boolean, dry_run: :boolean, help: :boolean],
    rescan: [destinations: :boolean, json: :boolean, help: :boolean],
    help: [json: :boolean]
  }

  @aliases [h: :help]

  @doc false
  # Each command's switches: the one list `parse/1` reads. The mix tasks
  # repeat theirs literally (the switch contract test reads task source) and
  # refuse to compile when it differs from this.
  @spec switches(command()) :: keyword()
  def switches(command), do: Map.fetch!(@switches, command)

  # Need the serving node (its queue, its importer backoff): refused under eval.
  @node_commands [:run, :rescan, :prune]
  # Run beside it: refused under rpc.
  @beside_commands [:verify, :preflight]

  @default_limit 20
  @max_limit 100
  @default_timeout_s 3 * 3600
  @max_timeout_s 24 * 3600
  @chunk_ms 10_000
  @poll_ms 2_000
  # `verify` when it decrypts: it hashes and decrypts whole backups.
  @verify_deadline_ms 24 * 60 * 60 * 1000

  @type exit_code :: 0 | 1 | 2
  @type command :: :list | :run | :verify | :preflight | :prune | :rescan | :help

  @doc """
  Parse `argv` into `{:ok, command, args}` or `{:usage, message}`. Never
  reads or writes anything, so it is safe on any input. `args` always has
  `:json`.
  """
  @spec parse([String.t()]) :: {:ok, command(), map()} | {:usage, String.t()}
  def parse([]), do: {:usage, "no command given"}

  def parse([flag | _rest]) when flag in ["--help", "-h"], do: {:ok, :help, %{json: false}}

  def parse(["-" <> _ = flag | _rest]),
    do: {:usage, "#{shown(flag)} comes before the command; put flags after it"}

  def parse([name | rest]) do
    case Map.fetch(@commands, name) do
      {:ok, command} -> parse_command(command, rest)
      :error -> {:usage, "unknown command #{shown(name)}"}
    end
  end

  defp parse_command(command, rest) do
    case OptionParser.parse(rest, strict: Map.fetch!(@switches, command), aliases: @aliases) do
      {opts, positional, []} ->
        if opts[:help],
          do: {:ok, :help, %{json: opts[:json] == true}},
          else: args(command, Map.new(opts), positional)

      {_opts, _positional, [{flag, _value} | _]} ->
        {:usage, "#{command}: #{shown(flag)} is not an option here"}
    end
  end

  defp args(:help, opts, []), do: {:ok, :help, json(opts)}

  defp args(:list, opts, []) do
    case Map.get(opts, :limit, @default_limit) do
      n when n in 1..@max_limit -> {:ok, :list, Map.put(json(opts), :limit, n)}
      _other -> {:usage, "list: --limit takes a whole number from 1 to #{@max_limit}"}
    end
  end

  defp args(:run, opts, []) do
    wait? = opts[:wait] == true

    with {:ok, components} <- components(:run, opts[:components]),
         {:ok, timeout} <- timeout(opts[:timeout], wait?) do
      {:ok, :run,
       Map.merge(json(opts), %{components: components, wait: wait?, timeout_s: timeout})}
    end
  end

  defp args(:verify, opts, [target]) do
    with {:ok, target} <- target(:verify, target),
         {:ok, identity_file} <- identity_file(:verify, opts[:identity_file]) do
      {:ok, :verify, Map.merge(json(opts), %{target: target, identity_file: identity_file})}
    end
  end

  defp args(:preflight, opts, [target]) do
    with {:ok, target} <- target(:preflight, target),
         {:ok, names} <- components(:preflight, opts[:components]),
         {:ok, identity_file} <- identity_file(:preflight, opts[:identity_file]) do
      # Each name passed `components/2`, so it is one of these.
      components = names && Enum.filter(Lock.components(), &(Atom.to_string(&1) in names))

      {:ok, :preflight,
       Map.merge(json(opts), %{
         target: target,
         components: components,
         identity_file: identity_file
       })}
    end
  end

  defp args(command, _opts, _positional) when command in [:verify, :preflight],
    do: {:usage, "#{command} takes one backup: its stamp (YYYYMMDD-HHMMSS) or its run id"}

  defp args(:prune, opts, []), do: {:ok, :prune, json(opts)}

  defp args(:rescan, opts, []),
    do: {:ok, :rescan, Map.put(json(opts), :destinations, opts[:destinations] == true)}

  defp args(command, _opts, [extra | _]),
    do: {:usage, "#{command}: unexpected argument #{shown(extra)}"}

  defp json(opts), do: %{json: Map.get(opts, :json) == true}

  # An argument, quoted, for a usage error; never an age secret key pasted
  # in by mistake (`AGE-SECRET-KEY-…`, any case), which would reach the
  # terminal, its scrollback and whatever collects the output.
  defp shown(arg) do
    if arg |> String.downcase() |> String.starts_with?("age-secret-key"),
      do: "an argument that looks like an age secret key (not printed)",
      else: inspect(arg)
  end

  defp target(command, target) do
    cond do
      WorkState.valid_stamp?(target) ->
        {:ok, {:stamp, target}}

      match?({:ok, _}, Ecto.UUID.cast(target)) ->
        {:ok, id} = Ecto.UUID.cast(target)
        {:ok, {:id, id}}

      true ->
        {:usage,
         "#{command}: #{shown(target)} is neither a backup stamp (YYYYMMDD-HHMMSS) nor a run id"}
    end
  end

  # `--components`, for each command that takes it: names, checked.
  defp components(_command, nil), do: {:ok, nil}

  defp components(command, text) do
    names = text |> String.split(",") |> Enum.map(&String.trim/1)
    known = Enum.map(Lock.components(), &Atom.to_string/1)

    cond do
      names == [] or "" in names ->
        {:usage, "#{command}: --components takes a list like db,media"}

      Enum.any?(names, &(&1 not in known)) ->
        {:usage, "#{command}: --components names #{Enum.join(known, " and ")} only"}

      Enum.uniq(names) != names ->
        {:usage, "#{command}: --components names each component once"}

      true ->
        {:ok, names}
    end
  end

  # `--identity-file`: an absolute path, since `bin/backup` runs in the
  # release's own directory. The value is never repeated: a key pasted in by
  # mistake must not reach the output.
  defp identity_file(_command, nil), do: {:ok, nil}

  defp identity_file(command, path) do
    if Path.type(path) == :absolute,
      do: {:ok, path},
      else: {:usage, "#{command}: --identity-file takes an absolute path to a key file"}
  end

  defp timeout(nil, _wait?), do: {:ok, @default_timeout_s}
  defp timeout(_seconds, false), do: {:usage, "run: --timeout only applies with --wait"}
  defp timeout(seconds, true) when seconds in 1..@max_timeout_s, do: {:ok, seconds}

  defp timeout(_seconds, true),
    do: {:usage, "run: --timeout takes seconds, from 1 to #{@max_timeout_s}"}

  @doc false
  # The commands the overlay sends through `rpc`; `KilnCMS.Release` refuses
  # them under `eval` before it starts anything.
  @spec node_command?(command()) :: boolean()
  def node_command?(command), do: command in @node_commands

  @doc false
  # The commands that read the database beside the node: `eval` starts the
  # repo for them, and only them.
  @spec reads_database?(command()) :: boolean()
  def reads_database?(command), do: command in [:list, :verify, :preflight]

  @doc """
  Run `argv` and return `{exit_code, output}`; see the moduledoc.

  Options: `:mode` (`:rpc`, `:eval` or `:mix`; absent allows everything, as
  `:mix`), and test seams, each defaulting to the real call: `:retention`
  (`&Retention.run/2`), `:rescan` (`&Backups.rescan/2`), `:await`
  (`&Backups.await/2`), `:read_runs` (`&Backups.list_runs/1`), `:caller_ref`
  (a monitor on the caller, for `run --wait`), `:now`, `:dir`, `:preflight`
  (`&Preflight.run/2`), `:crash_files` (`verify`'s, when it decrypts;
  `&KilnCMS.Backups.Restore.CrashFiles.turn_off/0`), and the `:pg_restore`,
  `:held_stamp` and `:decryptor` of `KilnCMS.Backups.Verify.run/2` and
  `KilnCMS.Backups.Restore.Preflight.run/2`.

  `database: :unavailable` says the repo couldn't be started. Only
  `preflight` reads it.
  """
  @spec main([String.t()], keyword()) :: {exit_code(), iodata()}
  def main(argv, opts \\ []) when is_list(argv) do
    case parse(argv) do
      {:usage, message} ->
        usage_error(message, "--json" in argv, opts)

      {:ok, :help, args} ->
        render(:help, args, {0, %{}, nil, usage(opts)})

      {:ok, command, args} ->
        result =
          case refusal(command, opts[:mode]) do
            nil -> run(command, args, opts)
            refused -> refused
          end

        render(command, args, result)
    end
  end

  @doc false
  # For `KilnCMS.Release`: the output of a command that failed before it
  # could run (`code` and `message` as the JSON `error`), exit 1.
  @spec failure([String.t()], String.t(), String.t()) :: {exit_code(), iodata()}
  def failure(argv, code, message) do
    case parse(argv) do
      {:ok, command, args} -> render(command, args, {1, %{}, {code, message}, []})
      {:usage, usage} -> usage_error(usage, "--json" in argv, [])
    end
  end

  @doc false
  # `mix kiln.backup.<command>`: start the app without its job queues, print,
  # and exit non-zero the Mix way. `start` is a test seam.
  @spec mix_main(String.t(), [String.t()], (-> term())) :: :ok
  def mix_main(command, argv, start \\ &mix_start/0) do
    start.()
    {code, output} = main([command | argv], mode: :mix)
    IO.write(output)
    if code == 0, do: :ok, else: exit({:shutdown, code})
  end

  @doc false
  # `mix kiln.backup.preflight`. Unlike `mix_main/3`, it never starts the
  # application: that makes the media directories, writes a probe file to
  # each, and starts the node's background work. Like `bin/backup preflight`,
  # it starts only the repo. `opts` are test seams: `:config` (loads the
  # checkout's config) and `KilnCMS.Release.preflight/3`'s.
  @spec mix_preflight([String.t()], keyword()) :: :ok
  def mix_preflight(argv, opts \\ []) do
    argv = ["preflight" | argv]
    Keyword.get(opts, :config, fn -> Mix.Task.run("app.config") end).()

    {code, output} =
      case parse(argv) do
        {:ok, :preflight, _args} -> KilnCMS.Release.preflight(argv, [mode: :mix], opts)
        _help_or_usage -> main(argv, mode: :mix)
      end

    IO.write(output)
    if code == 0, do: :ok, else: exit({:shutdown, code})
  end

  @doc false
  # A checkout's `app.start` boots a whole second node against the database
  # it is pointed at: every Oban queue would start draining that database's
  # jobs (its `:mail`, `:billing`, `:webhooks`, and this very backup's steps,
  # which the task's exit then kills mid-`pg_dump`), and the backup heartbeat
  # would beat and sweep the lock as one more backup node. So Oban starts in
  # `testing: :manual` (no queues, no plugins, never the leader; jobs are
  # inserted, and the serving application runs them) and the heartbeat is off.
  @spec mix_start() :: :ok
  def mix_start do
    Mix.Task.run("app.config")
    quiet_node_env()
    Mix.Task.run("app.start")
    :ok
  end

  @doc false
  @spec quiet_node_env() :: :ok
  def quiet_node_env do
    oban = Application.get_env(:kiln_cms, Oban, [])
    Application.put_env(:kiln_cms, Oban, Keyword.put(oban, :testing, :manual))
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(backups, :heartbeat?, false))
  end

  @doc "The usage text."
  @spec usage(keyword()) :: String.t()
  def usage(opts \\ []) do
    p = prefix(opts[:mode])

    """
    Usage:
      #{p}list [--limit N] [--json]
          The newest backups (default 20, at most 100), whether each one's files
          are on this host's disk, and what is running now.
      #{p}run [--components db,media] [--wait [--timeout SECONDS]] [--json]
          Ask for a backup now, as the Backups page does. --wait follows it until
          it ends (default 3 hours, at most 24); stopping the wait doesn't stop
          the backup.
      #{p}verify <stamp|id> [--identity-file PATH] [--json]
          Re-check a backup's files here: digests, sidecar, and the dump's table
          of contents. Records nothing. An encrypted backup is decrypted, in
          memory only, with --identity-file (an absolute path to an age key
          file) or the configured key; without one, only its digests are checked.
      #{p}preflight <stamp|id> [--components db,media] [--identity-file PATH] [--json]
          Check a backup in this backup directory, and facts about the app's
          database, before a restore. It restores nothing (for that, use
          scripts/restore.sh) and is designed not to change anything. It works
          for a backup with no recorded run, and checks the files even when
          there is no database. An encrypted backup needs --identity-file or
          the configured key, as for verify.
          #{wrapped(Report.exit_meaning())}
          #{wrapped(Report.risks())}
      #{p}prune [--dry-run] [--json]
          Report what retention would delete. Nothing is deleted: a real prune
          runs inside every backup (#{p}run).
      #{p}rescan [--destinations] [--json]
          Import backups cron made in this host's backup directory. With
          --destinations, also look on every backup destination for backups that
          aren't in history, and add them. Their history entries can't be
          removed, and retention never deletes them.

    Exit status: 0 success, 1 the command failed, 2 a usage error.
    """
  end

  # `text`, wrapped to fit under a command in the help.
  defp wrapped(text) do
    text
    |> String.split(" ")
    |> Enum.chunk_while(
      [],
      fn word, line ->
        if String.length(Enum.join(line ++ [word], " ")) > 68,
          do: {:cont, Enum.join(line, " "), [word]},
          else: {:cont, line ++ [word]}
      end,
      fn line -> {:cont, Enum.join(line, " "), []} end
    )
    |> Enum.join("\n" <> String.duplicate(" ", 10))
  end

  defp prefix(:mix), do: "mix kiln.backup."
  defp prefix(_mode), do: "bin/backup "

  defp usage_error(message, json?, opts) do
    if json?,
      do: {2, encode(nil, 2, %{}, {"usage", message})},
      else: {2, [message, "\n\n", usage(opts)]}
  end

  ## Where it runs

  defp refusal(command, :eval) when command in @node_commands do
    {1, %{}, {"needs_running_node", needs_running_node(command)}, []}
  end

  defp refusal(command, :rpc) when command in @beside_commands do
    message =
      "#{command} runs beside the application, not inside it: run `bin/backup #{command}` " <>
        "(it uses bin/kiln_cms eval)"

    {2, %{}, {"runs_beside_node", message}, []}
  end

  defp refusal(_command, _mode), do: nil

  defp needs_running_node(command) do
    "#{command} needs the running application on this host (its job queue and its " <>
      "importer), and this node has not started it. `bin/backup #{command}` runs it " <>
      "there through bin/kiln_cms rpc; check that the application is up."
  end

  ## Rendering

  # A command's result: `{exit_code, data, error | nil, text}`, where `error`
  # is `{code, message}`.
  # The caller left during `run --wait`: there is no one to print to.
  defp render(_command, _args, {code, _data, {"detached", _message}, _text}), do: {code, []}

  defp render(command, %{json: true}, {code, data, error, _text}),
    do: {code, encode(command, code, data, error)}

  defp render(_command, _args, {code, _data, nil, text}), do: {code, text}

  defp render(_command, _args, {code, _data, {_code, message}, text}),
    do: {code, [text, "error: ", message, "\n"]}

  defp encode(command, code, data, error) do
    envelope = %{
      schema: @schema,
      command: command && Atom.to_string(command),
      ok: code == 0,
      exit_code: code,
      error: error && %{code: elem(error, 0), message: elem(error, 1)}
    }

    [Jason.encode!(Map.merge(data, envelope)), "\n"]
  end

  ## Commands

  defp run(:list, args, opts), do: list(args, opts)
  defp run(:run, args, opts), do: request(args, opts)
  defp run(:verify, args, opts), do: verify(args, opts)
  defp run(:preflight, args, opts), do: preflight(args, opts)
  defp run(:prune, _args, opts), do: prune(opts)
  defp run(:rescan, args, opts), do: rescan(args, opts)

  ## list

  defp list(args, opts) do
    query = Run |> Ash.Query.sort(started_at: :desc, id: :desc) |> Ash.Query.limit(args.limit)

    case read_runs(opts, query) do
      {:ok, runs} ->
        now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
        view = DiskView.read(dir(opts), runs, now, cron_prunes: cron_prunes(runs, opts))
        in_flight = Backups.in_flight()

        rows = Enum.map(runs, &run_row(&1, view, in_flight))
        data = %{limit: args.limit, runs: rows, in_flight: in_flight_json(in_flight)}
        {0, data, nil, list_text(rows, in_flight)}

      {:error, error} ->
        read_failure(error, "couldn't read the backup history")
    end
  end

  defp run_row(%Run{} = run, view, in_flight) do
    presence = Map.get(view.presence, run.id, %{state: :none, artifacts: []})

    %{
      id: run.id,
      stamp: run.stamp,
      status: run.status,
      origin: run.origin,
      trigger: run.trigger,
      components: run.components,
      started_at: run.started_at,
      finished_at: run.finished_at,
      error: run.error,
      offsite_status: run.offsite_status,
      dir_id: run.dir_id,
      presence: presence.state,
      in_flight: match?(%{stamp: stamp} when stamp == run.stamp, in_flight),
      resumable: MapSet.member?(view.resumable, run.id),
      artifacts:
        run.artifacts
        |> Enum.with_index()
        |> Enum.map(fn {artifact, index} ->
          judged = Enum.at(presence.artifacts, index, %{})

          %{
            kind: artifact.kind,
            name: artifact.name,
            bytes: artifact.bytes,
            verified: artifact.verified,
            sha256: artifact.sha256,
            parts: if(artifact.parts == [], do: nil, else: length(artifact.parts)),
            presence: Map.get(judged, :state),
            gone: Map.get(judged, :gone, [])
          }
        end)
    }
  end

  defp list_text([], in_flight), do: [in_flight_text(in_flight), "No backups recorded.\n"]

  defp list_text(rows, in_flight) do
    lines =
      for row <- rows do
        size = row.artifacts |> Enum.map(& &1.bytes) |> Enum.sum()

        [
          row.stamp,
          "  ",
          pad(row.status, 10),
          pad(origin_text(row.origin), 9),
          pad(Enum.join(row.components, ","), 9),
          pad(row.presence, 17),
          format_bytes(size),
          if(row.in_flight, do: "  (running now)", else: ""),
          "\n"
        ]
      end

    [in_flight_text(in_flight) | lines]
  end

  # A set a rescan found on a destination is shown as imported, as on the
  # Backups page; the JSON keeps "found".
  defp origin_text(:found), do: :imported
  defp origin_text(origin), do: origin

  defp pad(value, width), do: value |> to_string() |> String.pad_trailing(width)

  defp format_bytes(bytes) when bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GiB"

  defp format_bytes(bytes) when bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)} MiB"
  defp format_bytes(bytes) when bytes >= 1024, do: "#{Float.round(bytes / 1024, 1)} KiB"
  defp format_bytes(bytes), do: "#{bytes} B"

  # The prunes cron recorded after the oldest imported row, read as
  # `KilnCMSWeb.BackupLive` reads them, with the `:read` grant the system
  # actor has (`:prune_windows` and `:newest_import` are the platform
  # admin's): the same filters, so presence matches the History page. A read
  # that fails passes none, the documented fallback.
  defp cron_prunes(runs, opts) do
    case for(%Run{origin: :imported, started_at: %DateTime{} = at} <- runs, do: at) do
      [] ->
        nil

      starts ->
        oldest = Enum.min(starts, DateTime)

        windows =
          Run
          |> Ash.Query.filter(
            origin == :imported and started_at > ^oldest and not is_nil(keep_days)
          )
          |> Ash.Query.select([:id, :started_at, :finished_at, :keep_days])
          |> Ash.Query.sort(started_at: :asc, id: :asc)

        newest =
          Run
          |> Ash.Query.filter(origin == :imported)
          |> Ash.Query.select([:id, :started_at])
          |> Ash.Query.sort(started_at: :desc, id: :desc)
          |> Ash.Query.limit(1)

        with {:ok, windows} <- read_runs(opts, windows),
             {:ok, newest} <- read_runs(opts, newest) do
          Presence.cron_prunes(windows, Enum.find_value(newest, & &1.started_at))
        else
          _refused -> nil
        end
    end
  end

  defp read_runs(opts, query) do
    reader = Keyword.get(opts, :read_runs, &Backups.list_runs/1)
    reader.(query: query, actor: Backups.system(), authorize_with: :error)
  end

  # A database that can't be reached gets a message that says so, and how to
  # check files without it; anything else is the read's own error.
  defp read_failure(error, what) do
    if unreachable?(error),
      do: {1, %{}, {"database_unreachable", unreachable_message()}, []},
      else: {1, %{}, {"read_failed", "#{what}: #{message(error)}"}, []}
  end

  @doc false
  @spec unreachable_message() :: String.t()
  def unreachable_message do
    "the database is unreachable; on the host, `scripts/backup.sh verify` checks a " <>
      "backup's files without it"
  end

  defp unreachable?(%DBConnection.ConnectionError{}), do: true

  defp unreachable?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &unreachable?/1)

  defp unreachable?(%{error: error}), do: unreachable?(error)
  # How Ash's unknown error carries an exception it caught: its message.
  defp unreachable?("** (DBConnection.ConnectionError)" <> _message), do: true
  defp unreachable?(_other), do: false

  defp message(%{__exception__: true} = error), do: Exception.message(error)
  defp message(other), do: inspect(other)

  ## run

  defp request(args, opts) do
    request_opts = [trigger: "console", components: args.components]

    case Backups.request(request_opts, Backups.system()) do
      {:ok, %{status: status, chain: chain}} ->
        stamp =
          case Backups.in_flight() do
            %{chain: ^chain, stamp: stamp} when status == :started -> stamp
            _other -> nil
          end

        base = %{
          status: status,
          chain: chain,
          stamp: stamp,
          components: args.components,
          waited: false,
          outcome: nil,
          run: nil
        }

        cond do
          not args.wait ->
            {0, base, nil, started_text(base)}

          status == :started ->
            waited(base, args, opts)

          true ->
            {1, base, not_waited(status), started_text(base)}
        end

      {:error, reason} ->
        {1, %{status: nil, chain: nil}, {reason_code(reason), describe_request(reason)}, []}
    end
  end

  # `--wait` follows only a backup this request started: the chain a queued
  # or folded request returns is the running one, not the one that will run
  # this request.
  defp not_waited(:queued) do
    {"queued",
     "queued behind the running backup, which --wait doesn't follow; run `bin/backup run " <>
       "--wait` again after it ends, or drop --wait"}
  end

  defp not_waited(:folded) do
    {"not_started",
     "a backup of the same kind is already queued behind the running one, and it covers " <>
       "this request; --wait doesn't follow it: run `bin/backup list` to see it start, " <>
       "or drop --wait"}
  end

  defp started_text(%{status: :started} = base),
    do: "Backup started#{stamp_text(base.stamp)} (chain #{base.chain}).\n"

  defp started_text(%{status: :queued} = base),
    do: "Backup queued: it starts when the running one (chain #{base.chain}) ends.\n"

  defp started_text(%{status: :folded} = base),
    do:
      "A backup of the same kind is already queued behind chain #{base.chain}; it covers " <>
        "this request.\n"

  defp stamp_text(nil), do: ""
  defp stamp_text(stamp), do: " as #{stamp}"

  defp waited(base, args, opts) do
    deadline = System.monotonic_time(:millisecond) + args.timeout_s * 1000

    case wait(base.chain, deadline, opts) do
      :detached ->
        # The caller is gone: nothing can be printed to it.
        {1, %{base | waited: true, outcome: :detached}, {"detached", "the caller left"}, []}

      outcome ->
        run = finished_run(base.chain, opts)
        data = %{base | waited: true, outcome: outcome_name(outcome), run: run}
        text = [started_text(base), outcome_text(outcome, run)]

        case outcome do
          :ok -> {0, data, nil, text}
          {:error, reason} -> {1, data, {outcome_code(reason), outcome_message(reason)}, text}
        end
    end
  end

  # `Backups.await/2` in chunks, so a caller that left (its group leader is
  # on the `bin/backup` node under rpc) is noticed within a chunk and the wait
  # stops; the backup itself carries on in its chain.
  defp wait(chain, deadline, opts) do
    await = Keyword.get(opts, :await, &Backups.await/2)
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      caller_gone?(opts[:caller_ref]) ->
        :detached

      remaining <= 0 ->
        {:error, :timeout}

      true ->
        case await.(chain, timeout: min(@chunk_ms, remaining), interval: @poll_ms) do
          {:error, :timeout} -> wait(chain, deadline, opts)
          outcome -> outcome
        end
    end
  end

  @doc false
  # Whether the monitor `ref` (on the caller) has fired. Consumes the
  # `:DOWN`, so callers check once.
  @spec caller_gone?(reference() | nil) :: boolean()
  def caller_gone?(nil), do: false

  def caller_gone?(ref) when is_reference(ref) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> true
    after
      0 -> false
    end
  end

  defp finished_run(chain, opts) do
    query = Run |> Ash.Query.filter(chain_id == ^chain) |> Ash.Query.limit(1)

    case read_runs(opts, query) do
      {:ok, [%Run{} = run | _]} ->
        %{id: run.id, stamp: run.stamp, status: run.status, error: run.error}

      _none ->
        nil
    end
  end

  defp outcome_name(:ok), do: :succeeded
  defp outcome_name({:error, :canceled}), do: :canceled
  defp outcome_name({:error, {:skipped, _}}), do: :skipped
  defp outcome_name({:error, :no_run}), do: :no_run
  defp outcome_name({:error, :timeout}), do: :timeout
  defp outcome_name({:error, _other}), do: :failed

  defp outcome_code(:canceled), do: "canceled"
  defp outcome_code({:skipped, _}), do: "skipped"
  defp outcome_code(:no_run), do: "no_run"
  defp outcome_code(:timeout), do: "timeout"
  defp outcome_code(_other), do: "failed"

  defp outcome_message(:canceled), do: "the backup was canceled"
  defp outcome_message({:skipped, error}), do: "the backup was skipped: #{text(error)}"
  defp outcome_message(:no_run), do: "the chain ended without a backup run"

  defp outcome_message(:timeout),
    do: "stopped waiting at --timeout; the backup carries on (bin/backup list shows it)"

  defp outcome_message(reason), do: "the backup failed: #{text(reason)}"

  defp outcome_text(:ok, run), do: "Backup succeeded#{run_stamp(run)}.\n"
  defp outcome_text({:error, _reason}, _run), do: ""

  defp run_stamp(%{stamp: stamp}), do: " (#{stamp})"
  defp run_stamp(_none), do: ""

  defp text(value) when is_binary(value), do: value
  defp text(value), do: inspect(value)

  defp describe_request({:queue_busy, :backup}),
    do: "a backup is already queued; ask again once it has started"

  defp describe_request({:queue_busy, {:resume, stamp}}),
    do: "a resume of #{stamp} is queued; ask again once it has started"

  defp describe_request(:disabled), do: "in-app backups are turned off (BACKUP_ENABLED=false)"
  defp describe_request(:no_database_url), do: "no database URL to back up is configured"
  defp describe_request(:no_pg_dump), do: "pg_dump is not installed on this node"
  defp describe_request(:no_pg_restore), do: "pg_restore is not installed on this node"
  defp describe_request(:invalid_components), do: "--components names db and media only"

  defp describe_request(:no_media_dir),
    do: "there is no media directory to back up on this deployment"

  defp describe_request(:forbidden), do: "the backup system actor was refused"
  defp describe_request(reason), do: text(reason)

  ## verify

  defp verify(args, opts) do
    case find_run(args.target, opts) do
      {:ok, %Run{} = run} ->
        verify_opts =
          [cron_prunes: cron_prunes([run], opts)] ++
            Keyword.take(opts, [:dir, :now, :pg_restore, :held_stamp, :decryptor])

        args
        |> decrypts?(run)
        |> verify_run(run, args.identity_file, verify_opts, opts)
        |> verify_outcome(run)

      {:ok, nil} ->
        {1, %{}, {"not_found", "no backup #{target_text(args.target)} is recorded"}, []}

      {:error, error} ->
        read_failure(error, "couldn't read the backup")
    end
  end

  defp verify_run(true, run, identity_file, verify_opts, opts),
    do: protected_verify(run, identity_file, verify_opts, opts)

  defp verify_run(false, run, _identity_file, verify_opts, _opts),
    do: Verify.run(run, verify_opts)

  defp verify_outcome({:ok, report}, run), do: verify_result(run, report)
  defp verify_outcome({:error, :in_progress}, run), do: in_progress(run)

  defp verify_outcome({:error, {:lock_unreadable, reason}}, run),
    do: lock_unreadable(run, reason)

  defp verify_outcome({:error, code}, run) when is_atom(code), do: verify_failure(run, code)

  defp verify_outcome({:error, reason}, _run),
    do: {1, %{}, {reason_code(reason), text(reason)}, []}

  # A key file was given, or the configured key is needed: a key and a
  # backup's plaintext will be in this VM's memory.
  defp decrypts?(%{identity_file: path}, _run) when is_binary(path), do: true

  defp decrypts?(_args, run),
    do: CryptConfig.mode() == :key and Enum.any?(run.artifacts, &Artifact.encrypted?/1)

  # The preflight's protections: the crash file off before the key is read,
  # and the key, the hashing and the decryption in a process that logs
  # nothing and dies with its caller (`Bounded`).
  defp protected_verify(run, identity_file, verify_opts, opts) do
    crash_files = Keyword.get(opts, :crash_files, &CrashFiles.turn_off/0)

    with :ok <- crash_files.() do
      work = fn -> verify_with_key(run, identity_file, verify_opts) end

      case Bounded.run(work, @verify_deadline_ms) do
        {:ok, result} -> result
        {:error, :timeout} -> {:error, :deadline}
        {:error, :crashed} -> {:error, :internal}
      end
    end
  end

  defp verify_with_key(run, identity_file, verify_opts) do
    with {:ok, identity} <- verify_identity(identity_file),
         do: Verify.run(run, [identity: identity] ++ verify_opts)
  end

  # A key file that can't be used ends the command; a configured key that
  # can't be read is said for each encrypted file.
  defp verify_identity(identity_file) do
    case Key.resolve(identity_file) do
      {:ok, identity} -> {:ok, identity}
      :none -> {:ok, nil}
      {:error, :key_unreadable} -> {:ok, {:error, :key_unreadable}}
      {:error, code} -> {:error, code}
    end
  end

  defp verify_failure(run, code)
       when code in [:identity_file_unreadable, :identity_file_invalid] do
    {1, %{run: run_ref(run)}, {Atom.to_string(code), identity_file_message(code)}, []}
  end

  defp verify_failure(run, code) when code in [:crash_files_on, :deadline, :internal] do
    message = if code == :internal, do: internal_message(), else: verify_message(code)
    {1, %{run: run_ref(run)}, {Atom.to_string(code), message}, []}
  end

  defp verify_failure(_run, code), do: {1, %{}, {reason_code(code), text(code)}, []}

  defp verify_message(:crash_files_on),
    do: "Erlang crash files couldn't be turned off, so nothing was decrypted or checked"

  defp verify_message(:deadline),
    do: "the checks were stopped at their time limit, so there is no result"

  defp identity_file_message(:identity_file_unreadable),
    do: "the --identity-file couldn't be read; nothing was checked"

  defp identity_file_message(:identity_file_invalid),
    do:
      "the --identity-file doesn't hold exactly one age post-quantum key " <>
        "(AGE-SECRET-KEY-PQ-1…, from age-keygen -pq); nothing was checked"

  defp find_run({:stamp, stamp}, opts) do
    query = Run |> Ash.Query.filter(stamp == ^stamp) |> Ash.Query.limit(1)
    with {:ok, runs} <- read_runs(opts, query), do: {:ok, List.first(runs)}
  end

  defp find_run({:id, id}, opts) do
    query = Run |> Ash.Query.filter(id == ^id) |> Ash.Query.limit(1)
    with {:ok, runs} <- read_runs(opts, query), do: {:ok, List.first(runs)}
  end

  defp target_text({_kind, value}), do: value

  defp lock_unreadable(run, reason) do
    message =
      "the backup lock couldn't be read (#{text(reason)}), so whether backup #{run.stamp} " <>
        "is still being written can't be told; nothing was checked. Try again"

    {1, %{run: run_ref(run)}, {"lock_unreadable", message}, []}
  end

  defp in_progress(run) do
    message = "backup #{run.stamp} is still running; verify it once it has finished"
    {1, %{run: run_ref(run)}, {"in_progress", message}, []}
  end

  defp verify_result(run, report) do
    data = %{
      run: run_ref(run),
      verified: report.verified,
      hashed: report.hashed,
      failed: report.failed,
      dir_id_mismatch: report.dir_id_mismatch,
      dir_id_error: report.dir_id_error,
      artifacts: report.artifacts,
      checks: report.checks
    }

    text = verify_text(run, report)

    cond do
      report.verified ->
        {0, data, nil, text}

      report.failed > 0 ->
        {1, data, {"not_verified", "#{report.failed} check(s) failed"}, text}

      true ->
        message =
          "none of this backup's files is on this host's disk to check (pruned or off-site only)"

        {1, data, {"nothing_local", message}, text}
    end
  end

  defp run_ref(run), do: %{id: run.id, stamp: run.stamp, status: run.status, dir_id: run.dir_id}

  defp verify_text(run, report) do
    lines =
      for check <- report.checks do
        ["  ", pad(check.result, 8), pad(check.check, 11), check.file, ": ", check.detail, "\n"]
      end

    verdict =
      if report.verified,
        do: "Backup #{run.stamp} verified here (#{report.hashed} file(s) hashed).\n",
        else: "Backup #{run.stamp} is NOT verified here.\n"

    ["Backup #{run.stamp}:\n", lines, verdict]
  end

  ## preflight

  defp preflight(args, opts) do
    preflight = Keyword.get(opts, :preflight, &Preflight.run/2)

    preflight_opts =
      [components: args.components, identity_file: args.identity_file] ++
        Keyword.take(opts, [:database, :dir, :pg_restore, :held_stamp, :read_runs, :decryptor])

    case preflight.(args.target, preflight_opts) do
      {:ok, report} ->
        # What was found is in the report; `error` is for when there is none.
        {if(Report.ok?(report), do: 0, else: 1), Report.data(report), nil, Report.text(report)}

      {:error, code} ->
        {1, %{}, {Atom.to_string(code), preflight_message(code, args.target)}, []}
    end
  end

  # A run id names no files, so only a stamp's message can speak of them.
  defp preflight_message(:not_found, {:id, id}), do: "no backup with id #{id} is recorded"

  defp preflight_message(:not_found, target),
    do:
      "no backup #{target_text(target)} is recorded, and this backup directory holds no " <>
        "files under its stamp"

  defp preflight_message(:not_found_here, target),
    do:
      "this backup directory holds no files of backup #{target_text(target)}, and its run " <>
        "couldn't be read"

  defp preflight_message(:id_needs_database, _target),
    do: "a run id can't be looked up without the database; use the backup's stamp instead"

  defp preflight_message(:read_refused, _target),
    do: "the backup system actor was refused the run; nothing was checked"

  defp preflight_message(:crash_files_on, _target),
    do: "Erlang crash files couldn't be turned off, so nothing was read"

  defp preflight_message(:deadline, _target),
    do: "the checks were stopped at their time limit, so there is no result"

  defp preflight_message(:internal, _target), do: internal_message()

  defp preflight_message(code, _target)
       when code in [:identity_file_unreadable, :identity_file_invalid],
       do: identity_file_message(code)

  defp internal_message,
    do: "the checks stopped on an unexpected error, so there is no result"

  @doc false
  # For `KilnCMS.Release`: `preflight` stopped on an error after it started,
  # exit 1, with no detail.
  @spec internal_failure([String.t()]) :: {exit_code(), iodata()}
  def internal_failure(argv), do: failure(argv, "internal", internal_message())

  ## prune

  # A destination with no dry run: off, blocked, or the local plan failed.
  @no_destination_plan %{would_delete: nil, kept: nil, error: nil}

  # Destination dry runs at a time, and one deadline for them all (#3845).
  @destination_concurrency 4
  @destination_plans_ms 10 * 60_000

  defp prune(opts) do
    retention = Keyword.get(opts, :retention, &Retention.run/2)
    in_flight = Backups.in_flight()
    destinations = destinations()

    base = %{
      report_only: true,
      in_flight: in_flight_json(in_flight),
      destinations: destinations.entries
    }

    # Every Retention pass here is a dry run: it plans and deletes nothing
    # (no file, no marker, no `mark_pruned`), here and on each destination.
    case retention.(dir(opts), dry_run: true) do
      {:ok, %{plan: plan}} ->
        would_delete = Enum.map(plan.delete, &plan_entry/1)
        entries = destination_plans(destinations, opts)

        data =
          Map.merge(base, %{
            would_delete: would_delete,
            kept: length(plan.keep),
            last_good: plan.last_good,
            destinations: entries
          })

        text = prune_text(would_delete, length(plan.keep), entries)
        {code, error} = prune_error(destinations.error, entries)
        {code, data, error, text}

      {:error, reason} ->
        entries = Enum.map(destinations.entries, &Map.merge(&1, @no_destination_plan))

        data =
          Map.merge(base, %{would_delete: nil, kept: nil, last_good: nil, destinations: entries})

        message = "retention couldn't plan: #{Retention.describe(reason)}"
        {1, data, {reason_code(reason), message}, [report_only_line()]}
    end
  end

  # Unreadable stored destinations first, as before; then any destination
  # whose dry run failed (#3456). Either exits 1.
  defp prune_error(nil, entries) do
    case Enum.filter(entries, & &1.error) do
      [] ->
        {0, nil}

      failed ->
        names = Enum.map_join(failed, ", ", & &1.name)
        {1, {"destination_plan_failed", "couldn't plan retention on #{names}"}}
    end
  end

  defp prune_error(message, _entries), do: {1, {"destinations_unreadable", message}}

  # What retention would delete on each destination whose pruning is on
  # (#3456): `Retention.run_on_destination/3` with `dry_run: true`, so the
  # ownership rule (ADR 0064) is retention's own, never rebuilt here. Off and
  # blocked destinations are not listed.
  #
  # Up to four dry runs at a time (#3845), under one
  # deadline for them all (`:destination_plans_ms`, 10 minutes unless given):
  # each listing is bounded by it and by `:list_call_ms` (retention's default
  # unless given), whichever comes first. A dry run still going at the
  # deadline is killed, and one not started by then never starts; either is
  # that destination's `timed_out` error. One that crashes is its `crashed`
  # error. The entries keep their order.
  defp destination_plans(destinations, opts) do
    run = Keyword.get(opts, :destination_retention, &Retention.run_on_destination/3)
    limit_ms = Keyword.get(opts, :destination_plans_ms, @destination_plans_ms)
    deadline = System.monotonic_time(:millisecond) + limit_ms
    bounds = [deadline: deadline] ++ Keyword.take(opts, [:list_call_ms])
    plan = &destination_plan(&1, destinations, run, bounds, opts)

    KilnCMS.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(
      destinations.entries,
      &bounded_destination_plan(&1, plan, deadline),
      max_concurrency: @destination_concurrency,
      ordered: true,
      # A backstop only: `bounded_destination_plan/3` stops at the deadline.
      timeout: limit_ms + 5_000,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(destinations.entries, fn result, entry ->
      Map.merge(entry, destination_plan_result(result, limit_ms))
    end)
  end

  defp bounded_destination_plan(%{state: :on} = entry, plan, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 ->
        # Linked: a crash here takes this task down too (`{:exit, _}`), and
        # killing this task at the backstop kills the dry run with it.
        task = Task.async(fn -> plan.(entry) end)

        case Task.yield(task, left) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _timed_out -> :timed_out
        end

      _passed ->
        :timed_out
    end
  end

  defp bounded_destination_plan(_off_or_blocked, _plan, _deadline), do: @no_destination_plan

  defp destination_plan_result({:ok, :timed_out}, limit_ms), do: timed_out_plan(limit_ms)
  defp destination_plan_result({:exit, :timeout}, limit_ms), do: timed_out_plan(limit_ms)
  defp destination_plan_result({:ok, plan}, _limit_ms), do: plan

  # The reason isn't shown: it can hold the destination's settings.
  defp destination_plan_result({:exit, _reason}, _limit_ms),
    do: failed_plan("crashed", "its dry run stopped on an unexpected error")

  defp timed_out_plan(limit_ms),
    do:
      failed_plan(
        "timed_out",
        "its dry run didn't finish within the report's time limit (#{duration(limit_ms)})"
      )

  defp failed_plan(code, message),
    do: %{would_delete: nil, kept: nil, error: %{code: code, message: message}}

  defp duration(ms) when ms >= 60_000 and rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} min"
  defp duration(ms) when ms >= 1000 and rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  defp duration(ms), do: "#{ms} ms"

  # In a task of its own, so the plugins' answers are read once here (#4043).
  defp destination_plan(entry, destinations, run, bounds, opts),
    do: Answers.once(fn -> plan_destination(entry, destinations, run, bounds, opts) end)

  defp plan_destination(entry, destinations, run, bounds, opts) do
    {source, adoptions} = destination_source(entry, destinations)

    with {:ok, config} <- Destination.resolve(source),
         {:ok, %{plan: plan}} <-
           run.(dir(opts), config, [dry_run: true, adoptions: adoptions] ++ bounds) do
      %{would_delete: Enum.map(plan.delete, &plan_entry/1), kept: length(plan.keep), error: nil}
    else
      {:error, reason} -> failed_plan(reason_code(reason), plan_failure(reason))
    end
  end

  defp destination_source(%{key: key, kind: kind} = entry, destinations) do
    case Map.get(destinations.rows, entry.key) do
      nil ->
        {%{"key" => key, "kind" => kind, "source" => "env", "id" => nil}, []}

      row ->
        {%{"key" => key, "kind" => kind, "source" => "db", "id" => row.id}, row.adoptions || []}
    end
  end

  defp plan_failure(:not_installed), do: "its adapter is not installed on this node"
  defp plan_failure(:plugin_unanswered), do: Destination.format_reason(:plugin_unanswered)
  defp plan_failure(:removed), do: "it was removed or disabled meanwhile"

  defp plan_failure(:undecryptable),
    do: "its secrets can't be decrypted (SECRET_KEY_BASE changed); re-enter them"

  defp plan_failure(:unreadable), do: "the stored destination couldn't be read"
  defp plan_failure(reason), do: Retention.describe(reason)

  defp report_only_line,
    do:
      "Report only — nothing is deleted. A real prune runs inside every backup (bin/backup run).\n"

  defp plan_entry(entry) do
    %{
      stamp: entry.stamp,
      kind: entry.kind,
      sub: entry.sub,
      files: entry.files,
      reason_code: reason_code(entry.reason)
    }
  end

  defp prune_text(would_delete, kept, destinations) do
    deletes =
      case would_delete do
        [] ->
          ["Nothing would be deleted here; ", Integer.to_string(kept), " kept.\n"]

        entries ->
          [
            "Would delete here (#{length(entries)}; #{kept} kept):\n"
            | for(
                e <- entries,
                do: "  #{e.sub}/#{Enum.join(e.files, ", ")}  (#{e.reason_code})\n"
              )
          ]
      end

    dests =
      for d <- destinations do
        reason = if d.reason, do: ": #{d.reason}", else: ""
        ["  #{d.name} (#{d.kind}): pruning #{d.state}#{reason}\n" | destination_plan_text(d)]
      end

    [report_only_line(), deletes, if(dests == [], do: [], else: ["Destinations:\n" | dests])]
  end

  defp destination_plan_text(%{error: %{message: message}}),
    do: "    couldn't plan: #{message}\n"

  defp destination_plan_text(%{would_delete: [], kept: kept}),
    do: "    nothing would be deleted there; #{kept} kept\n"

  defp destination_plan_text(%{would_delete: [_ | _] = entries, kept: kept}) do
    [
      "    would delete there (#{length(entries)}; #{kept} kept):\n"
      | for(e <- entries, do: "      #{e.sub}/#{Enum.join(e.files, ", ")}  (#{e.reason_code})\n")
    ]
  end

  defp destination_plan_text(_not_planned), do: []

  # Each enabled destination's pruning state (`Retention.prune_states/2`, the
  # function the Destinations tab calls too, #3459): settings only, no
  # secrets. Every stored row (enabled or not) counts toward the blockers, as
  # retention counts it; only the enabled ones are reported.
  defp destinations do
    env = Destination.env_destination()
    query = Ash.Query.sort(DestinationConfig, position: :asc, inserted_at: :asc, id: :asc)

    {rows, error} =
      case Backups.list_backup_destinations(
             query: query,
             actor: Backups.system(),
             authorize_with: :error
           ) do
        {:ok, rows} ->
          {rows, nil}

        {:error, error} ->
          {:unreadable, "couldn't read the stored backup destinations: #{message(error)}"}
      end

    by_id = if is_list(rows), do: Map.new(rows, &{&1.id, &1}), else: %{}

    entries =
      for state <- Retention.prune_states(rows, env: env),
          entry = state_entry(state, env, by_id),
          do: entry

    rows_by_key = for {id, row} <- by_id, into: %{}, do: {"dest:" <> id, row}

    %{entries: entries, error: error, rows: rows_by_key}
  end

  defp state_entry(%{id: nil} = state, env, _by_id),
    do: destination_entry(state, env["label"], env["kind"])

  defp state_entry(%{id: id} = state, _env, by_id) do
    case Map.fetch!(by_id, id) do
      %{enabled: true} = row -> destination_entry(state, row.name, row.kind)
      _disabled -> nil
    end
  end

  defp destination_entry(%{key: key, state: state, reason: reason}, name, kind) do
    %{
      key: key,
      name: name,
      kind: kind,
      state: state,
      reason_code: reason && reason_code(reason),
      reason: reason && blocker_text(reason)
    }
  end

  defp blocker_text(:unreadable), do: "the stored destinations couldn't be read"
  defp blocker_text(reason), do: Retention.describe(reason)

  ## rescan

  defp rescan(%{destinations: destinations?}, opts) do
    rescan = Keyword.get(opts, :rescan, &Backups.rescan/2)

    case rescan.(Backups.system(), destinations: destinations?) do
      {:ok, result} ->
        data = rescan_json(result)
        error = rescan_error(result)
        {if(error, do: 1, else: 0), data, error, rescan_text(result, data)}

      {:error, reason} ->
        scope = if destinations?, do: :destinations, else: :local

        {1, %{scope: scope, summary: nil},
         {"rescan_failed", "couldn't rescan: #{rescan_reason(reason)}"}, []}
    end
  end

  defp rescan_reason(:already_running), do: "a rescan is already running; wait for it to end"

  defp rescan_reason(:audit_failed),
    do: "the security log couldn't be written, so nothing found on a destination was added"

  defp rescan_reason(reason), do: text(reason)

  # `summary` is the local import's, as before `--destinations`.
  defp rescan_json(result) do
    local = %{
      scope: result.scope,
      summary: result.local.summary && integers(result.local.summary)
    }

    if result.scope == :destinations do
      Map.merge(local, %{
        destinations:
          for store <- result.destinations do
            %{
              key: store.key,
              name: store.label,
              kind: store.kind,
              state: store.state,
              sets: store.sets,
              error: store.error
            }
          end,
        counts: result.counts,
        registered: result.registered,
        not_recorded: result.not_recorded
      })
    else
      local
    end
  end

  defp integers(summary),
    do: for({key, value} <- summary, is_integer(value), into: %{}, do: {key, value})

  # The first of: the local import didn't run, some of it failed, a
  # destination failed, a found set couldn't be written.
  defp rescan_error(%{local: %{error: error}}) when is_binary(error),
    do: {"rescan_failed", "couldn't rescan this host's backup directory: #{error}"}

  defp rescan_error(%{local: %{summary: %{failed: n}}}) when n > 0,
    do: {"import_failed", "#{n} backup(s) couldn't be imported; the server log says why"}

  defp rescan_error(result) do
    failed = Enum.count(result.destinations, &(&1.state == :failed))

    cond do
      failed > 0 ->
        {"destination_failed", "#{failed} destination(s) couldn't be scanned"}

      result.counts.failed > 0 ->
        {"register_failed",
         "#{result.counts.failed} found backup(s) couldn't be added; the server log says why"}

      true ->
        nil
    end
  end

  defp rescan_text(result, data) do
    local =
      if data.summary,
        do: ["Rescanned this host's backup directory: ", summary_text(data.summary), "\n"],
        else: []

    if result.scope == :destinations,
      do: [local, Enum.map(result.destinations, &store_text/1), found_text(result)],
      else: local
  end

  defp store_text(%{state: :listed} = store),
    do: ["#{store.label}: #{store.sets} backup(s) there\n"]

  defp store_text(%{state: :unsupported} = store),
    do: ["#{store.label}: can't be scanned (this kind of destination can't list its files)\n"]

  defp store_text(store), do: ["#{store.label}: failed: #{store.error}\n"]

  defp found_text(result) do
    [
      ["Found on destinations: ", summary_text(result.counts), "\n"],
      for set <- result.registered do
        "  added #{set.stamp}  #{Enum.join(set.components, ",")}  #{format_bytes(set.bytes)}  " <>
          "on #{Enum.join(set.destinations, ", ")}\n"
      end,
      for set <- result.not_recorded do
        "  not added #{set.stamp}  #{set.reason}: #{set.detail}  " <>
          "on #{Enum.join(set.destinations, ", ")}\n"
      end
    ]
  end

  defp summary_text(counts) do
    counts
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map_join(", ", fn {key, value} -> "#{value} #{key}" end)
  end

  ## Shared

  defp dir(opts), do: Keyword.get_lazy(opts, :dir, &Backups.dir/0)

  defp in_flight_json(nil), do: nil

  defp in_flight_json(in_flight) do
    in_flight
    |> Map.take([:chain, :stamp, :resume, :trigger, :step, :part, :phase, :acquired_at])
    |> Map.put(:components, in_flight[:components])
    |> Map.put(:waiting, in_flight[:waiting])
  end

  defp in_flight_text(nil), do: ""

  defp in_flight_text(in_flight) do
    step = if in_flight.part, do: "#{in_flight.step} #{in_flight.part}", else: in_flight.step
    "Running now: #{in_flight.stamp || "a backup"} (#{in_flight.trigger}), step #{step}.\n"
  end

  # The leading atom of a reason term, as a string: `{:expired, rule, days}`
  # is `"expired"`. The whole term only reaches the text output.
  defp reason_code(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp reason_code(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      atom when is_atom(atom) -> Atom.to_string(atom)
      _other -> "error"
    end
  end

  defp reason_code(_reason), do: "error"
end
