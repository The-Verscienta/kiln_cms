defmodule KilnCMS.Backups.Seal do
  @moduledoc """
  Encrypts a backup file a producer has just written and verified (#3824,
  ADR 0112): the database dump and each media part, in a backup step
  (`KilnCMS.Backups.Steps`, `KilnCMS.Backups.MediaArchive`) and before
  migrations (`KilnCMS.Backups.Before.Migrate`).

  ## One decision per run

  Whether a run is encrypted, and to whom, is decided once, when it starts
  (`KilnCMS.Backups.Crypt.Config.decision/0`), and recorded with the run:
  `to_state/1` gives what a backup step's `state.json` holds under
  `"encryption"` (the recipients' public `age1pq1…` strings and their key ids;
  nothing secret), and `from_state/1` reads it back. Every later step seals to
  the recorded recipients, on whichever node it runs, never to that node's
  own configuration. A state without the field is a plaintext run.

  ## Sealing a file

  `seal/4` takes the plaintext partial a producer wrote and verified
  (`pg_restore --list`, `tar -tzf`) and its final plaintext path, and writes
  the age file of it to the `.age` name's own partial
  (`Artifact.partial_name(Artifact.encrypted_name(name), tag)`), so the start
  step's sweep and `backup.sh prune` recognise one a killed step left. The
  file is created exclusively, 0600, written chunk by chunk (bounded memory)
  and synced. It is then hashed like every producer's file
  (`Checksum.file/1`), and its size checked against the plaintext's
  (`Crypt.plaintext_size/2`) before the plaintext partial is removed. The
  caller renames the result into place. On any failure both partials are
  removed and nothing is left under either name.

  `create_private/1` makes the empty plaintext partial, 0600, before the tool
  that fills it starts, so the plaintext is never readable by others.

  ## The cipher

  `KilnCMS.Backups.Crypt` (`available?/0`, `encrypt/2`). The test build swaps
  it at compile time (`config :kiln_cms, KilnCMS.Backups.Seal, sealer:`, set
  only in `config/test.exs`), so CI, whose `:crypto` has no ML-KEM-768
  (#3851), can test names, checksums and failures. A release can't swap it.

  Nothing here touches Ash or Oban: the pre-migrate backup calls it.
  """

  alias KilnCMS.Backups.{Artifact, Checksum, Crypt}
  alias KilnCMS.Backups.Crypt.{Error, Format, Recipient}

  @sealer Application.compile_env(:kiln_cms, [__MODULE__, :sealer], Crypt)
  @max_recipients 16
  @read_chunk 1_048_576
  # `Format.header_size/1` refuses a header over 1 MiB.
  @header_prefix 1_048_577

  @typedoc "What a run is encrypted to: `KilnCMS.Backups.Crypt.Config.decision/0`."
  @type decision :: %{recipients: [Recipient.t(), ...], key_ids: [String.t(), ...]}

  @typedoc "A sealed file, still under its partial name."
  @type sealed :: %{
          partial: Path.t(),
          final: Path.t(),
          sha256: String.t(),
          bytes: non_neg_integer(),
          key_ids: [String.t(), ...]
        }

  @doc "Whether this node can encrypt (`KilnCMS.Backups.Crypt.available?/0`)."
  @spec available?() :: boolean()
  def available?, do: @sealer.available?()

  @doc "A decision as `state.json` records it: public keys and key ids only."
  @spec to_state(decision() | nil) :: map() | nil
  def to_state(nil), do: nil

  def to_state(%{recipients: recipients, key_ids: key_ids}),
    do: %{"recipients" => Enum.map(recipients, &to_string/1), "key_ids" => key_ids}

  @doc """
  The decision `state.json` recorded: `{:ok, nil}` for none (a plaintext
  run, or one an older release started), `{:ok, decision}`, or
  `{:error, :unreadable}` when the record is not one `to_state/1` wrote (a
  recipient that doesn't parse, key ids that aren't the recipients', more
  than #{@max_recipients}). Never read as plaintext.
  """
  @spec from_state(term()) :: {:ok, decision() | nil} | {:error, :unreadable}
  def from_state(nil), do: {:ok, nil}

  def from_state(%{"recipients" => [_ | _] = texts, "key_ids" => ids})
      when is_list(ids) and length(texts) <= @max_recipients do
    parsed = Enum.map(texts, &parse/1)

    with true <- Enum.all?(parsed, &match?({:ok, _}, &1)),
         recipients = Enum.map(parsed, &elem(&1, 1)),
         key_ids = recipients |> Enum.map(&Crypt.key_id/1) |> Enum.sort(),
         true <- key_ids == ids do
      {:ok, %{recipients: recipients, key_ids: key_ids}}
    else
      _ -> {:error, :unreadable}
    end
  end

  def from_state(_other), do: {:error, :unreadable}

  defp parse(text) when is_binary(text), do: Crypt.parse_recipient(text)
  defp parse(_other), do: :error

  @doc "Whether two decisions (or `nil`, off) encrypt to the same keys."
  @spec same?(decision() | nil, decision() | nil) :: boolean()
  def same?(nil, nil), do: true
  def same?(%{key_ids: a}, %{key_ids: b}), do: Enum.sort(a) == Enum.sort(b)
  def same?(_a, _b), do: false

  @doc "The path the encrypted copy of `path` is written to: its name with `.age`."
  @spec encrypted_path(Path.t()) :: Path.t()
  def encrypted_path(path),
    do: Path.join(Path.dirname(path), Artifact.encrypted_name(Path.basename(path)))

  @doc """
  Create `path` empty and readable by its owner only, before a tool writes
  plaintext into it (`pg_dump --file`, `tar -czf`, both of which keep the
  mode of a file they truncate). A file already there under the name (one a
  killed attempt left) is removed first.
  """
  # `path` is a producer's own partial name, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  @spec create_private(Path.t()) :: :ok | {:error, File.posix()}
  def create_private(path) do
    _ = File.rm(path)

    case :file.open(path, [:write, :binary, :exclusive, :raw]) do
      {:ok, io} ->
        result = :file.change_mode(path, 0o600)
        :ok = :file.close(io)
        with {:error, _} = error <- result, do: rm(error, [path])

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Seal the plaintext partial `plain` (verified, under `final`'s partial
  name) to `decision`'s recipients; see the moduledoc.

  `{:ok, sealed}` with the encrypted partial (removing `plain`), or
  `{:error, {:seal, name, reason}}`, `name` the file's final plaintext name,
  with nothing left under either partial name. `tag` is
  `Artifact.partial_name/2`'s.
  """
  # Both paths are a producer's own names under the backup directory.
  # sobelow_skip ["Traversal.FileModule"]
  @spec seal(Path.t(), Path.t(), String.t() | pos_integer() | nil, decision()) ::
          {:ok, sealed()} | {:error, {:seal, String.t(), term()}}
  def seal(plain, final, tag, %{recipients: [_ | _] = recipients, key_ids: key_ids}) do
    enc_final = encrypted_path(final)
    enc_partial = Artifact.partial_name(enc_final, tag)

    result =
      with :ok <- if(available?(), do: :ok, else: {:error, :unavailable}),
           {:ok, %File.Stat{type: :regular, size: plain_size}} <- File.lstat(plain),
           :ok <- write_sealed(plain, enc_partial, recipients),
           {:ok, sha256, bytes} <- Checksum.file(enc_partial),
           :ok <- check_size(enc_partial, bytes, plain_size),
           :ok <- File.rm(plain) do
        {:ok,
         %{partial: enc_partial, final: enc_final, sha256: sha256, bytes: bytes, key_ids: key_ids}}
      end

    case result do
      {:ok, %{partial: _}} = ok ->
        ok

      {:ok, %File.Stat{}} ->
        rm({:error, {:seal, Path.basename(final), :not_regular}}, [plain, enc_partial])

      {:error, reason} ->
        rm({:error, {:seal, Path.basename(final), reason}}, [plain, enc_partial])
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp rm(error, paths) do
    Enum.each(paths, &File.rm/1)
    error
  end

  # A boundary: whatever goes wrong while sealing (the cipher, a read, a
  # write) becomes an error the caller can clean up after, so no plaintext
  # partial outlives a failure in this process. Its frames are dropped from
  # error reports (`KilnCMS.Jobs.PrivateArgs`, "Frames only").
  # sobelow_skip ["Traversal.FileModule"]
  defp write_sealed(plain, enc_partial, recipients) do
    _ = File.rm(enc_partial)

    case :file.open(enc_partial, [:write, :binary, :exclusive, :raw]) do
      {:ok, io} ->
        try do
          with :ok <- :file.change_mode(enc_partial, 0o600) do
            plain
            |> File.stream!(@read_chunk)
            |> @sealer.encrypt(recipients)
            |> Enum.each(&write!(io, &1))

            :file.sync(io)
          end
        rescue
          error in Error -> {:error, error.reason}
          error in File.Error -> {:error, error.reason}
          _other -> {:error, :write_failed}
        catch
          _kind, _value -> {:error, :write_failed}
        after
          :file.close(io)
        end

      {:error, _} = error ->
        error
    end
  end

  defp write!(io, data) do
    case :file.write(io, data) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write", path: "backup file"
    end
  end

  # The written file decrypts to exactly as many bytes as the plaintext held:
  # a cipher stream cut short, or a write that lost a chunk, is caught here.
  # sobelow_skip ["Traversal.FileModule"]
  defp check_size(path, bytes, plain_size) do
    with {:ok, prefix} <- read_prefix(path),
         {:ok, header} <- Format.header_size(prefix),
         {:ok, ^plain_size} <- Crypt.plaintext_size(bytes, header) do
      :ok
    else
      {:error, _} = error -> error
      _mismatch -> {:error, :size_mismatch}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_prefix(path) do
    File.open(path, [:read, :binary], fn io ->
      case IO.binread(io, @header_prefix) do
        data when is_binary(data) -> data
        _eof_or_error -> ""
      end
    end)
  end

  @doc "A sentence for a `seal/4` error, naming the file, never a key."
  @spec describe({:seal, String.t(), term()}) :: String.t()
  def describe({:seal, name, :unavailable}) do
    "Could not encrypt #{name}: this node's crypto library has no ML-KEM-768, which backup " <>
      "encryption needs (BACKUP_ENCRYPTION_RECIPIENT, BACKUP_ENCRYPTION_KEY). It was not " <>
      "kept in plaintext instead."
  end

  def describe({:seal, name, reason}),
    do: "Could not encrypt #{name} (#{format(reason)}). It was not kept in plaintext instead."

  defp format(:size_mismatch), do: "the encrypted file is not the size its plaintext needs"
  defp format(:not_regular), do: "its plaintext is not a regular file"
  defp format(:write_failed), do: "the write failed"

  defp format(reason) when reason in [:header, :no_match, :hmac, :payload, :invalid_recipient],
    do: Error.describe(reason)

  defp format(reason) when is_atom(reason), do: reason |> :file.format_error() |> to_string()
  defp format(reason), do: inspect(reason)
end
