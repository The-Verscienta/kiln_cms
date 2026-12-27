defmodule KilnCMS.Backups.Recorder do
  @moduledoc """
  The worker's side of a `KilnCMS.Backups.Run` (#2217): an explicit accumulator
  of what a backup has done so far, and the best-effort writes that persist it.

  The worker threads one `%Recorder{}` through its steps (no process
  dictionary): `log/4` and `add_artifact/2` only change the struct, while
  `progress/1`, `finish/1` and `fail/2` write it.

  ## Best-effort, always

  A backup is the product; its history row is a record of it. Every write here
  runs inside a boundary that turns a refusal, an error or a raise into a
  warning and carries on with the last row it had, so a failed Run write — a
  revoked grant, a lost connection, the row deleted by a database restore mid-run —
  never fails a good backup, and never deletes one. With no row (`run: nil`,
  after a stamp collision or a failed start) every call is a no-op.

  ## Across the step chain (#2218)

  Each step of a chain is its own job, so the accumulator travels between them
  in `state.json` (`to_state/1`, `load/3`), which a step must write, rather than
  in the Run row, which is best-effort: a step that missed a Run write still
  hands the next step everything, and the run is closed from that. A step only
  writes a Run whose `chain_id` is its own chain's, and the UPDATE enforces it
  (`KilnCMS.Backups.Run.Changes.OwnChain`, #2538): a step that outlived its
  Cancel can't write over a resume of the same run.

  ## Off-site destinations (#2220)

  `destinations` is the Run-level summary, one entry per off-site destination
  (`KilnCMS.Backups.RunDestination`), upserted by key with
  `put_run_destination/3`. Like `artifacts`, every Run write re-sends it whole
  and it travels in `state.json`. `finish/1` and `fail/2` record the
  `offsite_status` that `offsite_outcome/1` derives from it.

  ## Live progress (#3489)

  Each Run write that lands (a progress, finish or fail write, the open, a
  skip, a re-open, a re-send's write and a refused resume's note) sends a
  `KilnCMS.Backups.Progress` message naming the run, so an open Backups page
  or Log tab re-reads it without waiting for its poll.
  """
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Progress, Redact, RunDestination}

  require Logger

  @type t :: %__MODULE__{
          run: KilnCMS.Backups.Run.t() | nil,
          chain_id: String.t() | nil,
          dir_id: String.t() | nil,
          components: [:db | :media],
          artifacts: [map()],
          log: [map()],
          destinations: [run_destination()]
        }

  @typedoc "A Run-level destination entry, as `KilnCMS.Backups.RunDestination` takes it."
  @type run_destination :: %{
          required(:key) => String.t(),
          optional(:kind) => String.t() | nil,
          optional(:label) => String.t() | nil,
          optional(:status) => :pending | :ok | :failed | :skipped,
          optional(:error) => String.t() | nil,
          optional(:at) => DateTime.t() | nil,
          optional(:files_ok) => non_neg_integer(),
          optional(:files_total) => non_neg_integer(),
          optional(:pruned) => non_neg_integer(),
          optional(:permanent) => boolean() | nil
        }

  @type offsite_outcome :: :none | :complete | :partial | :failed | :unknown

  @artifact_fields [
    :kind,
    :name,
    :bytes,
    :sha256,
    :verified,
    :parts,
    :encrypted?,
    :key_ids,
    :destinations
  ]

  @destination_fields [
    :key,
    :kind,
    :label,
    :status,
    :error,
    :at,
    :files_ok,
    :files_total,
    :pruned,
    :permanent
  ]
  @destination_statuses RunDestination.statuses()

  defstruct run: nil,
            chain_id: nil,
            dir_id: nil,
            components: [],
            artifacts: [],
            log: [],
            destinations: []

  @doc """
  Open the run for an attempt. On a stamp collision or any write error the
  attempt proceeds without a row.

  With a `chain_id`, a run this chain already opened under `stamp` (the start
  step retried) is taken up again instead of colliding with itself. `extra`
  may carry `scheduled_components` and `schedule_ids` (#2219), and `dir_id`,
  the directory the run's files go to (#2539), which `progress/1` records
  again, so a start retried on another node rebinds it, and `destinations`,
  the Run-level off-site entries the start settled (#2220).
  """
  @spec open(
          String.t(),
          String.t(),
          DateTime.t(),
          [:db | :media],
          integer() | nil,
          String.t() | nil,
          map()
        ) ::
          t()
  def open(stamp, trigger, started_at, components, job_id, chain_id \\ nil, extra \\ %{}) do
    destinations = Enum.map(Map.get(extra, :destinations, []), &destination_entry/1)

    attrs =
      Map.merge(Map.take(extra, [:scheduled_components, :schedule_ids, :dir_id]), %{
        stamp: stamp,
        trigger: trigger,
        components: components,
        started_at: started_at,
        oban_job_id: job_id,
        chain_id: chain_id,
        destinations: destinations
      })

    rec = %__MODULE__{
      components: components,
      chain_id: chain_id,
      dir_id: extra[:dir_id],
      destinations: destinations
    }

    case own_run(stamp, chain_id) do
      %{} = run -> %{rec | run: run}
      nil -> start_run(rec, attrs)
    end
  end

  defp start_run(rec, attrs) do
    case safely("open", fn -> Backups.start_run(attrs, actor: Backups.system()) end) do
      {:ok, run} -> %{rec | run: announced(run)}
      _ -> rec
    end
  end

  @doc """
  The recorder a later step of `chain_id` works with: the accumulator `saved`
  in `state.json` (`to_state/1`), writing to the run of `stamp` only if that
  run belongs to this chain. Never fails; with no such run the writes are
  no-ops.
  """
  @spec load(String.t(), String.t(), map() | nil) :: t()
  def load(stamp, chain_id, saved) do
    saved
    |> from_state()
    |> Map.merge(%{chain_id: chain_id, run: own_run(stamp, chain_id)})
  end

  @doc """
  A recorder seeded from the run row of `stamp` itself, for a chain whose
  `state.json` is gone: closing the run from it keeps what the row already
  holds rather than overwriting it with nothing.
  """
  @spec from_run(String.t() | nil, String.t()) :: t()
  def from_run(nil, chain_id), do: %__MODULE__{chain_id: chain_id}

  def from_run(stamp, chain_id), do: seeded(own_run(stamp, chain_id), chain_id)

  @doc """
  As `from_run/2`, but a read that fails is `{:error, reason}` rather than a
  recorder with no run: for a caller that must tell "no run of this chain"
  from "couldn't tell" (`KilnCMS.Backups.Steps`, a finish interrupted after
  it closed the run, #2419).
  """
  @spec fetch_run(String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def fetch_run(stamp, chain_id) do
    case Backups.get_run_by_stamp(stamp, actor: Backups.system(), authorize_with: :error) do
      {:ok, %{chain_id: ^chain_id} = run} -> {:ok, seeded(run, chain_id)}
      {:ok, _none_or_another_chains} -> {:ok, seeded(nil, chain_id)}
      {:error, _} = error -> error
    end
  end

  defp seeded(nil, chain_id), do: %__MODULE__{chain_id: chain_id}

  defp seeded(run, chain_id) do
    %__MODULE__{
      run: run,
      chain_id: chain_id,
      components: run.components,
      artifacts: artifact_attrs(run),
      log: Enum.map(run.log, &Map.take(&1, [:at, :level, :step, :message])),
      destinations: Enum.map(run.destinations, &stored_destination/1)
    }
  end

  defp artifact_attrs(run), do: Enum.map(run.artifacts, &Map.take(&1, @artifact_fields))

  # A loaded entry back into the accumulator's shape. A status this release
  # doesn't know (`UnknownAtom`) is written back as `pending`: input refuses
  # the struct, and nothing here may claim the destination was reached.
  defp stored_destination(%RunDestination{} = entry) do
    entry
    |> Map.take(@destination_fields)
    |> Map.update!(:status, &known_status/1)
  end

  defp known_status(status) when status in @destination_statuses, do: status
  defp known_status(_unknown), do: :pending

  defp own_run(_stamp, nil), do: nil

  defp own_run(stamp, chain_id) do
    case safely("load", fn -> Backups.get_run_by_stamp(stamp, actor: Backups.system()) end) do
      {:ok, %{chain_id: ^chain_id} = run} -> run
      _ -> nil
    end
  end

  @doc "The accumulator as JSON-safe data for `state.json`; `load/3` reads it back."
  @spec to_state(t()) :: map()
  def to_state(%__MODULE__{} = rec) do
    %{
      "components" => Enum.map(rec.components, &Atom.to_string/1),
      "artifacts" => rec.artifacts,
      "log" =>
        Enum.map(rec.log, fn entry ->
          %{
            "at" => entry.at,
            "level" => to_string(entry.level),
            "step" => entry.step,
            "message" => entry.message
          }
        end),
      "destinations" =>
        Enum.map(rec.destinations, fn entry ->
          for {key, value} <- entry, into: %{} do
            {Atom.to_string(key), if(key == :status, do: Atom.to_string(value), else: value)}
          end
        end)
    }
  end

  @artifact_keys ~w(kind name bytes sha256 verified parts encrypted? key_ids destinations part parts_total oversize)
  @levels ~w(info warn error)

  defp from_state(%{} = saved) do
    %__MODULE__{
      components:
        for(
          c <- List.wrap(saved["components"]),
          c in ["db", "media"],
          do: String.to_existing_atom(c)
        ),
      artifacts: for(a <- List.wrap(saved["artifacts"]), is_map(a), do: decode_artifact(a)),
      log: for(e <- List.wrap(saved["log"]), is_map(e), do: decode_entry(e)),
      destinations:
        for(
          d <- List.wrap(saved["destinations"]),
          is_map(d),
          is_binary(d["key"]),
          do: decode_destination(d)
        )
    }
  end

  defp from_state(_none), do: %__MODULE__{}

  defp decode_artifact(map) do
    for {key, value} <- map, key = to_string(key), key in @artifact_keys, into: %{} do
      case key do
        "kind" -> {:kind, if(value in ["db", :db], do: :db, else: :media)}
        key -> {String.to_existing_atom(key), value}
      end
    end
  end

  @destination_keys Enum.map(@destination_fields, &Atom.to_string/1)
  @destination_status_names Enum.map(@destination_statuses, &Atom.to_string/1)

  # Only the known fields; a status this release doesn't know reads as
  # `pending`, never as reached.
  defp decode_destination(map) do
    for {key, value} <- map, key in @destination_keys, into: %{} do
      case key do
        "status" ->
          {:status,
           if(value in @destination_status_names,
             do: String.to_existing_atom(value),
             else: :pending
           )}

        "at" ->
          {:at, decode_time(value, nil)}

        key ->
          {String.to_existing_atom(key), value}
      end
    end
  end

  defp decode_entry(entry) do
    at = decode_time(entry["at"], DateTime.utc_now())

    level = if entry["level"] in @levels, do: String.to_existing_atom(entry["level"]), else: :info
    %{at: at, level: level, step: to_string(entry["step"]), message: to_string(entry["message"])}
  end

  defp decode_time(%DateTime{} = at, _default), do: at

  defp decode_time(text, default) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _} -> at
      _ -> default
    end
  end

  defp decode_time(_other, default), do: default

  @doc """
  Re-open the run for `stamp` as `running` (#2218), through its `:resume` action:
  a failed (or stale-running) in-app run goes back to work with its old outcome
  cleared, and the accumulator starts from the run's existing log so the history
  keeps the first attempt's lines and gains the resume.

  `dir_id` is the directory the resume read `state.json` from (#2539): the
  run is rebound to it, which also back-fills a run from before #2539.

  The run's off-site outcome is cleared with it (#2220): the resume's start
  settles the destinations again.

  Unlike every other call here this one reports `{:error, reason}`: the caller
  must refuse the resume when the run can't be re-opened (it is no longer
  failed, the grant is revoked, the row is gone), not carry on without a row.
  """
  @spec reopen(String.t(), String.t() | nil, String.t() | nil) :: {:ok, t()} | {:error, term()}
  def reopen(stamp, chain_id \\ nil, dir_id \\ nil) do
    result =
      safely("reopen", fn ->
        with {:ok, %{} = run} <- Backups.get_run_by_stamp(stamp, actor: Backups.system()) do
          Backups.resume_run(run, resume_params(chain_id, dir_id), actor: Backups.system())
        end
      end)

    reopened_result(result, chain_id)
  end

  @doc """
  `reopen/3` with the run the caller already loaded, not read again (#2816):
  the `:resume` action's UPDATE is pinned to that struct's `updated_at`, so
  anything that wrote the row since (a resume canceled before it started,
  `Run :cancel_resume`) refuses it with `{:error, :not_resumable}`.
  """
  @spec reopen_run(Backups.Run.t(), String.t() | nil, String.t() | nil) ::
          {:ok, t()} | {:error, :not_resumable}
  def reopen_run(%Backups.Run{} = run, chain_id, dir_id) do
    "reopen"
    |> safely(fn ->
      Backups.resume_run(run, resume_params(chain_id, dir_id), actor: Backups.system())
    end)
    |> reopened_result(chain_id)
  end

  defp reopened_result({:ok, %{} = run}, chain_id),
    do: {:ok, resumed(announced(run), chain_id)}

  defp reopened_result(_result, _chain_id), do: {:error, :not_resumable}

  # A nil `dir_id` keeps the run's own: it is not evidence of anything.
  defp resume_params(chain_id, nil), do: %{chain_id: chain_id}
  defp resume_params(chain_id, dir_id), do: %{chain_id: chain_id, dir_id: dir_id}

  @doc """
  The accumulator for a run that chain `chain_id` already re-opened
  (`reopen/3`): a resume's start step retried after the re-open committed but
  before its `state.json` landed. `{:error, :not_resumable}` unless the run is
  `running` under `chain_id`.
  """
  @spec reopened(String.t(), String.t()) :: {:ok, t()} | {:error, :not_resumable}
  def reopened(stamp, chain_id) do
    case own_run(stamp, chain_id) do
      %{status: :running} = run -> {:ok, resumed(run, chain_id)}
      _ -> {:error, :not_resumable}
    end
  end

  defp resumed(run, chain_id) do
    %__MODULE__{
      run: run,
      chain_id: chain_id,
      dir_id: run.dir_id,
      components: run.components,
      artifacts: [],
      log: Enum.map(run.log, &Map.take(&1, [:at, :level, :step, :message])),
      destinations: []
    }
  end

  @doc """
  Say on the run of `stamp` that a resume of it was refused (#2539), through
  its `:note_resume_refused` action: for a resume that never re-opened the run
  (its files aren't on the node that picked it up, it gave up waiting for a
  node that has them). The run keeps its status, so it stays resumable; a
  stale `running` one is failed. Best-effort: a run that is live, imported,
  succeeded or gone is left alone, with a warning.
  """
  @spec resume_refused(String.t(), String.t()) :: :ok
  def resume_refused(stamp, message) do
    "resume refused"
    |> safely(fn ->
      with {:ok, %{} = run} <- Backups.get_run_by_stamp(stamp, actor: Backups.system()) do
        Backups.note_run_resume_refused(run, message, actor: Backups.system())
      end
    end)
    |> announce()
  end

  @doc """
  Record a refused attempt (no `pg_dump`, backups disabled) as a `skipped` run.
  The manifest is not touched by the caller. `extra` as `open/7`.
  """
  @spec skip(String.t(), String.t(), DateTime.t(), [:db | :media], String.t(), map()) :: :ok
  def skip(stamp, trigger, started_at, components, reason, extra \\ %{}) do
    attrs =
      Map.merge(Map.take(extra, [:scheduled_components, :schedule_ids]), %{
        stamp: stamp,
        trigger: trigger,
        components: components,
        started_at: started_at,
        error: reason
      })

    "skip"
    |> safely(fn -> Backups.skip_run(attrs, actor: Backups.system()) end)
    |> announce()
  end

  @doc "Append a log line. Redaction and the length bound happen when it is written."
  @spec log(t(), :info | :warn | :error, String.t(), term()) :: t()
  def log(%__MODULE__{} = rec, level, step, message) do
    entry = %{at: DateTime.utc_now(), level: level, step: step, message: to_string(message)}
    %{rec | log: rec.log ++ [entry]}
  end

  @doc "Add a landed artifact, given as the worker's `%{kind, path, bytes, verified}` map."
  @spec add_artifact(t(), map()) :: t()
  def add_artifact(%__MODULE__{} = rec, artifact) do
    case Artifact.from_manifest(artifact) do
      # A retried step adds the same artifact again (#2419): replace it.
      {:ok, attrs} ->
        %{rec | artifacts: Enum.reject(rec.artifacts, &(&1.name == attrs.name)) ++ [attrs]}

      :error ->
        rec
    end
  end

  @doc """
  Set the status of one destination (`"rclone:<remote>"`) for the file called
  `name`. `error` is redacted and capped here.

  `name` is a single-file artifact's name, or the name of one PART of a media
  set (the artifact itself is the logical `kiln-media-<stamp>`; see
  `Artifact.files/1`). A part's result lands on the part, and the artifact's own
  destination is re-derived from all its parts, as `Artifact.group_files/1`
  does: `ok` only when every part reached the destination, else the first part
  that did not (a part not attempted yet leaves it `pending`).

  `at` is recorded with the outcome: for a file that was sent, when its own
  copy began. A re-send's write compares it with retention's marks
  (`KilnCMS.Backups.Run.Changes.MergeResend`, #3448), so a time later than
  the copy would undo a mark made after it.
  """
  @spec put_destination(t(), String.t(), String.t(), :ok | {:error, term()}, DateTime.t()) :: t()
  def put_destination(%__MODULE__{} = rec, name, key, result, at \\ DateTime.utc_now()) do
    entry =
      case result do
        :ok ->
          %{"status" => "ok", "at" => iso(at)}

        {:error, error} ->
          %{"status" => "failed", "at" => iso(at), "error" => Redact.text(error, [], 500)}
      end

    artifacts =
      for attrs <- rec.artifacts do
        cond do
          attrs.name == name ->
            %{attrs | destinations: Map.put(attrs.destinations, key, entry)}

          Map.get(attrs, :parts, []) != [] and name in Artifact.files(attrs) ->
            put_part_destination(attrs, name, key, entry)

          true ->
            attrs
        end
      end

    %{rec | artifacts: artifacts}
  end

  @doc "Whether the file called `name` (as `put_destination/5`) is recorded `ok` at `key`."
  @spec reached?(t(), String.t(), String.t()) :: boolean()
  def reached?(%__MODULE__{} = rec, name, key) do
    Enum.any?(rec.artifacts, fn attrs ->
      holds? = &(get_in(&1, [key, "status"]) == "ok")

      if attrs.name == name,
        do: holds?.(attrs.destinations),
        else:
          Enum.any?(
            Map.get(attrs, :parts, []),
            &(&1["name"] == name and holds?.(&1["destinations"] || %{}))
          )
    end)
  end

  defp put_part_destination(attrs, name, key, entry) do
    parts =
      Enum.map(attrs.parts, fn part ->
        if part["name"] == name,
          do: Map.update(part, "destinations", %{key => entry}, &Map.put(&1, key, entry)),
          else: part
      end)

    %{
      attrs
      | parts: parts,
        destinations: Map.put(attrs.destinations, key, aggregate(parts, key))
    }
  end

  defp aggregate(parts, key) do
    entries = for part <- parts, entry = get_in(part, ["destinations", key]), do: entry

    cond do
      failing = Enum.find(entries, &(&1["status"] != "ok")) -> failing
      length(entries) == length(parts) -> List.last(entries)
      true -> %{"status" => "pending"}
    end
  end

  @doc """
  Upsert the Run-level entry for the off-site destination `key` (#2220):
  `attrs` (any of `kind`, `label`, `status`, `error`, `at`, `files_ok`,
  `files_total`, `pruned`, `permanent`) are merged into the entry with that key, or a new
  entry is appended (status `pending` unless given). A status given without
  `at` is stamped now. `error` and `label` are redacted and capped here, and
  again when written.
  """
  @spec put_run_destination(t(), String.t(), map() | keyword()) :: t()
  def put_run_destination(%__MODULE__{} = rec, key, attrs) when is_binary(key) do
    attrs = attrs |> Map.new() |> Map.take(@destination_fields -- [:key])

    attrs =
      if Map.has_key?(attrs, :status) and not Map.has_key?(attrs, :at),
        do: Map.put(attrs, :at, DateTime.utc_now()),
        else: attrs

    destinations =
      if Enum.any?(rec.destinations, &(&1.key == key)),
        do: Enum.map(rec.destinations, &merge_destination(&1, key, attrs)),
        else: rec.destinations ++ [destination_entry(Map.put(attrs, :key, key))]

    %{rec | destinations: destinations}
  end

  defp merge_destination(%{key: key} = entry, key, attrs),
    do: destination_entry(Map.merge(entry, attrs))

  defp merge_destination(entry, _key, _attrs), do: entry

  # An entry in the accumulator's shape: the known fields, the defaults the
  # embedded resource would give, and `error`/`label` scrubbed.
  defp destination_entry(%{} = attrs) do
    %{key: to_string(attrs[:key]), status: :pending, files_ok: 0, files_total: 0, pruned: 0}
    |> Map.merge(Map.take(attrs, @destination_fields -- [:key]))
    |> scrub(:error, 500)
    |> scrub(:label, 200)
  end

  defp scrub(entry, field, max) do
    case Map.get(entry, field) do
      text when is_binary(text) -> Map.put(entry, field, Redact.text(text, [], max))
      _none -> entry
    end
  end

  @doc """
  What a run's off-site destinations add up to (#2220), from its Run-level
  entries (maps or `KilnCMS.Backups.RunDestination`s):

    * `:none` - no destination (entries marked `skipped` don't count);
    * `:complete` - every destination is `ok`;
    * `:failed` - no destination is `ok` and every one that could be read
      `failed`, or the only entry is the `RunDestination.unreadable_key/0`
      one (the stored destinations couldn't be read and there was no
      `BACKUP_RCLONE_REMOTE`: nothing was copied off-site, #2951);
    * `:unknown` - every destination is still `pending`: nothing was
      settled. A running backup's off-site step hasn't reached them yet; a
      finished run like that was closed by a release from before #2220,
      whose off-site step and finish don't record destinations (critic
      change 12), so it must not read as "still sending". Never written as
      a Run's `offsite_status`: `finish/1` and `fail/2` leave it nil;
    * `:partial` - anything else: some `ok` and some not, a destination still
      `pending` (or in a status this release doesn't know) beside a settled
      one, or the `RunDestination.unreadable_key/0` entry beside a
      destination that was reached, which never counts as complete: the
      destinations it stands for may not have been sent to.
  """
  @spec offsite_outcome([run_destination() | RunDestination.t()]) :: offsite_outcome()
  def offsite_outcome(destinations) when is_list(destinations) do
    unreadable = RunDestination.unreadable_key()
    counted = Enum.reject(destinations, &(&1.status == :skipped))
    {fenced, real} = Enum.split_with(counted, &(&1.key == unreadable))
    statuses = Enum.map(real, & &1.status)

    cond do
      counted == [] -> :none
      real == [] -> :failed
      fenced == [] and Enum.all?(statuses, &(&1 == :pending)) -> :unknown
      fenced == [] and Enum.all?(statuses, &(&1 == :ok)) -> :complete
      Enum.all?(statuses, &(&1 == :failed)) -> :failed
      true -> :partial
    end
  end

  @doc """
  Whether the only destination entry that counts (skipped ones left out) is
  the `RunDestination.unreadable_key/0` one (#2951): the stored destinations
  couldn't be read and there was no `BACKUP_RCLONE_REMOTE`, so nothing was
  sent anywhere.
  """
  @spec unreadable_only?([run_destination() | RunDestination.t()]) :: boolean()
  def unreadable_only?(destinations) when is_list(destinations) do
    unreadable = RunDestination.unreadable_key()

    case Enum.reject(destinations, &(&1.status == :skipped)) do
      [_ | _] = counted -> Enum.all?(counted, &(&1.key == unreadable))
      [] -> false
    end
  end

  @doc """
  Mark the artifact holding the file called `name` as not verified (#2218): a
  file whose off-site copy was refused because it changed on disk after the
  backup verified it. `name` is a single-file artifact's name or one part of a
  media set, which marks the whole set (a set is verified only if every part
  is). Unknown names change nothing.
  """
  @spec put_unverified(t(), String.t()) :: t()
  def put_unverified(%__MODULE__{} = rec, name) do
    artifacts =
      for attrs <- rec.artifacts do
        if attrs.name == name or name in Artifact.files(attrs),
          do: %{attrs | verified: false},
          else: attrs
      end

    %{rec | artifacts: artifacts}
  end

  @doc "Persist what has happened so far."
  @spec progress(t()) :: t()
  def progress(%__MODULE__{run: nil} = rec), do: rec

  def progress(%__MODULE__{dir_id: nil} = rec),
    do: write(rec, "progress", &Backups.record_run_progress/3)

  def progress(%__MODULE__{} = rec),
    do: write(rec, "progress", &Backups.record_run_progress/3, %{dir_id: rec.dir_id})

  @doc """
  The recorder a re-send (#2949) works with, seeded from `run` as its
  `:begin_resend` returned it (already on the re-send's chain).
  """
  @spec from_begun(KilnCMS.Backups.Run.t()) :: t()
  def from_begun(%KilnCMS.Backups.Run{chain_id: chain_id} = run), do: seeded(run, chain_id)

  @doc """
  Persist what a re-send (#2949) has done so far, through the run's
  `:record_resend` action: the artifacts' per-file outcomes, the log, the
  destination entries and the `offsite_status` they now add up to
  (`offsite_outcome/1`; the stored one is kept while that is `:unknown`).
  Never the status: the run stays `succeeded`.
  """
  @spec resend_progress(t()) :: t()
  def resend_progress(%__MODULE__{} = rec) do
    case resend_written(rec) do
      {:ok, rec} -> rec
      {:error, rec} -> rec
    end
  end

  @doc """
  `resend_progress/1`, saying whether the write landed: `{:ok, rec}` with the
  run as written, or `{:error, rec}` (no run, or the write was refused or
  failed, with a warning). For a re-send's last write, whose
  `manifest.json` follows only a Run write that landed (#2949).

  The action merges the artifacts into the row's (#3448), and `rec` carries
  on with the merged ones. `state.json` is written before the Run, so it may
  lack a mark retention made meanwhile; the next write merges again.
  """
  @spec resend_written(t()) :: {:ok, t()} | {:error, t()}
  def resend_written(%__MODULE__{run: nil} = rec), do: {:error, rec}

  def resend_written(%__MODULE__{} = rec) do
    params = %{artifacts: rec.artifacts, log: rec.log, destinations: rec.destinations}

    params =
      case offsite_outcome(rec.destinations) do
        :unknown -> params
        settled -> Map.put(params, :offsite_status, settled)
      end

    case safely("resend", fn ->
           Backups.record_run_resend(rec.run, params, actor: Backups.system())
         end) do
      {:ok, run} -> {:ok, %{rec | run: announced(run), artifacts: artifact_attrs(run)}}
      _ -> {:error, rec}
    end
  end

  @doc """
  Drop the Run-level entry `key` (#2949): the `"unreadable"` entry a re-send
  replaces with the stored destinations it stood for (owner decision O3).
  """
  @spec drop_run_destination(t(), String.t()) :: t()
  def drop_run_destination(%__MODULE__{} = rec, key) when is_binary(key),
    do: %{rec | destinations: Enum.reject(rec.destinations, &(&1.key == key))}

  @doc """
  Close the run as succeeded, with the `offsite_status` its destinations add
  up to (`offsite_outcome/1`; nil while it is `:unknown`).
  """
  @spec finish(t()) :: t()
  def finish(%__MODULE__{run: nil} = rec), do: rec

  def finish(%__MODULE__{} = rec) do
    offsite =
      case offsite_outcome(rec.destinations) do
        :unknown -> nil
        settled -> settled
      end

    write(rec, "finish", &Backups.finish_run/3, %{offsite_status: offsite})
  end

  @doc """
  Close the run as failed. `error` is redacted and capped when written.

  `offsite_status` is recorded only when it is settled: `:failed` when every
  destination failed, `:none` when there is none. A run that failed before
  its destinations were all tried leaves it nil: there is nothing to say
  about an off-site copy that never ran to the end. Nor does a run whose
  only entry is the `RunDestination.unreadable_key/0` one (#2951): that
  entry is recorded at the start, before anything was tried.
  """
  @spec fail(t(), String.t()) :: t()
  def fail(%__MODULE__{run: nil} = rec, _error), do: rec

  def fail(%__MODULE__{} = rec, error) do
    offsite =
      case {unreadable_only?(rec.destinations), offsite_outcome(rec.destinations)} do
        {false, settled} when settled in [:failed, :none] -> settled
        _unsettled -> nil
      end

    write(rec, "fail", &Backups.fail_run/3, %{error: error, offsite_status: offsite})
  end

  @doc """
  Add to a run already failed as interrupted (#3078) what this accumulator
  holds (components, artifacts, log, destinations), through the run's
  `:record_interrupted` action: only a `failed` run of this chain whose
  `updated_at` is still `failed_at`, the fail's own write. Never the status
  or the error. `{:ok, rec}`, or `{:stale, rec}` when the write didn't land
  (no run, written since, or refused, which is logged).
  """
  @spec record_interrupted(t(), DateTime.t()) :: {:ok, t()} | {:stale, t()}
  def record_interrupted(%__MODULE__{run: nil} = rec, _failed_at), do: {:stale, rec}

  def record_interrupted(%__MODULE__{run: %{updated_at: at}} = rec, failed_at) do
    if DateTime.compare(at, failed_at) == :eq do
      written =
        write(rec, "record_interrupted", &Backups.record_run_interrupted/3, %{
          failed_at: failed_at
        })

      if written.run == rec.run, do: {:stale, written}, else: {:ok, written}
    else
      {:stale, rec}
    end
  end

  @doc """
  `fail/2`, saying whether this write failed the run: `{:ok, rec}` with the
  run as written, or `{:stale, rec}` (no run, not running, not this chain's,
  or the write failed, with a warning).
  """
  @spec fail_written(t(), String.t()) :: {:ok, t()} | {:stale, t()}
  def fail_written(%__MODULE__{run: nil} = rec, _error), do: {:stale, rec}

  def fail_written(%__MODULE__{} = rec, error) do
    failed = fail(rec, error)

    if failed.run != rec.run and failed.run.status == :failed,
      do: {:ok, failed},
      else: {:stale, failed}
  end

  @doc """
  Mark `key` as `pruned` on the artifacts of OTHER runs whose files a
  retention pass just deleted there (`names` are file names): `"local"` for
  this host's backup directory (the default), or a destination's key for
  retention on that destination (#2220). Best-effort per run, through the
  run's `:mark_pruned` action, which marks the row as it locks it (#2846).

  A media set's parts are one artifact: each deleted part is marked, and the
  artifact itself once none of its files is left to mark. Names that are not
  artifacts (a checksum sidecar) are ignored.
  """
  @spec mark_pruned([String.t()], String.t()) :: :ok
  def mark_pruned(names, key \\ "local") when is_binary(key) do
    at = now()

    names
    |> Enum.group_by(fn name ->
      with {:ok, %{stamp: stamp}} <- Artifact.parse_file(name), do: stamp
    end)
    |> Enum.each(fn
      {stamp, stamp_names} when is_binary(stamp) -> mark_run_pruned(stamp, stamp_names, key, at)
      _unparsed -> :ok
    end)
  end

  # The artifacts are computed from the row as locked (`Run.Changes.MarkFiles`),
  # so the run read here only has to name it: a struct gone stale since loses
  # nothing another writer recorded meanwhile.
  defp mark_run_pruned(stamp, names, key, at) do
    safely("prune", fn ->
      with {:ok, %{} = run} <- Backups.get_run_by_stamp(stamp, actor: Backups.system()) do
        Backups.mark_run_pruned(run, %{names: names, key: key, at: at}, actor: Backups.system())
      end
    end)

    :ok
  end

  defp write(rec, label, fun, extra \\ %{}) do
    params =
      Map.merge(
        %{
          components: rec.components,
          artifacts: rec.artifacts,
          log: rec.log,
          destinations: rec.destinations
        },
        extra
      )

    case safely(label, fn -> fun.(rec.run, params, actor: Backups.system()) end) do
      {:ok, run} -> %{rec | run: announced(run)}
      _ -> rec
    end
  end

  # A Run write that landed tells an open Backups page or Log tab to re-read
  # (#3489): its chain, stamp and id only (`Progress.run/1`), after the
  # commit. Run writes happen outside the lock transaction, so this is
  # normally at once.
  defp announced(%Backups.Run{} = run) do
    Progress.after_commit(Progress.run(run))
    run
  end

  defp announced(other), do: other

  defp announce({:ok, %Backups.Run{} = run}) do
    announced(run)
    :ok
  end

  defp announce(_not_written), do: :ok

  # The boundary: a write that is refused, errors or raises is a warning, and
  # the caller carries on. Returns the write's result, or `{:error, _}`.
  defp safely(label, fun) do
    case fun.() do
      {:error, error} = result ->
        warn(label, error)
        result

      result ->
        result
    end
  rescue
    error ->
      warn(label, error)
      {:error, error}
  catch
    kind, reason ->
      warn(label, {kind, reason})
      {:error, {kind, reason}}
  end

  defp warn(label, error) do
    detail = error |> inspect(limit: 5, printable_limit: 300) |> Redact.text([], 300)

    Logger.warning(
      "Backup run record (#{label}) not written — the backup itself is unaffected: #{detail}"
    )
  end

  defp now, do: iso(DateTime.utc_now())
  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
