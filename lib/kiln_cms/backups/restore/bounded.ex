defmodule KilnCMS.Backups.Restore.Bounded do
  @moduledoc """
  Runs a function in a process of its own, with a deadline, for the restore
  preflight (part of #2226).

    * Past the deadline the process is killed. Any child command it started
      goes with it (`KilnCMS.Backups.Restore.Reader`), and so does its
      database connection. This also limits the wait for a connection, which
      no statement timeout covers.
    * If the caller is killed, the process is killed too.
    * A raise, throw or exit becomes `{:error, :crashed}`, and its reason is
      dropped here, so nothing about the work reaches a log.
    * Nothing the process itself logs is written, whatever the log level.
      This doesn't change how other processes log.
  """

  @doc """
  `{:ok, result}`, `{:error, :timeout}` after `timeout` milliseconds, or
  `{:error, :crashed}`.
  """
  @spec run((-> result), pos_integer()) :: {:ok, result} | {:error, :timeout | :crashed}
        when result: term()
  def run(fun, timeout) when is_function(fun, 0) and is_integer(timeout) and timeout > 0 do
    caller = self()
    ref = make_ref()
    # As `Task` does, so a test's database sandbox is found.
    callers = [caller | Process.get(:"$callers", [])]

    {worker, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        Logger.put_process_level(self(), :none)
        watch(caller, self())
        send(caller, {ref, guarded(fun)})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :crashed}
    after
      timeout ->
        stop(worker, monitor)
        flush(ref)
        {:error, :timeout}
    end
  end

  # The boundary the moduledoc describes: nothing about the failure leaves.
  defp guarded(fun) do
    {:ok, fun.()}
  catch
    _kind, _reason -> {:error, :crashed}
  end

  # Started by the worker before its work, so there is no moment when a
  # killed caller would leave it running. A caller that is already gone is
  # reported at once.
  defp watch(caller, worker) do
    spawn(fn ->
      caller_ref = Process.monitor(caller)
      worker_ref = Process.monitor(worker)

      receive do
        {:DOWN, ^caller_ref, :process, _pid, _reason} -> Process.exit(worker, :kill)
        {:DOWN, ^worker_ref, :process, _pid, _reason} -> :ok
      end
    end)
  end

  defp stop(worker, monitor) do
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end
  end

  # A result sent just before the kill.
  defp flush(ref) do
    receive do
      {^ref, _result} -> :ok
    after
      0 -> :ok
    end
  end
end
