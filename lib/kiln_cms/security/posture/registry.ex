defmodule KilnCMS.Security.Posture.Registry do
  @moduledoc """
  The checks a posture report runs (#2252): the core's own, then every
  installed plugin's `c:Kiln.Plugin.security_checks/0`, then `checks:` from
  `KilnCMS.Security.Posture`'s config (a test seam, not a plugin path).

  Each is resolved with `Kiln.Security.Check.describe/1`. A module that does
  not conform is left out and logged. Ids are unique: a core check always
  wins, a plugin may not take an id under `core.`, and of two plugins
  answering to one id the first registered wins (`mix kiln.plugins.doctor`
  reports the collision). A plugin compiled against a `kiln_plugin` older than
  1.4 has no such callback and contributes none, and a callback that raises
  contributes none rather than taking the page down.

  The metadata (`title/0`, `description/0`) is read on every report, in the
  reader's locale, so a translated title follows the page. Text that is not
  valid UTF-8 has its bad bytes replaced (U+FFFD) rather than the check being
  left out, and a plugin name that is not valid UTF-8 is replaced by the
  plugin's module name, so a report always encodes.

  ## A plugin's metadata is read under a deadline (#2523)

  The core's own checks are described in the caller. Everything else (each
  plugin's `security_checks/0`, `name/0` and its checks' metadata callbacks,
  and each `checks:` module) is read in a task under
  `KilnCMS.Security.Posture.TaskSupervisor`, one per plugin, with a deadline
  of 1000 ms and the reader's locale set for every Gettext backend (so a
  plugin's own `gettext` translates too). A plugin whose metadata blocks
  past the deadline (or crashes, or finds no free task) is killed, logged,
  and answered by `read/1` as unread: its checks are replaced in the report
  by one `core.plugin_checks_unread` line that could not run, so it can
  neither hang the page, hold one of the site's report slots, nor leave the
  page green.

  A `security_checks/0` that raises, or answers something that is not a list,
  is logged once per plugin on each node (`mix kiln.plugins.doctor` names it
  too); the plugin then contributes no checks.

  ## Callers outside a report (#3812)

  System's plugin list (`Kiln.Plugins.manifests/0`) and
  `mix kiln.plugins.doctor` read the same metadata through `of_plugins/2` and
  `bounded_read/2`: the same deadline, in processes nobody supervises, so a
  plugin whose callback blocks can hang neither the page nor the doctor.
  `of_plugins/2` says, per plugin, whether its checks could be read, so the
  plugin list can tell "couldn't be read" from "contributes none" (#3846);
  the doctor names a plugin by `plugin_name/1` read the same way. Readers keep
  the caller's `Logger.metadata/0`, and a plugin or `checks:` module that
  cannot be read is logged once per node, however many reports read it.
  """

  require Logger

  alias KilnCMS.FetchError
  alias KilnCMS.Security.Posture.Checks

  @core [
    Checks.SecondFactor,
    Checks.SecondFactorRequired,
    Checks.IdleTimeout,
    Checks.SecurityAlerts,
    Checks.AdminAllowlist,
    Checks.BreachedPasswords,
    Checks.SiteHumanVerification,
    Checks.OperatorSecondFactor,
    Checks.Transport,
    Checks.PostQuantum,
    Checks.ExposedEndpoints,
    Checks.ApiKeys,
    Checks.HumanVerification,
    Checks.Release,
    Checks.CoreSecurityNotices,
    Checks.PreOperationBackups,
    Checks.AntiVirus,
    Checks.FormFileUploads,
    Checks.PluginHealth
  ]

  @min_timeout 100
  @max_timeout 5000
  @describe_timeout 1000

  @typedoc "A check as the runner uses it."
  @type descriptor :: %{
          module: module(),
          id: String.t(),
          title: String.t(),
          description: String.t() | nil,
          scope: :site | :deployment,
          timeout: pos_integer(),
          source: :core | {:plugin, String.t()} | :config
        }

  @doc "The core's own check modules."
  @spec core() :: [module()]
  def core, do: @core

  @doc """
  The check modules installed plugins contribute, in registration order, each
  plugin's read under the deadline (`of_plugins/2`).
  """
  @spec plugin_checks() :: [module()]
  def plugin_checks, do: Kiln.Plugins.all() |> of_plugins() |> Enum.flat_map(&elem(&1, 1))

  @typedoc """
  Whether a plugin's `security_checks/0` could be read (#3846): `:ok`, or
  `{:unread, why}` when it overran the deadline or crashed the process reading
  it. An unread plugin's checks are `[]`, which is not the same as having none.
  """
  @type read_status :: :ok | {:unread, :timeout | :crashed}

  @doc """
  What each of `plugins` contributes (`of_plugin/1`), every plugin read at
  once in a process of its own under one deadline (`bounded_read/2`), in the
  order given, with whether it could be read (`t:read_status/0`). A plugin
  whose `security_checks/0` overruns the deadline or crashes the process
  reading it contributes nothing, is marked unread, and is logged once per
  plugin on this node (#3812, #3846).

  For callers outside `read/1`: System's plugin list (`Kiln.Plugins.manifests/0`)
  and `mix kiln.plugins.list`. Options: `:timeout` (default
  #{@describe_timeout} ms).
  """
  @spec of_plugins([module()], keyword()) :: [{module(), [module()], read_status()}]
  def of_plugins(plugins, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @describe_timeout)

    plugins
    |> Enum.map(fn plugin -> fn -> of_plugin(plugin) end end)
    |> bounded_read(timeout)
    |> Enum.zip_with(plugins, fn result, plugin ->
      {checks, status} = checks_read(plugin, result, timeout)
      {plugin, checks, status}
    end)
  end

  @doc """
  `plugin`'s checks and `t:read_status/0` from what `bounded_read/2` answered
  for a `fn -> of_plugin(plugin) end` read under `timeout`, logged once per
  plugin on this node when it could not be read. For a caller that reads
  the checks in the same `bounded_read/2` as other plugin metadata
  (`Kiln.Plugins.manifests/1`).
  """
  @spec checks_read(module(), bounded(), pos_integer()) :: {[module()], read_status()}
  def checks_read(_plugin, {:ok, checks}, _timeout), do: {checks, :ok}

  def checks_read(plugin, {:error, :timeout}, timeout) do
    log_once(
      plugin,
      "took longer than #{timeout} ms; the plugin contributes no security checks"
    )

    {[], {:unread, :timeout}}
  end

  def checks_read(plugin, {:error, {:crashed, why}}, _timeout) do
    log_once(plugin, "failed (#{why}); the plugin contributes no security checks")
    {[], {:unread, :crashed}}
  end

  @typedoc "What `bounded_read/2` answers for one function."
  @type bounded :: {:ok, term()} | {:error, :timeout | {:crashed, String.t()}}

  @doc """
  Runs each of `funs` at once, each in a process of its own, and answers, in
  order, `{:ok, what it returned}`, `{:error, :timeout}` for one still running
  `timeout` ms after the call began (it is killed), or `{:error, {:crashed,
  why}}` for one that raised, threw, exited, or was taken down by a process it
  linked.

  Supervisor-free (#3812): it needs no running application, so
  `mix kiln.plugins.doctor` can use it as well as a LiveView. The readers are
  monitored, never linked, so nothing a plugin does reaches the caller, and
  each carries its own kill timer, so it dies on time even if the caller is
  gone. They inherit the caller's `$callers`, so test stubs and sandboxes
  follow them, and its `Logger.metadata/0` (#3846), so what a plugin logs
  keeps the request's `request_id`. `read/1` keeps its supervised tasks: it
  also needs to know when no task is free.

  `why` names what a function raised, threw or exited with, not its message,
  which can quote a request (`KilnCMS.FetchError.crash/2`). With
  `messages: true` it is `KilnCMS.FetchError.crash_message/2`: for
  `mix kiln.plugins.doctor` alone, which shows it to the plugin's author.
  """
  @spec bounded_read([(-> term())], pos_integer(), keyword()) :: [bounded()]
  def bounded_read(funs, timeout \\ @describe_timeout, opts \\ []) when is_list(funs) do
    say = if opts[:messages], do: &FetchError.crash_message/2, else: &FetchError.crash/2
    caller = self()
    callers = [caller | Process.get(:"$callers", [])]
    metadata = Logger.metadata()

    started =
      Enum.map(funs, fn fun ->
        ref = make_ref()

        {pid, monitor} =
          spawn_monitor(fn -> reader(caller, ref, {callers, metadata, say}, timeout, fun) end)

        {ref, pid, monitor}
      end)

    deadline = System.monotonic_time(:millisecond) + timeout
    Enum.map(started, &collect(&1, deadline, say))
  end

  defp reader(caller, ref, {callers, metadata, say}, timeout, fun) do
    Process.put(:"$callers", callers)
    Logger.metadata(metadata)
    {:ok, timer} = :timer.kill_after(timeout)

    result =
      try do
        {:ok, fun.()}
      catch
        kind, reason -> {:error, {:crashed, crash(kind, reason, say)}}
      end

    :timer.cancel(timer)
    send(caller, {ref, result})
  end

  defp collect({ref, pid, monitor}, deadline, say) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _pid, reason} ->
        down(reason, say)
    after
      wait ->
        Process.exit(pid, :kill)

        # A reply sent before the kill arrives before the `:DOWN`.
        receive do
          {^ref, result} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, _pid, _reason} ->
            {:error, :timeout}
        end
    end
  end

  # Its own kill timer fired first.
  defp down(:killed, _say), do: {:error, :timeout}
  defp down(reason, say), do: {:error, {:crashed, crash(:exit, reason, say)}}

  defp crash(:error, reason, say), do: "raised " <> say.(:error, reason)
  defp crash(kind, reason, say), do: say.(kind, reason)

  @doc """
  What `plugin` contributes. Tolerant: no callback (an older SDK), a raising
  one, or something that is not a list of modules contributes nothing. A
  raising callback, or one that answers a non-list, is logged once per plugin
  on this node.
  """
  @spec of_plugin(module()) :: [module()]
  def of_plugin(plugin) do
    with true <- Code.ensure_loaded?(plugin),
         true <- function_exported?(plugin, :security_checks, 0) do
      case safely(fn -> plugin.security_checks() end) do
        list when is_list(list) ->
          Enum.filter(list, &is_atom/1)

        :raised ->
          log_once(plugin, "raised; the plugin contributes no security checks")
          []

        other ->
          log_once(
            plugin,
            "answered #{inspect(other, limit: 5, printable_limit: 80)}, not a list; " <>
              "the plugin contributes no security checks"
          )

          []
      end
    else
      _none -> []
    end
  end

  # Once per plugin per node: the callback is read on every report and every
  # System page, and a broken one would otherwise either flood the log or (as
  # before #2523) say nothing at all. Two reports racing on the very first
  # read can both log it; after that it stays quiet until the node restarts.
  defp log_once(plugin, message) do
    once({:security_checks_logged, plugin}, fn ->
      "Security posture: #{inspect(plugin)}.security_checks/0 #{message}. " <>
        "Logged once per node; `mix kiln.plugins.doctor` reports it too."
    end)
  end

  @doc false
  # Logs `message.()` as a warning the first time `topic` is seen on this
  # node. `Kiln.Plugins.manifests/1` uses it too, for an unread manifest.
  @spec once(term(), (-> String.t())) :: :ok
  def once(topic, message) do
    key = {__MODULE__, topic}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.warning(message.())
    end

    :ok
  end

  @doc """
  Every usable check, resolved, core first, each id once. `read/1`'s
  descriptors, without what could not be read.
  """
  @spec checks(keyword()) :: [descriptor()]
  def checks(opts \\ []), do: opts |> read() |> elem(0)

  @typedoc """
  A plugin (by its name) or a `checks:` module (by its module name) whose
  metadata could not be read, and why: `:timeout`, `:crashed`, or `:busy`
  (no task was free to read it).
  """
  @type unread :: {String.t(), :timeout | :crashed | :busy}

  @doc """
  Every usable check, resolved, core first, each id once, and every plugin
  or `checks:` module whose metadata could not be read within the deadline
  (`KilnCMS.Security.Posture.report/3` turns those into one `:error` line, so
  a check that could not be read never leaves the page green).

  Options:

    * `:locale` — the locale the metadata is read in (default: the
      `KilnCMSWeb.Gettext` locale of the caller);
    * `:timeout` — the deadline, in milliseconds, for one plugin's metadata
      (default #{@describe_timeout}).
  """
  @spec read(keyword()) :: {[descriptor()], [unread()]}
  def read(opts \\ []) do
    locale = Keyword.get(opts, :locale) || Gettext.get_locale(KilnCMSWeb.Gettext)
    timeout = Keyword.get(opts, :timeout, @describe_timeout)

    # The core's own, in the caller: they are this codebase's constants.
    core =
      Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
        Enum.map(@core, &{&1, :core, Kiln.Security.Check.describe(&1)})
      end)

    # Everyone else's, each plugin (and each `checks:` module) in its own
    # bounded task, all at once.
    groups =
      Enum.map(Kiln.Plugins.all(), fn plugin ->
        {{:plugin, plugin}, fn -> describe_plugin(plugin) end}
      end) ++
        Enum.map(configured(), fn module ->
          {{:config, module}, fn -> [{module, :config, describe(module)}] end}
        end)

    {read, unread} =
      groups
      |> bounded(locale, timeout)
      |> Enum.reduce({[], []}, fn
        {:ok, list}, {read, unread} -> {[list | read], unread}
        {:unread, entry}, {read, unread} -> {read, [entry | unread]}
      end)

    described = core ++ (read |> Enum.reverse() |> Enum.concat())

    {descriptors, _seen} =
      Enum.reduce(described, {[], MapSet.new()}, fn {module, source, result}, {acc, seen} ->
        case resolve(module, source, result, seen) do
          {:ok, descriptor} -> {[descriptor | acc], MapSet.put(seen, descriptor.id)}
          :skip -> {acc, seen}
        end
      end)

    {Enum.reverse(descriptors), Enum.reverse(unread)}
  end

  defp describe_plugin(plugin) do
    name = plugin_name(plugin)
    Enum.map(of_plugin(plugin), &{&1, {:plugin, name}, describe(&1)})
  end

  # `Kiln.Security.Check.describe/1` already turns a raising callback into a
  # problem; this also covers an exit or a throw out of `Code.ensure_loaded?`.
  defp describe(module) do
    Kiln.Security.Check.describe(module)
  catch
    kind, reason -> {:error, ["reading it failed: " <> FetchError.crash(kind, reason)]}
  end

  # Runs each group's `fun` in its own task and answers, in order, `{:ok,
  # what it returned}`, or `{:unread, {name, reason}}` for a group that
  # overran `timeout`, crashed, or found no free task (logged). The kill
  # timer comes first in the task, so it dies on time even if the caller is
  # gone.
  defp bounded(groups, locale, timeout) do
    metadata = Logger.metadata()

    started =
      Enum.map(groups, fn {label, fun} ->
        {label, start_bounded(fn -> in_locale(locale, metadata, timeout, fun) end)}
      end)

    tasks = for {_label, {:ok, task}} <- started, do: task

    results =
      Map.new(Task.yield_many(tasks, timeout), fn {task, result} -> {task.ref, result} end)

    Enum.map(started, fn
      {label, :busy} ->
        unread(label, :busy, "no task was free to read it")

      {label, {:ok, task}} ->
        case Map.get(results, task.ref) || Task.shutdown(task, :brutal_kill) do
          {:ok, list} -> {:ok, list}
          nil -> unread(label, :timeout, "it took longer than #{timeout} ms")
          {:exit, :killed} -> unread(label, :timeout, "it took longer than #{timeout} ms")
          {:exit, reason} -> unread(label, :crashed, "it failed: #{FetchError.describe(reason)}")
        end
    end)
  end

  defp unread({:plugin, plugin} = label, reason, why) do
    log_unread(label, why)
    # The module name: `name/0` is plugin code too, and may be what blocked.
    {:unread, {inspect(plugin), reason}}
  end

  defp unread({:config, module} = label, reason, why) do
    log_unread(label, why)
    {:unread, {inspect(module), reason}}
  end

  defp start_bounded(fun) do
    {:ok, Task.Supervisor.async_nolink(KilnCMS.Security.Posture.Runner.supervisor(), fun)}
  rescue
    # `async_nolink/2` raises when the supervisor is at `max_children`.
    RuntimeError -> :busy
  end

  defp in_locale(locale, metadata, timeout, fun) do
    {:ok, timer} = :timer.kill_after(timeout)
    Logger.metadata(metadata)
    # Every backend's default (a plugin's own `gettext`), and the core's.
    Gettext.put_locale(locale)
    Gettext.put_locale(KilnCMSWeb.Gettext, locale)
    result = fun.()
    :timer.cancel(timer)
    result
  end

  # Once per plugin (or `checks:` module) per node (#3846), like `log_once/2`:
  # every report reads it again, and the report itself shows it unread each
  # time, so the log need not repeat it.
  defp log_unread({:plugin, plugin} = label, why) do
    once({:unread_logged, label}, fn ->
      "Security posture: the checks of #{inspect(plugin)} could not be read (#{why}); " <>
        "they are one \"could not run\" line in each report. Logged once per node."
    end)
  end

  defp log_unread({:config, module} = label, why) do
    once({:unread_logged, label}, fn ->
      "Security posture: #{inspect(module)} could not be read (#{why}); it is one " <>
        "\"could not run\" line in each report. Logged once per node."
    end)
  end

  defp resolve(module, source, result, seen) do
    case result do
      {:ok, %{id: id} = described} ->
        cond do
          source != :core and String.starts_with?(id, "core.") ->
            Logger.warning(
              "Security posture: #{inspect(module)} takes the reserved id #{inspect(id)}; skipped"
            )

            :skip

          MapSet.member?(seen, id) ->
            Logger.warning(
              "Security posture: #{inspect(module)} repeats the id #{inspect(id)}; the first one registered is used"
            )

            :skip

          true ->
            {:ok,
             described
             |> Map.put(:title, String.replace_invalid(described.title))
             |> Map.update(:description, nil, &valid_text/1)
             |> Map.put(:timeout, clamp(described.timeout))
             |> Map.put(:source, source)}
        end

      {:error, problems} ->
        Logger.warning(
          "Security posture: #{inspect(module)} is not a usable check and is skipped: " <>
            Enum.join(problems, "; ")
        )

        :skip
    end
  end

  @doc "A check's own timeout held to #{@min_timeout}..#{@max_timeout} ms."
  @spec clamp(integer()) :: pos_integer()
  def clamp(ms) when is_integer(ms), do: ms |> max(@min_timeout) |> min(@max_timeout)

  defp configured do
    case Keyword.get(Application.get_env(:kiln_cms, KilnCMS.Security.Posture, []), :checks, []) do
      list when is_list(list) -> Enum.filter(list, &is_atom/1)
      _other -> []
    end
  end

  @doc """
  The name a plugin's checks are listed under: its `name/0`, or its module
  name when that raises, is not a string, or is not valid UTF-8 (which would
  make the report unencodable on the page and at `GET /api/security/posture`).
  """
  @spec plugin_name(module()) :: String.t()
  def plugin_name(plugin) do
    case safely(fn -> plugin.name() end) do
      name when is_binary(name) -> if String.valid?(name), do: name, else: inspect(plugin)
      _unnamed -> inspect(plugin)
    end
  end

  defp valid_text(text) when is_binary(text), do: String.replace_invalid(text)
  defp valid_text(other), do: other

  defp safely(fun) do
    fun.()
  rescue
    _error -> :raised
  catch
    _kind, _reason -> :raised
  end
end
