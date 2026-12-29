defmodule KilnCMS.Backups.Rescan do
  @moduledoc """
  Looks for backup sets that aren't in history, in this server's backup
  directory and on the backup destinations, and records each new one once
  (#3838): sets another installation sent there, or this one's own after its
  host or database was rebuilt.

  Run by `KilnCMS.Backups.Run`'s `:rescan` action, which decides who may ask
  (`KilnCMS.Backups.rescan/2`; the Backups page's **Rescan** and
  `bin/backup rescan`). It writes as `KilnCMS.Backups.system/0`.

  ## This server's backup directory

  First `KilnCMS.Backups.Importer.retry_failed/0`, exactly as before #3838:
  what it finds is `origin: :imported`. That directory is where this host's
  cron writes, so its sets count in the backup status and age by the
  retention rules. Recorded as `:found` they would be kept forever, and
  every cron backup met by a rescan would fill the disk. The importer commits
  its own rows, before anything below.

  ## The destinations

  With `destinations: true`, the env destination (`BACKUP_RCLONE_REMOTE`) and
  every stored destination, a disabled one included, whose adapter can list.
  A listing only reads. Four are asked at once. Each has a bound of 2
  minutes, and all of them together 10 minutes; one that fails, runs out of
  time, or lists more than 100,000 files is reported as its own failure, and
  the others go on. The limit on files is checked once the adapter has
  listed them; only the time bounds what a listing holds in memory.

  What a store lists is untrusted. A file counts only under a backup file's
  exact name (`KilnCMS.Backups.Destination.backup_file?/1`), with no path in
  it, in the `db/` or `media/` its kind belongs to. Everything recorded
  is built from the parsed name, so no store's text reaches a row. A stamp
  that is no real instant, or lies in the future, is `skipped`.

  ## What is recorded

  A row recorded here is final: it is never rewritten, never pruned, and
  nothing deletes one. So a set is recorded only when nothing speaks against
  it, and otherwise reported, to be judged again by the next rescan:

    * **known**: the stamp has a row. The row is never modified (ADR 0033).
    * **pending**: its newest file is younger than `settle_s/0`. A store
      shows only finished files, so a set whose media archive is still being
      made looks like a whole database-only one. Or this server's own backup
      directory has files of it with no row, which the importer will record;
      or that directory couldn't be listed, so there is no telling.
    * **incomplete** (in `not_recorded`): files are missing, ambiguous or
      empty.
    * **conflicting** (in `not_recorded`): two destinations hold copies whose
      files or sizes differ, or one of them doesn't tell its sizes. They may
      be backups two installations made in the same second. Neither is chosen.
    * **new**: recorded as `origin: :found`, a foreign set
      (`KilnCMS.Backups.Run.foreign?/1`): shown as imported, never counted in
      the backup status, never resumed, re-sent or downloaded, and never
      pruned, here or on any destination (the owner's decision, 2026-12-26;
      ADR 0064). Nothing was downloaded or hashed, so it is unverified.

  Copies with the same file names and sizes on several destinations make one
  row naming each of them. Two destinations can be one place under two names,
  so two of them don't prove two copies. A destination that failed this time
  is not in the row, and is not added later.

  At most 500 are recorded per rescan, taken in turn from each destination so
  that none crowds out the others, the newest first; the rest are counted in
  `remaining`, and the next rescan records them.

  ## The audit

  Each rescan records one `backup_rescanned` instance event with its counts,
  also when it fails. The found rows and the event are written in one
  transaction: an event that can't be written records no found set. One
  exception: a rescan whose server stops in the middle leaves no event. It
  has then recorded no found set either, though the local import may have
  committed.

  ## Two at once

  One runs at a time across connected nodes (`:already_running`). Where nodes
  aren't connected, two are still safe: `:register_found` does nothing on a
  stamp that has a row, both write in stamp order, and the one that comes
  second counts the set as known.
  """
  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups

  alias KilnCMS.Backups.{
    Artifact,
    Destination,
    DestinationConfig,
    Importer,
    Redact,
    Retention,
    Run
  }

  alias KilnCMS.Backups.Destination.Answers
  alias KilnCMS.Repo
  alias KilnCMS.Security.Recorder

  require Logger

  @settle_s 24 * 3600
  @list_ms :timer.minutes(2)
  @total_ms :timer.minutes(10)
  @at_once 4
  @max_entries 100_000
  @max_new 500
  # No backup has this many files; a store that lists more is not read as one.
  @max_set_files 10_000
  # The sets named in `not_recorded`; `counts` has them all.
  @max_named 100
  # The rows one rescan may leave out because their write failed.
  @max_failed 20

  @typedoc "A destination as the result lists it. `state` says how its listing went."
  @type store :: %{
          key: String.t(),
          label: String.t(),
          kind: String.t() | nil,
          state: :listed | :unsupported | :failed,
          sets: non_neg_integer(),
          error: String.t() | nil
        }

  @typedoc "A set this rescan recorded, and the labels of the destinations that hold it."
  @type found :: %{
          stamp: String.t(),
          components: [:db | :media],
          bytes: non_neg_integer(),
          destinations: [String.t()]
        }

  @typedoc "A set that was found and not recorded, and why."
  @type not_recorded :: %{
          stamp: String.t(),
          reason: :incomplete | :conflicting | :failed,
          detail: String.t(),
          destinations: [String.t()]
        }

  @type result :: %{
          scope: :local | :destinations,
          local: %{summary: Importer.summary() | nil, error: String.t() | nil},
          destinations: [store()],
          registered: [found()],
          not_recorded: [not_recorded()],
          counts: %{atom() => non_neg_integer()}
        }

  @doc """
  How long, in seconds, a set's newest file on a destination must have been
  there before the set is recorded.
  """
  @spec settle_s() :: pos_integer()
  def settle_s, do: @settle_s

  @doc """
  Rescan. `request` holds `:destinations` (whether to scan them), `:user`
  (who asked, nil for the command line) and `:security` (the request context
  the event records).

  `{:ok, result}` also when the local import or some destinations failed:
  each says so in its place. `{:error, reason}`, with no found set recorded:
  `:already_running`, `{:read_runs, module}` (the history couldn't be read),
  `{:crashed, module}`, `:audit_failed` or `:register_failed`.

  `opts` are test seams: `:importer`, `:record`, `:register`, `:now` (Unix
  seconds), `:list_ms`, `:total_ms`, `:max_entries`, `:max_new`.
  """
  @spec run(map(), keyword()) :: {:ok, result()} | {:error, term()}
  def run(request, opts \\ []) do
    # Released by `:global` as well when this process or its node dies.
    lock = {__MODULE__, self()}

    if :global.set_lock(lock, [node() | Node.list()], 0) do
      try do
        rescan(request, opts)
      after
        :global.del_lock(lock)
      end
    else
      {:error, :already_running}
    end
  end

  defp rescan(request, opts) do
    local = import_local(opts)

    with {:error, reason} <- find(request, local, opts) do
      Logger.warning("Backup rescan failed: #{inspect(reason)}")
      if reason != :audit_failed, do: record(request, "failed", local, [], %{}, opts)
      {:error, reason}
    end
  end

  # A crash is a failed rescan, with its event, like any other.
  defp find(request, local, opts) do
    with {:ok, existing} <- existing_stamps() do
      stores = if request.destinations, do: scan(opts), else: []
      judged = judge(stores, existing, local_stamps(local), now(opts))
      {new, remaining} = share(judged.new, Keyword.get(opts, :max_new, @max_new))

      commit(request, local, stores, %{judged | new: new}, remaining, opts)
    end
  rescue
    error -> {:error, {:crashed, error.__struct__}}
  catch
    :exit, _reason -> {:error, {:crashed, :exit}}
  end

  ## This server's backup directory

  defp import_local(opts) do
    importer = Keyword.get(opts, :importer, &Importer.retry_failed/0)

    case importer.() do
      {:ok, summary} -> %{summary: summary, error: nil}
      {:error, reason} -> %{summary: nil, error: local_error(reason)}
    end
  end

  # Never the directory's path: the Backups page shows this.
  defp local_error({:ls, sub, reason}), do: "couldn't list #{sub}/ (#{inspect(reason)})"
  defp local_error(reason), do: inspect(reason)

  # The stamps with files here, or `:unknown`. Read after the import, so what
  # has no row by now is a set the importer is still waiting on.
  defp local_stamps(%{error: nil}) do
    case Importer.list(Backups.dir()) do
      {:ok, listed} ->
        {files, partials, _sidecars} = Importer.classify(listed)
        {:ok, MapSet.new(Map.keys(files) ++ Map.keys(partials))}

      {:error, _reason} ->
        :unknown
    end
  end

  defp local_stamps(_failed), do: :unknown

  defp existing_stamps do
    case Backups.list_runs(
           query: [select: [:stamp]],
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, runs} -> {:ok, MapSet.new(runs, & &1.stamp)}
      {:error, error} -> {:error, {:read_runs, error.__struct__}}
    end
  end

  ## Listing the destinations

  # `[%{store, copies: %{stamp => copy}}]`, the env destination first, then
  # the stored ones by position.
  defp scan(opts) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :total_ms, @total_ms)
    now = now(opts)
    answers = Answers.once(&Answers.current/0)

    # No timeout of its own: `Destination.call/4` bounds and kills each
    # listing, and `scan_one/5` answers for whatever it returns.
    sources()
    |> Task.async_stream(
      fn {store, config} ->
        Answers.once(answers, fn -> scan_one(store, config, deadline, now, opts) end)
      end,
      max_concurrency: @at_once,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, scanned} -> scanned end)
  end

  defp sources do
    env =
      for entry <- List.wrap(Destination.env_destination()),
          do: {store(entry["key"], entry["label"], entry["kind"]), Destination.resolve(entry)}

    env ++ stored_sources()
  end

  defp stored_sources do
    case Backups.list_backup_destinations(
           query: [sort: [position: :asc, inserted_at: :asc, id: :asc]],
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, rows} ->
        for row <- rows,
            do:
              {store(DestinationConfig.key(row), row.name, row.kind),
               DestinationConfig.to_config(row)}

      {:error, _error} ->
        [{store("unreadable", "Stored destinations", nil), {:error, :unreadable}}]
    end
  end

  defp store(key, label, kind) do
    %{key: key, label: Redact.text(label), kind: kind, state: :failed, sets: 0, error: nil}
  end

  defp scan_one(store, config, deadline, now, opts) do
    # `support/2` says `:no` of a kind whose plugin was removed too: that store
    # wasn't looked at, which is a failure.
    with {:ok, %Config{} = config} <- config,
         {:ok, _module} <- Destination.adapter(config.kind),
         :yes <- Destination.support(config, [:list]),
         {:ok, listing} <- list(config, deadline, opts) do
      copies = copies(listing, now)
      %{store: %{store | state: :listed, sets: map_size(copies)}, copies: copies}
    else
      :no -> %{store: %{store | state: :unsupported}, copies: %{}}
      :unanswered -> failed(store, :plugin_unanswered)
      {:error, reason} -> failed(store, reason)
    end
  rescue
    # A plugin's listing can be anything; its shape breaks only its own scan.
    error -> failed(store, "its listing couldn't be read (#{inspect(error.__struct__)})")
  catch
    :exit, _reason -> failed(store, "its scan stopped on an unexpected error")
  end

  defp failed(store, reason),
    do: %{store: %{store | error: Destination.format_reason(reason)}, copies: %{}}

  defp list(config, deadline, opts) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, "not scanned: the rescan ran out of time"}
    else
      call = Destination.call_deadline(deadline, Keyword.get(opts, :list_ms, @list_ms))
      max = Keyword.get(opts, :max_entries, @max_entries)

      config |> Destination.call(:list, [], deadline: call) |> listing(max)
    end
  end

  defp listing({:ok, listing}, max) when is_list(listing) do
    if length(listing) > max,
      do: {:error, "it lists more than #{max} files"},
      else: {:ok, listing}
  end

  defp listing({:ok, _other}, _max), do: {:error, "the adapter's listing is not a list"}
  defp listing({:error, reason}, _max), do: {:error, reason}

  ## Reading a listing

  # `%{stamp => %{files, problem, newest}}` of every stamp with a data file.
  defp copies(listing, now) do
    listing
    |> Enum.flat_map(&member(&1, now))
    |> Enum.uniq_by(& &1.name)
    |> Enum.group_by(& &1.stamp)
    |> Enum.flat_map(fn {stamp, members} ->
      case Enum.filter(members, &(&1.role == :data)) do
        [] -> []
        files -> [{stamp, copy(files, members)}]
      end
    end)
    |> Map.new()
  end

  defp copy(files, members) do
    files = Enum.sort_by(files, &{&1.kind, &1.part || 0, &1.name})
    sidecars = Enum.filter(members, &(&1.role == :sidecar))

    %{
      files: files,
      problem: problem(files, sidecars),
      newest: members |> Enum.map(& &1.mtime) |> Enum.max()
    }
  end

  # An empty sidecar of a kind the set has is a problem whatever the kind:
  # `restore.sh` refuses a dump, a single archive and a part set beside one.
  # A size the store doesn't tell is not empty.
  defp problem(files, sidecars) do
    sidecar? = Enum.any?(sidecars, &(&1.kind == :media))
    kinds = Enum.map(files, & &1.kind)

    cond do
      length(files) > @max_set_files -> "more than #{@max_set_files} files under one stamp"
      problem = Importer.set_problem(files, sidecar?) -> problem
      Enum.any?(files, &(&1.bytes == 0)) -> "empty artifact"
      Enum.any?(sidecars, &(&1.bytes == 0 and &1.kind in kinds)) -> Run.empty_sidecar_error()
      true -> nil
    end
  end

  defp member(%{subdir: subdir, name: name} = item, now)
       when is_binary(subdir) and is_binary(name) do
    with true <- Destination.backup_file?(name) and name == Path.basename(name),
         {role, %{kind: kind, stamp: stamp} = parsed} <- parsed(name),
         true <- Artifact.subdir(kind) == subdir do
      [
        %{
          name: name,
          kind: kind,
          stamp: stamp,
          part: Map.get(parsed, :part),
          role: role,
          bytes: size(item[:bytes]),
          mtime: Retention.remote_age(item[:mtime], stamp, now)
        }
      ]
    else
      _ -> []
    end
  end

  defp member(_item, _now), do: []

  defp parsed(name) do
    case Artifact.parse_file(name) do
      {:ok, parsed} ->
        {:data, parsed}

      :error ->
        with {:ok, parsed} <- Artifact.parse_sidecar_name(name), do: {:sidecar, parsed}
    end
  end

  # `nil` for a size the store doesn't tell: not empty, and equal to no other.
  defp size(bytes) when is_integer(bytes) and bytes >= 0, do: bytes
  defp size(_untold), do: nil

  ## Judging the sets

  defp judge(stores, existing, local, now) do
    stores
    |> Enum.flat_map(fn %{store: store, copies: copies} ->
      Enum.map(copies, fn {stamp, copy} -> {stamp, {store, copy}} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort(:desc)
    |> Enum.reduce(%{new: [], refused: [], known: 0, pending: 0, skipped: 0}, fn
      {stamp, copies}, acc ->
        case verdict(stamp, copies, existing, local, now) do
          :new ->
            %{acc | new: [set(stamp, copies) | acc.new]}

          {reason, detail} ->
            %{acc | refused: [refused(stamp, copies, reason, detail) | acc.refused]}

          other ->
            Map.update!(acc, other, &(&1 + 1))
        end
    end)
    |> Map.update!(:new, &Enum.reverse/1)
    |> Map.update!(:refused, &Enum.reverse/1)
  end

  defp verdict(stamp, copies, existing, local, now) do
    cond do
      MapSet.member?(existing, stamp) ->
        :known

      not Retention.plausible_stamp?(stamp, now) ->
        :skipped

      here?(local, stamp) ->
        :pending

      not settled?(copies, now) ->
        :pending

      not agree?(copies) ->
        {:conflicting, conflict(copies)}

      problem = Enum.find_value(copies, fn {_store, copy} -> copy.problem end) ->
        {:incomplete, problem}

      true ->
        :new
    end
  end

  # Copies that agree are as old as the oldest of them: a store that dates
  # every file today can't hold back what another one vouches for. Copies
  # that differ may be one still being sent, so all of them must be old.
  defp settled?(copies, now) do
    old? = fn {_store, copy} -> now - copy.newest >= @settle_s end
    if agree?(copies), do: Enum.any?(copies, old?), else: Enum.all?(copies, old?)
  end

  defp conflict(copies) do
    if Enum.all?(copies, &sized?/1),
      do: "its copies differ in their files or sizes",
      else: "a destination doesn't tell its file sizes, so the copies can't be compared"
  end

  defp sized?({_store, copy}), do: Enum.all?(copy.files, & &1.bytes)

  # A size a store doesn't tell agrees with nothing.
  defp agree?([_one]), do: true

  defp agree?(copies) do
    signatures =
      Enum.map(copies, fn {_store, copy} ->
        {copy.problem, Enum.map(copy.files, &{&1.name, &1.bytes})}
      end)

    match?([_same], Enum.uniq(signatures)) and
      Enum.all?(copies, &sized?/1)
  end

  defp here?({:ok, stamps}, stamp), do: MapSet.member?(stamps, stamp)
  defp here?(:unknown, _stamp), do: true

  defp set(stamp, [{_store, copy} | _] = copies),
    do: %{stamp: stamp, copy: copy, stores: Enum.map(copies, &elem(&1, 0))}

  defp refused(stamp, copies, reason, detail) do
    %{
      stamp: stamp,
      reason: reason,
      detail: detail,
      destinations: Enum.map(copies, fn {store, _copy} -> store.label end)
    }
  end

  # `{taken, how many were left}`: the newest of each destination in turn.
  defp share(sets, max) do
    {taken, rest} =
      sets
      |> Enum.group_by(&hd(&1.stores).key)
      |> Enum.flat_map(fn {_key, sets} -> Enum.with_index(sets) end)
      |> Enum.sort_by(fn {_set, turn} -> turn end)
      |> Enum.split(max)

    {Enum.map(taken, &elem(&1, 0)), length(rest)}
  end

  ## Recording them

  # The rows and the event, or neither. Rows in stamp order, so two rescans
  # at once wait for each other rather than deadlock. A set whose write fails
  # is reported and the rest are tried without it: it must not keep every
  # later rescan from recording anything.
  defp commit(request, local, stores, judged, remaining, opts) do
    destinations = Enum.map(stores, & &1.store)

    case Repo.transaction(fn ->
           write(request, local, destinations, judged, remaining, opts)
         end) do
      {:ok, {registered, counts}} ->
        {:ok,
         %{
           scope: if(request.destinations, do: :destinations, else: :local),
           local: local,
           destinations: destinations,
           registered: registered,
           not_recorded: Enum.take(judged.refused, @max_named),
           counts: counts
         }}

      {:error, {:register_failed, set}} ->
        without(set, judged, fn judged ->
          commit(request, local, stores, judged, remaining, opts)
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp without(set, judged, again) do
    failures = Enum.count(judged.refused, &(&1.reason == :failed))

    if failures < @max_failed do
      refused = %{
        stamp: set.stamp,
        reason: :failed,
        detail: "it couldn't be written to history; the server log says why",
        destinations: Enum.map(set.stores, & &1.label)
      }

      again.(%{judged | new: List.delete(judged.new, set), refused: [refused | judged.refused]})
    else
      {:error, :register_failed}
    end
  end

  defp write(request, local, destinations, judged, remaining, opts) do
    {registered, raced} =
      judged.new
      |> Enum.sort_by(& &1.stamp)
      |> Enum.map(&register(&1, opts))
      |> Enum.split_with(&(&1 != :known))

    refused = Enum.frequencies_by(judged.refused, & &1.reason)

    counts = %{
      registered: length(registered),
      known: judged.known + length(raced),
      pending: judged.pending,
      skipped: judged.skipped,
      remaining: remaining,
      incomplete: Map.get(refused, :incomplete, 0),
      conflicting: Map.get(refused, :conflicting, 0),
      failed: Map.get(refused, :failed, 0)
    }

    case record(request, outcome(local, destinations, counts), local, destinations, counts, opts) do
      {:ok, _event} -> {Enum.reverse(registered), counts}
      _not_recorded -> Repo.rollback(:audit_failed)
    end
  end

  defp outcome(local, stores, counts) do
    if local.error || match?(%{failed: n} when n > 0, local.summary) || counts.failed > 0 ||
         Enum.any?(stores, &(&1.state == :failed)),
       do: "partial",
       else: "ok"
  end

  defp register(set, opts) do
    register =
      Keyword.get(opts, :register, &Backups.register_found_run(&1, actor: Backups.system()))

    attrs = attrs(set)

    case register.(attrs) do
      {:ok, run} ->
        if run.__metadata__[:registered?], do: found(set, attrs), else: :known

      {:error, error} ->
        # The class only: an error's message can quote what a store listed.
        Logger.warning("Couldn't record the found backup #{set.stamp}: #{kind_of(error)}")
        Repo.rollback({:register_failed, set})
    end
  end

  defp kind_of(%module{}), do: inspect(module)
  defp kind_of(_other), do: "an unknown error"

  defp found(set, attrs) do
    %{
      stamp: set.stamp,
      components: attrs.components,
      bytes: set.copy.files |> Enum.map(&(&1.bytes || 0)) |> Enum.sum(),
      destinations: Enum.map(set.stores, & &1.label)
    }
  end

  defp attrs(%{stamp: stamp, copy: copy, stores: stores}) do
    {:ok, started_at} = Artifact.parse_stamp(stamp)
    count = length(copy.files)

    %{
      stamp: stamp,
      trigger: "rescan",
      status: :succeeded,
      components: copy.files |> Enum.map(& &1.kind) |> Enum.uniq() |> Enum.sort(),
      started_at: started_at,
      finished_at: DateTime.from_unix!(copy.newest),
      log: log(copy, stores),
      artifacts: copy.files |> Enum.map(&artifact(&1, stores)) |> Artifact.group_files(),
      destinations:
        Enum.map(stores, fn store ->
          %{
            key: store.key,
            kind: store.kind,
            label: store.label,
            status: :ok,
            at: DateTime.utc_now(),
            files_ok: count,
            files_total: count
          }
        end)
    }
  end

  defp log(copy, stores) do
    [
      %{
        level: :info,
        step: "rescan",
        message:
          "Found by a rescan on #{Enum.map_join(stores, ", ", & &1.label)}; this installation " <>
            "did not record the backup. Not verified, and never deleted by retention"
      }
      | unknown_size_log(copy)
    ]
  end

  defp unknown_size_log(copy) do
    if Enum.all?(copy.files, & &1.bytes),
      do: [],
      else: [
        %{
          level: :warn,
          step: "rescan",
          message: "The destination doesn't tell the size of every file; those count as 0 bytes"
        }
      ]
  end

  defp artifact(file, stores) do
    base = %{
      kind: file.kind,
      name: file.name,
      bytes: file.bytes || 0,
      verified: false,
      destinations: Map.new(stores, &{&1.key, %{"status" => "ok"}})
    }

    if Artifact.encrypted?(base),
      do: Map.merge(base, %{encrypted?: true, key_ids: []}),
      else: base
  end

  ## The audit

  defp record(request, outcome, local, stores, counts, opts) do
    recorder = Keyword.get(opts, :record, &Recorder.record/2)
    summary = local.summary || %{}
    count = &Map.get(counts, &1, 0)

    recorder.(:backup_rescanned,
      scope: :instance,
      user: request.user,
      metadata: %{
        "outcome" => outcome,
        "destinations" => length(stores),
        "destinations_failed" => Enum.count(stores, &(&1.state == :failed)),
        "imported" => Map.get(summary, :imported, 0),
        "registered" => count.(:registered),
        "known" => count.(:known),
        "not_recorded" => count.(:incomplete) + count.(:conflicting) + count.(:failed),
        # As `second_factor_reset`: asked for on the server, by no one named.
        "via" => if(is_nil(request.user), do: "release")
      },
      request: request.security
    )
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)
end
