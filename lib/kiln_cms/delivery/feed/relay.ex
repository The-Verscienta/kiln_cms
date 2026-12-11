defmodule KilnCMS.Delivery.Feed.Relay do
  @moduledoc """
  Takes the change feed's local fan-out off the publisher (#2083).

  `Phoenix.PubSub.broadcast/3` delivers to every subscriber on the calling
  node before it returns, so a publish whose site had 10,000 feed subscribers
  paid for 10,000 sends inside the editor's request. `dispatch/4` splits the
  broadcast in two:

    * **remote nodes**, from the caller as before: one
      `Phoenix.PubSub.direct_broadcast/4` per node in `Node.list/0`, each a
      single send whose fan-out runs in that node's PubSub server. The PG2
      adapter picks its shard by the sender's pid, so the event leaves through
      the same shard as the caller's earlier `KilnCMS.Cache.ClusterBust`
      broadcast and a remote node still sees the bust before the event.
    * **this node**, handed to a relay: one cast, after which the relay runs
      `Phoenix.PubSub.local_broadcast/3`. The publisher's cost no longer
      grows with the number of subscribers.

  Relays run under a `PartitionSupervisor` (`KilnCMS.Delivery.Feed.Relays` in
  `KilnCMS.Application`, one partition per scheduler) keyed by org id, so one
  site's events always pass through the same relay, in the order they reach
  it. Sites are spread over the partitions by hash, so a burst on one site
  queues only behind (and ahead of) the sites that share its partition.

  When no relay can be found (the supervisor is not running, or the
  partition's child is restarting), the local half is broadcast inline as
  before.

  ## Paced fan-out

  Moving the send loop into the relay was not enough on its own. A broadcast
  to 10,000 subscribers makes all of them runnable at once, and the
  publisher's remaining work (the other `after_transaction` hooks, its reply)
  then waits in the schedulers' run queues behind them: publish p95 stayed at
  about 124 ms against 33 ms with no subscribers.

  So a relay sends to at most `chunk_size` subscribers at a time and pauses
  `pause_ms` between chunks (default: 1,000 and 1 ms), which keeps the run
  queues short enough for other processes to get through. A topic with no more
  subscribers than one chunk gets them all in one go, as
  `Phoenix.PubSub.local_broadcast/3` would send them. The cost moves to the
  subscribers: the last of 10,000 hears an event nine pauses (some 10–20 ms)
  later, and the sites sharing the relay's partition wait for it too.

  The chunks are sent from the PubSub registry's subscriber list as it stood
  when the relay took the event, so a process that subscribes mid-event gets
  the next event, not this one. A PubSub started with a custom dispatcher is
  broadcast unpaced. Both settings are read from
  `config :kiln_cms, #{inspect(__MODULE__)}`, for tuning and tests.
  """
  use GenServer

  require Logger

  @pubsub KilnCMS.PubSub
  @relays KilnCMS.Delivery.Feed.Relays
  @chunk_size 1_000
  @pause_ms 1

  @doc "The `PartitionSupervisor` the application starts the relays under."
  def supervisor, do: @relays

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Broadcast `message` on `topic` to every node: remote nodes from the caller,
  this node through `org_id`'s relay under `relays` (inline when there is
  none). Returns `:ok`; a relay's own failure is logged there, not raised here.
  """
  @spec dispatch(atom(), String.t(), String.t(), term()) :: :ok
  def dispatch(relays \\ @relays, org_id, topic, message) do
    for node <- Node.list() do
      Phoenix.PubSub.direct_broadcast(node, @pubsub, topic, message)
    end

    case whereis(relays, org_id) do
      nil -> Phoenix.PubSub.local_broadcast(@pubsub, topic, message)
      pid -> GenServer.cast(pid, {:broadcast, topic, message})
    end

    :ok
  end

  @doc """
  Wait until `org_id`'s relay under `relays` has broadcast every event it
  received before this call. `:ok` at once when there is no relay.
  """
  @spec sync(atom(), String.t()) :: :ok
  def sync(relays \\ @relays, org_id) do
    case whereis(relays, org_id) do
      nil -> :ok
      pid -> GenServer.call(pid, :sync)
    end
  end

  @doc "The pid of `org_id`'s relay under `relays`, or `nil` when it is not running."
  @spec whereis(atom(), String.t()) :: pid() | nil
  def whereis(relays \\ @relays, org_id) do
    # A missing PartitionSupervisor *exits* (`:noproc`), and a cast to a `:via`
    # name that does not resolve is silently dropped: resolve the pid first so
    # both fall back to the inline broadcast.
    case GenServer.whereis({:via, PartitionSupervisor, {relays, org_id}}) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      _not_running -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_cast({:broadcast, topic, message}, state) do
    config = Application.get_env(:kiln_cms, __MODULE__, [])

    :ok =
      fan_out(
        @pubsub,
        topic,
        message,
        Keyword.get(config, :chunk_size, @chunk_size),
        Keyword.get(config, :pause_ms, @pause_ms)
      )

    {:noreply, state}
  rescue
    # One malformed event must not crash-loop the relay every other event of
    # its partition passes through.
    error ->
      Logger.error(
        "Feed relay could not broadcast on #{inspect(topic)}: " <> Exception.message(error)
      )

      {:noreply, state}
  end

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  # What `Phoenix.PubSub.local_broadcast/3` does with the default dispatcher
  # (`Phoenix.PubSub.dispatch/3` over every entry registered on `topic`), a
  # chunk at a time with a pause between chunks. Called in the relay, never in the publisher.
  @doc false
  @spec fan_out(atom(), String.t(), term(), pos_integer(), non_neg_integer()) :: :ok
  def fan_out(pubsub, topic, message, chunk_size, pause_ms)
      when is_atom(pubsub) and is_binary(topic) and is_integer(chunk_size) and chunk_size > 0 do
    case Registry.meta(pubsub, :pubsub) do
      {:ok, {_adapter, _name, Phoenix.PubSub}} ->
        pubsub
        |> Registry.lookup(topic)
        |> Enum.chunk_every(chunk_size)
        |> Enum.with_index()
        |> Enum.each(&send_chunk(&1, message, pause_ms))

      _custom_dispatcher ->
        Phoenix.PubSub.local_broadcast(pubsub, topic, message)
    end
  end

  # Every chunk after the first waits `pause_ms` first. Each chunk goes
  # through the default dispatcher's own `dispatch/3`, so a subscriber
  # registered with `sender:` (a channel's fastlane) still gets its sender's
  # encoded message and `finalize/1`, exactly as `local_broadcast/3` gives it.
  defp send_chunk({chunk, index}, message, pause_ms) do
    if index > 0, do: Process.sleep(pause_ms)
    Phoenix.PubSub.dispatch(chunk, :none, message)
  end
end
