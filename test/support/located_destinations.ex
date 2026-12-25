defmodule KilnCMS.Test.LocatedDestinations do
  @moduledoc """
  Two plugin backup destination adapters that tell where they write
  (`c:Kiln.BackupDestination.location/1`, #3118, #3864): `Located`
  (`"located_test"`) and `LocatedOther` (`"located_other_test"`). Not
  registered by default: `install!/1` adds them, for the rest of the test.
  """

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.Destination

  @doc """
  Install `adapters` as the only ones besides Kiln's own until the test ends.
  `callback_timeout_ms:` shortens the deadline `location/1` gets.
  """
  @spec install!([module()], keyword()) :: :ok
  def install!(adapters, opts \\ []) do
    original = Application.get_env(:kiln_cms, Destination, [])
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:kiln_cms, Destination, original) end)
    Application.put_env(:kiln_cms, Destination, [{:extra_adapters, adapters} | opts])
  end

  @doc """
  The kinds whose `location/1` was called for the calling test process since
  the last look, in order. A call reports itself before it answers, so all of
  them are here once the read has returned.
  """
  @spec location_calls() :: [String.t()]
  def location_calls do
    receive do
      {:location_called, kind, _secrets} -> [kind | location_calls()]
    after
      0 -> []
    end
  end

  # Two plugin kinds that tell where they write: `"store"` names the store,
  # `"path"` the folder in it. `"location_mode"` breaks `location/1` the
  # ways a plugin might, `"sleep"` by never answering. Every call reports the
  # secrets it was handed to the test process: `location/1` runs in a reader
  # of its own, whose `$callers` name it.
  for {name, kind} <- [{Located, "located_test"}, {LocatedOther, "located_other_test"}] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Kiln.BackupDestination

      @impl Kiln.BackupDestination
      def kind, do: unquote(kind)
      @impl Kiln.BackupDestination
      def label, do: unquote(kind)

      @impl Kiln.BackupDestination
      def fields do
        [
          %{name: "store", type: :string, required?: true, help: nil},
          %{name: "path", type: :string, required?: false, help: nil},
          %{name: "note", type: :string, required?: false, help: nil},
          %{name: "location_mode", type: :string, required?: false, help: nil},
          %{name: "token", type: :secret, required?: false, help: nil}
        ]
      end

      @impl Kiln.BackupDestination
      def supports, do: [:list, :delete]

      @impl Kiln.BackupDestination
      def location(%Config{settings: settings, secrets: secrets}) do
        [_caller | _] = callers = Process.get(:"$callers")
        send(List.last(callers), {:location_called, unquote(kind), secrets})
        answer(settings["location_mode"], settings)
      end

      defp answer("sleep", _settings), do: Process.sleep(:infinity)

      defp answer("own_timeout", _settings),
        do: Task.await(Task.async(fn -> Process.sleep(:infinity) end), 10)

      # The timeout is in a task it awaits, linked to it.
      defp answer("linked_timeout", _settings) do
        fn -> Task.await(Task.async(fn -> Process.sleep(:infinity) end), 10) end
        |> Task.async()
        |> Task.await()
      end

      defp answer("task_exit", _settings),
        do: Task.await(Task.async(fn -> exit(:location_helper_broke) end))

      defp answer("linked_exit", _settings) do
        spawn_link(fn -> exit(:location_helper_broke) end)
        Process.sleep(:infinity)
      end

      defp answer("unknown", _settings), do: :unknown
      defp answer("raise", _settings), do: raise("location broke")
      defp answer("throw", _settings), do: throw(:location_broke)
      defp answer("exit", _settings), do: exit(:location_broke)
      defp answer("bad_shape", _settings), do: {:ok, "store/path"}
      defp answer("bad_segments", settings), do: {:ok, {settings["store"], [1, 2]}}
      defp answer("bad_namespace", _settings), do: {:ok, {:store, ["kiln"]}}

      # `["kiln" | "prod"]`, built at runtime: Dialyzer refuses it as a literal.
      defp answer("improper", settings),
        do: {:ok, {settings["store"], List.foldr(["kiln"], "prod", &[&1 | &2])}}

      defp answer(_mode, settings),
        do: {:ok, {settings["store"], String.split(settings["path"] || "", "/", trim: true)}}

      @impl Kiln.BackupDestination
      def validate(_config), do: :ok
      @impl Kiln.BackupDestination
      def test(_config), do: :ok
      @impl Kiln.BackupDestination
      def put(_config, _file, _opts), do: :ok
      @impl Kiln.BackupDestination
      def list(_config), do: {:ok, []}
      @impl Kiln.BackupDestination
      def get(_config, _ref, _to), do: :ok
      @impl Kiln.BackupDestination
      def delete(_config, _ref), do: :ok
      @impl Kiln.BackupDestination
      def describe(config), do: "#{config.settings["store"]}/#{config.settings["path"]}"
    end
  end
end
