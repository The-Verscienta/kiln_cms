defmodule Rankscore.Poller do
  @moduledoc """
  Queues a sync shortly after boot and then every `RANKSCORE_POLL_MINUTES`.

  Plugins can't add cron entries, so this is a timer. Every node runs one, and
  `Rankscore.SyncWorker` is unique, so they share one job. Not started when
  the plugin isn't configured.
  """
  use GenServer

  require Logger

  @first_poll :timer.seconds(30)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    case Rankscore.Config.load() do
      {:ok, config} ->
        Process.send_after(self(), :poll, @first_poll)
        {:ok, :timer.minutes(config.poll_minutes)}

      :disabled ->
        :ignore

      {:error, message} ->
        Logger.error("RankScore import is off: #{message}")
        :ignore
    end
  end

  @impl true
  def handle_info(:poll, interval) do
    Process.send_after(self(), :poll, interval)
    enqueue()
    {:noreply, interval}
  end

  # A database blip costs one poll. Crashing here repeatedly would take the
  # whole application's supervisor down with it.
  defp enqueue do
    case Oban.insert(Rankscore.SyncWorker.new(%{})) do
      {:ok, _job} -> :ok
      {:error, reason} -> Logger.error("RankScore sync was not queued: #{inspect(reason)}")
    end
  rescue
    error -> Logger.error("RankScore sync was not queued: #{Exception.message(error)}")
  catch
    :exit, reason -> Logger.error("RankScore sync was not queued: #{inspect(reason)}")
  end
end
