defmodule KilnCMS.Firing.SiteRefireWorker do
  @moduledoc """
  Re-fires every published document of one site, off the request path
  (#3282).

  Enqueued by `KilnCMS.Accounts.Changes.BustSiteUrls` once a new `slug` or
  `custom_domain` commits. Fired artifacts bake absolute URLs in when they fire
  (a byline's link, built in `KilnCMS.Firing.Bylines`), so without this a fired
  document linked to the old host until it was next published, edited or
  re-fired by hand.

  The job only enqueues: `KilnCMS.Firing.Sweep.run_org/2` streams the org's
  published ids into `KilnCMS.Firing.FireWorker` jobs, so the fires themselves
  run through the `:firing` queue with its bounded concurrency and retries,
  exactly as `mix kiln.refire_all` does for every site.

  One pending sweep per org: a second host change before the first sweep has
  started is already covered by it, since each fire reads the org when it
  runs. A change made once the sweep is running queues its own.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:org_id],
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.Firing.Sweep

  @doc "Queue a re-fire of every published document of `org_id`."
  @spec enqueue(Ash.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(org_id) when is_binary(org_id) do
    %{"org_id" => org_id} |> new() |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"org_id" => org_id}}) do
    Sweep.run_org(org_id)
    :ok
  end
end
