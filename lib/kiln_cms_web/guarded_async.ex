defmodule KilnCMSWeb.GuardedAsync do
  @moduledoc """
  `start_async/3` for a LiveView's work that reads site content (#3881). The
  view hears of it in `c:Phoenix.LiveView.handle_async/3`, as
  `{:ok, {:done, result}}` or `{:ok, :stopped}`.

  A task that raises takes its reason with it: into the task's crash report and
  into `handle_async/3`. What a cast or a query raises may quote a stored value,
  so here it stops, and only its kind is logged.

  The work speaks the view's language. It asks for whatever else it needs of the
  view (the actor, the tenant, the request) before it starts: the function must
  close over those and not over the socket.

    * `start/4` for work that is of no use without the view. It ends when the
      view does, so a transaction it is in rolls back.
    * `start_detached/4` for work that saves. It runs under
      `KilnCMS.TaskSupervisor`, not linked to the view, and goes on without it:
      what follows a commit (cache busts, re-fires, the audit event) is not lost
      because somebody closed a page. It ends early only with the node, and a
      transaction still open then rolls back.
  """

  import Phoenix.LiveView, only: [start_async: 3]

  alias Phoenix.LiveView.Socket

  require Logger

  @doc "Runs `fun` for as long as the view is there. `what` names it in the log."
  @spec start(Socket.t(), term(), String.t(), (-> term())) :: Socket.t()
  def start(socket, name, what, fun) do
    work = guarded(what, fun)
    start_async(socket, name, work)
  end

  @doc "Runs `fun` to its end, whether the view is there or not. `what` names it in the log."
  @spec start_detached(Socket.t(), term(), String.t(), (-> term())) :: Socket.t()
  def start_detached(socket, name, what, fun) do
    work = guarded(what, fun)
    start_async(socket, name, fn -> wait_for(what, work) end)
  end

  # The view's own task does nothing but wait, and may end at any time.
  defp wait_for(what, work) do
    task = Task.Supervisor.async_nolink(KilnCMS.TaskSupervisor, work)

    case Task.yield(task, :infinity) do
      {:ok, answer} -> answer
      # Killed: `work` catches everything else.
      {:exit, _reason} -> stopped(what, "killed")
    end
  rescue
    # `async_nolink/2` raises when the supervisor has no room.
    RuntimeError -> stopped(what, "no room to start")
  end

  defp guarded(what, fun) do
    locale = Gettext.get_locale(KilnCMSWeb.Gettext)

    fn ->
      Gettext.put_locale(KilnCMSWeb.Gettext, locale)
      run(what, fun)
    end
  end

  defp run(what, fun) do
    {:done, fun.()}
  rescue
    error -> stopped(what, inspect(error.__struct__))
  catch
    kind, _reason -> stopped(what, to_string(kind))
  end

  defp stopped(what, kind) do
    Logger.error("#{what} stopped before it finished: #{kind}")
    :stopped
  end
end
