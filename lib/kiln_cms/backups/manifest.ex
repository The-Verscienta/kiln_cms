defmodule KilnCMS.Backups.Manifest do
  @moduledoc """
  The one file that says what the last backup was (#484).

  A JSON document at `<BACKUP_DIR>/manifest.json`, written by **both** backup
  paths — `scripts/backup.sh` and `KilnCMS.Backups.Worker` — and read by the
  console. It exists because the console has to be able to report on a backup
  it did not run: the canonical path is still cron calling the shell script,
  and a status panel that only knew about app-triggered backups would show
  "never" on exactly the deployments that are backing up correctly.

  Deriving the same facts by scanning the directory was the alternative, and
  it can't answer the question that matters. A `.dump` on disk proves a file
  exists, not that `pg_restore --list` accepted it — and an unverified dump is
  the one thing a backup system must never count. Verification is a fact only
  the writer knows, so the writer records it.

  ## Shape

  ```json
  {
    "version": 1,
    "started_at": "2026-08-05T03:17:00Z",
    "finished_at": "2026-08-05T03:18:42Z",
    "trigger": "cron",
    "ok": true,
    "artifacts": [
      {"kind": "db", "path": "db/kiln-db-20260805-031700.dump",
       "bytes": 48317216, "verified": true}
    ],
    "offsite": "r2:kiln-backups",
    "keep_days": 14,
    "error": null
  }
  ```

  Paths are **relative to the backup directory**, so a manifest stays true
  when the directory is moved or read from a different mount.

  ## Checksums and parts (#2218)

  An entry may also carry `"sha256"` (hex of that file's bytes), and a media
  entry written in parts carries `"part"` (1-based) and `"parts_total"`. Each
  part is its own flat entry, in part order:

  ```json
  {"kind": "media", "path": "media/kiln-media-20260805-031700.part01.tar.gz",
   "bytes": 419430400, "verified": true, "sha256": "3b1f…",
   "part": 1, "parts_total": 2}
  ```

  ## Encryption (#3824)

  An entry for an [age](https://age-encryption.org/v1)-encrypted file (ADR
  0112; its path ends `.age`, `KilnCMS.Backups.Artifact.encrypted_name/1`)
  carries `"encrypted": true` and `"key_ids"`, the recipients' key ids
  (`KilnCMS.Backups.Crypt.key_id/1`, full `sha256:<hex>`, sorted). Its
  `"sha256"` and `"bytes"` are the ciphertext's. A plaintext entry carries
  neither key. A reader takes a `.age` path as encrypted whether or not the
  entry says so. No writer sets them yet.

  ```json
  {"kind": "db", "path": "db/kiln-db-20260805-031700.dump.age",
   "bytes": 48317390, "verified": true, "sha256": "9ac0…",
   "encrypted": true, "key_ids": ["sha256:5b0e…"]}
  ```

  ## Components (#2219)

  A backup may cover only the database or only the media. Kiln writes what it
  covered as `"components"` (`["db"]`, `["media"]` or `["db", "media"]`); a
  manifest without the key (`scripts/backup.sh`, or Kiln before #2219) covers
  the kinds of its artifacts (`components/1`).

  ## Destinations (#2220)

  An in-app backup that had off-site destinations lists them as
  `"destinations"`, one `{"key", "label", "status"}` object each, in the
  order they were sent to: `key` as in a Run's artifact `destinations` map
  (`"rclone:<redacted remote>"`, `"dest:<uuid>"`), `label` redacted, and
  `status` `"ok"` or `"failed"` (a status this release doesn't know reads as
  it is written). `"offsite"` keeps its meaning: the `BACKUP_RCLONE_REMOTE`
  remote, and only when that destination was reached. `scripts/backup.sh`
  never writes the key, and a backup without destinations omits it.

  ## Database (#2228)

  The pre-migrate backup records which database it dumped as `"database"`:
  `{"name", "postmaster_start", "system_identifier"}`, the name, the server's
  start time (seconds since the epoch, as text) and, when the role may read
  it, the cluster's system identifier (`null` otherwise). A boot reuses a
  recent dump only when this matches the database it is about to migrate.
  Other writers omit the key.

  ## Stamp

  The run's stamp (`"20260805-031700"`, the name its files and its Run carry)
  is written as `"stamp"`. It is not derivable from `started_at`: Kiln takes
  the stamp when the chain is leased and stamps the start a moment later, and
  steps the stamp past one already in use, so the two can name different
  seconds. A reader keys a run by `"stamp"` when it is there and by
  `started_at` otherwise (a manifest written before the key existed). A stamp
  that is not a real instant reads as absent.

  The keys are additive and the version stays 1: a manifest without them reads
  exactly as before (the keys are absent from the parsed entry, not `nil`), and
  a reader that doesn't know them ignores them. `total_bytes/1` and
  `verified?/1` count every part.

  ## Reading is total

  `read/1` never raises. A missing file, a truncated write, a manifest from a
  future version, a hand-edited one — all return `nil` or a struct with the
  fields that parsed. The console's job is to say "no backup has ever run
  here", and it can't do that if reading throws.
  """

  @type artifact :: %{
          required(:kind) => String.t(),
          required(:path) => String.t(),
          required(:bytes) => non_neg_integer(),
          required(:verified) => boolean(),
          optional(:sha256) => String.t(),
          optional(:part) => pos_integer(),
          optional(:parts_total) => pos_integer(),
          optional(:encrypted) => true,
          optional(:key_ids) => [String.t()]
        }

  @type destination :: %{key: String.t(), label: String.t() | nil, status: String.t()}

  @type t :: %__MODULE__{
          version: pos_integer(),
          stamp: String.t() | nil,
          started_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil,
          trigger: String.t(),
          ok: boolean(),
          components: [String.t()] | nil,
          artifacts: [artifact()],
          offsite: String.t() | nil,
          destinations: [destination()] | nil,
          keep_days: pos_integer() | nil,
          database: database() | nil,
          error: String.t() | nil
        }

  @type database :: %{
          required(String.t()) => String.t() | nil
        }

  defstruct version: 1,
            stamp: nil,
            started_at: nil,
            finished_at: nil,
            trigger: "unknown",
            ok: false,
            components: nil,
            artifacts: [],
            offsite: nil,
            destinations: nil,
            keep_days: nil,
            database: nil,
            error: nil

  @filename "manifest.json"

  @doc "The manifest's path inside a backup directory."
  @spec path(Path.t()) :: Path.t()
  def path(dir), do: Path.join(dir, @filename)

  @doc """
  Read the manifest from `dir`, or `nil` when there isn't a usable one.

  Total by design — see the moduledoc.
  """
  # `dir` comes from application config, never from a request — the traversal
  # warning is the same false positive as elsewhere in this codebase.
  # sobelow_skip ["Traversal.FileModule"]
  @spec read(Path.t()) :: t() | nil
  def read(dir) when is_binary(dir) do
    with {:ok, contents} <- File.read(path(dir)),
         {:ok, %{} = decoded} <- Jason.decode(contents) do
      from_map(decoded)
    else
      _ -> nil
    end
  end

  def read(_dir), do: nil

  @doc """
  Write `manifest` into `dir`, atomically.

  Written to a temp name and renamed, for the same reason `backup.sh` renames
  its dumps: a reader that catches a half-written manifest would report a
  backup that didn't happen, and `rename` within a directory is atomic on
  every filesystem this runs on.

  Best-effort — a failed manifest write must never fail the backup it
  describes. Losing the record of a good backup is bad; deleting a good backup
  because its record couldn't be written is worse.

  `opts` are `KilnCMS.Backups.WorkState.write/3`'s `:tag` and `:rename`: a
  backup step writes `manifest.json.<tag>.partial` and renames it under its
  lease (#2818), so a superseded step's manifest is refused with
  `{:error, :superseded}` and its temporary file removed.

  Without a `:tag` the temporary name still carries one: a random positive
  integer, `manifest.json.<digits>.partial` (#2832). Every writer has a temp
  name of its own, so two writers finishing together (a cron `backup.sh`, the
  in-app backup, a step recording an interruption) never write into one
  file, and whichever renames last publishes its own complete JSON. Random
  rather than `System.unique_integer/1`: the nodes of a cluster share the
  backup directory. `backup.sh` writes `manifest.json.<pid>-<random>.partial`.
  """
  # sobelow_skip ["Traversal.FileModule"]
  @spec write(Path.t(), t(), keyword()) :: :ok | {:error, term()}
  def write(dir, %__MODULE__{} = manifest, opts \\ []) when is_binary(dir) do
    target = path(dir)
    tmp = KilnCMS.Backups.Artifact.partial_name(target, opts[:tag] || unique_tag())
    rename = opts[:rename] || (&File.rename/2)

    with :ok <- File.mkdir_p(dir),
         {:ok, json} <- Jason.encode(to_map(manifest), pretty: true),
         :ok <- write_tmp(tmp, json <> "\n") do
      put_in_place(tmp, target, rename)
    end
  end

  # A positive integer, so `Artifact.tag?/1` holds and the start step's sweep
  # removes a leftover once it is old (`Steps.sweep_manifest_partials/2`).
  defp unique_tag, do: :rand.uniform(Bitwise.bsl(1, 62))

  # sobelow_skip ["Traversal.FileModule"]
  defp write_tmp(tmp, contents) do
    with {:error, _} = error <- File.write(tmp, contents) do
      File.rm(tmp)
      error
    end
  end

  # The temporary file is removed whenever the rename didn't put it in place,
  # including when the rename raises (a fenced rename's lock query timing out,
  # #2818); a leftover would otherwise sit at the directory's root until the
  # start step's sweep. On success the rename has already moved it. Every temp
  # name is this write's own (#2832), so the removal never touches another
  # writer's file.
  # sobelow_skip ["Traversal.FileModule"]
  defp put_in_place(tmp, target, rename) do
    case rename.(tmp, target) do
      :ok ->
        :ok

      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  catch
    kind, reason ->
      File.rm(tmp)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc "Total bytes across every artifact — what the panel shows as the backup's size."
  @spec total_bytes(t() | nil) :: non_neg_integer()
  def total_bytes(nil), do: 0

  def total_bytes(%__MODULE__{artifacts: artifacts}),
    do: Enum.sum(Enum.map(artifacts, & &1.bytes))

  @doc """
  Whether every artifact in the manifest verified.

  An empty artifact list is **not** verified: a backup that produced nothing
  is a failed backup, and `Enum.all?/2` over an empty list would call it a
  success.
  """
  @spec verified?(t() | nil) :: boolean()
  def verified?(nil), do: false
  def verified?(%__MODULE__{artifacts: []}), do: false
  def verified?(%__MODULE__{artifacts: artifacts}), do: Enum.all?(artifacts, & &1.verified)

  @doc """
  What the backup covered: its `"components"`, or, in a manifest without the
  key, the kinds of its artifacts. `[]` for neither.
  """
  @spec components(t() | nil) :: [String.t()]
  def components(nil), do: []
  def components(%__MODULE__{components: components}) when is_list(components), do: components

  def components(%__MODULE__{artifacts: artifacts}),
    do: artifacts |> Enum.map(& &1.kind) |> Enum.uniq()

  @doc """
  Whether `scripts/backup.sh` wrote this manifest: one without
  `"components"`, which Kiln always writes (#2219). The trigger says nothing
  here; an operator sets it.
  """
  @spec cron?(t() | nil) :: boolean()
  def cron?(%__MODULE__{components: nil}), do: true
  def cron?(_kiln_or_none), do: false

  @doc """
  Cron's `BACKUP_KEEP_DAYS` as this manifest recorded it, or `nil` when the
  manifest is Kiln's (`cron?/1`), records none, or there is no manifest.
  """
  @spec cron_keep_days(t() | nil) :: pos_integer() | nil
  def cron_keep_days(%__MODULE__{keep_days: days} = manifest) when is_integer(days),
    do: if(cron?(manifest), do: days)

  def cron_keep_days(_none), do: nil

  defp to_map(%__MODULE__{} = m) do
    %{
      "version" => m.version,
      "started_at" => iso(m.started_at),
      "finished_at" => iso(m.finished_at),
      "trigger" => m.trigger,
      "ok" => m.ok,
      "artifacts" =>
        Enum.map(m.artifacts, fn a ->
          %{"kind" => a.kind, "path" => a.path, "bytes" => a.bytes, "verified" => a.verified}
          |> put_present("sha256", Map.get(a, :sha256))
          |> put_present("part", Map.get(a, :part))
          |> put_present("parts_total", Map.get(a, :parts_total))
          |> put_encryption(a)
        end),
      "offsite" => m.offsite,
      "keep_days" => m.keep_days,
      "error" => m.error
    }
    |> put_present("components", m.components)
    |> put_present("stamp", m.stamp)
    |> put_present("destinations", destinations_out(m.destinations))
    |> put_present("database", m.database)
  end

  defp from_map(map) do
    %__MODULE__{
      version: integer(map["version"]) || 1,
      stamp: stamp(map["stamp"]),
      started_at: datetime(map["started_at"]),
      finished_at: datetime(map["finished_at"]),
      trigger: string(map["trigger"]) || "unknown",
      ok: map["ok"] == true,
      components: components_list(map["components"]),
      artifacts: artifacts(map["artifacts"]),
      offsite: string(map["offsite"]),
      destinations: destinations_in(map["destinations"]),
      keep_days: positive(map["keep_days"]),
      database: database(map["database"]),
      error: string(map["error"])
    }
  end

  defp artifacts(list) when is_list(list) do
    for %{} = entry <- list,
        kind = string(entry["kind"]),
        path = string(entry["path"]),
        kind && path do
      %{
        kind: kind,
        path: path,
        bytes: integer(entry["bytes"]) || 0,
        verified: entry["verified"] == true
      }
      |> put_present(:sha256, sha256(entry["sha256"]))
      |> put_present(:part, positive(entry["part"]))
      |> put_present(:parts_total, positive(entry["parts_total"]))
      |> read_encryption(entry)
    end
  end

  defp artifacts(_other), do: []

  # `"encrypted"` is written only as `true`, with the entry's `"key_ids"`
  # (#3824); a plaintext entry carries neither key.
  defp put_encryption(map, artifact) do
    if Map.get(artifact, :encrypted) == true,
      do:
        Map.merge(map, %{
          "encrypted" => true,
          "key_ids" => KilnCMS.Backups.Artifact.key_ids(Map.get(artifact, :key_ids))
        }),
      else: map
  end

  # Anything but `true` reads as absent, and so do the key ids of an entry
  # that isn't encrypted; ids of the wrong shape are dropped.
  defp read_encryption(map, %{"encrypted" => true} = entry),
    do:
      Map.merge(map, %{
        encrypted: true,
        key_ids: KilnCMS.Backups.Artifact.key_ids(entry["key_ids"])
      })

  defp read_encryption(map, _entry), do: map

  defp destinations_out([_ | _] = list) do
    for d <- list, do: %{"key" => d.key, "label" => d[:label], "status" => d.status}
  end

  defp destinations_out(_none), do: nil

  # Entries without a key and a status read as absent; anything else in an
  # entry is ignored.
  defp destinations_in(list) when is_list(list) do
    for %{} = entry <- list,
        key = string(entry["key"]),
        status = string(entry["status"]),
        key && status,
        do: %{key: key, label: string(entry["label"]), status: status}
  end

  defp destinations_in(_other), do: nil

  # Known names only, each once; anything else reads as absent.
  defp components_list(list) when is_list(list) do
    case for(name <- ["db", "media"], name in list, do: name) do
      [] -> nil
      names -> names
    end
  end

  defp components_list(_other), do: nil

  # The three keys, as text; anything else reads as absent.
  defp database(%{"name" => name, "postmaster_start" => start} = map)
       when is_binary(name) and is_binary(start) do
    %{
      "name" => name,
      "postmaster_start" => start,
      "system_identifier" => string(map["system_identifier"])
    }
  end

  defp database(_other), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp stamp(value) when is_binary(value) do
    case KilnCMS.Backups.Artifact.parse_stamp(value) do
      {:ok, _at} -> value
      :error -> nil
    end
  end

  defp stamp(_value), do: nil

  defp sha256(value) when is_binary(value) do
    if value =~ ~r/\A[0-9a-fA-F]{64}\z/, do: String.downcase(value), else: nil
  end

  defp sha256(_value), do: nil

  defp positive(value) when is_integer(value) and value >= 1, do: value
  defp positive(_value), do: nil

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp datetime(_value), do: nil

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil
end
