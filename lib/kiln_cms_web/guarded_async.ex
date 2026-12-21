defmodule KilnCMSWeb.GuardedAsync do
  @moduledoc """
  The function a LiveView hands to `start_async/3` for work that reads site
  content (#3881).

  A task that raises takes its reason with it: into the task's crash report and
  into `c:Phoenix.LiveView.handle_async/3`. What a cast or a query raises may
  quote a stored value, so here it stops, and only its kind is logged.
  """

  require Logger

  @doc """
  Runs `fun` and answers `{:done, result}`, or `:stopped` when it raised, threw
  or exited. `what` names the work in the log.
  """
  @spec run(String.t(), (-> result)) :: {:done, result} | :stopped when result: term()
  def run(what, fun) do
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
