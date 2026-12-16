defmodule KilnCMS.Test.NoDescriptors do
  @moduledoc """
  Runs human-verification checks in a VM of their own that has no file
  descriptors left, so that what they read and connect with really fails.

  The VM is a `:peer` with a low limit on open files, set for it alone. It
  shares nothing with this one, and nothing here is used up. It has no
  database: its Repo is given a socket that doesn't exist, so
  `KilnCMS.Accounts.ThrottleStore` counts on its node-local fallback. Nothing
  it runs may open a connection.

  `run/3` makes calls there, in one process, as `{module, function, arguments}`.
  Their modules must be ones this build has (a test's own are not). With
  `:full`, every descriptor is taken before the first and given back after the
  last. Each comes back as `{result, reports}`: what it returned, and, in
  order, what was reported by the process that made it:

    * `{:checked, result}`, `{:decided, decision}` and
      `{:probed, result, armed}`: `KilnCMS.Challenge`'s telemetry;
    * `{:logged, text}`.
  """

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Test.BudgetWindow

  @max_open 256

  @events [
    [:kiln_cms, :challenge, :verify, :stop],
    [:kiln_cms, :challenge, :decision],
    [:kiln_cms, :challenge, :probe, :stop]
  ]

  # Loaded before anything is used up, as a release loads all it has at boot.
  @applications [:kernel, :stdlib, :elixir, :logger, :crypto, :telemetry, :hammer] ++
                  [:plug_crypto, :decimal, :db_connection, :postgrex, :ecto, :ecto_sql] ++
                  [:asn1, :public_key, :ssl, :req, :finch, :mint, :nimble_pool] ++
                  [:nimble_options, :hpax, :mime, :jason]
  @modules ~r/\AElixir\.(Kiln\.Challenge|KilnCMS\.(Challenge|Crypto\.TLS|Keys|Repo|SafeFetch|Webhooks\.SafeUrl|Test\.(NoD|PinnedFetch)|Accounts\.((Account)?Throttle|SignInVelocity)|Security\.(Recorder|Cidr)))/

  @doc "Starts the VM, for the rest of the test, or of the module from `setup_all`."
  @spec start!(keyword()) :: pid()
  def start!(challenge) do
    erl = Path.join([:code.root_dir(), "bin", "erl"])
    limited = "ulimit -n #{@max_open} && exec \"$0\" \"$@\""

    {:ok, peer, _node} =
      :peer.start(%{
        connection: :standard_io,
        exec: {~c"/bin/sh", Enum.map(["-c", limited, erl], &to_charlist/1)},
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1]),
        wait_boot: 60_000
      })

    ExUnit.Callbacks.on_exit(fn -> stop(peer) end)

    endpoint = [secret_key_base: KilnCMS.Keys.Vault.secret_key_base()]
    :ok = :peer.call(peer, __MODULE__, :prepare, [challenge, endpoint], 60_000)

    # A process linked to the one making a call would stop with it.
    for spec <- [
          KilnCMS.Repo.child_spec([]),
          ThrottleStore.Local.child_spec([]),
          Task.Supervisor.child_spec(name: KilnCMS.TaskSupervisor)
        ] do
      {:ok, _pid} = :peer.call(peer, :supervisor, :start_child, [:kernel_safe_sup, spec], 60_000)
    end

    peer
  end

  defp stop(peer) do
    :peer.stop(peer)
  catch
    :exit, _already_down -> :ok
  end

  @doc "Makes `calls` there (see the moduledoc)."
  @spec run(pid(), :full | :free, [{module(), atom(), [term()]}]) :: [{term(), [tuple()]}]
  def run(peer, how, calls) when how in [:full, :free],
    do: :peer.call(peer, __MODULE__, :make, [how, calls], 30_000)

  @doc false
  def prepare(challenge, endpoint) do
    # This VM looks for each module it loads in one directory after another, of
    # which there are over 200. With their listings kept, it asks the file
    # system for each listing once, not for each module in each directory,
    # which can take over a minute on a busy machine.
    true = :code.set_path(:code.get_path(), :cache)

    {:ok, _started} =
      Application.ensure_all_started(
        [:logger, :telemetry, :plug_crypto, :postgrex, :ecto_sql] ++ [:ssl, :req]
      )

    for application <- @applications do
      _loaded = Application.load(application)
      :ok = load(Application.spec(application, :modules))
    end

    _loaded = Application.load(:kiln_cms)

    :ok =
      :kiln_cms
      |> Application.spec(:modules)
      |> Enum.filter(&(to_string(&1) =~ @modules))
      |> load()

    # What a check reports, and never to this VM's own output: that carries
    # the calls.
    :ok = :logger.add_handler(__MODULE__, __MODULE__, %{})
    _removed = :logger.remove_handler(:default)
    :ok = :telemetry.attach_many(__MODULE__, @events, &__MODULE__.event/4, nil)

    # One attempt at a connection, and no other. A request for one is refused
    # at once.
    Application.put_env(:kiln_cms, KilnCMS.Repo,
      socket: "/nonexistent/kiln-no-database",
      database: "none",
      username: "none",
      pool_size: 1,
      queue_target: 10,
      queue_interval: 10,
      backoff_min: :timer.hours(1),
      backoff_max: :timer.hours(1)
    )

    # No window ends while these run: they count by this VM's clock.
    window = BudgetWindow.fresh_window_ms()
    Application.put_env(:kiln_cms, AccountThrottle, window: window)
    Application.put_env(:kiln_cms, KilnCMSWeb.Endpoint, endpoint)
    Application.put_env(:kiln_cms, Challenge, Keyword.put(challenge, :ip_window, window))
  end

  defp load(modules), do: Enum.each(modules, &Code.ensure_loaded!/1)

  @doc false
  def make(how, calls) do
    held = if how == :full, do: take_all([]), else: []

    try do
      Enum.map(calls, fn {module, function, arguments} ->
        Process.put(__MODULE__, [])
        result = apply(module, function, arguments)
        {result, Enum.reverse(Process.get(__MODULE__))}
      end)
    after
      Enum.each(held, &:file.close/1)
    end
  end

  # More than the limit can't be opened, unless it isn't the limit.
  defp take_all(held) when length(held) < @max_open do
    case :file.open(~c"/dev/null", [:read, :raw]) do
      {:ok, device} -> take_all([device | held])
      {:error, :emfile} -> held
    end
  end

  @doc false
  def event([_app, _challenge, :verify, :stop], _measurements, %{result: result}, _config),
    do: report({:checked, result})

  def event([_app, _challenge, :decision], _measurements, %{decision: decision}, _config),
    do: report({:decided, decision})

  def event([_app, _challenge, :probe, :stop], _measurements, metadata, _config),
    do: report({:probed, metadata.result, metadata.armed})

  @doc false
  # The `:logger` handler's callback. It runs in the process that logs.
  def log(%{msg: {:string, text}}, _config), do: report({:logged, IO.chardata_to_string(text)})
  def log(_event, _config), do: :ok

  defp report(report) do
    Process.put(__MODULE__, [report | Process.get(__MODULE__, [])])
    :ok
  end
end
