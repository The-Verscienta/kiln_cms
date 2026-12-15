defmodule KilnCMS.Test.CryptoTLSTrace do
  @moduledoc """
  Which `KilnCMS.Crypto.TLS` functions a piece of code calls, and with which
  link (#3821). This is how the tests prove each TLS call site goes through
  that module without giving production code a hook of its own.

  The calls are traced in the calling process only, and in the processes it
  spawns while `fun` runs. A test using this must be `async: false`: the
  trace pattern is global to the VM.
  """

  @module KilnCMS.Crypto.TLS

  @doc """
  Runs `fun` and returns `{result, calls}`, where `calls` lists each call to
  `KilnCMS.Crypto.TLS` as `{function, args}`, in order.
  """
  @spec calls((-> result)) :: {result, [{atom(), list()}]} when result: term()
  def calls(fun) do
    Code.ensure_loaded!(@module)
    # A process does not receive its own trace messages, so a collector does.
    collector = spawn_link(&collect/0)
    :erlang.trace_pattern({@module, :_, :_}, true, [:global])
    :erlang.trace(self(), true, [:call, :set_on_spawn, {:tracer, collector}])

    result =
      try do
        fun.()
      rescue
        error ->
          Process.unlink(collector)
          Process.exit(collector, :kill)
          reraise error, __STACKTRACE__
      after
        :erlang.trace(self(), false, [:call, :set_on_spawn])
        :erlang.trace_pattern({@module, :_, :_}, false, [:global])
      end

    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      5_000 -> raise "trace messages were not delivered"
    end

    send(collector, {:calls, self()})

    receive do
      {:calls, ^collector, calls} -> {result, calls}
    after
      5_000 -> raise "the trace collector did not answer"
    end
  end

  @doc "The links `calls` passed to `function`, in order."
  @spec links([{atom(), list()}], atom()) :: [atom()]
  def links(calls, function),
    do: for({^function, [link | _rest]} <- calls, do: link)

  defp collect(acc \\ []) do
    receive do
      {:trace, _pid, :call, {@module, function, args}} -> collect([{function, args} | acc])
      {:calls, from} -> send(from, {:calls, self(), Enum.reverse(acc)})
    end
  end
end
