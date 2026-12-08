defmodule KilnCMS.Jobs.Logger do
  @moduledoc """
  Logs Oban's job lifecycle without the jobs' arguments (#3668).

  Attached by `KilnCMS.Application` in place of
  `Oban.Telemetry.attach_default_logger/1`, so a failing job (a misconfigured
  mailer, say) still shows up in the log rather than only in `oban_jobs`.
  Oban's own logger writes every job's `args`, `meta` and `tags` on each start
  and stop, and a mail job's args name its recipient's address. This handler
  writes the same events in the same shape (a JSON object with
  `"source":"oban"`, logged under the `[:oban]` domain), keeping only:

    * `worker`, `queue`, `id`, `attempt` and `max_attempts` of the job;
    * `state`, `duration` and `queue_time` (microseconds) when it stops;
    * for an exception, its `error_kind` and the `error` banner, scrubbed.

  `args`, `meta`, `tags` and the job's stored `errors` are never written.

  An exception's message can quote the values it failed on, which in a job
  are its arguments: a `FunctionClauseError` blamed with its arguments, a
  `MatchError` or `CaseClauseError` with the term it could not match, a
  `KeyError` with the map, an `{:error, reason}` return that Oban wraps in
  `Oban.PerformError`. So the arguments of a `FunctionClauseError` and the map
  of a `KeyError` are dropped, the message of an exception that exists to
  quote a term, and of a `throw`, is withheld, and every message has email
  addresses replaced with `<redacted>` and is cut to 1,000 characters.

  The notifier, peer, plugin, queue and stager events Oban's logger covers
  carry no job arguments (job ids at most), and are logged as Oban logs them.

  Lifecycle lines are logged at `:level` (default `:info`, as before), an
  exception at `:exception_level` (default `:warning`), so a failure stands out
  from the start and stop lines around it.
  """
  require Logger

  @handler_id "kiln-job-logger"

  @events [
    [:oban, :job, :start],
    [:oban, :job, :stop],
    [:oban, :job, :exception],
    [:oban, :notifier, :switch],
    [:oban, :peer, :election, :stop],
    [:oban, :plugin, :exception],
    [:oban, :plugin, :stop],
    [:oban, :queue, :shutdown],
    [:oban, :stager, :switch]
  ]

  @max_error_length 1_000

  # Exceptions whose message is the term they failed on. Their message is
  # withheld whole: what they quote is, in a job, the job's arguments.
  @term_quoting [
    BadArityError,
    BadBooleanError,
    BadFunctionError,
    BadMapError,
    BadStructError,
    CaseClauseError,
    CondClauseError,
    MatchError,
    Protocol.UndefinedError,
    TryClauseError,
    WithClauseError
  ]

  @email ~r/[^\s@<>"'`,;:()\[\]{}]+@[^\s@<>"'`,;:()\[\]{}]+\.[^\s@<>"'`,;:()\[\]{}]+/u

  @typedoc "`:level` for lifecycle lines, `:exception_level` for a job or plugin exception."
  @type opts :: [level: Logger.level(), exception_level: Logger.level()]

  @doc "Attach the handler to every Oban instance's events; see the moduledoc."
  @spec attach(opts()) :: :ok | {:error, :already_exists}
  def attach(opts \\ []) do
    config = %{
      level: Keyword.get(opts, :level, :info),
      exception_level: Keyword.get(opts, :exception_level, :warning)
    }

    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, config)
  end

  @doc "Detach what `attach/1` attached."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc false
  @spec handle_event([atom()], map(), map(), map()) :: :ok
  def handle_event([:oban, :job, event], measure, %{job: job} = meta, config) do
    details = %{
      attempt: job.attempt,
      id: job.id,
      max_attempts: job.max_attempts,
      queue: job.queue,
      worker: job.worker
    }

    {level, extra} =
      case event do
        :start ->
          {config.level, %{event: "job:start", system_time: measure.system_time}}

        :stop ->
          {config.level,
           %{
             event: "job:stop",
             duration: convert(measure.duration),
             queue_time: convert(measure.queue_time),
             state: meta.state
           }}

        :exception ->
          {config.exception_level,
           %{
             event: "job:exception",
             error_kind: meta.kind,
             error: error_banner(meta.kind, meta.reason),
             duration: convert(measure.duration),
             queue_time: convert(measure.queue_time),
             state: meta.state
           }}
      end

    log(level, fn -> Map.merge(details, extra) end)
  end

  def handle_event([:oban, :notifier, :switch], _measure, %{status: status}, config) do
    message =
      case status do
        :isolated ->
          "notifier can't receive messages from any nodes, functionality degraded"

        :solitary ->
          "notifier only receiving messages from its own node, functionality may be degraded"

        :clustered ->
          "notifier is receiving messages from other nodes"
      end

    log(config.level, fn ->
      %{event: "notifier:switch", connectivity_status: status, message: message}
    end)
  end

  def handle_event([:oban, :peer, :election, :stop], _measure, meta, config) do
    %{leader: leader, was_leader: was_leader} = meta

    message =
      cond do
        leader and not was_leader -> "peer became leader"
        not leader and was_leader -> "peer is no longer leader"
        true -> nil
      end

    if message do
      log(config.level, fn ->
        %{
          event: "peer:election",
          leader: leader,
          message: message,
          node: meta.conf.node,
          was_leader: was_leader
        }
      end)
    else
      :ok
    end
  end

  def handle_event([:oban, :plugin, :exception], measure, meta, config) do
    {kind, reason} =
      case meta do
        %{kind: kind, reason: reason} -> {kind, reason}
        %{error: error} -> {:error, error}
      end

    log(config.exception_level, fn ->
      %{
        duration: convert(measure.duration),
        error_kind: kind,
        error: error_banner(kind, reason),
        event: "plugin:exception",
        plugin: inspect(meta.plugin)
      }
    end)
  end

  def handle_event([:oban, :plugin, :stop], measure, %{conf: conf, plugin: plugin} = meta, config) do
    # Oban's plugins report counts and job ids here (`format_logger_output/2`).
    if function_exported?(plugin, :format_logger_output, 2) do
      log(config.level, fn ->
        %{event: "plugin:stop", plugin: inspect(plugin), duration: convert(measure.duration)}
        |> Map.merge(plugin.format_logger_output(conf, meta))
        |> Map.merge(plugin_error(meta))
      end)
    else
      :ok
    end
  end

  def handle_event([:oban, :queue, :shutdown], measure, %{orphaned: [_ | _]} = meta, config) do
    log(config.level, fn ->
      %{
        elapsed: measure.elapsed,
        event: "queue:shutdown",
        orphaned: meta.orphaned,
        queue: meta.queue,
        message: "jobs were orphaned because they didn't finish executing in the allotted time"
      }
    end)
  end

  def handle_event([:oban, :stager, :switch], _measure, %{mode: mode}, config) do
    message =
      case mode do
        :local ->
          "job staging switched to local mode. local mode polls for jobs for every queue; " <>
            "restore global mode with a functional notifier"

        :global ->
          "job staging switched back to global mode"
      end

    log(config.level, fn -> %{event: "stager:switch", mode: mode, message: message} end)
  end

  def handle_event(_event, _measure, _meta, _config), do: :ok

  @doc """
  The `"** (Module) message"` banner of a job's failure, with nothing in it
  that could quote the job's arguments; see the moduledoc.
  """
  @spec error_banner(atom(), term()) :: String.t()
  def error_banner(:error, %module{__exception__: true} = exception) do
    "** (#{inspect(module)}) " <> scrub(exception_message(exception))
  end

  def error_banner(:throw, _value), do: "** (throw) value withheld"
  def error_banner(kind, reason), do: scrub(Exception.format_banner(kind, reason))

  defp exception_message(%FunctionClauseError{} = error),
    do: safe_message(%{error | args: nil, kind: nil, clauses: nil})

  defp exception_message(%KeyError{} = error), do: safe_message(%{error | term: nil})
  defp exception_message(%module{}) when module in @term_quoting, do: "message withheld"
  defp exception_message(exception), do: safe_message(exception)

  # A custom exception's `message/1` can raise on a struct it did not expect;
  # the log line must still be written.
  defp safe_message(exception) do
    Exception.message(exception)
  rescue
    _ -> "message unavailable"
  end

  defp scrub(message) do
    message = Regex.replace(@email, message, "<redacted>")

    if String.length(message) > @max_error_length,
      do: String.slice(message, 0, @max_error_length) <> "…",
      else: message
  end

  defp plugin_error(%{error: error}), do: %{error: error_banner(:error, error)}
  defp plugin_error(_meta), do: %{}

  # `domain: [:oban]`, as Oban's logger tags its lines, so a handler or filter
  # keyed on the domain still finds them. It is a logger option, not metadata
  # for the formatter to print.
  defp log(level, fun) do
    # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
    Logger.log(
      level,
      fn -> fun.() |> Map.put(:source, "oban") |> JSON.encode_to_iodata!() end,
      domain: [:oban]
    )
  end

  defp convert(value), do: System.convert_time_unit(value, :native, :microsecond)
end
