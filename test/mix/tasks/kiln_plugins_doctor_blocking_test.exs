defmodule Mix.Tasks.Kiln.Plugins.DoctorBlockingTest do
  @moduledoc """
  `mix kiln.plugins.doctor` on plugins whose code blocks or crashes (#3854):
  each is a problem line, one per blocker, and never a hung or crashed run.

  `async: false`: one test selects an image backend in application env.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Kiln.Plugins.Doctor

  # The doctor asks nothing of these: version and homepage are display only,
  # and the rest are read where they are used.
  @not_read [:version, :homepage, :advisories, :spam_checks, :children]

  # One plugin per callback that never answers it, and one per callback that
  # raises, from the doctor's own list: a callback added there is covered here.
  for callback <- Doctor.callbacks() do
    for {kind, body} <- [
          {Blocks, quote(do: Process.sleep(:infinity))},
          {Raises, quote(do: raise("broken on purpose"))}
        ] do
      defmodule Module.concat([__MODULE__, kind, Macro.camelize(to_string(callback))]) do
        @moduledoc false
        use Kiln.Plugin
        def unquote(callback)(), do: unquote(body)
      end
    end
  end

  # Loads what the doctor's own checks need (the router, every core block), so
  # no test's time limit pays for it.
  setup_all do
    Doctor.report([])
    :ok
  end

  defp plugin(kind, callback),
    do: Module.concat([__MODULE__, kind, Macro.camelize(to_string(callback))])

  # `report/2` with short deadlines, failing when it takes longer than `ms`.
  defp report(plugins, ms \\ 8_000) do
    {micros, report} =
      :timer.tc(fn -> Doctor.report(plugins, timeout: 300, module_timeout: 500) end)

    assert micros < ms * 1000, "took #{div(micros, 1000)} ms"
    report
  end

  # What a run without the plugin finds (the checkout's own state).
  defp problems(plugins) do
    {found, _notes} = report(plugins)
    {baseline, _notes} = Doctor.report([])
    found -- baseline
  end

  test "the callbacks it reads are the contract's, but for the ones it never calls" do
    contract =
      for {name, 0} <- Kiln.Plugin.behaviour_info(:callbacks),
          name not in @not_read,
          do: name

    assert Enum.sort(Doctor.callbacks()) == Enum.sort(contract)
  end

  describe "a plugin with one callback that" do
    for callback <- Doctor.callbacks() do
      test "blocks (#{callback}/0) is one problem line" do
        plugin = plugin(Blocks, unquote(callback))
        assert [problem] = problems([plugin])
        assert problem =~ "#{unquote(callback)}/0 did not answer within 300 ms"
      end

      test "raises (#{callback}/0) is one problem line" do
        plugin = plugin(Raises, unquote(callback))
        assert [problem] = problems([plugin])
        assert problem =~ "#{unquote(callback)}/0"
        assert problem =~ "broken on purpose"
      end
    end
  end

  test "a client's error is named without the request, and a long message is cut" do
    defmodule QuotingPlugin do
      use Kiln.Plugin

      @client %Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, "/quoted"}}

      def blocks, do: raise(@client)
      def security_checks, do: raise(@client)
      def nav_items, do: raise("one\ntwo " <> String.duplicate("a", 5_000))
    end

    found = problems([QuotingPlugin])
    assert length(found) == 3
    refute Enum.any?(found, &(&1 =~ "/quoted"))

    for callback <- ["blocks/0", "security_checks/0"],
        do: assert(Enum.any?(found, &(&1 =~ callback and &1 =~ "invalid_request_target")))

    assert nav = Enum.find(found, &(&1 =~ "nav_items/0"))
    assert nav =~ "raised one two aaa"
    assert String.length(nav) < 400
  end

  test "every callback blocking at once costs one deadline, and one line each" do
    found = problems(for callback <- Doctor.callbacks(), do: plugin(Blocks, callback))
    assert length(found) == length(Doctor.callbacks())

    for callback <- Doctor.callbacks() do
      assert Enum.any?(found, &(&1 =~ "#{callback}/0 did not answer within")),
             "no line for #{callback}/0 in:\n#{Enum.join(found, "\n")}"
    end
  end

  test "a callback that answers something other than a list is a problem line" do
    defmodule MapBlocksPlugin do
      use Kiln.Plugin
      def blocks, do: %{not: :a_list}
      def nav_items, do: [%{path: "/editor/x"} | :improper]
    end

    assert ["" <> blocks, "" <> nav] = problems([MapBlocksPlugin])
    assert blocks =~ "blocks/0 must return a list, got %{not: :a_list}"
    assert nav =~ "nav_items/0 must return a list"
  end

  test "a blocker costs neither its plugin's nor another's other checks" do
    defmodule HalfBlockedPlugin do
      use Kiln.Plugin
      def blocks, do: Process.sleep(:infinity)
      def oban_queues, do: [firing: 9]
    end

    defmodule RudeNeighbourPlugin do
      use Kiln.Plugin
      def admin_routes, do: [{"/elsewhere", KilnCMS.FixturePlugin.PanelLive, :index}]
    end

    found = problems([HalfBlockedPlugin, RudeNeighbourPlugin])
    assert length(found) == 3
    assert Enum.any?(found, &(&1 =~ "blocks/0 did not answer"))
    assert Enum.any?(found, &(&1 =~ "queue :firing redefines a core Oban queue"))
    assert Enum.any?(found, &(&1 =~ "must live under /editor"))
  end

  describe "a plugin with a hand-written @behaviour" do
    {required, may_be_missing} = Doctor.contract()

    # Every callback but one, for each one.
    for left_out <- required ++ may_be_missing do
      defmodule Module.concat([__MODULE__, Without, Macro.camelize(to_string(left_out))]) do
        @moduledoc false
        for callback <- required ++ may_be_missing, callback != left_out do
          case callback do
            :name -> def name, do: "handwritten"
            :summary -> def summary, do: "Does nothing"
            nilable when nilable in [:version, :homepage] -> def unquote(nilable)(), do: nil
            list -> def unquote(list)(), do: []
          end
        end
      end
    end

    defp without(callback),
      do: Module.concat([__MODULE__, Without, Macro.camelize(to_string(callback))])

    test "is held to the whole contract, but for what may be missing" do
      {required, may_be_missing} = Doctor.contract()
      contract = for {name, 0} <- Kiln.Plugin.behaviour_info(:callbacks), do: name
      assert Enum.sort(required ++ may_be_missing) == Enum.sort(contract)
    end

    # `domains/0` is how a plugin is told from any other module.
    for callback <- required, callback != :domains do
      test "that leaves out #{callback}/0 is one problem line" do
        plugin = without(unquote(callback))
        name = if unquote(callback) == :name, do: inspect(plugin), else: "handwritten"
        assert problems([plugin]) == ["#{name}: #{unquote(callback)}/0 is missing"]
      end
    end

    test "that leaves out domains/0 is not a plugin" do
      assert [problem] = problems([without(:domains)])
      assert problem =~ "is not a Kiln.Plugin"
    end

    for callback <- may_be_missing do
      test "may leave out #{callback}/0" do
        assert problems([without(unquote(callback))]) == []
      end
    end
  end

  test "a module that isn't a plugin is reported, not a crash" do
    assert [problem] = problems([Kiln.NoSuchPlugin])
    assert problem =~ "Kiln.NoSuchPlugin is not a Kiln.Plugin"
  end

  describe "nothing is reported twice because a list couldn't be read:" do
    test "the selected image backend and verification provider" do
      previous = Application.fetch_env(:kiln_cms, :image_backend)
      Application.put_env(:kiln_cms, :image_backend, KilnCMS.FixturePlugin.ImageBackend)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, :image_backend, value)
          :error -> Application.delete_env(:kiln_cms, :image_backend)
        end
      end)

      # Undeclared is a problem; undeclared as far as anyone can tell isn't.
      assert [problem] = image_problems([])
      assert problem =~ "is not declared by any installed plugin"
      assert [problem] = image_problems([plugin(Blocks, :image_backends)])
      assert problem =~ "image_backends/0 did not answer"

      assert [problem] = Doctor.challenge_provider_problems([], "acme")
      assert problem =~ ~s(CHALLENGE_PROVIDER names "acme")

      assert [problem] =
               Doctor.challenge_provider_problems([plugin(Blocks, :challenge_providers)], "acme",
                 timeout: 100
               )

      assert problem =~ "challenge_providers/0 did not answer within 100 ms"
    end

    test "a compiled plugin's mounted routes" do
      # `KilnCMS.FixturePlugin` is mounted in the compiled router; its own plug
      # routes stay its own while another plugin's can't be read.
      assert Doctor.plug_route_problems([KilnCMS.FixturePlugin], nil, timeout: 1000) == []

      assert [problem] =
               Doctor.plug_route_problems(
                 [KilnCMS.FixturePlugin, plugin(Blocks, :public_routes)],
                 nil,
                 timeout: 300
               )

      assert problem =~ "public_routes/0 did not answer"
    end

    test "a compiled plugin that isn't one of those checked, whose routes can't be read" do
      blocked = plugin(Blocks, :public_routes)
      opts = [timeout: 300, compiled: [KilnCMS.FixturePlugin, blocked, blocked]]

      # Its line is here, since nothing else read it...
      assert [problem] = Doctor.plug_route_problems([KilnCMS.FixturePlugin], nil, opts)
      assert problem =~ "public_routes/0 did not answer within 300 ms"

      # ...and only once when it is among those checked.
      assert [_one] = Doctor.plug_route_problems([KilnCMS.FixturePlugin, blocked], nil, opts)

      {found, _notes} = Doctor.report([blocked], opts)
      assert Enum.count(found, &(&1 =~ "public_routes/0 did not answer")) == 1

      {found, _notes} = Doctor.report([], opts)
      assert Enum.count(found, &(&1 =~ "public_routes/0 did not answer")) == 1
    end

    test "the domains of a plugin whose scrub declaration couldn't be read" do
      alias KilnCMS.PluginScrubFixtures, as: F

      defmodule BlockedScrubPlugin do
        use Kiln.Plugin
        def domains, do: F.DeclaringPlugin.domains()
        def staging_scrub, do: Process.sleep(:infinity)
      end

      defmodule BlockedDomainsPlugin do
        use Kiln.Plugin
        def domains, do: Process.sleep(:infinity)
      end

      domains = Doctor.core_domains() ++ F.DeclaringPlugin.domains()

      for plugin <- [BlockedScrubPlugin, BlockedDomainsPlugin] do
        opts = [timeout: 300]
        assert [problem] = Doctor.staging_scrub_problems([plugin], domains, opts)
        assert problem =~ "/0 did not answer within 300 ms"
        assert Doctor.undeclared_scrub_tables([plugin], domains, opts) == []
      end

      # Nobody's, as far as the doctor can tell, when every plugin answers.
      assert [_ | _] = Doctor.undeclared_scrub_tables([], domains)
    end
  end

  defp image_problems(plugins) do
    Doctor.image_backend_problems(plugins, KilnCMS.FixturePlugin.ImageBackend, timeout: 300)
  end

  # The modules a plugin contributes, each checked in a process of its own.

  defmodule SlowCastType do
    @moduledoc false
    use Kiln.FieldType
    def name, do: :slow_cast
    def cast(_value, _definition), do: Process.sleep(:infinity)
    # Checked after cast/2, which blocks first: its line is not reached.
    def widgets(_definition), do: :not_a_list
  end

  defmodule SlowHookType do
    @moduledoc false
    use Kiln.FieldType
    def name, do: :slow_hook
    # Wrong, and checked before input_hook/1: the line is kept.
    def cast(_value, _definition), do: {:ok, %{}}
    def input_hook(_definition), do: Process.sleep(:infinity)
  end

  defmodule SlowNameType do
    @moduledoc false
    use Kiln.FieldType
    def name, do: Process.sleep(:infinity)
    def cast(value, _definition), do: {:ok, value}
  end

  defmodule SlowSchemaBlock do
    @moduledoc false
    use Kiln.Block

    block :slow_schema do
      field :label, :string
    end

    @impl Kiln.Block.Renderer
    def render(_block, _surface), do: nil
    @impl Kiln.Block.Renderer
    def search_text(_block), do: ""
    @impl Kiln.Block.Renderer
    def json_schema, do: Process.sleep(:infinity)
  end

  defmodule SlowRenderBlock do
    @moduledoc false
    use Kiln.Block

    block :slow_render do
      field :label, :string
    end

    @impl Kiln.Block.Renderer
    def render(_block, _surface), do: Process.sleep(:infinity)
    @impl Kiln.Block.Renderer
    def search_text(_block), do: ""
  end

  defmodule BadRenderBlock do
    @moduledoc false
    use Kiln.Block

    block :bad_render do
      field :label, :string
    end

    @impl Kiln.Block.Renderer
    def render(_block, :json), do: %{"_type" => "bad_render", "surprise" => 1}
    def render(_block, _surface), do: nil
    @impl Kiln.Block.Renderer
    def search_text(_block), do: ""
  end

  defmodule SlowBackend do
    @moduledoc false
    @behaviour Kiln.ImageBackend
    def configured?, do: true
    def accepts?(_candidate), do: true
    def store(key, _path), do: {:ok, key}
    def fetch(_key), do: {:error, :not_found}
    def delete(_key), do: :ok
    def url(key), do: key
    def render_url(_key, _spec), do: :unsupported
    def key_for_url(_url), do: :error
    def csp_hosts, do: []
    def name, do: Process.sleep(:infinity)
  end

  defmodule SlowProvider do
    @moduledoc false
    @behaviour Kiln.Challenge.Provider
    def id, do: "slow_provider"
    def label, do: Process.sleep(:infinity)
    def widget, do: %{}
    def csp_sources, do: %{}
    def verify(_token, _opts), do: :ok
  end

  defmodule SlowDestination do
    @moduledoc false
    use Kiln.BackupDestination
    def kind, do: Process.sleep(:infinity)
    def label, do: "slow"
    def fields, do: []
    def validate(_config), do: :ok
    def test(_config), do: :ok
    def put(_config, _file, _opts), do: :ok
    def list(_config), do: {:ok, []}
    def get(_config, _ref, _to), do: :ok
    def delete(_config, _ref), do: :ok
    def describe(_config), do: "slow"
  end

  defmodule CrashingDestination do
    @moduledoc false
    use Kiln.BackupDestination
    def kind, do: "crashing"
    def supports, do: exit(:gone)
    def label, do: "crashing"
    def fields, do: []
    def validate(_config), do: :ok
    def test(_config), do: :ok
    def put(_config, _file, _opts), do: :ok
    def list(_config), do: {:ok, []}
    def get(_config, _ref, _to), do: :ok
    def delete(_config, _ref), do: :ok
    def describe(_config), do: "crashing"
  end

  defmodule SlowModulesPlugin do
    @moduledoc false
    use Kiln.Plugin
    def name, do: "slow_modules"
    def field_types, do: [SlowCastType, SlowHookType, SlowNameType]
    def blocks, do: [SlowSchemaBlock, SlowRenderBlock, BadRenderBlock]
    def image_backends, do: [SlowBackend]
    def challenge_providers, do: [SlowProvider]
    def backup_destinations, do: [SlowDestination, CrashingDestination]
  end

  test "each contributed module that blocks is one line naming it and what it was doing, " <>
         "and what was found before it is kept" do
    found = problems([SlowModulesPlugin])

    blocked = [
      {SlowCastType, "field type", "checking cast/2"},
      {SlowHookType, "field type", "building its input_hook/1"},
      {SlowNameType, "field type", "name/0"},
      {SlowSchemaBlock, "block", "json_schema/0"},
      {SlowRenderBlock, "block", "checking its :json render"},
      {SlowBackend, "image backend", "name/0"},
      {SlowProvider, "challenge provider", "reading what it declares"},
      {SlowDestination, "backup destination", "kind/0"}
    ]

    for {module, what, doing} <- blocked do
      line = "slow_modules: #{what} #{inspect(module)}: #{doing} did not answer within 500 ms"
      assert line in found, "missing: #{line}\nin:\n#{Enum.join(found, "\n")}"
    end

    assert Enum.any?(
             found,
             &(&1 =~ "#{inspect(CrashingDestination)}: supports/0 crashed (exit: :gone)")
           )

    # Found although a sibling module blocks, and before SlowHookType did.
    assert Enum.any?(found, &(&1 =~ "block :bad_render :json render disagrees"))
    assert Enum.any?(found, &(&1 =~ "field type :slow_hook's cast/2 returns object"))

    assert Enum.count(found, &(&1 =~ "did not answer")) == length(blocked)
    assert Enum.count(found, &(&1 =~ inspect(SlowCastType))) == 1
  end
end
