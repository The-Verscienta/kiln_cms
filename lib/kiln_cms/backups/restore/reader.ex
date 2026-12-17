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

  ## Standard input

  `read/3` gives the command no input. `read_stdin/4` streams one into it:
  the decrypted plaintext of an encrypted backup (#3824), which never touches
  the disk. The same limits apply, and also:

    * **Its length is known first.** The wrapper passes exactly that many
      bytes on (`head -c`), then closes the command's input, so it sees the
      end of its input without the port closing.
    * **A linked process feeds it**, chunk by chunk as the stream yields
      them, so memory stays bounded. A command that stops reading early
      (`pg_restore --list` stops after the table of contents) is normal: the
      rest is drained and dropped. Input that fails part way (a decryption
      error), or ends short of or past its length, is `:input_failed`, and
      what the command printed is dropped. A command that exits 0 counts
      only once the feeder has said how its input went.
    * **The caller's death takes it down.** The wrapper's watcher can't
      always see the port close here: it reads the same pipe as the input,
      and a command that stops reading leaves the input's copier blocked
      (`head`, writing). So the Erlang side kills the command's process group
      itself (`kill -s KILL`, on the wrapper's own group): when a limit stops
      it, and, from a guard process that monitors the caller, when the caller
      dies. The feeder is linked to the caller and dies with it.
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

  # As `@wrapper`, with standard input passed on. fd 3 is the port's input.
  # `head` passes exactly `$len` bytes from it into a pipe to the program,
  # then the pipe closes: the program sees the end of its input. A background
  # `cat` then drains fd 3 until the port closes, and kills the process group:
  # the same watcher, started once `head` is done. It also keeps fd 3 open, so
  # a write from the feeder never fails while the status is on its way. A
  # program that stops reading early ends `head` with SIGPIPE at its next
  # write; the status is the program's own (the pipeline's last command). If
  # the port closes while `head` is reading, `head` ends, the program sees the
  # end of its input, and the watcher kills them at once.
  @stdin_wrapper ~S"""
  exec 3<&0 </dev/null 2>/dev/null
  kill -0 -"$$" || exit 125
  ulimit -c 0 || exit 125
  ulimit -f 0 || exit 125
  len=$1
  shift
  { head -c "$len" <&3; exec >/dev/null; { cat <&3; kill -KILL 0; } & } | "$@" 3<&-
  """

  @shell "/bin/sh"
  @kept ~w(PATH LD_LIBRARY_PATH)
  @set [{~c"LC_ALL", ~c"C"}, {~c"TMPDIR", ~c"/dev/null"}]

  @type error :: :byte_limit | :line_limit | :timeout | :command_failed

  @typedoc """
  Standard input for `read_stdin/4`: its exact length in bytes, and an
  enumerable of binaries that yields that many.
  """
  @type input :: {non_neg_integer(), Enumerable.t()}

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

  @doc """
  `read/3`, with `input` (`t:input/0`) on the command's standard input; see
  "Standard input" in the moduledoc. `:timeout` may also be `:infinity`.

  `{:error, :input_failed}` when the input raised, or yielded more or fewer
  bytes than its length, before the command exited.
  """
  @spec read_stdin(Path.t(), [String.t()], input(), keyword()) ::
          {:ok, binary()} | {:error, error() | :input_failed}
  def read_stdin(exe, args, {length, input}, opts)
      when is_binary(exe) and is_list(args) and is_integer(length) and length >= 0 do
    if Path.type(exe) != :absolute, do: raise(ArgumentError, "exe must be an absolute path")
    ref = make_ref()

    limits = %{
      bytes: Keyword.fetch!(opts, :max_bytes),
      lines: Keyword.fetch!(opts, :max_lines),
      deadline: deadline(Keyword.fetch!(opts, :timeout)),
      input: {ref, length}
    }

    port =
      Port.open({:spawn_executable, @shell}, [
        :binary,
        :exit_status,
        # `exe` and `args` are `"$@"`, never shell syntax; `length` is digits.
        {:args, ["-c", @stdin_wrapper, "kiln-read", Integer.to_string(length), exe | args]},
        {:env, env()},
        {:cd, "/"}
      ])

    # The guard first: from here on the caller's death kills the group.
    # Until the feeder starts, nothing can block the wrapper's copier, so a
    # caller that dies before this line closes the port, and the copier's
    # end of input ends the wrapper (as for `read/3`). The wrapper leads its
    # own process group (it checks), so its pid is the group's id.
    group = os_pid(port)
    guard = guard(port, group, self())

    # Not linked: once the group is killed, a write to its input ends the
    # port with `:epipe`, which through a link would end the caller. A
    # monitor says when it is gone instead.
    monitor = Port.monitor(port)
    Process.unlink(port)
    feeder = feed(port, input, self(), ref)

    try do
      collect(port, [], 0, 0, Map.merge(limits, %{group: group, monitor: monitor}))
    after
      Process.unlink(feeder)
      Process.exit(feeder, :kill)
      Process.exit(guard, :kill)
      Process.demonitor(monitor, [:flush])
      flush(ref)
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # `nil` when the wrapper has already exited and the port with it.
  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> nil
    end
  end

  # Kills the command's group and closes the port if the caller dies before
  # `read_stdin/4` returns (it kills this process when it does). Not linked,
  # so it outlives the caller.
  defp guard(port, group, caller) do
    spawn(fn ->
      ref = Process.monitor(caller)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} ->
          kill_group(group)
          close(port)
      end
    end)
  end

  # Sends the input to the port and always reports, once: `{:fed, sent}`
  # when the input ended, `{:closed, sent}` when the port closed first (the
  # command exited; its status is what counts), or `:input_failed`. `sent`
  # counts the bytes the port took. Linked to the caller, so it dies with it;
  # a process suspended on a busy port can still be killed. Nothing it fails
  # on reaches a log: the reason could hold the input.
  defp feed(port, input, caller, ref) do
    spawn_link(fn ->
      Logger.put_process_level(self(), :none)

      report =
        try do
          {:fed, Enum.reduce(input, 0, &send_chunk(port, &1, &2))}
        catch
          :throw, {:port_closed, sent} -> {:closed, sent}
          _kind, _reason -> :input_failed
        end

      send(caller, {ref, report})
    end)
  end

  # The wrapper and everything it started. Its pid can't be reused while the
  # group has a member, and the group outlives the port only when something
  # in it is stuck, which is when this runs.
  defp kill_group(nil), do: :ok

  defp kill_group(group) do
    port =
      Port.open({:spawn_executable, @shell}, [
        :binary,
        :exit_status,
        {:args,
         ["-c", ~S(kill -s KILL -- "-$1" 2>/dev/null), "kiln-kill", Integer.to_string(group)]},
        {:env, env()},
        {:cd, "/"}
      ])

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      5_000 -> :ok
    end
  end

  # The bytes sent so far, with this chunk's once the port took it.
  defp send_chunk(port, chunk, sent) do
    Port.command(port, chunk)
    sent + IO.iodata_length(chunk)
  rescue
    # The command exited and the port closed.
    ArgumentError -> throw({:port_closed, sent})
  end

  defp flush(ref) do
    receive do
      {^ref, _report} -> flush(ref)
    after
      0 -> :ok
    end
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
          bytes > limits.bytes -> stop(port, :byte_limit, limits)
          lines > limits.lines -> stop(port, :line_limit, limits)
          true -> collect(port, [acc, chunk], bytes, lines, limits)
        end

      {^port, {:exit_status, 0}} ->
        finished(limits, IO.iodata_to_binary(acc))

      {^port, {:exit_status, _status}} ->
        {:error, :command_failed}

      # Gone without a status: its input's readers were killed.
      {:DOWN, monitor, :port, ^port, _reason}
      when is_map_key(limits, :monitor) and limits.monitor == monitor ->
        {:error, :command_failed}

      {ref, report} when is_map_key(limits, :input) and elem(limits.input, 0) == ref ->
        if fed?(report, limits.input),
          do: collect(port, acc, bytes, lines, Map.put(limits, :report, report)),
          else: stop(port, :input_failed, limits)
    after
      wait(limits.deadline) -> stop(port, :timeout, limits)
    end
  end

  defp wait(:infinity), do: :infinity
  defp wait(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The input ended at its length, or the command stopped reading before
  # it had more: a port that closed early took no more than the length.
  defp fed?({:fed, sent}, {_ref, length}), do: sent == length
  defp fed?({:closed, sent}, {_ref, length}), do: sent <= length
  defp fed?(_failed, _input), do: false

  # A command that exited 0 counts only once the feeder has said how its
  # input went: input that failed, or was too long or too short, fails it,
  # since what it read may not be what it was meant to. The feeder always
  # reports, at the latest one chunk after the port closed; one that hasn't
  # within `@report_ms` fails it too.
  @report_ms 5_000
  defp finished(%{input: {ref, _length} = input} = limits, output) do
    report =
      Map.get_lazy(limits, :report, fn ->
        receive do
          {^ref, report} -> report
        after
          @report_ms -> :no_report
        end
      end)

    if fed?(report, input), do: {:ok, output}, else: {:error, :input_failed}
  end

  defp finished(_limits, output), do: {:ok, output}

  # Closing the port is what stops the command. With standard input, the
  # group is killed first (see the moduledoc), and its status awaited, so no
  # message from it can arrive after this returns. What it already sent is
  # dropped, so none of it stays in the caller's mailbox.
  defp stop(port, reason, %{group: group, monitor: monitor}) do
    kill_group(group)
    await_exit(port, monitor)
    close(port)
    drain(port)
    {:error, reason}
  end

  defp stop(port, reason, _limits) do
    close(port)
    drain(port)
    {:error, reason}
  end

  defp await_exit(port, monitor) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {^port, _data} -> await_exit(port, monitor)
      {:DOWN, ^monitor, :port, ^port, _reason} -> :ok
    after
      5_000 -> :ok
    end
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
