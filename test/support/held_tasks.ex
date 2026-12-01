defmodule KilnCMS.Test.HeldTasks do
  @moduledoc """
  A task supervisor whose tasks start and then never run, as on a node too busy
  to get to them. They can still be stopped.

  It passes each request on to a `Task.Supervisor` of its own and suspends what
  that starts before it answers. A task first waits for what it is to run,
  which is only sent after that answer, so it runs nothing.
  """
  use GenServer

  @doc "Starts one, to pass as a `task_supervisor`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(_arg), do: Task.Supervisor.start_link()

  @impl true
  def handle_call(request, _from, tasks) do
    case GenServer.call(tasks, request) do
      {:ok, task} = started ->
        true = :erlang.suspend_process(task)
        {:reply, started, tasks}

      refused ->
        {:reply, refused, tasks}
    end
  end
end
