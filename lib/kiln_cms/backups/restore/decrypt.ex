defmodule KilnCMS.Backups.Restore.Decrypt do
  @moduledoc """
  Reads an encrypted backup file (#3824, ADR 0112) for `bin/backup verify`
  and `bin/backup preflight`, without ever writing its plaintext to disk.

    * `authenticate/3` decrypts the whole file into nothing: every chunk's
      tag and the final chunk are checked. It runs before anything reads the
      plaintext, because a command that reads only a prefix (`pg_restore
      --list` stops after the table of contents) proves nothing about the
      rest.
    * `plaintext/3` is the file's plaintext as a lazy stream, with its exact
      length (`KilnCMS.Backups.Crypt.plaintext_size/2`), for
      `KilnCMS.Backups.Restore.Reader.read_stdin/4` to pass to a command's
      standard input.
    * `classify/3` turns a failure into what an operator can act on: the
      wrong key, a damaged header, or a damaged or truncated file.

  The decryptor is a seam (default `KilnCMS.Backups.Crypt.decrypt/2`), so the
  plumbing can be tested on a node without ML-KEM-768. A failure is a code:
  no text from the file, the key or the error reaches the caller.
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Error, Format, Identity}

  # One sealed chunk per read, as `Crypt` reads a file.
  @read_size Format.chunk_size() + 16
  # The header is 1 MiB at most (`Format`); a little more is read, so one at
  # the limit is still found whole.
  @header_read 1_048_576 + 1024

  @typedoc "Decrypts an enumerable of ciphertext with an identity, lazily, as `Crypt.decrypt/2`."
  @type decryptor :: (Enumerable.t(), Identity.t() -> Enumerable.t())

  @typedoc "Why a file couldn't be decrypted: `Crypt.Error`'s reasons, or `:unreadable`."
  @type failure :: Error.reason() | :unreadable

  @typedoc """
  What a failure means here: the file wasn't read (`:unreadable`), this node
  can't decrypt (`:no_ml_kem`), the key isn't one the file was encrypted to
  (`:wrong_key`), the header of a file that was encrypted to it is damaged
  (`:header_damaged`), either of those (`:wrong_key_or_damaged`, when the run
  recorded no key ids), or the file is damaged or truncated (`:damaged`).
  """
  @type code ::
          :unreadable
          | :no_ml_kem
          | :wrong_key
          | :header_damaged
          | :wrong_key_or_damaged
          | :damaged

  @doc "The default decryptor, `KilnCMS.Backups.Crypt.decrypt/2`."
  @spec default_decryptor() :: decryptor()
  def default_decryptor, do: &Crypt.decrypt/2

  @doc """
  Decrypt the whole file at `path` into nothing. `:ok` only when every chunk
  authenticated, the file ended with a valid final chunk, and its layout is
  one `plaintext/3` reads the same way: a header of 1 MiB at most, and a
  size it computes a plaintext length from. A file that decrypts but fails
  that (a header just over 1 MiB that the decryptor still found whole) is
  `:header`, so it is called damaged here, never changed later.
  """
  @spec authenticate(Path.t(), Identity.t(), decryptor()) :: :ok | {:error, failure()}
  def authenticate(path, %Identity{} = identity, decryptor) when is_function(decryptor, 2) do
    path |> ciphertext() |> decryptor.(identity) |> Stream.run()

    with {:ok, _length} <- layout(path), do: :ok
  rescue
    error in Error -> {:error, error.reason}
  catch
    :throw, :unreadable -> {:error, :unreadable}
  end

  @doc """
  The plaintext of the file at `path`, as `{length, stream}`
  (`t:KilnCMS.Backups.Restore.Reader.input/0`). Nothing is decrypted until the
  stream is consumed, and a failure then raises `KilnCMS.Backups.Crypt.Error`
  in the consumer. Call `authenticate/3` first: this only reads the header.
  """
  @spec plaintext(Path.t(), Identity.t(), decryptor()) ::
          {:ok, {non_neg_integer(), Enumerable.t()}} | {:error, failure()}
  def plaintext(path, %Identity{} = identity, decryptor) when is_function(decryptor, 2) do
    with {:ok, length} <- layout(path),
         do: {:ok, {length, path |> ciphertext() |> decryptor.(identity)}}
  rescue
    error in Error -> {:error, error.reason}
  end

  @doc """
  What `failure` means for a file the artifact says was encrypted to
  `key_ids` (`KilnCMS.Backups.Artifact`'s, `[]` when none were recorded),
  tried with `identity`.
  """
  @spec classify(failure(), Identity.t(), [String.t()]) :: code()
  def classify(:unreadable, _identity, _key_ids), do: :unreadable
  def classify(:unavailable, _identity, _key_ids), do: :no_ml_kem
  def classify(:no_match, _identity, []), do: :wrong_key_or_damaged

  def classify(:no_match, identity, key_ids) do
    if Crypt.key_id(identity) in key_ids, do: :header_damaged, else: :wrong_key
  end

  def classify(_header_hmac_or_payload, _identity, _key_ids), do: :damaged

  # The plaintext length, from the file's size and its header's.
  defp layout(path) do
    with {:ok, size} <- size(path),
         {:ok, header_size} <- header_size(path),
         do: length(size, header_size)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp size(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      _other -> {:error, :unreadable}
    end
  end

  defp header_size(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          case :file.read(io, @header_read) do
            {:ok, prefix} -> header(prefix)
            :eof -> {:error, :header}
            {:error, _posix} -> {:error, :unreadable}
          end
        after
          :file.close(io)
        end

      {:error, _posix} ->
        {:error, :unreadable}
    end
  end

  defp header(prefix) do
    case Format.header_size(prefix) do
      {:ok, size} -> {:ok, size}
      :error -> {:error, :header}
    end
  end

  defp length(size, header_size) do
    case Crypt.plaintext_size(size, header_size) do
      {:ok, length} -> {:ok, length}
      :error -> {:error, :payload}
    end
  end

  # The file, a sealed chunk at a time, opened only when the stream is
  # consumed and closed however it ends. A read error throws `:unreadable`,
  # which `authenticate/3` turns into a code; in a `Reader` feeder it is an
  # input failure like any other.
  defp ciphertext(path) do
    Stream.resource(
      fn -> open(path) end,
      fn io ->
        case :file.read(io, @read_size) do
          {:ok, data} -> {[data], io}
          :eof -> {:halt, io}
          {:error, _posix} -> throw(:unreadable)
        end
      end,
      &:file.close/1
    )
  end

  defp open(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} -> io
      {:error, _posix} -> throw(:unreadable)
    end
  end
end
