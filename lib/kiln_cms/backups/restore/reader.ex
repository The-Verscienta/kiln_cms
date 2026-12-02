defmodule KilnCMS.Backups.Restore.Reader do
  @moduledoc """
  Reads what a command prints, up to a byte, line and time limit, for the
  restore preflight (part of #2226): `pg_restore`, whose output can be a
  backup's rows, and `df`.

  It is separate from `KilnCMS.ExternalCommand` so that existing callers keep
  their behavior. It stops the command the same way (see
  `KilnCMS.ExternalCommand`, "How the child is stopped"): the wrapper's
  watcher kills the process group when the port closes, which happens at a
  limit, or when the calling process or the VM dies.

  What it does:

    * **Limits.** Past any of them, the command is stopped and what it had
      printed is dropped. The port delivers output in chunks, so slightly
      more than the limit can be in memory for a moment.
    * **Standard error goes to `/dev/null`**, never into the parsed output.
    * **A failed command returns a code only.** What it printed is dropped,
      even if the output looks complete.
    * **The environment is cleared.** Only `PATH` and the dynamic linker's
      library path are passed on. That removes `SECRET_KEY_BASE`,
      `TOKEN_SIGNING_SECRET`, `DATABASE_URL`, `BACKUP_DATABASE_URL`, every
      `PG*` setting and everything else. `LC_ALL` is `C`, so output doesn't
      depend on the server's language.
    * **Its file size limit is 0**, so the kernel refuses any write that
      would put data in a regular file. It can still create an empty file, so `TMPDIR` is `/dev/null`, where no temporary file can be made,
      and it starts in `/`. Its core file limit is also 0: a crash must not
      leave a backup's rows on disk. If a limit can't be set, the command
      doesn't start.

  Run it inside `KilnCMS.Backups.Restore.Bounded`, so a killed caller takes
  the command with it and nothing it held reaches a log.
  """

  # `KilnCMS.ExternalCommand`'s wrapper, without its fd 4: the program's
  # stderr is the wrapper's own, `/dev/null`. The limits come first and are
  # inherited. Status 125 means the program never started.
  @wrapper ~S"""
  exec 3<&0 </dev/null 2>/dev/null
  kill -0 -"$$" || exit 125
  ulimit -c 0 || exit 125
  ulimit -f 0 || exit 125
  "$@" 3<&- &
  child=$!
  { read -r _ <&3; kill -KILL 0; } >/dev/null &
  watcher=$!
  exec 3<&-
  wait "$child"
  status=$?
  kill -KILL "$watcher"
  wait "$watcher"
  exit "$status"
  """

  @shell "/bin/sh"
  @kept ~w(PATH LD_LIBRARY_PATH)
  @set [{~c"LC_ALL", ~c"C"}, {~c"TMPDIR", ~c"/dev/null"}]

  @type error :: :byte_limit | :line_limit | :timeout | :command_failed

  @doc """
  Run `exe` (an absolute path, never looked up) with `args`, and return what
  it printed if it exited 0 within every limit.

  Options, all required: `:max_bytes`, `:max_lines` (newlines) and `:timeout`
  (milliseconds, for the whole run).
  """
  @spec read(Path.t(), [String.t()], keyword()) :: {:ok, binary()} | {:error, error()}
  def read(exe, args, opts) when is_binary(exe) and is_list(args) do
    if Path.type(exe) != :absolute, do: raise(ArgumentError, "exe must be an absolute path")

    limits = %{
      bytes: Keyword.fetch!(opts, :max_bytes),
      lines: Keyword.fetch!(opts, :max_lines),
      deadline: System.monotonic_time(:millisecond) + Keyword.fetch!(opts, :timeout)
    }

    port =
      Port.open({:spawn_executable, @shell}, [
        :binary,
        :exit_status,
        # `exe` and `args` are `"$@"`, never shell syntax.
        {:args, ["-c", @wrapper, "kiln-read", exe | args]},
        {:env, env()},
        {:cd, "/"}
      ])

    collect(port, [], 0, 0, limits)
  end

  # `false` unsets a variable for the child.
  defp env do
    unset =
      for name <- Map.keys(System.get_env()),
          name not in @kept,
          do: {String.to_charlist(name), false}

    unset ++ @set
  end

  defp collect(port, acc, bytes, lines, limits) do
    receive do
      {^port, {:data, chunk}} ->
        bytes = bytes + byte_size(chunk)
        lines = lines + length(:binary.matches(chunk, "\n"))

        cond do
          bytes > limits.bytes -> stop(port, :byte_limit)
          lines > limits.lines -> stop(port, :line_limit)
          true -> collect(port, [acc, chunk], bytes, lines, limits)
        end

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(acc)}

      {^port, {:exit_status, _status}} ->
        {:error, :command_failed}
    after
      max(limits.deadline - System.monotonic_time(:millisecond), 0) -> stop(port, :timeout)
    end
  end

  # Closing the port is what stops the command. What it already sent is
  # dropped, so none of it stays in the caller's mailbox.
  defp stop(port, reason) do
    close(port)
    drain(port)
    {:error, reason}
  end

  defp close(port) do
    Port.close(port)
  rescue
    # Already closed: the command exited as the limit was reached.
    ArgumentError -> true
  end

  defp drain(port) do
    receive do
      {^port, _anything} -> drain(port)
    after
      0 -> :ok
    end
  end
end
