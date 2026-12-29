defmodule Mix.Tasks.Kiln.Plugins.Doctor do
  @shortdoc "Verify installed Kiln plugins against the host configuration"

  # How long one plugin callback gets, and how long the checks of one module a
  # plugin contributes (a block, a field type, ...) get together.
  @callback_timeout_ms 1000
  @module_timeout_ms 5000

  @moduledoc """
  Sanity-checks every plugin in `config :kiln_cms, :plugins` (decision D18),
  and the domain list a project's `config/project.exs` restates:

    * every core domain is still registered in `:ash_domains` — a project's
      list replaces the core's, so a domain a later release adds is missing
      until the project adds it (#1540);
    * the module implements `Kiln.Plugin`, with every callback the core calls
      without checking for it first (`my_plugin: oban_queues/0 is missing`):
      `use Kiln.Plugin` gives each a default, and a hand-written
      `@behaviour Kiln.Plugin` that leaves one out stops the build, the boot
      or the console's plugin list;
    * every declared domain is registered in **both** `:ash_domains` and
      `:content_domains` (plugins can't auto-wire those — Ash's own mix tasks
      read them straight from config, so the install step must add them);
    * block type names don't collide (across core and all plugins);
    * field-type modules implement `Kiln.FieldType` and their names don't
      collide (across core, the built-in types, and all plugins);
    * plugin Oban queues don't redefine core queues;
    * image backends (#1955) implement `Kiln.ImageBackend` with a usable,
      unique `name/0` — it is recorded on every image the backend holds — and
      the backend selected in `config :kiln_cms, :image_backend` is one an
      installed plugin declares;
    * backup destinations (#2220) implement `Kiln.BackupDestination` with a
      usable `kind/0` (lowercase letters, digits and `_`, at most 32
      characters) — it is stored on every destination of that adapter — that
      is neither one of Kiln's own (`local`, `rclone`, `s3`) nor another module's,
      and that implement `abort_upload/3` when `supports/0` declares
      `:resume` (#2223);
    * human-verification providers (#2249) pass
      `Kiln.Challenge.Provider.conformance/1`, and their ids collide neither
      with a built-in (`turnstile`, `recaptcha`, which always win) nor with
      each other; when `CHALLENGE_PROVIDER` is set, it is a well-formed id
      (lowercase letters, digits and `_`, starting with a letter) and one
      provider is installed under it;
    * security posture checks (#2252) pass `Kiln.Security.Check.conformance/1`,
      take no id under `core.` (KilnCMS's own, which a plugin's never
      displaces) and no id another plugin's check already has (the first
      registered is the one shown);
    * nav paths and admin routes are well-formed (`/editor/...`);
    * plug routes (#2272) are well-formed `{verb, path, plug, opts}` /
      `{:forward, path, plug, opts}` tuples, take no first segment a core route
      already owns (`/editor`, `/api`, `/gql`, `/mcp`, and every other static
      root in the compiled router) and no parameter or wildcard first segment,
      and do not overlap another plugin's plug or public routes, compared on
      whole path segments;
    * a block's `:json` render agrees with its exported schema (#937) —
      the same conformance check `test/kiln/block/json_schema_test.exs` runs
      for core blocks, which a third-party plugin never executes;
    * a field type whose `cast/2` output doesn't match what its editor widget
      implies declares `c:Kiln.FieldType.json_schema/1` to say so (#937), the
      same reason `KilnCMS.CMS.FieldTypes.Recurrence` has one;
    * a field type's client hook (`c:Kiln.FieldType.input_hook/1`, #1918)
      was actually bundled: the name it returns is registered in LiveView's
      colocated-hook manifest. A typo, or a `<script>` in a template that never
      compiled, otherwise surfaces only as a silent no-op in the browser;
    * a field type's editor inputs (`c:Kiln.FieldType.widgets/1`, #2284) are
      a list of machine-name atoms or `{name, label}` pairs, with no name
      twice. The host drops a malformed entry without a word, so the fields
      admin would simply not offer it;
    * a field type's list capability (`c:Kiln.FieldType.multiple?/0` and
      `c:Kiln.FieldType.unique_items?/0`, #2680) answers a boolean without
      raising, and one that takes lists is a scalar: its `input_parts/1` is
      `[]` for every editor input it offers, and its `cast/2` of a sample
      value answers one string or number. The host otherwise leaves the type
      single-valued, or refuses every write of the list;
    * a plugin's staging scrub declaration (`c:Kiln.Plugin.staging_scrub/0`,
      #2975) is usable: a list of well-formed entries, each naming an
      AshPostgres resource of the plugin's own domains (not a core table, not
      another plugin's, not one with `:context` multitenancy, no table
      declared twice), a rewrite only of attributes it may change with values
      that cast, and a keep with a reason. `mix kiln.staging.scrub` refuses
      to run on any of these;
    * every dependency that requires `kiln_plugin` (a plugin shipped as a
      Hex, git or `path:` dependency, #1909) accepts the version this core
      bundles. The core takes the package with `override: true`, which is
      what lets a plugin's Hex requirement converge on the bundled copy, and
      Mix does not check an overridden dependency's requirements, so this
      does;
    * with an overlay dependency list (`config/project_deps.exs`, #1967),
      every core dependency in `config/project.lock` is still at the version
      this release's `mix.lock` pins. The overlay lock is where `mix deps.get`
      writes once the overlay has dependencies, so an overlay dependency that
      needs a newer shared dependency would otherwise move a core one past
      what the release was tested with, without a word.

  Exits non-zero with every violation listed, so it can gate CI/precommit.

  It also **notes**, without failing:

    * a field type with `c:Kiln.FieldType.unique_items?/0` but not
      `c:Kiln.FieldType.multiple?/0` (it has no effect), or with both
      `c:Kiln.FieldType.multiple?/0` and `c:Kiln.FieldType.input_hook/1` (the
      hook is not attached to a list field's item inputs) (#2680);

    * a plugin that doesn't say what it does: no `c:Kiln.Plugin.summary/0`,
      or the `TODO:` placeholder `mix kiln.gen.plugin` scaffolds. The
      console's System → Plugins panel still lists such a plugin's
      contributions, but not why it's installed;
    * a plugin installed through the overlay's `config/project_deps.exs`
      (#1967) but missing from `config :kiln_cms, :plugins`. It compiled, but
      nothing it contributes is active until it is listed there;
    * a table of a plugin's or the overlay's domains that no
      `c:Kiln.Plugin.staging_scrub/0` entry names and that is not kept as
      content (#2975). `mix kiln.staging.scrub` refuses to run while it
      exists, but a site that never stages is not broken by it.

  Every line names a plugin by its `c:Kiln.Plugin.name/0`; one that can't be
  read, or answers something unusable, names the plugin by its module name.

  ## A plugin that blocks or crashes

  Every callback read here is plugin code, so none runs in the task's own
  process (#3846, #3854), and one that blocks or crashes is a problem line,
  never a hung or crashed doctor:

    * the manifest callbacks (`c:Kiln.Plugin.blocks/0`,
      `c:Kiln.Plugin.plug_routes/0`, ...) are each read once, all at once,
      within #{@callback_timeout_ms} ms: `my_plugin: blocks/0 did not answer within
      #{@callback_timeout_ms} ms`. The checks then see an empty answer for that callback
      alone, and leave out what it would have decided;
    * each module a plugin contributes (a block, a field type, an image
      backend, a backup destination, a verification provider) is checked in a
      process of its own within #{@module_timeout_ms} ms. The line names the module and what
      it was doing, and the rest of its checks are skipped.

  The task compiles the project first, and compiling reads some of the same
  callbacks (`blocks/0`, the routes, `field_types/0`) with no deadline: a
  plugin that blocks there hangs `mix compile`, before the doctor starts.

  The final line names where each plugin came from: `projects/` (an overlay
  compiled inside the core), `project_deps` (the overlay's dependency list),
  `dependency` (one the core's own mix.exs declares) or `core`.
  """
  use Mix.Task

  alias Kiln.Block.Info
  alias Kiln.Block.JsonSchema
  alias Kiln.Block.Sample
  alias KilnCMS.Backups.Destination
  alias KilnCMS.Blocks
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.FetchError
  alias KilnCMS.JsonSchemaValidator
  alias KilnCMS.SchemaExport
  alias KilnCMS.Security.Posture.Registry
  alias KilnCMS.Staging.PluginScrub
  alias Mix.Kiln.ProjectLock

  @requirements ["compile"]

  # Every manifest callback this task reads, so `read_manifests/3` can read
  # them up front. `security_checks/0` is not here: `security_check_problems/2`
  # bounds its own read of it. A test holds this list to the contract's, so a
  # callback added to `Kiln.Plugin` has to be read here or listed as not read.
  @callbacks ~w(name summary domains blocks field_types image_backends challenge_providers
                backup_destinations staging_scrub nav_items admin_routes editor_routes
                public_routes plug_routes oban_queues)a

  # What `use Kiln.Plugin` defaults and a hand-written `@behaviour Kiln.Plugin`
  # may leave out without the doctor failing: `summary/0`'s absence was never a
  # problem here, and the others came with a later SDK than some plugin was
  # built against. A test holds these two lists to the contract's.
  @may_be_missing [
    :summary,
    :image_backends,
    :challenge_providers,
    :security_checks,
    :backup_destinations,
    :staging_scrub,
    :plug_routes
  ]

  # The rest: `Kiln.Plugins` calls them on every plugin with no guard, some at
  # boot, the ones this task doesn't otherwise read (`children/0`, ...) too.
  @required ~w(name version homepage domains blocks field_types advisories spam_checks nav_items
               admin_routes editor_routes public_routes children oban_queues)a

  # The ones that answer something other than a list.
  @not_lists [:name, :summary]

  # What `KilnCMS.Staging.PluginScrub` reads of a plugin.
  @scrub_callbacks [:name, :domains, :staging_scrub]

  @route_callbacks [:admin_routes, :editor_routes, :public_routes, :plug_routes]

  @impl Mix.Task
  def run(_argv) do
    plugins = Application.get_env(:kiln_cms, :plugins, [])
    project_deps = Mix.Project.config()[:kiln_project_deps] || []
    {problems, notes} = report(plugins)

    # Printed before the verdict so a failing run still shows them.
    Enum.each(notes, &Mix.shell().info("note: " <> &1))

    case problems do
      [] ->
        Mix.shell().info("#{length(plugins)} plugin(s) OK: #{names(plugins, project_deps)}")

      problems ->
        Mix.raise("""
        Plugin configuration problems:

        #{Enum.map_join(problems, "\n", &bulleted/1)}
        """)
    end
  end

  @doc false
  # Every problem and every note, as lines. Every callback of a plugin, and of
  # a module it contributes, is plugin code that may block or crash (#3854), so
  # none runs in this process: the manifest callbacks are read once, all at
  # once (`read_manifests/3`), and each contributed module is checked in a
  # process of its own (`run_steps/2`). Public so a test can shorten the two
  # deadlines (`:timeout`, `:module_timeout`).
  @spec report([module()], keyword()) :: {[String.t()], [String.t()]}
  def report(plugins, opts \\ []) do
    ash_domains = Application.get_env(:kiln_cms, :ash_domains, [])
    # First: this loads the core's resources, which the module checks use, so
    # loading them doesn't count against a plugin's deadline.
    core_problems = core_domain_problems(ash_domains)
    # Every plugin's name first, before any line needs one: `name/0` is plugin
    # code too.
    plugin_names(plugins, Keyword.take(opts, [:timeout]))
    read = read_manifests(plugins, @callbacks, opts)
    opts = Keyword.put(opts, :read, read)
    {field_type_problems, field_type_notes} = field_type_report(plugins, read, opts)

    problems =
      core_problems ++
        read.problems ++
        Enum.flat_map(plugins, &plugin_problems(&1, read)) ++
        block_problems(plugins, read, opts) ++
        queue_collisions(plugins, read) ++
        plug_route_problems(plugins, nil, opts) ++
        image_backend_problems(plugins, Application.get_env(:kiln_cms, :image_backend), opts) ++
        backup_destination_problems(plugins, opts) ++
        challenge_provider_problems(
          plugins,
          selected_challenge_provider(System.get_env("CHALLENGE_PROVIDER")),
          opts
        ) ++
        security_check_problems(plugins, Keyword.take(opts, [:timeout])) ++
        staging_scrub_problems(plugins, ash_domains, opts) ++
        field_type_problems ++
        sdk_requirement_problems(sdk_version(), sdk_requirements(declared_deps())) ++
        project_lock_problems(File.cwd!())

    {problems, notes(plugins, read, field_type_notes, ash_domains, opts)}
  end

  # Never a problem: a missing description, say, is a gap for operators, not a
  # fault.
  defp notes(plugins, read, field_type_notes, ash_domains, opts) do
    undescribed =
      for plugin <- undescribed(plugins, read) do
        "#{name(plugin)} has no summary/0 — add one line saying what it " <>
          "adds; it's shown in System → Plugins and by mix kiln.plugins.list"
      end

    unregistered =
      for plugin <- unregistered(Mix.Project.config()[:kiln_project_deps] || [], plugins) do
        "#{inspect(plugin)} is installed from config/project_deps.exs but not " <>
          "listed in config :kiln_cms, :plugins, so nothing it contributes is active"
      end

    undeclared =
      for table <- undeclared_scrub_tables(plugins, ash_domains, opts) do
        "no staging_scrub/0 entry for #{table}. mix kiln.staging.scrub refuses " <>
          "to run while the table exists: declare it {:purge, ...}, " <>
          "{:rewrite, ..., set: [...]} or {:keep, ..., reason}"
      end

    undescribed ++ field_type_notes ++ unregistered ++ undeclared
  end

  @doc false
  # The manifest callbacks this task calls. Public for the test that compares
  # them with `Kiln.Plugin`'s.
  @spec callbacks() :: [atom()]
  def callbacks, do: [:security_checks | @callbacks]

  @doc false
  # `{required, may be missing}`, for the test that compares them with
  # `Kiln.Plugin`'s callbacks.
  @spec contract() :: {[atom()], [atom()]}
  def contract, do: {@required, @may_be_missing}

  # ── bounded reads (#3854) ──────────────────────────────────────────────────

  # `callbacks` of every plugin, each in a process of its own, all at once
  # under one deadline, so one that blocks costs only itself:
  #
  #   * `answers` - `{plugin, callback}` to what it answered;
  #   * `unread` - the `{plugin, callback}` pairs that didn't answer in time,
  #     crashed, or answered something other than the list they must. A check
  #     that would judge others by such an answer (is the selected backend
  #     declared?) skips that part instead of reporting it twice;
  #   * `problems` - one line for each of those.
  #
  # What a callback raised is quoted (`messages: true`), here and in
  # `run_steps/2`: this is the author's terminal, and nothing read here is a
  # call that may make a request, such as an image backend's `check/0` or a
  # backup destination's `test/1`.
  #
  # A callback the plugin doesn't export is in none of them: one the core needs
  # is `missing_problems/1`'s to report.
  defp read_manifests(plugins, callbacks, opts) do
    timeout = Keyword.get(opts, :timeout, @callback_timeout_ms)

    asked =
      for plugin <- plugins,
          # Here, so loading it doesn't count against the deadline.
          Code.ensure_loaded?(plugin),
          callback <- callbacks,
          function_exported?(plugin, callback, 0),
          do: {plugin, callback}

    asked
    |> Enum.map(fn {plugin, callback} -> fn -> apply(plugin, callback, []) end end)
    |> Registry.bounded_read(timeout, messages: true)
    |> Enum.zip(asked)
    |> Enum.reduce(%{plugins: plugins, answers: %{}, unread: MapSet.new(), problems: []}, fn
      {result, {plugin, callback} = key}, read ->
        case manifest_answer(callback, result, timeout) do
          {:ok, answer} ->
            put_in(read.answers[key], answer)

          {:error, why} ->
            line = "#{name(plugin)}: #{callback}/0 #{why}"
            %{read | unread: MapSet.put(read.unread, key), problems: read.problems ++ [line]}
        end
    end)
  end

  defp manifest_answer(callback, {:ok, answer}, _timeout) do
    if callback in @not_lists or (is_list(answer) and not List.improper?(answer)),
      do: {:ok, answer},
      else: {:error, "must return a list, got #{inspect(answer)}"}
  end

  defp manifest_answer(_callback, {:error, why}, timeout), do: {:error, unanswered(why, timeout)}

  defp unanswered(:timeout, timeout), do: "did not answer within #{timeout} ms"
  defp unanswered({:crashed, why}, _timeout), do: "crashed (#{why})"

  # The read `report/2` made, and no problem lines of its own (they are already
  # listed); or, for a check called by itself (a test, a plugin's own suite),
  # a read of what it needs, with its lines.
  defp manifests(plugins, callbacks, opts) do
    case Keyword.get(opts, :read) do
      nil ->
        read = read_manifests(plugins, callbacks, opts)
        {read, read.problems}

      read ->
        {read, []}
    end
  end

  defp answer(read, plugin, callback), do: Map.get(read.answers, {plugin, callback}, [])

  defp contributed(plugins, read, callback),
    do: for(plugin <- plugins, entry <- answer(read, plugin, callback), do: {plugin, entry})

  defp unread?(read, plugins, callbacks),
    do: Enum.any?(for(p <- plugins, c <- callbacks, do: {p, c}), &(&1 in read.unread))

  # Runs each subject's steps, in order, in a process per subject, all subjects
  # at once under one deadline. A subject is `{what it is, steps}` and a step
  # `{key, what it does, fun}`. Answers, in order, `{done, problems}`: `done`
  # maps each step that finished to what it returned, and `problems` is one line
  # when one blocked or crashed. The steps after it are not run: they call the
  # same module, and one line per blocker is enough.
  #
  # Each finished step is sent here at once, so what a module's earlier steps
  # found is kept when a later one blocks.
  defp run_steps(subjects, opts) do
    timeout = Keyword.get(opts, :module_timeout, @module_timeout_ms)
    caller = self()
    # `name/1` reads this process's dictionary, not the reader's.
    names = Process.get(__MODULE__, %{})
    tagged = Enum.map(subjects, fn {subject, steps} -> {make_ref(), subject, steps} end)

    tagged
    |> Enum.map(fn {tag, _subject, steps} ->
      fn ->
        Process.put(__MODULE__, names)
        Enum.each(steps, &run_step(&1, tag, caller))
      end
    end)
    |> Registry.bounded_read(timeout, messages: true)
    |> Enum.zip_with(tagged, fn result, {tag, subject, steps} ->
      {done, last} = finished(tag, %{}, nil)
      {done, step_problems(result, subject, steps, last, timeout)}
    end)
  end

  defp run_step({key, _doing, fun}, tag, caller) do
    send(caller, {tag, :began, key})
    send(caller, {tag, :done, key, fun.()})
  end

  # The reader has ended, so everything it sent is here.
  defp finished(tag, done, last) do
    receive do
      {^tag, :began, key} -> finished(tag, done, key)
      {^tag, :done, key, value} -> finished(tag, Map.put(done, key, value), last)
    after
      0 -> {done, last}
    end
  end

  defp step_problems({:ok, _done}, _subject, _steps, _last, _timeout), do: []

  defp step_problems({:error, why}, subject, steps, last, timeout) do
    doing = Enum.find_value(steps, "its checks", fn {key, doing, _} -> key == last && doing end)
    ["#{subject}: #{doing} #{unanswered(why, timeout)}"]
  end

  # Plugins with no usable summary. The generator's `"TODO: …"` placeholder
  # counts as none — otherwise every scaffolded plugin would pass for described.
  # Skips a module that isn't a plugin at all (`plugin_problems/2` reports it)
  # and one whose summary/0 couldn't be read (`read_manifests/3` does).
  defp undescribed(plugins, read) do
    Enum.filter(plugins, fn plugin ->
      match?({:ok, _}, Map.fetch(read.answers, {plugin, :summary})) and
        blank_summary?(read.answers[{plugin, :summary}])
    end)
  end

  defp blank_summary?(summary) when is_binary(summary) do
    trimmed = String.trim(summary)
    trimmed == "" or String.starts_with?(trimmed, "TODO")
  end

  defp blank_summary?(_summary), do: true

  @doc false
  # Reads every plugin's name at once under one deadline (`:timeout`, default
  # 1000 ms), each `Registry.plugin_name/1` in a process of its own
  # (`Registry.bounded_read/2`), and keeps them for `name/1` in this process.
  # One that overruns or crashes is named by its module. Public so a test can
  # read names under a short deadline.
  @spec plugin_names([module()], keyword()) :: %{module() => String.t()}
  def plugin_names(plugins, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @callback_timeout_ms)
    Enum.each(plugins, &Code.ensure_loaded/1)

    names =
      plugins
      |> Enum.map(fn plugin -> fn -> Registry.plugin_name(plugin) end end)
      |> Registry.bounded_read(timeout)
      |> Enum.zip_with(plugins, fn
        {:ok, name}, plugin -> {plugin, name}
        {:error, _why}, plugin -> {plugin, inspect(plugin)}
      end)
      |> Map.new()

    Process.put(__MODULE__, Map.merge(Process.get(__MODULE__, %{}), names))
    names
  end

  # A plugin's name for a problem or note line (#3846): the one `plugin_names/2`
  # read, or, for a plugin it was not asked about (a test calling one check),
  # read now under the default deadline and kept.
  defp name(plugin) do
    case Process.get(__MODULE__, %{}) do
      %{^plugin => name} -> name
      _unread -> plugin |> List.wrap() |> plugin_names() |> Map.fetch!(plugin)
    end
  end

  defp names([], _project_deps), do: "(none)"

  defp names(plugins, project_deps),
    do: Enum.map_join(plugins, ", ", &"#{name(&1)} (#{source(&1, project_deps)})")

  @doc false
  # Core entries of the overlay lock that moved away from mix.lock (#1967).
  # Public so the test can point it at any directory.
  @spec project_lock_problems(Path.t()) :: [String.t()]
  def project_lock_problems(root) do
    if ProjectLock.present?(root) do
      root
      |> ProjectLock.lock_path()
      |> ProjectLock.read()
      |> ProjectLock.drift(root |> ProjectLock.core_lock_path() |> ProjectLock.read())
      |> Enum.map(fn {app, project_entry, core_entry} ->
        "config/project.lock has #{app} at #{lock_version(project_entry)}, but this " <>
          "release's mix.lock pins #{lock_version(core_entry)}. Core dependencies stay at " <>
          "the release's versions: delete config/project.lock and run mix deps.get to " <>
          "re-seed it, and if an overlay dependency then fails to resolve, use a version " <>
          "of it built for this core"
      end)
    else
      []
    end
  end

  defp lock_version({:hex, _app, version, _inner, _managers, _deps, _repo, _outer}), do: version
  defp lock_version({:git, _url, ref, _opts}) when is_binary(ref), do: String.slice(ref, 0, 7)
  defp lock_version(entry), do: inspect(entry)

  @doc false
  # Where a plugin module came from (#1967), for the summary line. Public for
  # testing; `project_deps` is the app list mix.exs read from the overlay.
  @spec source(module(), [atom()]) :: String.t()
  def source(plugin, project_deps) do
    case :application.get_application(plugin) do
      {:ok, :kiln_cms} -> if overlay_source?(plugin), do: "projects/", else: "core"
      {:ok, app} -> if app in project_deps, do: "project_deps", else: "dependency"
      :undefined -> "unknown"
    end
  end

  defp overlay_source?(module) do
    source = module.module_info(:compile) |> Keyword.get(:source, ~c"") |> to_string()
    String.contains?(source, "/projects/")
  end

  @doc false
  # Plugin entry modules shipped by the overlay's dependencies that
  # `config :kiln_cms, :plugins` doesn't list. Public for testing.
  @spec unregistered([atom()], [module()]) :: [module()]
  def unregistered(project_deps, plugins) do
    for app <- project_deps,
        Application.load(app) in [:ok, {:error, {:already_loaded, app}}],
        {:ok, modules} = :application.get_key(app, :modules),
        module <- modules,
        plugin_module?(module),
        module not in plugins,
        do: module
  end

  defp plugin_module?(module) do
    Code.ensure_loaded?(module) and
      Kiln.Plugin in (module.module_info(:attributes)
                      |> Keyword.get_values(:behaviour)
                      |> List.flatten())
  end

  # A rescued exception's `Exception.message/1` can itself be multi-line
  # (`Protocol.UndefinedError`, for one) — only the first line would land
  # under the bullet and the rest would print flush against the margin.
  # Collapsing to one line keeps every problem exactly one bulleted entry.
  defp bulleted(problem), do: "  * " <> String.replace(problem, "\n", " ")

  defp plugin_problems(plugin, read) do
    if Code.ensure_loaded?(plugin) and function_exported?(plugin, :domains, 0) do
      missing_problems(plugin) ++ domain_problems(plugin, read) ++ path_problems(plugin, read)
    else
      ["#{inspect(plugin)} is not a Kiln.Plugin (module missing or contract not implemented)"]
    end
  end

  defp missing_problems(plugin) do
    for callback <- @required, not function_exported?(plugin, callback, 0) do
      "#{name(plugin)}: #{callback}/0 is missing"
    end
  end

  # Declared domains must be registered where Ash reads them from.
  defp domain_problems(plugin, read) do
    ash = Application.get_env(:kiln_cms, :ash_domains, [])
    content = Application.get_env(:kiln_cms, :content_domains, [])

    Enum.flat_map(answer(read, plugin, :domains), fn domain ->
      Enum.reject(
        [
          domain not in ash &&
            "#{name(plugin)}: domain #{inspect(domain)} missing from :ash_domains",
          domain not in content &&
            "#{name(plugin)}: domain #{inspect(domain)} missing from :content_domains"
        ],
        &(&1 == false)
      )
    end)
  end

  @doc false
  # A project's `config/project.exs` REPLACES the core's `:ash_domains` list
  # rather than appending to it, so a core domain added in a later release is
  # missing from every overlay that restated the list before it existed —
  # `KilnCMS.Notifications` (0.9) was missing even from the in-tree example
  # until the upgrade rehearsal (#1540) ran codegen against it. Such a domain's
  # tables then look orphaned to `mix ash.codegen`, which offers to DROP them
  # with "yes" as the default answer.
  #
  # The core's domains are found rather than listed, so this cannot drift from
  # `config/config.exs`: every `Ash.Domain` compiled from the core's own `lib/`.
  # Public, taking the list, so it can be tested without `put_env` on a key
  # every other test reads.
  def core_domain_problems(ash_domains) do
    for domain <- core_domains(), domain not in ash_domains do
      "core domain #{inspect(domain)} is missing from :ash_domains. A project's " <>
        "config/project.exs replaces the core list, so restate every domain in " <>
        "config/config.exs; otherwise mix ash.codegen offers to DROP its tables"
    end
  end

  @doc false
  # `{app, requirement}` for every dependency that declares one on
  # `kiln_plugin`. Takes `{app, [{child_app, requirement}]}` pairs (what
  # `declared_deps/0` reads) so the test can hand it any shape.
  @spec sdk_requirements([{atom(), [{atom(), String.t() | nil}]}]) :: [{atom(), String.t()}]
  def sdk_requirements(declared) do
    for {app, children} <- declared,
        {:kiln_plugin, requirement} <- children,
        is_binary(requirement),
        do: {app, requirement}
  end

  @doc false
  # Each loaded dependency with the requirements it declares on its own
  # dependencies, from the dependency graph Mix already resolved for this
  # build. `Mix.Dep` is Mix's own (undocumented) graph. The public alternative,
  # `Mix.Project.in_project/3` on each dependency's mix.exs, `cd`s the whole VM
  # into that directory, which breaks every async test that reads a relative
  # path while this task runs.
  @spec declared_deps() :: [{atom(), [{atom(), String.t() | nil}]}]
  def declared_deps do
    for dep <- Mix.Dep.cached(), do: {dep.app, Enum.map(dep.deps, &{&1.app, &1.requirement})}
  end

  @doc false
  # Public so it can be tested with any version and requirement list.
  @spec sdk_requirement_problems(String.t(), [{atom(), String.t()}]) :: [String.t()]
  def sdk_requirement_problems(sdk_version, requirements) do
    for {app, requirement} <- requirements,
        problem = sdk_requirement_problem(sdk_version, requirement),
        problem != nil do
      "#{app} requires kiln_plugin #{problem}, but this core bundles kiln_plugin " <>
        "#{sdk_version} (sdk/kiln_plugin). Use a version of #{app} built for this " <>
        "core, or a core that bundles a matching kiln_plugin"
    end
  end

  defp sdk_requirement_problem(sdk_version, requirement) do
    case Version.parse_requirement(requirement) do
      {:ok, parsed} ->
        if Version.match?(sdk_version, parsed), do: nil, else: requirement

      :error ->
        "#{inspect(requirement)} (not a valid version requirement)"
    end
  end

  defp sdk_version do
    _ = Application.load(:kiln_plugin)
    :kiln_plugin |> Application.spec(:vsn) |> to_string()
  end

  @doc false
  def core_domains do
    {:ok, modules} = :application.get_key(:kiln_cms, :modules)

    modules
    |> Enum.filter(&(core_source?(&1) and Spark.Dsl.is?(&1, Ash.Domain)))
    |> Enum.sort()
  end

  defp core_source?(module) do
    source = module.module_info(:compile) |> Keyword.get(:source, ~c"") |> to_string()
    String.contains?(source, "/lib/kiln_cms/")
  end

  defp path_problems(plugin, read) do
    nav =
      for %{path: path} <- answer(read, plugin, :nav_items), not String.starts_with?(path, "/") do
        "#{name(plugin)}: nav path #{inspect(path)} must be absolute"
      end

    routes =
      for {path, _lv, _action} <- answer(read, plugin, :admin_routes),
          not String.starts_with?(path, "/editor") do
        "#{name(plugin)}: admin route #{inspect(path)} must live under /editor"
      end

    editor_routes =
      for {path, _lv, _action} <- answer(read, plugin, :editor_routes),
          not String.starts_with?(path, "/editor") do
        "#{name(plugin)}: editor route #{inspect(path)} must live under /editor"
      end

    public_routes =
      for {path, _lv, _action} <- answer(read, plugin, :public_routes),
          not String.starts_with?(path, "/") or
            Enum.any?(
              ["/editor", "/api", "/gql", "/mcp"],
              &String.starts_with?(path, &1)
            ) do
        "#{name(plugin)}: public route #{inspect(path)} must be absolute and outside /editor, /api, /gql, /mcp"
      end

    nav ++ routes ++ editor_routes ++ public_routes
  end

  @doc false
  # Plug routes (#2272). `core_roots` is injectable so a test can pass a table
  # without compiling a router; by default (`nil`) it is read from the compiled
  # `KilnCMSWeb.Router`, minus the routes plugins themselves mounted there.
  def plug_route_problems(plugins, core_roots \\ nil, opts \\ []) do
    {read, unread_problems} = manifests(plugins, @route_callbacks, opts)

    {core_roots, other_problems} =
      if core_roots, do: {core_roots, []}, else: core_route_roots(read, opts)

    claims = contributed(plugins, read, :plug_routes)

    {valid, shape_problems} =
      Enum.reduce(claims, {[], []}, fn {plugin, route} = claim, {valid, problems} ->
        case plug_route_problem(plugin, route, core_roots) do
          nil -> {[claim | valid], problems}
          problem -> {valid, [problem | problems]}
        end
      end)

    public =
      for {plugin, {path, _lv, _action}} <- contributed(plugins, read, :public_routes),
          do: {plugin, {:get, path, :public_route, nil}}

    valid = Enum.reverse(valid)

    unread_problems ++
      other_problems ++
      Enum.reverse(shape_problems) ++ plug_route_overlaps(valid ++ public)
  end

  defp plug_route_problem(plugin, route, core_roots) do
    case Kiln.Plugins.PlugRoute.validate(route) do
      {:error, reason} ->
        "#{name(plugin)}: plug route #{reason}"

      :ok ->
        {_verb, path, _plug, _opts} = route
        root = Kiln.Plugins.PlugRoute.root(path)

        if root in core_roots do
          "#{name(plugin)}: plug route #{inspect(path)} sits under /#{root}, " <>
            "which core routes already own"
        end
    end
  end

  # Every pair that can answer the same request. At least one side must be a
  # plug route: public routes are not this check's business among themselves.
  defp plug_route_overlaps(claims) do
    for {{plugin_a, {verb_a, path_a, plug_a, _}}, index} <- Enum.with_index(claims),
        {plugin_b, {verb_b, path_b, plug_b, _}} <- Enum.drop(claims, index + 1),
        :public_route != plug_a or :public_route != plug_b,
        Kiln.Plugins.PlugRoute.overlap?({verb_a, path_a}, {verb_b, path_b}) do
      "#{name(plugin_a)}: plug route #{inspect(path_a)} overlaps #{name(plugin_b)}'s " <>
        "#{route_kind(plug_b)} #{inspect(path_b)}"
    end
  end

  defp route_kind(:public_route), do: "public route"
  defp route_kind(_plug), do: "plug route"

  # The static first segments of the compiled core route table. Routes a plugin
  # mounted itself are left out (they would collide with their own plugin), and
  # the roots the endpoint answers outside the router are always included. The
  # compiled plugins are `Kiln.Plugins.all/0`, normally the ones being checked;
  # any other is read here, bounded the same way, and the lines for what that
  # read couldn't get are answered too: no other read has them. When one of the
  # compiled plugins can't say what it mounted, its routes can't be told from
  # the core's, so only the reserved roots are used, and the line says why; the
  # check is whole again once it answers. `:compiled` is for a test.
  defp core_route_roots(read, opts) do
    compiled = opts |> Keyword.get_lazy(:compiled, &Kiln.Plugins.all/0) |> Enum.uniq()

    others =
      compiled |> Enum.reject(&(&1 in read.plugins)) |> read_manifests(@route_callbacks, opts)

    roots =
      if unread?(read, compiled, @route_callbacks) or unread?(others, compiled, @route_callbacks) do
        Kiln.Plugins.PlugRoute.reserved_roots()
      else
        mounted = %{read | answers: Map.merge(read.answers, others.answers)}
        core_route_roots_without(compiled, mounted)
      end

    {roots, others.problems}
  end

  defp core_route_roots_without(compiled, mounted) do
    # A malformed route is `plug_route_problem/3`'s to report.
    plugin_modules =
      for {_plugin, {_verb, _path, mod, _opts}} <- contributed(compiled, mounted, :plug_routes),
          do: mod

    live_views =
      for callback <- [:admin_routes, :editor_routes, :public_routes],
          {_plugin, {_path, lv, _action}} <- contributed(compiled, mounted, callback),
          do: lv

    roots =
      for route <- Phoenix.Router.routes(KilnCMSWeb.Router),
          not plugin_mounted?(route, plugin_modules, live_views),
          root = Kiln.Plugins.PlugRoute.root(route.path),
          not String.starts_with?(root, [":", "*"]),
          do: root

    Enum.uniq(roots ++ Kiln.Plugins.PlugRoute.reserved_roots())
  end

  defp plugin_mounted?(route, plugin_modules, live_views) do
    live_view =
      case route.metadata do
        %{phoenix_live_view: {view, _action, _opts, _session}} -> view
        _ -> nil
      end

    route.plug in plugin_modules or live_view in live_views
  end

  defp block_collisions(named) do
    core = KilnCMS.Blocks.core_types()

    named
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {name, owners} ->
      cond do
        name in core -> ["block #{inspect(name)} collides with a core block"]
        length(owners) > 1 -> ["block #{inspect(name)} declared by multiple plugins"]
        true -> []
      end
    end)
  end

  # Every check of every plugin's field types: `{problems, notes}`.
  defp field_type_report(plugins, read, opts) do
    declared = contributed(plugins, read, :field_types)
    manifest = if Enum.any?(declared, &hooked?/1), do: colocated_manifest()

    results =
      declared
      |> Enum.map(fn {plugin, mod} ->
        {field_type_subject(plugin, mod), field_type_steps(plugin, mod, manifest)}
      end)
      |> run_steps(opts)

    names = for {pair, {%{name: name}, _}} <- Enum.zip(declared, results), do: {name, pair}

    found =
      for step <- [:schema, :hook, :widgets, :list],
          {done, _problems} <- results,
          problem <- Map.get(done, step, []),
          do: problem

    blocked = Enum.flat_map(results, &elem(&1, 1))
    notes = Enum.flat_map(results, fn {done, _problems} -> Map.get(done, :notes, []) end)

    {field_type_contract_problems(declared) ++
       field_type_collisions(names) ++ blocked ++ found, notes}
  end

  defp field_type_subject(plugin, mod), do: "#{name(plugin)}: field type #{inspect(mod)}"

  defp field_type_steps(plugin, mod, manifest) do
    name =
      if field_type_named?(mod), do: [{:name, "name/0", fn -> mod.name() end}], else: []

    if field_type_module?(mod) do
      name ++
        [
          {:schema, "checking cast/2", fn -> field_type_schema_problems(plugin, mod) end},
          {:hook, "building its input_hook/1",
           fn -> field_type_hook_problems(plugin, mod, manifest) end},
          {:widgets, "listing its widgets/1", fn -> field_type_widget_problems(plugin, mod) end},
          {:list, "checking it can hold a list", fn -> list_problems(plugin, mod) end},
          {:notes, "checking its list callbacks", fn -> list_notes(plugin, mod) end}
        ]
    else
      name
    end
  end

  defp hooked?({_plugin, mod}),
    do: field_type_module?(mod) and function_exported?(mod, :input_hook, 1)

  # `field_type_module?/1` (below) is the one place this contract check lives —
  # it also carries the `rescue` a non-atom `field_types()` entry needs.
  defp field_type_contract_problems(declared) do
    for {plugin, mod} <- declared, not field_type_module?(mod) do
      "#{name(plugin)}: field type #{inspect(mod)} does not implement Kiln.FieldType"
    end
  end

  # Names must be unique across core and all plugins (same stance as blocks).
  # Core types *and* the in-tree `Kiln.FieldType` implementations
  # (`:geolocation`, `:computed`) are off limits — a plugin claiming either
  # would shadow it in the registry.
  defp field_type_collisions(names) do
    reserved = KilnCMS.CMS.FieldTypes.reserved()

    names
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {name, owners} ->
      cond do
        name in reserved -> ["field type #{inspect(name)} collides with a built-in field type"]
        length(owners) > 1 -> ["field type #{inspect(name)} declared by multiple plugins"]
        true -> []
      end
    end)
  end

  defp queue_collisions(plugins, read) do
    core =
      :kiln_cms |> Application.get_env(Oban, []) |> Keyword.get(:queues, []) |> Keyword.keys()

    Enum.flat_map(plugins, fn plugin ->
      for {queue, _limit} <- answer(read, plugin, :oban_queues), queue in core do
        "#{name(plugin)}: queue #{inspect(queue)} redefines a core Oban queue"
      end
    end)
  end

  # ── image backends (#1955) ──────────────────────────────────────────────────
  #
  # `name/0` is the one thing that has to be right forever: it is written on
  # every row the backend holds, and an item whose name no installed backend
  # answers to cannot be read until one does. Hence a usable, unique name, and
  # a selected backend that a plugin actually declares — a module wired
  # straight into config works, but the System page and this check can't see
  # where it came from.
  @doc false
  def image_backend_problems(plugins, selected, opts \\ []) do
    {read, unread_problems} = manifests(plugins, [:image_backends], opts)
    declared = contributed(plugins, read, :image_backends)

    {backends, contract} =
      Enum.split_with(declared, fn {_plugin, mod} -> Kiln.ImageBackend.Registry.backend?(mod) end)

    contract =
      for {plugin, mod} <- contract do
        "#{name(plugin)}: image backend #{inspect(mod)} does not implement Kiln.ImageBackend"
      end

    results =
      backends
      |> Enum.map(fn {plugin, mod} ->
        {"#{name(plugin)}: image backend #{inspect(mod)}",
         [{:name, "name/0", fn -> backend_name(mod) end}]}
      end)
      |> run_steps(opts)

    blocked = Enum.flat_map(results, &elem(&1, 1))

    named =
      for {{plugin, mod}, {%{name: name}, _problems}} <- Enum.zip(backends, results),
          do: {plugin, mod, name}

    names =
      for {plugin, mod, name} <- named, not usable_backend_name?(name) do
        "#{name(plugin)}: image backend #{inspect(mod)} needs a name/0 of 1-64 characters, " <>
          "got #{inspect(name)}"
      end

    collisions =
      named
      |> Enum.filter(fn {_plugin, _mod, name} -> usable_backend_name?(name) end)
      |> Enum.uniq_by(fn {_plugin, mod, _name} -> mod end)
      |> Enum.group_by(fn {_plugin, _mod, name} -> name end)
      |> Enum.flat_map(fn
        {_name, [_one]} ->
          []

        {name, _many} ->
          ["image backend name #{inspect(name)} is declared by more than one module"]
      end)

    unread_problems ++
      contract ++
      blocked ++
      names ++
      collisions ++
      selected_backend_problems(
        selected,
        backends,
        unread?(read, plugins, [:image_backends])
      )
  end

  # ── backup destinations (#2220) ─────────────────────────────────────────────
  #
  # `kind/0` is what every stored destination of the adapter carries, so like
  # an image backend's name it has to be usable and unique. The registry
  # keeps the first module of a kind and drops the rest without a word; this
  # is where the operator hears about it.
  @doc false
  def backup_destination_problems(plugins, opts \\ []) do
    {read, unread_problems} = manifests(plugins, [:backup_destinations], opts)
    declared = contributed(plugins, read, :backup_destinations)

    {adapters, contract} =
      Enum.split_with(declared, fn {_plugin, mod} -> Destination.adapter?(mod) end)

    contract =
      for {plugin, mod} <- contract do
        "#{name(plugin)}: backup destination #{inspect(mod)} does not implement " <>
          "Kiln.BackupDestination"
      end

    results =
      adapters
      |> Enum.map(fn {plugin, mod} ->
        {"#{name(plugin)}: backup destination #{inspect(mod)}",
         [
           {:kind, "kind/0", fn -> Destination.kind_of(mod) end},
           {:supports, "supports/0", fn -> declared_supports(mod) end}
         ]}
      end)
      |> run_steps(opts)

    blocked = Enum.flat_map(results, &elem(&1, 1))

    supports =
      for {{_plugin, mod}, {%{supports: supports}, _}} <- Enum.zip(adapters, results),
          into: %{},
          do: {mod, supports}

    {kinded, unkinded} =
      adapters
      |> Enum.zip(results)
      |> Enum.flat_map(fn
        {{plugin, mod}, {%{kind: kind}, _problems}} -> [{plugin, mod, kind}]
        _blocked -> []
      end)
      |> Enum.split_with(fn {_plugin, _mod, kind} -> match?({:ok, _}, kind) end)

    kinds =
      for {plugin, mod, :error} <- unkinded do
        "#{name(plugin)}: backup destination #{inspect(mod)} needs a kind/0 of lowercase " <>
          "letters, digits and _, at most 32 characters"
      end

    core = MapSet.new(Destination.core_kinds())

    taken =
      for {plugin, mod, {:ok, kind}} <- kinded, kind in core do
        "#{name(plugin)}: backup destination #{inspect(mod)} takes the kind " <>
          "#{inspect(kind)} of one of Kiln's own destinations"
      end

    collisions =
      kinded
      |> Enum.reject(fn {_plugin, _mod, {:ok, kind}} -> kind in core end)
      |> Enum.uniq_by(fn {_plugin, mod, _kind} -> mod end)
      |> Enum.group_by(fn {_plugin, _mod, {:ok, kind}} -> kind end)
      |> Enum.flat_map(fn
        {_kind, [_one]} ->
          []

        {kind, _many} ->
          ["backup destination kind #{inspect(kind)} is declared by more than one module"]
      end)

    # #2223: without `abort_upload/3` an upload it started could never be
    # freed, so the core never resumes it; the operator hears why here.
    unabortable =
      for {plugin, mod, {:ok, _kind}} <- kinded,
          :resume in Map.get(supports, mod, []),
          not function_exported?(mod, :abort_upload, 3) do
        "#{name(plugin)}: backup destination #{inspect(mod)} declares :resume in supports/0 " <>
          "but does not implement abort_upload/3, so its uploads are never resumed"
      end

    unread_problems ++ contract ++ blocked ++ kinds ++ taken ++ collisions ++ unabortable
  end

  # A plugin's `supports/0`, or `[]` when it has none or it misbehaves.
  defp declared_supports(mod) do
    with true <- function_exported?(mod, :supports, 0),
         list when is_list(list) <- mod.supports() do
      list
    else
      _ -> []
    end
  rescue
    _error -> []
  end

  # ── staging scrub (#2975) ────────────────────────────────────────────────
  #
  # The same checks `KilnCMS.Staging.PluginScrub.plan!/1` refuses on, minus
  # the ones that need the database (which tables exist, foreign keys), so a
  # bad declaration is heard about at precommit rather than mid-staging.
  @doc false
  def staging_scrub_problems(plugins, ash_domains, opts \\ []) do
    {read, unread_problems} = manifests(plugins, @scrub_callbacks, opts)
    {found, blocked} = scrub_step(plugins, ash_domains, read, &PluginScrub.problems/2, opts)
    unread_problems ++ found ++ blocked
  end

  @doc false
  # Notes: a read that failed is `staging_scrub_problems/3`'s to report.
  def undeclared_scrub_tables(plugins, ash_domains, opts \\ []) do
    {read, _reported} = manifests(plugins, @scrub_callbacks, opts)
    {found, _reported} = scrub_step(plugins, ash_domains, read, &PluginScrub.undeclared/2, opts)
    found
  end

  # `PluginScrub` reads each plugin's declaration again, for all of them at
  # once, so a plugin with one that couldn't be read is left out, and its
  # domains with it: they would read as an overlay's, with no plugin. When it
  # is `domains/0` itself that didn't answer, no unclaimed domain can be told
  # from that plugin's, so only the others' own are looked at.
  defp scrub_step(plugins, ash_domains, read, fun, opts) do
    {left_out, scrubbed} =
      plugins
      |> Enum.filter(&Code.ensure_loaded?/1)
      |> Enum.split_with(&unread?(read, [&1], @scrub_callbacks))

    claimed = for {_plugin, domain} <- contributed(scrubbed, read, :domains), do: domain

    domains =
      if unread?(read, left_out, [:domains]),
        do: Enum.filter(ash_domains, &(&1 in claimed)),
        else: ash_domains -- for({_, domain} <- contributed(left_out, read, :domains), do: domain)

    [{done, blocked}] =
      run_steps(
        [
          {"the plugins' staging_scrub/0",
           [{:scrub, "checking the declarations", fn -> fun.(scrubbed, domains) end}]}
        ],
        opts
      )

    {Map.get(done, :scrub, []), blocked}
  end

  # `unread?`: some plugin couldn't say what it declares, so whether one
  # declares the selected backend isn't known.
  defp selected_backend_problems(nil, _backends, _unread?), do: []

  defp selected_backend_problems(selected, backends, unread?) do
    cond do
      not Kiln.ImageBackend.Registry.backend?(selected) ->
        [
          "config :kiln_cms, :image_backend — #{inspect(selected)} does not implement Kiln.ImageBackend"
        ]

      not unread? and not Enum.any?(backends, fn {_plugin, mod} -> mod == selected end) ->
        [
          "config :kiln_cms, :image_backend — #{inspect(selected)} is not declared by any " <>
            "installed plugin's image_backends/0"
        ]

      true ->
        []
    end
  end

  defp backend_name(mod) do
    mod.name()
  rescue
    error -> {:raised, FetchError.crash_message(:error, error)}
  end

  defp usable_backend_name?(name),
    do: is_binary(name) and String.trim(name) != "" and String.length(name) <= 64

  # ── human-verification providers (#2249) ───────────────────────────────────
  #
  # The core checks a provider the same way before it uses one, and turns
  # verification off when it fails — safe, but silent until a page asks. This
  # says so before deploy. A plugin id equal to a built-in's is a problem even
  # though the built-in wins: the plugin's provider can never be selected.
  @doc false
  def challenge_provider_problems(plugins, selected, opts \\ []) do
    # The raw list, not the registry's tolerant reading of it: the registry
    # drops an entry that is not a module, which is right at run time and
    # exactly what an author needs to hear about here.
    {read, unread_problems} = manifests(plugins, [:challenge_providers], opts)
    entries = contributed(plugins, read, :challenge_providers)

    {declared, not_modules} = Enum.split_with(entries, fn {_plugin, entry} -> is_atom(entry) end)

    malformed =
      for {plugin, entry} <- not_modules do
        "#{name(plugin)}: challenge_providers/0 entry #{inspect(entry)} is not a module"
      end

    results =
      declared
      |> Enum.map(fn {plugin, mod} ->
        {"#{name(plugin)}: challenge provider #{inspect(mod)}",
         [
           {:id, "id/0", fn -> KilnCMS.Challenge.Registry.id_of(mod) end},
           {:conformance, "reading what it declares",
            fn -> Kiln.Challenge.Provider.conformance(mod) end}
         ]}
      end)
      |> run_steps(opts)

    blocked = Enum.flat_map(results, &elem(&1, 1))

    conformance =
      for {{plugin, mod}, {%{conformance: {:error, problems}}, _}} <- Enum.zip(declared, results),
          problem <- problems do
        "#{name(plugin)}: challenge provider #{inspect(mod)}: #{problem}"
      end

    built_in_ids = Enum.map(KilnCMS.Challenge.Registry.built_in(), & &1.id())

    named =
      for {{plugin, mod}, {%{id: id}, _}} <-
            declared |> Enum.zip(results) |> Enum.uniq_by(fn {{_plugin, mod}, _} -> mod end),
          is_binary(id),
          do: {plugin, mod, id}

    # An id that couldn't be read may be the selected one.
    unread? =
      unread?(read, plugins, [:challenge_providers]) or
        Enum.any?(results, fn {done, _problems} -> not is_map_key(done, :id) end)

    built_in_collisions =
      for {plugin, mod, id} <- named, id in built_in_ids do
        "#{name(plugin)}: challenge provider #{inspect(mod)} takes the id #{inspect(id)}, " <>
          "which is a built-in's: it can never be selected"
      end

    collisions =
      named
      |> Enum.reject(fn {_plugin, _mod, id} -> id in built_in_ids end)
      |> Enum.group_by(fn {_plugin, _mod, id} -> id end)
      |> Enum.flat_map(fn
        {_id, [_one]} ->
          []

        {id, _many} ->
          ["challenge provider id #{inspect(id)} is declared by more than one module"]
      end)

    installed_ids = built_in_ids ++ Enum.map(named, fn {_plugin, _mod, id} -> id end)

    unread_problems ++
      malformed ++
      blocked ++
      conformance ++
      built_in_collisions ++
      collisions ++ selected_provider_problems(selected, installed_ids, unread?)
  end

  defp selected_provider_problems(nil, _installed_ids, _unread?), do: []

  # Booting with it records the variable as unusable and selects nothing
  # from it (#2508): with no provider in a config file, that is verification
  # off, so a typo is a problem, not a pass.
  defp selected_provider_problems({:malformed, raw}, _installed_ids, _unread?) do
    [
      "CHALLENGE_PROVIDER is #{inspect(raw)}, which is not a provider id: turnstile, " <>
        "recaptcha or a plugin's (a-z, 0-9, _). Kiln ignores it, so it selects no provider"
    ]
  end

  defp selected_provider_problems(id, installed_ids, unread?) do
    if unread? or id in installed_ids,
      do: [],
      else: ["CHALLENGE_PROVIDER names #{inspect(id)}, which no installed provider answers to"]
  end

  # Only what the operator set: a provider configured in a config file is the
  # project's own business, and an unset variable selects nothing. A value
  # that is not an id is `{:malformed, raw}`, reported above.
  @doc false
  def selected_challenge_provider(raw) do
    case KilnCMS.Challenge.parse_provider_id(raw) do
      {:ok, id} -> id
      :unset -> nil
      :invalid -> {:malformed, raw}
    end
  end

  # ── security posture checks (#2252) ────────────────────────────────────────
  #
  # The core resolves checks the same way at run time and drops a bad one with
  # a log line, so the page just shows one line fewer. This says so before
  # deploy, and names the collision the registry settles silently.
  #
  # Every read of plugin code here (`security_checks/0`, then each check's
  # metadata) runs under the posture registry's deadline, in processes nobody
  # supervises (`Registry.bounded_read/2`, #3812): this task starts no
  # application, and a callback that blocks is reported, not a hung doctor.
  @doc false
  def security_check_problems(plugins, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @callback_timeout_ms)

    raw =
      plugins
      |> Enum.map(fn plugin -> fn -> raw_security_checks(plugin) end end)
      |> Registry.bounded_read(timeout, messages: true)
      |> Enum.zip_with(plugins, fn result, plugin ->
        {plugin, checks_read(result, timeout)}
      end)

    # A plugin whose read was cut off is named by its module: `name/0` is
    # plugin code too, and may be what blocked.
    malformed =
      for {plugin, {:error, message}} <- raw,
          do: "#{name(plugin)}: security_checks/0 #{message}"

    malformed =
      malformed ++
        for {plugin, {:unread, message}} <- raw,
            do: "#{inspect(plugin)}: security_checks/0 #{message}"

    entries =
      for {plugin, {:ok, list}} <- raw,
          entry <- list,
          do: {plugin, entry}

    {declared, not_modules} = Enum.split_with(entries, fn {_plugin, entry} -> is_atom(entry) end)

    malformed =
      malformed ++
        for {plugin, entry} <- not_modules do
          "#{name(plugin)}: security_checks/0 entry #{inspect(entry)} is not a module"
        end

    unique = Enum.uniq_by(declared, &elem(&1, 1))

    described =
      unique
      |> Enum.map(fn {_plugin, mod} -> fn -> Kiln.Security.Check.describe(mod) end end)
      |> Registry.bounded_read(timeout, messages: true)
      |> Enum.zip_with(unique, fn result, {plugin, mod} ->
        {plugin, mod, check_read(result, timeout)}
      end)

    conformance =
      for {plugin, mod, {:error, problems}} <- described, problem <- problems do
        "#{name(plugin)}: security check #{inspect(mod)}: #{problem}"
      end

    named = for {plugin, mod, {:ok, %{id: id}}} <- described, do: {plugin, mod, id}

    reserved =
      for {plugin, mod, id} <- named, String.starts_with?(id, "core.") do
        "#{name(plugin)}: security check #{inspect(mod)} takes the id #{inspect(id)}, " <>
          "which is reserved for KilnCMS's own checks: it is never shown"
      end

    collisions =
      named
      |> Enum.reject(fn {_plugin, _mod, id} -> String.starts_with?(id, "core.") end)
      |> Enum.group_by(fn {_plugin, _mod, id} -> id end)
      |> Enum.flat_map(fn
        {_id, [_one]} ->
          []

        {id, [{first, _mod, _id} | _rest] = many} ->
          [
            "security check id #{inspect(id)} is declared by more than one module " <>
              "(#{Enum.map_join(many, ", ", fn {_p, mod, _id} -> inspect(mod) end)}); " <>
              "only #{name(first)}'s is shown"
          ]
      end)

    malformed ++ conformance ++ reserved ++ collisions
  end

  # The bounded read's answer, in `raw_security_checks/1`'s shape.
  defp checks_read({:ok, raw}, _timeout), do: raw

  defp checks_read({:error, :timeout}, timeout),
    do: {:unread, "did not answer within #{timeout} ms"}

  defp checks_read({:error, {:crashed, why}}, _timeout), do: {:unread, why}

  # In `Kiln.Security.Check.describe/1`'s shape.
  defp check_read({:ok, described}, _timeout), do: described

  defp check_read({:error, :timeout}, timeout),
    do: {:error, ["its metadata (id/0, title/0, ...) took longer than #{timeout} ms to read"]}

  defp check_read({:error, {:crashed, why}}, _timeout),
    do: {:error, ["reading its metadata failed: #{why}"]}

  # `{:ok, list}`, or `{:error, why}` for a callback that raises or answers
  # something other than a list; `{:ok, []}` for a plugin built against an
  # SDK without the callback.
  defp raw_security_checks(plugin) do
    if Code.ensure_loaded?(plugin) and function_exported?(plugin, :security_checks, 0) do
      case plugin.security_checks() do
        list when is_list(list) -> {:ok, list}
        other -> {:error, "must return a list, got #{inspect(other)}"}
      end
    else
      {:ok, []}
    end
  rescue
    error -> {:error, "raised: " <> FetchError.crash_message(:error, error)}
  catch
    # A throw or an exit is the plugin's fault too: reported, not a crash of
    # the whole doctor run.
    kind, reason -> {:error, FetchError.crash_message(kind, reason)}
  end

  # ── block :json render vs exported schema (#937) ───────────────────────────
  #
  # Mirrors `test/kiln/block/json_schema_test.exs`'s "conformance" describe —
  # build a populated struct, render it to `:json`, validate against the same
  # `$defs` `GET /api/schema` publishes. That test only ever runs core blocks
  # plus the in-repo test-suite fixture plugin; a downstream overlay's plugin
  # blocks are in `Blocks.modules()` at boot but never sit in this repo's
  # `mix test` run, so this is the only place the check reaches them.
  #
  # `$defs` is built from `plugins` (this task's own argument) rather than
  # `Kiln.Plugins.blocks()`: the latter is `Application.compile_env`, baked
  # when `lib/kiln/plugins.ex` compiled, so every other check in this task
  # already reads `plugin.blocks()` off the runtime config instead — the same
  # reason `mix kiln.plugins.doctor` is testable via `Application.put_env` at
  # all. `Blocks.core_modules/0` supplies "core blocks" directly rather than
  # backing them out of `Blocks.modules() -- Kiln.Plugins.blocks()`.
  #
  # Two failure modes need guarding against before `JsonSchema.defs/1` runs:
  #
  #   * a plugin block's own `c:Kiln.Block.Renderer.json_schema/0` raising —
  #     or blocking — `for_module/1` calls it with no rescue of its own, so
  #     unguarded it would cost every other block its check. Each plugin
  #     block's callback is probed first, in a process of its own; one that
  #     raises or blocks is excluded from the `$defs` build entirely (core
  #     blocks aren't probed — a raise there is a core bug, already covered by
  #     `test/kiln/block/json_schema_test.exs`, not a plugin's).
  #
  #   * two *different* plugins declaring a block with the same `_type` name —
  #     `JsonSchema.block_modules/1` (which `defs/1` calls) dedupes by `_type`
  #     via `Enum.uniq_by/2`, keeping only the first module for a given name.
  #     Plugin blocks are listed *before* the core set in the concatenation so
  #     a plugin/core collision always resolves to the plugin's own schema
  #     rather than the core block's (needed so that check isn't silently
  #     validated against the wrong shape either). But which of *two* plugin
  #     modules sharing a name comes first is only the order they are listed in.
  #     `winners` is exactly the module set `JsonSchema.block_modules/1` kept,
  #     so only the module that actually produced the `$defs` entry for its
  #     name gets its render checked against it; the other is already flagged
  #     as a naming conflict by `block_collisions/1` and skipped here rather
  #     than validated against a schema that isn't its own.
  defp block_problems(plugins, read, opts) do
    declared = contributed(plugins, read, :blocks)

    results =
      declared
      |> Enum.map(fn {plugin, module} ->
        {block_subject(plugin, module),
         [
           {:name, "reading its name", fn -> Info.name(module) end},
           {:schema, "json_schema/0", fn -> probe_block_json_schema(module) end}
         ]}
      end)
      |> run_steps(opts)

    probed = Enum.zip(declared, results)
    named = for {{plugin, _module}, {%{name: name}, _}} <- probed, do: {name, plugin}

    raised =
      for {{plugin, module}, {%{schema: {:error, message}}, _}} <- probed do
        "#{name(plugin)}: block #{inspect(module)}'s json_schema/0 raised (#{message})"
      end

    sound = for {pair, {%{name: _, schema: :ok}, _}} <- probed, do: pair

    block_collisions(named) ++
      Enum.flat_map(results, &elem(&1, 1)) ++ raised ++ block_schema_problems(sound, opts)
  end

  defp block_subject(plugin, module), do: "#{name(plugin)}: block #{inspect(module)}"

  defp block_schema_problems([], _opts), do: []

  # `blocks` are `{plugin, module}` pairs whose json_schema/0 just answered.
  defp block_schema_problems(blocks, opts) do
    candidates = Enum.uniq(Enum.map(blocks, &elem(&1, 1)) ++ Blocks.core_modules())
    # Loaded here, so it doesn't count against the deadline.
    Enum.each(candidates, &Code.ensure_loaded/1)

    build = fn -> {JsonSchema.defs(candidates), JsonSchema.block_modules(candidates)} end

    case run_steps([{"block schemas", [{:defs, "building them", build}]}], opts) do
      [{%{defs: {defs, winners}}, _none}] ->
        blocks
        |> Enum.filter(fn {_plugin, module} -> module in winners end)
        |> block_renders(defs, opts)

      [{_none, blocked}] ->
        blocked
    end
  end

  defp block_renders(blocks, defs, opts) do
    document = %{"$defs" => defs}

    blocks
    |> Enum.map(fn {plugin, module} ->
      render = fn -> block_render_problems(plugin, module, defs, document) end
      {block_subject(plugin, module), [{:render, "checking its :json render", render}]}
    end)
    |> run_steps(opts)
    |> Enum.flat_map(fn {done, blocked} -> Map.get(done, :render, []) ++ blocked end)
  end

  defp probe_block_json_schema(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :json_schema, 0) do
      module.json_schema()
    end

    :ok
  rescue
    e -> {:error, FetchError.crash_message(:error, e)}
  end

  defp block_render_problems(plugin, module, defs, document) do
    with true <- Code.ensure_loaded?(module) and function_exported?(module, :render, 2),
         name when not is_nil(name) <- Info.name(module),
         schema when not is_nil(schema) <- Map.get(defs, JsonSchema.def_name(name)) do
      # Both the populated branch (every field carrying a value) and the
      # required-only branch (`Sample.required_only/3` — the emptiest a block
      # can legitimately be post-#935, not a bare `struct(module)` with every
      # field nil, which a required field can no longer actually reach) — a
      # block like `KilnCMS.Blocks.Video` takes a different `:json` path
      # depending on which *optional* fields are present, and the core
      # conformance test checks both branches for exactly that reason.
      [Sample.populated(module), Sample.required_only(module)]
      |> Enum.flat_map(fn block ->
        rendered = Blocks.render(block, :json)
        validation = JsonSchemaValidator.validate(rendered, schema, document)
        block_validation_problems(plugin, name, validation)
      end)
    else
      _ -> []
    end
  rescue
    e ->
      raised_problem(
        plugin,
        "block #{inspect(module)}",
        "checking its :json render against its schema",
        e
      )
  end

  defp block_validation_problems(_plugin, _name, :ok), do: []

  defp block_validation_problems(plugin, name, {:error, errors}) do
    for error <- errors do
      "#{name(plugin)}: block #{inspect(name)} :json render disagrees with its " <>
        "exported schema (#{error}) — reconcile via c:Kiln.Block.Renderer.json_schema/0"
    end
  end

  # ── field type cast/2 vs its widget's implied shape (#937) ─────────────────
  #
  # `KilnCMS.SchemaExport` infers a field type's delivered JSON shape from its
  # editor widget (`c:Kiln.FieldType.input_type/0` / `c:input_parts/1`) unless
  # the type overrides `c:Kiln.FieldType.json_schema/1` to say otherwise —
  # `KilnCMS.CMS.FieldTypes.Recurrence` is the in-tree example: its widget is a
  # text input, but `cast/2` stores a list, so it declares the callback rather
  # than shipping a schema `SchemaExport` would infer wrong.
  #
  # This probes every plugin type that has *not* declared the callback by
  # casting a value shaped like what its own widget would submit, and
  # comparing the returned value's JSON kind against what the widget implies.
  # It is necessarily best-effort: a type whose `cast/2` rejects a generic
  # placeholder (a date format, an enum) answers `{:error, _}` and is skipped
  # rather than flagged — this catches a type that silently returns the wrong
  # *shape*, not one that merely dislikes the probe's sample value.
  defp field_type_schema_problems(plugin, mod) do
    if function_exported?(mod, :json_schema, 1), do: [], else: field_type_divergence(plugin, mod)
  end

  # `plugin.field_types()` is unvalidated third-party input — a non-atom entry
  # crashes `Code.ensure_loaded?/1` with a `FunctionClauseError` that isn't
  # about *this* module at all, and without a rescue here it takes the whole
  # doctor run down instead of being reported as that plugin's own problem.
  defp field_type_module?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :cast, 2) and
      function_exported?(mod, :name, 0)
  rescue
    _ -> false
  end

  # Same unvalidated-input hazard as `field_type_module?/1` above (a non-atom
  # `mod` crashes `Code.ensure_loaded?/1`), but for the collision check, which
  # only needs `name/0` — not the full contract `field_type_module?/1` checks.
  defp field_type_named?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :name, 0)
  rescue
    _ -> false
  end

  defp field_type_divergence(plugin, mod) do
    html_type = if function_exported?(mod, :input_type, 0), do: mod.input_type(), else: "text"

    definition =
      struct(FieldDefinition,
        name: "sample_field",
        field_type: mod.name(),
        required: false,
        content_type: probe_content_type(),
        # A select/enum-style `cast/2` legitimately validates its input against
        # `definition.options` (the real struct field this stands in for) —
        # an empty list would refuse every possible probe value unconditionally
        # and this check would never actually run for such a type, so it
        # carries the one value `scalar_divergence` is about to try.
        options: [widget_sample(html_type)]
      )

    case SchemaExport.parts(mod, definition) do
      [] -> scalar_divergence(plugin, mod, html_type, definition)
      parts -> composite_divergence(plugin, mod, definition, parts)
    end
  rescue
    # `inspect(mod)` rather than `mod.name()`: the exception being reported
    # may be `mod.name()` itself raising (it runs above, building
    # `definition`), and calling it again here would just raise past the
    # rescue instead of producing a message.
    e -> raised_problem(plugin, "field type #{inspect(mod)}", "checking cast/2", e)
  end

  # #1918: every hook a field type names must be in the colocated manifest
  # LiveView wrote at compile time (`@requirements ["compile"]` above). The
  # manifest is read as text — it is generated JS, one
  # `imp_…["<Module>.<Name>"] = …;` line per hook — because LiveView offers
  # no API listing the hooks it collected.
  defp field_type_hook_problems(plugin, mod, manifest) do
    if function_exported?(mod, :input_hook, 1),
      do: hook_problems(plugin, mod, manifest),
      else: []
  end

  defp hook_problems(plugin, mod, manifest) do
    definition =
      struct(FieldDefinition,
        name: "sample_field",
        field_type: mod.name(),
        required: false,
        content_type: probe_content_type()
      )

    case mod.input_hook(definition) do
      nil ->
        []

      %{hook: hook} when is_binary(hook) and hook != "" ->
        cond do
          is_nil(manifest) ->
            [
              "#{name(plugin)}: field type #{inspect(mod.name())} names hook #{inspect(hook)}, " <>
                "but no colocated-hook manifest was found at #{colocated_manifest_path()}"
            ]

          String.contains?(manifest, "[#{inspect(hook)}]") ->
            []

          true ->
            [
              "#{name(plugin)}: field type #{inspect(mod.name())} names hook #{inspect(hook)}, " <>
                "which is not a bundled colocated hook (declare it as " <>
                ~s(<script :type={ColocatedHook} name=".Name"> in a template of a module that ) <>
                "uses Phoenix.Component, " <>
                "and build the name with Kiln.FieldType.colocated_hook/2)"
            ]
        end

      other ->
        [
          "#{name(plugin)}: field type #{inspect(mod.name())} input_hook/1 returned " <>
            "#{inspect(other)}; expected %{hook: name, data: map} or nil"
        ]
    end
  rescue
    e -> raised_problem(plugin, "field type #{inspect(mod)}", "building its input_hook/1", e)
  end

  # #2284: `widgets/1` is read by the host on every field-definition write and
  # editor render, where a malformed entry is dropped silently (a plugin must
  # not be able to fail a save). This is where it gets named instead.
  defp field_type_widget_problems(plugin, mod) do
    if function_exported?(mod, :widgets, 1), do: widget_problems(plugin, mod), else: []
  end

  defp widget_problems(plugin, mod) do
    subject = "#{name(plugin)}: field type #{inspect(mod.name())} widgets/1"

    case mod.widgets(widget_probe(mod)) do
      widgets when is_list(widgets) ->
        names = Enum.map(widgets, &widget_entry_name/1)

        malformed =
          for {entry, nil} <- Enum.zip(widgets, names) do
            "#{subject} has entry #{inspect(entry)}; expected a machine-name atom " <>
              ~s[(lowercase letters, digits and underscores) or {name, "Label"}]
          end

        duplicates =
          names
          |> Enum.reject(&is_nil/1)
          |> Enum.frequencies()
          |> Enum.filter(fn {_name, count} -> count > 1 end)
          |> Enum.map(fn {name, _count} -> "#{subject} names #{inspect(name)} more than once" end)

        malformed ++ duplicates

      other ->
        ["#{subject} returned #{inspect(other)}; expected a list of names or {name, label} pairs"]
    end
  rescue
    e -> raised_problem(plugin, "field type #{inspect(mod)}", "listing its widgets/1", e)
  end

  @doc false
  # #2680: `multiple?/0` and `unique_items?/0` are read once, at compile time
  # (`KilnCMS.CMS.FieldTypes.list_capable/0`), where a raise or an answer that
  # is not `true` quietly leaves the type single-valued. A type that does take
  # lists must be a scalar for every editor input it offers, and cast a sample
  # to one string or number — the write path refuses a list whose items cast
  # to anything else. Public so a test can hand it inline modules.
  @spec field_type_list_problems([module()], %{module() => [module()]}, keyword()) ::
          [String.t()]
  def field_type_list_problems(plugins, field_types_by_plugin, opts \\ []) do
    plugins
    |> field_type_step(field_types_by_plugin, :list, opts)
    |> Enum.flat_map(fn {done, blocked} -> Map.get(done, :list, []) ++ blocked end)
  end

  # One of `field_type_steps/3` alone, for each field type.
  defp field_type_step(plugins, field_types_by_plugin, key, opts) do
    for(
      plugin <- plugins,
      mod <- Map.get(field_types_by_plugin, plugin, []),
      field_type_module?(mod),
      do:
        {field_type_subject(plugin, mod),
         plugin |> field_type_steps(mod, nil) |> Enum.filter(&(elem(&1, 0) == key))}
    )
    |> run_steps(opts)
  end

  defp list_problems(plugin, mod) do
    subject = "#{name(plugin)}: field type #{inspect(mod.name())}"

    answers =
      for callback <- [:multiple?, :unique_items?],
          function_exported?(mod, callback, 0),
          do: {callback, list_answer(plugin, mod, callback)}

    shape_problems =
      for {callback, {:ok, other}} <- answers, not is_boolean(other) do
        "#{subject} #{callback}/0 returned #{inspect(other)}; expected true or false"
      end

    raised = for {_callback, {:raised, problem}} <- answers, do: problem

    list? = match?({:ok, true}, Keyword.get(answers, :multiple?))

    problems =
      shape_problems ++
        raised ++ if(list?, do: scalar_list_problems(plugin, mod, subject), else: [])

    problems ++ probe_problems(list?, problems, mod, subject)
  end

  # The host decides list capability once, at compile time, probing
  # `input_parts/1` with a bare definition map rather than a
  # `FieldDefinition` struct; a type whose `input_parts/1` raises on that map
  # is quietly left single-valued. Say so, since nothing else would.
  defp probe_problems(true = _list?, [] = _problems, mod, subject) do
    if KilnCMS.CMS.FieldTypes.Capability.list_capable?(mod),
      do: [],
      else: [
        "#{subject} multiple?/0 returns true, but the host's probe of input_parts/1 " <>
          "(a definition map with only name, label, field_type, widget and multiple) " <>
          "raised or returned parts, so the type stays single-valued; make input_parts/1 " <>
          "return [] without reading other definition keys"
      ]
  end

  defp probe_problems(_list?, _problems, _mod, _subject), do: []

  defp list_answer(plugin, mod, callback) do
    {:ok, apply(mod, callback, [])}
  rescue
    e ->
      {:raised,
       hd(raised_problem(plugin, "field type #{inspect(mod)}", "answering #{callback}/0", e))}
  end

  # Every editor input the type offers, and none: `input_parts/1` must be `[]`
  # under each (a composite value is a repeating group's job), and a sample
  # of its single input must cast to one string or number.
  defp scalar_list_problems(plugin, mod, subject) do
    definitions =
      for widget <- [nil | offered_widget_names(mod)] do
        struct(FieldDefinition,
          name: "sample_field",
          label: "Sample field",
          field_type: mod.name(),
          required: false,
          multiple: false,
          widget: widget,
          content_type: probe_content_type()
        )
      end

    composite =
      for definition <- definitions,
          SchemaExport.parts(mod, %{definition | multiple: true}) != [] do
        "#{subject} multiple?/0 is true, but its input_parts/1 is not [] " <>
          if(definition.widget, do: "for its #{inspect(definition.widget)} input", else: "") <>
          "; a list holds one scalar per item — use a repeating group field for composite values"
      end

    case Enum.uniq(composite) do
      [] -> sample_cast_problems(mod, hd(definitions), subject)
      composite -> composite
    end
  rescue
    e -> raised_problem(plugin, "field type #{inspect(mod)}", "checking it can hold a list", e)
  end

  # A sample of the type's single input, cast as one item of a list is: it
  # must answer one string or number. A refusal is the sample's fault, not a
  # problem (`field_type_divergence/2` says the same).
  defp sample_cast_problems(mod, definition, subject) do
    html_type = if function_exported?(mod, :input_type, 0), do: mod.input_type(), else: "text"

    case mod.cast(widget_sample(html_type), definition) do
      {:ok, value} when not (is_binary(value) or is_number(value)) ->
        [
          "#{subject} multiple?/0 is true, but cast/2 of a sample value returned " <>
            "#{inspect(value)}; each item of a list must cast to one string or number"
        ]

      _scalar_or_refused ->
        []
    end
  end

  defp offered_widget_names(mod) do
    if function_exported?(mod, :widgets, 1) do
      for entry <- List.wrap(mod.widgets(widget_probe(mod))),
          name = widget_entry_name(entry),
          name != nil,
          uniq: true,
          do: Atom.to_string(name)
    else
      []
    end
  rescue
    _exception -> []
  end

  @doc false
  # #2680: what `field_type_list_problems/2` does not fail on but an author
  # should hear. Public for the same reason.
  @spec field_type_list_notes([module()], %{module() => [module()]}) :: [String.t()]
  def field_type_list_notes(plugins, field_types_by_plugin) do
    plugins
    |> field_type_step(field_types_by_plugin, :notes, [])
    |> Enum.flat_map(fn {done, _blocked} -> Map.get(done, :notes, []) end)
  end

  defp list_notes(plugin, mod) do
    subject = "#{name(plugin)}: field type #{inspect(mod.name())}"
    list? = KilnCMS.CMS.FieldTypes.Capability.list_capable?(mod)

    unique? =
      function_exported?(mod, :unique_items?, 0) and
        KilnCMS.CMS.FieldTypes.Capability.unique_items?(mod)

    hooked? = list? and hook?(mod)

    Enum.reject(
      [
        (unique? and not list?) &&
          "#{subject} has unique_items?/0 but does not take lists (multiple?/0), so it has no effect",
        hooked? &&
          "#{subject} takes lists and has an input_hook/1; the hook is not attached to a list " <>
            "field's item inputs, so a list field of it works without it"
      ],
      &(&1 == false)
    )
  end

  defp hook?(mod) do
    function_exported?(mod, :input_hook, 1) and
      mod.input_hook(struct(FieldDefinition, name: "sample_field", field_type: mod.name())) != nil
  rescue
    _exception -> false
  end

  # The one definition every `widgets/1` probe here asks with (#2883): a whole
  # `FieldDefinition`, as the host passes on save and in the fields admin, so
  # the shape check and the list check see the same answer.
  defp widget_probe(mod) do
    struct(FieldDefinition,
      name: "sample_field",
      label: "Sample field",
      field_type: mod.name(),
      required: false,
      content_type: probe_content_type()
    )
  end

  # The widget's name when `entry` is one the SDK allows, else nil.
  defp widget_entry_name({name, label}) when is_binary(label), do: widget_entry_name(name)

  defp widget_entry_name(name) when is_atom(name) and name not in [nil, true, false] do
    if Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, Atom.to_string(name)), do: name
  end

  defp widget_entry_name(_entry), do: nil

  defp colocated_manifest do
    case File.read(colocated_manifest_path()) do
      {:ok, text} -> text
      {:error, _reason} -> nil
    end
  end

  # Where `Phoenix.LiveView.ColocatedAssets` writes it: the configured
  # `:target_directory` (or `<build>/phoenix-colocated`), then the app name.
  defp colocated_manifest_path do
    settings =
      Application.get_env(
        :phoenix_live_view,
        :colocated_assets,
        Application.get_env(:phoenix_live_view, :colocated_js, [])
      )

    settings
    |> Keyword.get(:target_directory, Path.join(Mix.Project.build_path(), "phoenix-colocated"))
    |> Path.join(to_string(Mix.Project.config()[:app]))
    |> Path.join("index.js")
  end

  # Shared "this plugin's own code raised" message, used by every rescue in
  # this task that reports one (`block_render_problems/4`,
  # `field_type_divergence/2`) — kept as one template so the phrasing doesn't
  # drift between them.
  defp raised_problem(plugin, subject, action, exception) do
    why = FetchError.crash_message(:error, exception)
    ["#{name(plugin)}: #{subject} raised while #{action} (#{why})"]
  end

  # A synthetic probe `definition` inevitably leaves most `FieldDefinition`
  # fields unset (there's no real content write to draw them from), but
  # `content_type`/`type_definition_id` being BOTH nil is a state a real
  # definition never has (see `FieldDefinition`'s own moduledoc) — and a
  # `cast/2` that reasonably reads `definition.content_type` (the core
  # `coerce_reference/3` does exactly this) raises on it, which this check's
  # `rescue` then reports as a plugin problem for a plugin that works
  # correctly against every real definition it's ever actually called with.
  # Picking a real, compiled content type closes that gap without needing to
  # guess anything content-type-specific about what the plugin itself does.
  defp probe_content_type do
    case KilnCMS.CMS.ContentTypes.types() do
      [type | _] -> type
      [] -> nil
    end
  end

  defp scalar_divergence(plugin, mod, html_type, definition) do
    case mod.cast(widget_sample(html_type), definition) do
      {:ok, value} ->
        divergence_problem(
          plugin,
          mod,
          value_kind(value),
          widget_kind(html_type),
          "for a value its #{inspect(html_type)} widget submits",
          "that widget"
        )

      _ ->
        []
    end
  end

  defp composite_divergence(plugin, mod, definition, parts) do
    sample =
      Map.new(parts, fn part -> {part.key, widget_sample(Map.get(part, :type, "text"))} end)

    case mod.cast(sample, definition) do
      {:ok, result} when is_map(result) ->
        # `cast/2`'s contract only requires a JSON-native return, not that its
        # keys match `input_parts/1`'s exact key type — an idiomatic
        # atom-keyed composite return (e.g. `%{lat: 1.0}`) is JSON-native too
        # (Jason stringifies atom keys on encode, so it round-trips correctly
        # through the real jsonb write path) and must not read as "missing".
        stringified = Map.new(result, fn {k, v} -> {to_string(k), v} end)
        Enum.flat_map(parts, &part_divergence(plugin, mod, &1, stringified))

      {:ok, other} ->
        [
          "#{name(plugin)}: field type #{inspect(mod.name())} declares composite input_parts/1 " <>
            "but cast/2 returns #{value_kind(other)}, not an object — declare " <>
            "c:Kiln.FieldType.json_schema/1 to describe the delivered shape"
        ]

      _ ->
        []
    end
  end

  defp part_divergence(plugin, mod, part, result) do
    # `to_string/1` on the lookup key: `c:Kiln.FieldType.input_part/0`'s `:key`
    # is typed as a `String.t()`, but nothing at runtime enforces a plugin
    # actually declares one — coercing here keeps the lookup working against
    # `composite_divergence/4`'s now-stringified `result` even if it doesn't.
    actual = result |> Map.get(to_string(part.key)) |> value_kind()
    expected = widget_kind(Map.get(part, :type, "text"))

    divergence_problem(
      plugin,
      mod,
      actual,
      expected,
      "for part #{inspect(part.key)}",
      "that part's widget"
    )
  end

  # Shared "cast/2 returns the wrong JSON kind" message, used by both the
  # scalar (`scalar_divergence/4`) and composite-part (`part_divergence/4`)
  # checks — `location`/`widget_ref` are the only wording that differs
  # between them ("a value its ... widget submits" vs "part ...").
  defp divergence_problem(plugin, mod, actual, expected, location, widget_ref) do
    if divergent?(actual, expected) do
      [
        "#{name(plugin)}: field type #{inspect(mod.name())}'s cast/2 returns #{actual} " <>
          "#{location}, but #{widget_ref} implies #{expected} — declare " <>
          "c:Kiln.FieldType.json_schema/1 if this is intentional"
      ]
    else
      []
    end
  end

  # `"unknown"` means `value_kind/1` couldn't classify `actual` at all (some
  # JSON-encodable struct neither it nor `widget_kind/1` has a case for, since
  # the latter never returns `"unknown"` itself) — that's inconclusive, not a
  # mismatch. Flagging it would false-positive on any plugin struct this table
  # simply hasn't been taught about yet, the same reason `Decimal` earned an
  # explicit `value_kind/1` clause instead of being left to fall through here.
  defp divergent?("unknown", _expected), do: false
  defp divergent?(actual, expected), do: actual != expected

  defp widget_sample("number"), do: "3"
  defp widget_sample("range"), do: "3"
  defp widget_sample("checkbox"), do: "true"
  defp widget_sample("date"), do: "2026-01-01"
  defp widget_sample("datetime-local"), do: "2026-01-01T00:00:00"
  defp widget_sample("month"), do: "2026-01"
  defp widget_sample("week"), do: "2026-W01"
  defp widget_sample("time"), do: "00:00"
  defp widget_sample("email"), do: "sample@example.com"
  defp widget_sample("url"), do: "https://example.com"
  defp widget_sample("color"), do: "#112233"
  defp widget_sample("tel"), do: "+15555550100"
  defp widget_sample(_), do: "sample"

  # Delegates to `KilnCMS.SchemaExport.html_input_json_type/1` rather than
  # reimplementing its clause table — that function already answers exactly
  # "what JSON type does this HTML input type imply", the same question this
  # module asks of a widget.
  defp widget_kind(html_type), do: SchemaExport.html_input_json_type(html_type)

  # Not the same question `KilnCMS.JsonSchemaValidator.type_matches?/2` answers,
  # despite the overlapping is_binary/is_boolean/is_number/is_list/is_map
  # cases: that function tests a value against one *named* schema type from an
  # already-JSON-serialized `:json` render; this classifies a *raw* value
  # straight off `cast/2`, which can still be a native `Date`/`DateTime`
  # struct (never a bare struct once it's gone through JSON). Two different
  # value domains, so not consolidated.
  defp value_kind(v) when is_binary(v), do: "string"
  defp value_kind(v) when is_boolean(v), do: "boolean"
  defp value_kind(v) when is_number(v), do: "number"
  defp value_kind(v) when is_list(v), do: "array"
  # `cast/2` may legitimately hand back a native date/time struct rather than
  # the ISO 8601 string it will eventually be delivered as — without this,
  # `is_map/1` below classified it as `"object"`, a false-positive divergence
  # against any ordinary string-typed widget.
  defp value_kind(%mod{}) when mod in [Date, DateTime, NaiveDateTime, Time], do: "string"
  # `Decimal` is the common non-builtin numeric struct a field type's cast/2
  # returns (currency, precision-sensitive amounts) without declaring
  # `json_schema/1` — `Jason.Encoder` renders it as a JSON *string*
  # (`Decimal.to_string/1`), matching what an ordinary text-input widget
  # already implies, so it belongs with the date/time family above rather
  # than falling through to `"unknown"`.
  defp value_kind(%Decimal{}), do: "string"
  defp value_kind(%_{}), do: "unknown"
  defp value_kind(v) when is_map(v), do: "object"
  defp value_kind(nil), do: "null"
  defp value_kind(_), do: "unknown"
end
