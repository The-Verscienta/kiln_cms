defmodule Rankscore.SyncWorker do
  @moduledoc """
  Runs `Rankscore.Sync` once.

  One attempt, since the next poll is the retry. Unique while queued or
  running, but only for 30 minutes: a job orphaned by a hard stop stays
  `executing` for hours, and must not hold up imports until it is rescued. The
  locked row in `Rankscore.Imports.Article`'s `:create_draft` is what rules
  out duplicates if two runs ever overlap.
  """
  use Oban.Worker,
    queue: :rankscore,
    max_attempts: 1,
    unique: [period: 1800, states: [:available, :scheduled, :executing, :retryable]]

  alias Rankscore.Config
  alias Rankscore.Sync

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(20)

  @impl Oban.Worker
  def perform(_job) do
    case Config.load() do
      {:ok, config} -> Sync.run(config)
      :disabled -> {:cancel, "RANKSCORE_API_KEY is not set"}
      {:error, message} -> {:cancel, message}
    end
  end
end
