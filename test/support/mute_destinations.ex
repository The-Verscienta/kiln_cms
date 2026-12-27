defmodule KilnCMS.Test.MuteDestinations do
  @moduledoc """
  Plugin backup destination adapters whose static callbacks (`kind/0`,
  `label/0`, `fields/0`, `supports/0`) block or break when a test says so
  (#4043): `Mute` (`"mute_test"`), `Chatty` (`"chatty_test"`) and `Twin`,
  which has `Mute`'s kind. `Plugin` is a plugin that contributes them. Not
  registered by default: `install!/2` adds them, for the rest of the test.

  Every call is told to the test process: `{:asked, module, callback}` for a
  static callback, `{:did, module, fun}` for one that would reach a store.
  """

  alias KilnCMS.Backups.Destination

  @doc """
  Installs `adapters`, in order, as the only ones besides Kiln's own until the
  test ends. Options: `:entries` (what `list/1` answers) and
  `:callback_timeout_ms` (500 by default).
  """
  @spec install!([module()], keyword()) :: :ok
  def install!(adapters, opts \\ []) do
    restore_later(Destination)
    restore_later(__MODULE__)

    Application.put_env(:kiln_cms, __MODULE__,
      notify: self(),
      entries: Keyword.get(opts, :entries, [])
    )

    Application.put_env(:kiln_cms, Destination,
      extra_adapters: adapters,
      callback_timeout_ms: Keyword.get(opts, :callback_timeout_ms, 500)
    )
  end

  @doc "Installs `Plugin`, contributing `adapters`, as the only plugin, after `install!/2`."
  @spec install_plugin!([module()]) :: :ok
  def install_plugin!(adapters) do
    put(:contributes, adapters)

    Application.put_env(
      :kiln_cms,
      Destination,
      Keyword.put(Application.get_env(:kiln_cms, Destination), :plugins, [__MODULE__.Plugin])
    )
  end

  @doc """
  From now on `module`'s `callback` does `mode`: `:sleep`, `:raise`, `:exit`,
  `:malformed` (an improper list), `{:answer, value}`, or `nil` to answer as
  usual again.
  """
  @spec mute!(module(), atom(), term()) :: :ok
  def mute!(module, callback, mode), do: put({module, callback}, mode)

  @doc "As `mute!/3`, from the end of the next `put/3` of `module` on."
  @spec mute_after_put!(module(), atom(), term()) :: :ok
  def mute_after_put!(module, callback, mode), do: put({module, :after_put}, {callback, mode})

  @doc "The `{module, callback}`s asked since the last look."
  @spec asked() :: [{module(), atom()}]
  def asked do
    receive do
      {:asked, module, callback} -> [{module, callback} | asked()]
    after
      0 -> []
    end
  end

  @doc "The functions that would have reached a store, since the last look."
  @spec did() :: [{module(), atom()}]
  def did do
    receive do
      {:did, module, fun} -> [{module, fun} | did()]
    after
      0 -> []
    end
  end

  @doc false
  def say(module, callback, answer) do
    send(get(:notify), {:asked, module, callback})

    case get({module, callback}) do
      nil -> answer
      :sleep -> Process.sleep(:infinity)
      :raise -> raise "#{callback} broke"
      :exit -> exit(:broke)
      :malformed -> List.foldr([:a], :b, &[&1 | &2])
      {:answer, value} -> value
    end
  end

  @doc false
  def reach(module, fun) do
    send(get(:notify), {:did, module, fun})

    with :put <- fun,
         {callback, mode} <- get({module, :after_put}),
         do: mute!(module, callback, mode)

    :ok
  end

  @doc false
  def get(key),
    do: :kiln_cms |> Application.get_env(__MODULE__, []) |> List.keyfind(key, 0) |> value()

  defp value({_key, value}), do: value
  defp value(nil), do: nil

  defp put(key, value) do
    settings = Application.get_env(:kiln_cms, __MODULE__, [])
    Application.put_env(:kiln_cms, __MODULE__, List.keystore(settings, key, 0, {key, value}))
  end

  # The first call in a test keeps what was there; a second `install!/2` must
  # not take the first one's settings for it.
  defp restore_later(key) do
    if Process.put({__MODULE__, :kept, key}, true) == nil do
      original = Application.fetch_env(:kiln_cms, key)

      ExUnit.Callbacks.on_exit(fn -> restore(key, original) end)
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:kiln_cms, key, value)
  defp restore(key, :error), do: Application.delete_env(:kiln_cms, key)

  defmodule Plugin do
    @moduledoc false
    use Kiln.Plugin

    @impl Kiln.Plugin
    def name, do: "mute_plugin"

    @impl Kiln.Plugin
    def backup_destinations,
      do:
        KilnCMS.Test.MuteDestinations.say(
          __MODULE__,
          :backup_destinations,
          KilnCMS.Test.MuteDestinations.get(:contributes) || []
        )
  end

  for {name, kind} <- [{Mute, "mute_test"}, {Chatty, "chatty_test"}, {Twin, "mute_test"}] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Kiln.BackupDestination

      alias KilnCMS.Test.MuteDestinations

      @impl Kiln.BackupDestination
      def kind, do: MuteDestinations.say(__MODULE__, :kind, unquote(kind))
      @impl Kiln.BackupDestination
      def label, do: MuteDestinations.say(__MODULE__, :label, unquote("The #{kind} store"))

      @impl Kiln.BackupDestination
      def fields do
        MuteDestinations.say(__MODULE__, :fields, [
          %{name: "store", type: :string, required?: false, help: nil},
          %{name: "token", type: :secret, required?: false, help: nil}
        ])
      end

      @impl Kiln.BackupDestination
      def supports, do: MuteDestinations.say(__MODULE__, :supports, [:list, :delete, :resume])
      @impl Kiln.BackupDestination
      def validate(_config), do: :ok
      @impl Kiln.BackupDestination
      def test(_config), do: MuteDestinations.reach(__MODULE__, :test)
      @impl Kiln.BackupDestination
      def put(_config, _file, _opts), do: MuteDestinations.reach(__MODULE__, :put)

      @impl Kiln.BackupDestination
      def list(_config) do
        MuteDestinations.reach(__MODULE__, :list)
        {:ok, MuteDestinations.get(:entries)}
      end

      @impl Kiln.BackupDestination
      def get(_config, _ref, _to), do: MuteDestinations.reach(__MODULE__, :get)
      @impl Kiln.BackupDestination
      def delete(_config, _ref), do: MuteDestinations.reach(__MODULE__, :delete)
      @impl Kiln.BackupDestination
      def abort_upload(_config, _upload, _opts),
        do: MuteDestinations.reach(__MODULE__, :abort_upload)

      @impl Kiln.BackupDestination
      def describe(_config), do: unquote(kind)
    end
  end
end
