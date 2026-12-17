defmodule KilnCMS.Backups.Verify do
  @moduledoc """
  Re-check a recorded backup's files on this host's disk (#2234), for
  `bin/backup verify` and `mix kiln.backup.verify`.

  Read-only. It hashes, lists and compares; it never writes the run, a
  sidecar, a marker or the manifest, and never sets an artifact's
  `verified` (ADR 0033: only the backup that wrote a file vouches for it).

  ## What is checked, per file of each artifact

    1. Its name. Each file name on the row must be a bare backup file name
       of this run's stamp and the artifact's kind, not a `.partial`, with
       part numbers in list order (`Artifact.parse_file/1`). A name that
       isn't is refused as `:unsafe_name` before any path is built from it.
    2. That it is here: a regular file (`lstat`, so a symlink is
       `:not_regular`). An absent file is skipped when the run says why it
       is gone, judged per part: its own `"local"` destination marked
       `"pruned"`, a copy that reached an off-site destination (never
       fetched), or cron's prune by the same judgment the History page makes
       (`KilnCMS.Backups.DiskView`, `:expired` / `:probably_expired`).
       Otherwise it is `:missing`.
    3. Its SHA-256 and size against the row's (`Checksum.concat/1`, one pass);
       for a media set whose every part is here, the set digest too. A row
       with no digest (a cron backup imported without one) is checked against
       the sidecar instead; with neither, the file fails as `:no_digest`.
    4. The sidecar (`kiln-<kind>-<stamp>.sha256`) against the row's digests
       (`Checksum.check_sidecar/2`).
    5. A dump whose digest matched: `pg_restore --list`, so its table of
       contents still reads. A missing `pg_restore` is a failure
       (`:pg_restore_missing`), not a pass.

  ## Encrypted files

  An encrypted file (`.age`, `Artifact.encrypted?/1`, #3824, ADR 0112) has
  its digest, size and sidecar checked as any file, since they are the
  ciphertext's. What else is checked depends on the `:identity` option
  (`KilnCMS.Backups.Restore.Key` resolves it for the command line):

    * **No key.** A dump is not listed: its `:pg_restore` check is
      `:skipped` with the code `:encrypted`, which fails nothing. A media
      part gets no further check.
    * **A key.** Each file whose digest matched is decrypted into nothing
      first, every chunk authenticated (`:decrypt`,
      `KilnCMS.Backups.Restore.Decrypt`): a listing of a prefix proves
      nothing about the rest. A failure says whether it is the wrong key
      (with the key ids the run records), a damaged header, either, or a
      damaged or truncated file. On a node without ML-KEM-768 it fails as
      `:no_ml_kem`: a key was asked for, so a file it couldn't decrypt is not
      verified. A dump that decrypted is then listed with its plaintext
      streamed into `pg_restore --list`'s standard input
      (`KilnCMS.Backups.Restore.Reader.read_stdin/4`, with its limits). The
      plaintext is never written to disk, and none of what `pg_restore`
      prints is kept.
    * **A key in key mode that can't be read now.** `:decrypt` fails as
      `:key_unreadable`.

  The listing decrypts the file a second time, after the full pass. A file
  changed in between (check, then use) fails the listing as
  `:decrypt_changed` when the change breaks authentication; a whole other
  file encrypted to the same key in between would be listed as itself. Its
  digest was checked first, so that needs a writer in the backup directory
  during the run.

  Run it with the protections `bin/backup verify` gives it when it decrypts:
  crash file and core files off, and nothing logged
  (`KilnCMS.Backups.CLI`).

  `verified` is true only when at least one file was hashed and nothing
  failed: a run whose files are all skipped (pruned, off-site only) is not
  verified here.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Chain, Checksum, Command, Crypt, DirId, DiskView, Run}
  alias KilnCMS.Backups.Restore.{Decrypt, Reader}
  alias KilnCMS.Backups.WorkState

  # What a decrypted dump's listing may print: as the restore preflight's.
  @stdin_limits [max_bytes: 32 * 1024 * 1024, max_lines: 500_000]

  @type result :: :ok | :failed | :skipped

  @type check :: %{
          optional(:key_ids) => [String.t()],
          kind: :db | :media,
          file: String.t(),
          check: :name | :present | :sha256 | :set_sha256 | :sidecar | :pg_restore | :decrypt,
          result: result(),
          code: atom() | nil,
          detail: String.t()
        }

  @type report :: %{
          verified: boolean(),
          hashed: non_neg_integer(),
          failed: non_neg_integer(),
          checks: [check()],
          artifacts: [
            %{
              kind: :db | :media,
              name: String.t(),
              recorded_verified: boolean(),
              result: result()
            }
          ],
          dir_id_mismatch: boolean(),
          dir_id_error: String.t() | nil
        }

  @doc """
  Verify `run`'s files under the backup directory.

  Options: `:dir` (default `KilnCMS.Backups.dir/0`), `:pg_restore` (the
  executable, default `"pg_restore"`), `:pg_restore_timeout` (milliseconds,
  default `:infinity`; a listing stopped at it fails as
  `:pg_restore_stopped`), `:command` (what runs the listing, default
  `KilnCMS.Backups.Command.cmd/4`, whose results it returns), `:now`,
  `:cron_prunes` (as `KilnCMS.Backups.DiskView.read/4` takes it, default
  `nil`) and `:held_stamp` (a 0-arity function answering the stamp the backup
  lock holds, default `KilnCMS.Backups.Chain.fetch_held_stamp/0`).

  For encrypted files (see "Encrypted files"): `:identity` (a
  `KilnCMS.Backups.Crypt.Identity`, `{:error, :key_unreadable}`, or `nil`,
  the default), `:decryptor` (default `KilnCMS.Backups.Crypt.decrypt/2`) and
  `:list_stdin` (what lists a decrypted dump, default `list_stdin/4`).

  `{:ok, report}`, or `{:error, reason}`: `:in_progress` (the run is still
  running, or the lock holds its stamp), `{:lock_unreadable, reason}` (the
  lock couldn't be read, so whether it is still running can't be told: a
  backup being written is never hashed as if it were finished) or
  `:invalid_stamp`.
  """
  @spec run(Run.t(), keyword()) ::
          {:ok, report()}
          | {:error, :in_progress | {:lock_unreadable, term()} | :invalid_stamp}
  def run(%Run{} = run, opts \\ []) do
    dir = Keyword.get_lazy(opts, :dir, &Backups.dir/0)

    with :ok <- valid_stamp(run),
         :ok <- not_in_progress(run, opts) do
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      view = DiskView.read(dir, [run], now, cron_prunes: Keyword.get(opts, :cron_prunes))
      presence = Map.get(view.presence, run.id, %{artifacts: []})
      dir_id = dir_id(run, dir)

      ctx = %{
        dir: dir,
        run: run,
        pg_restore: Keyword.get(opts, :pg_restore, "pg_restore"),
        pg_restore_timeout: Keyword.get(opts, :pg_restore_timeout, :infinity),
        command: Keyword.get(opts, :command, &Command.cmd/4),
        dir_id: dir_id,
        identity: Keyword.get(opts, :identity),
        decryptor: Keyword.get(opts, :decryptor, &Crypt.decrypt/2),
        list_stdin: Keyword.get(opts, :list_stdin, &list_stdin/4)
      }

      judged =
        run.artifacts
        |> Enum.with_index()
        |> Enum.map(fn {artifact, index} ->
          state = presence.artifacts |> Enum.at(index, %{}) |> Map.get(:state)
          {artifact, artifact(artifact, state, ctx)}
        end)

      {:ok, report(judged, dir_id)}
    end
  end

  defp valid_stamp(%Run{stamp: stamp}),
    do: if(WorkState.valid_stamp?(stamp), do: :ok, else: {:error, :invalid_stamp})

  defp not_in_progress(%Run{status: :running}, _opts), do: {:error, :in_progress}

  # Fails closed: a lock that can't be read may hold this stamp.
  defp not_in_progress(%Run{stamp: stamp}, opts) do
    case Keyword.get(opts, :held_stamp, &Chain.fetch_held_stamp/0).() do
      {:ok, ^stamp} -> {:error, :in_progress}
      {:ok, _other_or_none} -> :ok
      {:error, reason} -> {:error, {:lock_unreadable, reason}}
    end
  end

  # How this host's backup directory relates to the run's: `:same`, `:unpinned`
  # (the run records none), `{:other, id}`, or `{:error, reason}` when this
  # directory's id can't be read, which says nothing about where the run is.
  defp dir_id(%Run{dir_id: nil}, _dir), do: :unpinned

  defp dir_id(%Run{dir_id: dir_id}, dir) do
    case DirId.current(dir) do
      {:ok, ^dir_id} -> :same
      {:ok, other} -> {:other, other}
      {:error, reason} -> {:error, reason}
    end
  end

  defp report(judged, dir_id) do
    checks = Enum.flat_map(judged, fn {_artifact, checks} -> checks end)
    failed = Enum.count(checks, &(&1.result == :failed))
    hashed = Enum.count(checks, &(&1.check == :sha256 and &1.result == :ok))

    %{
      verified: failed == 0 and hashed > 0,
      hashed: hashed,
      failed: failed,
      checks: checks,
      artifacts:
        Enum.map(judged, fn {artifact, checks} ->
          %{
            kind: artifact.kind,
            name: artifact.name,
            recorded_verified: artifact.verified == true,
            result: overall(checks)
          }
        end),
      dir_id_mismatch: match?({:other, _}, dir_id),
      dir_id_error:
        case dir_id do
          {:error, reason} ->
            "this host's backup directory id couldn't be read (#{inspect(reason)})"

          _other ->
            nil
        end
    }
  end

  defp overall(checks) do
    cond do
      Enum.any?(checks, &(&1.result == :failed)) -> :failed
      Enum.any?(checks, &(&1.check == :sha256 and &1.result == :ok)) -> :ok
      true -> :skipped
    end
  end

  ## One artifact

  # The row's names are checked by `Artifact.checked_files/2` (shared with a
  # download, #2225): only names that pass are ever joined to a path.
  defp artifact(%Artifact{} = artifact, state, ctx) do
    case Artifact.checked_files(artifact, ctx.run.stamp) do
      {:ok, files} -> check_files(artifact, files, state, ctx)
      {:error, detail} -> [check(artifact, artifact.name, :name, :failed, :unsafe_name, detail)]
    end
  end

  defp digest(hex) when is_binary(hex) do
    if hex =~ ~r/\A[0-9a-fA-F]{64}\z/, do: String.downcase(hex)
  end

  defp digest(_other), do: nil

  defp check_files(artifact, files, state, ctx) do
    sub = Path.join(ctx.dir, Artifact.subdir(artifact.kind))
    {here, absent_checks} = locate(artifact, files, state, sub, ctx)

    if here == [] do
      absent_checks
    else
      expected = expected_digests(artifact, files, sub)
      {hashed, _set_sha256} = hashing = hash(artifact, here, expected, sub)

      absent_checks ++
        hashed ++
        set_check(artifact, files, here, hashing) ++
        sidecar_check(artifact, files, expected, sub) ++
        content_checks(artifact, here, hashed, sub, ctx)
    end
  end

  defp content_checks(artifact, here, hashed, sub, ctx) do
    if Artifact.encrypted?(artifact),
      do: encrypted_checks(artifact, here, hashed, sub, ctx),
      else: pg_restore_check(artifact, here, hashed, sub, ctx)
  end

  # The files that are here (regular, by `lstat`), and a check for each one
  # that isn't.
  # sobelow_skip ["Traversal.FileModule"]
  defp locate(artifact, files, state, sub, ctx) do
    Enum.reduce(files, {[], []}, fn file, {here, checks} ->
      case File.lstat(Path.join(sub, file.name)) do
        {:ok, %File.Stat{type: :regular}} ->
          {[file | here], checks}

        {:ok, %File.Stat{type: type}} ->
          detail = "#{file.name} is a #{type}, not a regular file"
          {here, [check(artifact, file.name, :present, :failed, :not_regular, detail) | checks]}

        {:error, :enoent} ->
          {here, [absent(artifact, file, state, ctx) | checks]}

        {:error, reason} ->
          detail = "couldn't read #{file.name} (#{inspect(reason)})"
          {here, [check(artifact, file.name, :present, :failed, :unreadable, detail) | checks]}
      end
    end)
    |> then(fn {here, checks} -> {Enum.reverse(here), Enum.reverse(checks)} end)
  end

  # Why an absent file is gone, per part: its own `"local"` marker, an
  # off-site copy, or cron's prune as the History page judges it.
  defp absent(artifact, file, state, ctx) do
    cond do
      local_status(file.destinations) == "pruned" ->
        skipped(artifact, file, :pruned, "pruned here by retention")

      off_site?(file.destinations) ->
        skipped(artifact, file, :off_site_only, "off-site only (not fetched)")

      state in [:expired, :probably_expired] ->
        skipped(artifact, file, state, "removed by the cron prune (#{state})")

      match?({:other, _}, ctx.dir_id) ->
        detail =
          "#{file.name} is missing: this run's files are in another node's backup " <>
            "directory (#{ctx.run.dir_id})"

        check(artifact, file.name, :present, :failed, :missing, detail)

      match?({:error, _}, ctx.dir_id) ->
        {:error, reason} = ctx.dir_id

        detail =
          "#{file.name} is missing, and this host's backup directory id couldn't be read " <>
            "(#{inspect(reason)}), so whether the run was recorded on another node can't be told"

        check(artifact, file.name, :present, :failed, :missing, detail)

      true ->
        check(artifact, file.name, :present, :failed, :missing, "#{file.name} is missing")
    end
  end

  defp skipped(artifact, file, code, detail),
    do: check(artifact, file.name, :present, :skipped, code, detail)

  defp local_status(%{"local" => %{"status" => status}}), do: status
  defp local_status(_destinations), do: nil

  defp off_site?(destinations) when is_map(destinations) do
    Enum.any?(destinations, fn
      {"local", _local} -> false
      {key, %{"status" => "ok"}} when is_binary(key) -> true
      _other -> false
    end)
  end

  defp off_site?(_destinations), do: false

  # `{:recorded, %{name => hex}}` when the row has every file's digest, else
  # the sidecar's (`{:sidecar, ...}`), else `:none`.
  defp expected_digests(artifact, files, sub) do
    if Enum.all?(files, &is_binary(&1.sha256)) do
      {:recorded, Map.new(files, &{&1.name, &1.sha256})}
    else
      case read_sidecar(artifact, sub) do
        {:ok, entries} -> {:sidecar, Map.new(entries, fn {hex, name} -> {name, hex} end)}
        _none -> :none
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_sidecar(artifact, sub) do
    path = sidecar_path(artifact, sub)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> Checksum.parse_sidecar(path)
      {:ok, _other} -> {:error, :not_regular}
      {:error, _} = error -> error
    end
  end

  defp sidecar_path(artifact, sub) do
    stamp = artifact_stamp(artifact)
    Path.join(sub, Artifact.sidecar_name(artifact.kind, stamp))
  end

  # The stamp a validated file name carries (every file of an artifact has
  # the run's stamp, `Artifact.checked_files/2` checked).
  defp artifact_stamp(artifact) do
    [name | _] = Artifact.files(artifact)
    {:ok, %{stamp: stamp}} = Artifact.parse_file(name)
    stamp
  end

  defp hash(artifact, here, expected, sub) do
    paths = Enum.map(here, &Path.join(sub, &1.name))

    case Checksum.concat(paths) do
      {:ok, %{files: hashed, sha256: set_sha256}} ->
        checks =
          here
          |> Enum.zip(hashed)
          |> Enum.map(fn {file, found} -> compare(artifact, file, found, expected) end)

        {checks, set_sha256}

      {:error, reason} ->
        checks =
          for file <- here do
            detail = "couldn't hash #{file.name} (#{inspect(reason)})"
            check(artifact, file.name, :sha256, :failed, :unreadable, detail)
          end

        {checks, nil}
    end
  end

  defp compare(artifact, file, _found, :none) do
    detail = "#{file.name} has no digest on record and no sidecar: nothing to check it against"
    check(artifact, file.name, :sha256, :failed, :no_digest, detail)
  end

  defp compare(artifact, file, found, {source, digests}) do
    case Map.get(digests, file.name) do
      nil ->
        detail = "#{file.name} is not in the sidecar, and the run has no digest for it"
        check(artifact, file.name, :sha256, :failed, :no_digest, detail)

      hex ->
        bytes_ok? = source == :sidecar or not is_integer(file.bytes) or file.bytes == found.bytes

        if Plug.Crypto.secure_compare(found.sha256, hex) and bytes_ok? do
          check(artifact, file.name, :sha256, :ok, nil, matched(source))
        else
          detail =
            "#{file.name} changed: expected sha256 #{hex}#{bytes(file.bytes, source)}, " <>
              "found #{found.sha256} (#{found.bytes} bytes)"

          check(artifact, file.name, :sha256, :failed, :changed, detail)
        end
    end
  end

  defp matched(:recorded), do: "matches the digest the backup recorded"
  defp matched(:sidecar), do: "matches the sidecar (the run recorded no digest)"

  defp bytes(bytes, :recorded) when is_integer(bytes), do: " (#{bytes} bytes)"
  defp bytes(_bytes, _source), do: ""

  # A media set's own digest, the parts' bytes in order (what `concat/1`
  # folded while it hashed them), once every part is here and each matched.
  defp set_check(%Artifact{parts: [_ | _]} = artifact, files, here, {hashed, set_sha256}) do
    expected = digest(artifact.sha256)

    cond do
      length(here) != length(files) or Enum.any?(hashed, &(&1.result != :ok)) ->
        []

      is_nil(expected) or is_nil(set_sha256) ->
        []

      Plug.Crypto.secure_compare(set_sha256, expected) ->
        [
          check(
            artifact,
            artifact.name,
            :set_sha256,
            :ok,
            nil,
            "the parts in order match the set's digest"
          )
        ]

      true ->
        detail =
          "the parts in order hash to #{set_sha256}, not the set's recorded #{expected}"

        [check(artifact, artifact.name, :set_sha256, :failed, :changed, detail)]
    end
  end

  defp set_check(_artifact, _files, _here, _hashed), do: []

  defp sidecar_check(_artifact, _files, :none, _sub), do: []
  defp sidecar_check(_artifact, _files, {:sidecar, _digests}, _sub), do: []

  # sobelow_skip ["Traversal.FileModule"]
  defp sidecar_check(artifact, files, {:recorded, digests}, sub) do
    path = sidecar_path(artifact, sub)
    name = Path.basename(path)
    entries = Enum.map(files, &{&1.name, Map.fetch!(digests, &1.name)})

    case Checksum.check_sidecar(path, entries) do
      :ok ->
        [check(artifact, name, :sidecar, :ok, nil, "lists the recorded digests")]

      {:error, :enoent} ->
        [check(artifact, name, :sidecar, :failed, :sidecar_missing, "#{name} is missing")]

      {:error, :sidecar_changed} ->
        detail = "#{name} no longer lists the digests the backup recorded"
        [check(artifact, name, :sidecar, :failed, :sidecar_changed, detail)]

      {:error, :malformed} ->
        [check(artifact, name, :sidecar, :failed, :sidecar_malformed, "#{name} can't be read")]

      {:error, :not_regular} ->
        detail = "#{name} is not a regular file"
        [check(artifact, name, :sidecar, :failed, :not_regular, detail)]

      {:error, reason} ->
        detail = "couldn't read #{name} (#{inspect(reason)})"
        [check(artifact, name, :sidecar, :failed, :unreadable, detail)]
    end
  end

  @encrypted_detail "encrypted: listing needs the key, so the dump's table of contents " <>
                      "was not listed; pass --identity-file <key file> to decrypt it"

  # Only a dump whose digest matched: listing a changed one proves nothing.
  defp pg_restore_check(%Artifact{kind: :db} = artifact, [file], [%{result: :ok}], sub, ctx),
    do: pg_restore_list(artifact, file, sub, ctx)

  defp pg_restore_check(_artifact, _here, _hashed, _sub, _ctx), do: []

  ## Encrypted files (#3824)

  # Without a key, a dump's digest is all that can be checked, said as a
  # result of its own; a media part says nothing more.
  defp encrypted_checks(%Artifact{kind: :db} = artifact, [file], [%{result: :ok}], _sub, %{
         identity: nil
       }),
       do: [check(artifact, file.name, :pg_restore, :skipped, :encrypted, @encrypted_detail)]

  defp encrypted_checks(_artifact, _here, _hashed, _sub, %{identity: nil}), do: []

  # With one, each file whose digest matched is decrypted in full before
  # anything reads its plaintext; then a dump is listed from it.
  defp encrypted_checks(artifact, here, hashed, sub, ctx) do
    decrypted =
      for {file, %{result: :ok}} <- Enum.zip(here, hashed),
          do: {file, decrypt_check(artifact, file, sub, ctx)}

    checks = Enum.map(decrypted, &elem(&1, 1))

    case {artifact.kind, here, decrypted} do
      {:db, [file], [{file, %{result: :ok}}]} -> checks ++ stdin_list(artifact, file, sub, ctx)
      _media_or_not_decrypted -> checks
    end
  end

  defp decrypt_check(artifact, file, _sub, %{identity: {:error, :key_unreadable}}) do
    detail =
      "not decrypted: the configured key (BACKUP_ENCRYPTION_KEY) couldn't be read now; " <>
        "pass --identity-file <key file>"

    decrypt(artifact, file.name, :failed, :key_unreadable, detail)
  end

  defp decrypt_check(artifact, file, sub, ctx) do
    case Decrypt.authenticate(Path.join(sub, file.name), ctx.identity, ctx.decryptor) do
      :ok ->
        detail = "decrypts with the key (#{short(ctx.identity)}): every chunk authenticated"
        decrypt(artifact, file.name, :ok, nil, detail)

      {:error, reason} ->
        # A key was asked for, so a file it couldn't decrypt, for whatever
        # reason, is not verified: `:no_ml_kem` fails too.
        code = Decrypt.classify(reason, ctx.identity, key_ids(artifact))
        decrypt(artifact, file.name, :failed, code, decrypt_detail(code, artifact, ctx.identity))
    end
  end

  defp decrypt(artifact, file, result, code, detail),
    do:
      Map.put(check(artifact, file, :decrypt, result, code, detail), :key_ids, key_ids(artifact))

  defp key_ids(%Artifact{key_ids: ids}) when is_list(ids), do: ids
  defp key_ids(_artifact), do: []

  defp short(identity), do: identity |> Crypt.key_id() |> Crypt.short_key_id()

  defp shorts(ids), do: Enum.map_join(ids, ", ", &Crypt.short_key_id/1)

  defp decrypt_detail(:wrong_key, artifact, identity),
    do:
      "not encrypted to this key (#{short(identity)}); it needs one of: " <>
        shorts(key_ids(artifact))

  defp decrypt_detail(:header_damaged, _artifact, identity),
    do:
      "encrypted to this key (#{short(identity)}), but its header doesn't open with it: " <>
        "the header is damaged"

  defp decrypt_detail(:wrong_key_or_damaged, _artifact, identity),
    do:
      "doesn't open with this key (#{short(identity)}): the wrong key, or a damaged header " <>
        "(the run records no key ids to tell which)"

  defp decrypt_detail(:damaged, _artifact, _identity),
    do: "doesn't decrypt: the file is damaged or truncated"

  defp decrypt_detail(:unreadable, _artifact, _identity), do: "couldn't be read to decrypt it"

  defp decrypt_detail(:no_ml_kem, _artifact, _identity),
    do:
      "not decrypted: this node's crypto library has no ML-KEM-768 (it needs OTP built " <>
        "against OpenSSL 3.5 or later)"

  # The dump's plaintext into `pg_restore --list`'s standard input. What it
  # prints is the backup's, so none of it is kept, even on a failure.
  defp stdin_list(artifact, file, sub, ctx) do
    path = Path.join(sub, file.name)

    result =
      with {:ok, input} <- Decrypt.plaintext(path, ctx.identity, ctx.decryptor) do
        ctx.list_stdin.(ctx.pg_restore, ["--list"], input, timeout: ctx.pg_restore_timeout)
      end

    [stdin_list_check(artifact, file, result)]
  end

  defp stdin_list_check(artifact, file, :ok),
    do:
      check(
        artifact,
        file.name,
        :pg_restore,
        :ok,
        nil,
        "pg_restore --list reads the decrypted dump"
      )

  defp stdin_list_check(artifact, file, {:error, :pg_restore_missing}) do
    detail =
      "the dump decrypted, but pg_restore is not installed here, so its table of contents " <>
        "was not listed"

    check(artifact, file.name, :pg_restore, :failed, :pg_restore_missing, detail)
  end

  defp stdin_list_check(artifact, file, {:error, :stopped}) do
    detail = "pg_restore --list was stopped before it finished, at a time or output limit"
    check(artifact, file.name, :pg_restore, :failed, :pg_restore_stopped, detail)
  end

  defp stdin_list_check(artifact, file, {:error, :failed}) do
    detail = "pg_restore --list can't read the decrypted dump (its output is not shown)"
    check(artifact, file.name, :pg_restore, :failed, :pg_restore_list, detail)
  end

  # It decrypted in full a moment before, so it changed in between.
  defp stdin_list_check(artifact, file, {:error, _input_or_decrypt}) do
    detail =
      "the dump stopped decrypting while pg_restore read it: it changed after it was checked"

    check(artifact, file.name, :pg_restore, :failed, :decrypt_changed, detail)
  end

  @doc false
  # The default `:list_stdin`: `exe` (a name or a path) run on `input` by the
  # bounded reader, with none of its output. `opts`: `:timeout`.
  @spec list_stdin(String.t(), [String.t()], Reader.input(), keyword()) ::
          :ok | {:error, :pg_restore_missing | :stopped | :failed | :input_failed}
  def list_stdin(exe, args, input, opts) do
    case System.find_executable(exe) do
      nil ->
        {:error, :pg_restore_missing}

      found ->
        limits = Keyword.put(@stdin_limits, :timeout, Keyword.get(opts, :timeout, :infinity))

        case Reader.read_stdin(Path.expand(found), args, input, limits) do
          {:ok, _listing} -> :ok
          {:error, :command_failed} -> {:error, :failed}
          {:error, :input_failed} -> {:error, :input_failed}
          {:error, _limit} -> {:error, :stopped}
        end
    end
  end

  defp pg_restore_list(artifact, file, sub, ctx) do
    args = ["--list", Path.join(sub, file.name)]

    case ctx.command.(ctx.pg_restore, args, [], timeout: ctx.pg_restore_timeout) do
      :ok ->
        [check(artifact, file.name, :pg_restore, :ok, nil, "pg_restore --list reads it")]

      {:error, {_exe, :enoent}} ->
        detail =
          "the digest matched, but pg_restore is not installed here, so the dump's " <>
            "table of contents was not listed"

        [check(artifact, file.name, :pg_restore, :failed, :pg_restore_missing, detail)]

      {:error, {:exit_status, _exe, :timeout, _output}} ->
        detail = "pg_restore --list was stopped before it finished"
        [check(artifact, file.name, :pg_restore, :failed, :pg_restore_stopped, detail)]

      {:error, {:exit_status, _exe, status, output}} ->
        detail = "pg_restore --list exited #{inspect(status)}: #{output}"
        [check(artifact, file.name, :pg_restore, :failed, :pg_restore_list, detail)]
    end
  end

  defp check(artifact, file, check, result, code, detail),
    do: %{
      kind: artifact.kind,
      file: file,
      check: check,
      result: result,
      code: code,
      detail: detail
    }
end
