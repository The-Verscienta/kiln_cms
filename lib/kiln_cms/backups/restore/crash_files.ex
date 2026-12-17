defmodule KilnCMS.Backups.Restore.CrashFiles do
  @moduledoc """
  Turns off this VM's crash file for the restore preflight (part of #2226),
  and for `bin/backup verify` when it decrypts a backup (#3824).

  While the preflight reads a backup, part of it is in this VM's memory; so
  are a backup key and decrypted plaintext while `verify` decrypts. A crash
  file (`erl_crash.dump`) is a copy of that memory, so it's turned off before
  anything is read. If that fails, nothing is read.

  Erlang reads `ERL_CRASH_DUMP_SECONDS` when it crashes, so setting it to `0`
  here works in a VM that's already running. It stays off until the VM exits.

  It doesn't turn off what the operating system writes when it stops the VM,
  such as a core file or a crash report. `bin/backup preflight` and
  `bin/backup verify` turn off core files for themselves. The Mix tasks
  don't. A crash reporter can be set up
  to run even then. An operator who needs that covered should turn off core
  files and crash reporters on the server.
  """

  @var "ERL_CRASH_DUMP_SECONDS"

  @doc """
  Turn it off, and check that the setting took. `put` is a test seam.
  """
  @spec turn_off((String.t(), String.t() -> term())) :: :ok | {:error, :crash_files_on}
  def turn_off(put \\ &System.put_env/2) do
    put.(@var, "0")
    if System.get_env(@var) == "0", do: :ok, else: {:error, :crash_files_on}
  catch
    # A boundary: whatever went wrong, it may still be on.
    _kind, _reason -> {:error, :crash_files_on}
  end
end
