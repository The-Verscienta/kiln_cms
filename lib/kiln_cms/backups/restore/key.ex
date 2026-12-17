defmodule KilnCMS.Backups.Restore.Key do
  @moduledoc """
  The key `bin/backup verify` and `bin/backup preflight` decrypt an encrypted
  backup with (#3824, ADR 0112), in this order:

    1. `--identity-file PATH`: an age post-quantum identity file
       (`age-keygen -pq`), read by `read_file/1`.
    2. Else, on a node in key mode, the configured key
       (`KilnCMS.Backups.Crypt.Config.identity/0`, `BACKUP_ENCRYPTION_KEY` or
       `BACKUP_ENCRYPTION_KEY_FILE`).
    3. Else none: an encrypted file is not decrypted, as before.

  The key's text never leaves `read_file/1`: it returns the parsed
  `KilnCMS.Backups.Crypt.Identity` (whose `inspect/2` hides it) or a code, and
  nothing it fails on is logged or re-raised. Callers read it only once this
  VM's crash file is off and their process logs nothing
  (`KilnCMS.Backups.Restore.CrashFiles`, `KilnCMS.Backups.Restore.Bounded`).
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Config, Identity}

  # An identity file is one key and a few comment lines.
  @max_bytes 64 * 1024

  @type file_error :: :identity_file_unreadable | :identity_file_invalid

  @doc """
  The identity to decrypt with: from `path` when one is given, else the
  configured key in key mode (`{:error, :key_unreadable}` when it can't be
  read now), else `:none`.
  """
  @spec resolve(Path.t() | nil) ::
          {:ok, Identity.t()} | :none | {:error, file_error() | :key_unreadable}
  def resolve(nil) do
    if Config.mode() == :key do
      case Config.identity() do
        {:ok, identity} -> {:ok, identity}
        {:error, _reason} -> {:error, :key_unreadable}
      end
    else
      :none
    end
  end

  def resolve(path) when is_binary(path), do: read_file(path)

  @doc """
  Read and parse the identity file at `path`. `{:error,
  :identity_file_unreadable}` when it can't be read,
  `{:error, :identity_file_invalid}` when it doesn't hold exactly one age
  post-quantum identity (or is over 64 KiB). Catches everything: whatever
  fails, only one of those codes leaves.
  """
  @spec read_file(Path.t()) :: {:ok, Identity.t()} | {:error, file_error()}
  def read_file(path) when is_binary(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          case :file.read(io, @max_bytes + 1) do
            {:ok, text} when byte_size(text) <= @max_bytes -> parse(text)
            {:ok, _too_long} -> {:error, :identity_file_invalid}
            :eof -> {:error, :identity_file_invalid}
            {:error, _posix} -> {:error, :identity_file_unreadable}
          end
        after
          :file.close(io)
        end

      {:error, _posix} ->
        {:error, :identity_file_unreadable}
    end
  catch
    # A boundary: the key's text may be in what was raised.
    _kind, _reason -> {:error, :identity_file_unreadable}
  end

  defp parse(text) do
    case Crypt.parse_identity(text) do
      {:ok, identity} -> {:ok, identity}
      {:error, _reason} -> {:error, :identity_file_invalid}
    end
  end
end
