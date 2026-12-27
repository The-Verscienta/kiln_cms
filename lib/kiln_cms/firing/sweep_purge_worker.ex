defmodule KilnCMS.Firing.SweepPurgeWorker do
  @moduledoc """
  Purges one site's CDN once a **notifying** re-fire sweep of it has drained
  (#2584).

  `KilnCMS.Firing.Sweep.run(notify: true)` (`mix kiln.refire_all --notify`)
  sends no CDN purge per document: a purge per fire would empty the site's
  cache about every two seconds for the length of the sweep (#2463). One
  purge at the end does the job instead. The sweep queues one of these per
  site it queued fires for, when a purge URL is configured
  (`KilnCMS.CDN.enabled?/0`); a silent sweep queues none.

  Each run looks for that site's sweep fires still to finish: `FireWorker`
  jobs not yet completed whose args carry the site's `org_id` and
  `"announce" => "delivery"`, the mark a notifying sweep puts on its jobs.
  Another site's sweep, a publish or a requested re-fire does not hold it
  up. While any remain it snoozes (`purge_poll_seconds`, default 30); once
  none do it calls `KilnCMS.CDN.purge_site/2` and ends.

  It waits at most `purge_wait_seconds` (default 6 hours) from when the sweep
  queued it. Past that it purges anyway, logs a warning, and queues one
  **follow-up** watcher (`"follow_up" => true`, #3933) for the fires still to
  finish. The follow-up polls the same way and purges once more when they are
  done. It has its own `purge_wait_seconds`; past that it purges, logs that it
  gave up, and queues nothing, so one sweep sends a site at most two purges.
  Fires that land later still are not purged by it (the site's next publish
  purges). Both settings are `config :kiln_cms, KilnCMS.Firing.Sweep, ...`.

  One per site at a time (unique on `org_id`): a second notifying sweep of a
  site while one is waiting shares it, and moves its deadline to the second
  sweep's. A waiting follow-up becomes the second sweep's first watcher the
  same way, with a follow-up of its own to come if that sweep needs one.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:org_id],
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  @default_poll_seconds 30
  @default_wait_seconds 6 * 60 * 60

  # A fire that has not finished, by Oban's state names: the FireWorker's own
  # pending states and the one running now.
  @unfinished ~w(scheduled available executing retryable suspended)

  @doc """
  Queue the watcher for `org_id` when a CDN purge URL is configured.
  Returns `:ok` either way.
  """
  @spec schedule(Ash.UUID.t()) :: :ok
  def schedule(org_id) when is_binary(org_id) do
    if KilnCMS.CDN.enabled?() do
      %{"org_id" => org_id, "deadline" => deadline()}
      # A newer sweep of a site whose watcher is waiting moves its deadline
      # on: the newer sweep's fires get the full wait too.
      |> new(schedule_in: poll_seconds(), replace: [scheduled: [:args]])
      |> Oban.insert!()
    end

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"org_id" => org_id, "deadline" => deadline} = args}) do
    cond do
      not unfinished?(org_id) ->
        KilnCMS.CDN.purge_site(org_id, "re-fire sweep purge")

      past?(deadline) ->
        give_up_waiting(org_id, args)
        KilnCMS.CDN.purge_site(org_id, "re-fire sweep purge")

      true ->
        {:snooze, poll_seconds()}
    end
  end

  defp give_up_waiting(org_id, %{"follow_up" => true}) do
    Logger.warning(
      "Re-fire sweep of org #{org_id} still has fires queued after a second " <>
        "#{wait_seconds()}s; purging its CDN now and no more"
    )
  end

  # Queued before the purge: should the insert fail, the job is retried and
  # nothing has been sent yet. This job is `:executing`, which the unique
  # states leave out, so it does not absorb its own follow-up. A watcher that
  # is already waiting (a newer sweep's) does, and keeps its args: no
  # `replace` here, or the newer sweep would lose its own first wait.
  defp give_up_waiting(org_id, _args) do
    Logger.warning(
      "Re-fire sweep of org #{org_id} still has fires queued after " <>
        "#{wait_seconds()}s; purging its CDN now, and once more when they finish"
    )

    %{"org_id" => org_id, "deadline" => deadline(), "follow_up" => true}
    |> new(schedule_in: poll_seconds())
    |> Oban.insert!()
  end

  @doc "Whether `org_id` has notifying-sweep fires that have not finished."
  @spec unfinished?(Ash.UUID.t()) :: boolean()
  def unfinished?(org_id) do
    # `@>` so Oban's GIN index on `args` can answer it: a `->>` comparison
    # would read every queued fire of every site to prove this one has none.
    marker = %{"org_id" => org_id, "announce" => "delivery"}
    worker = inspect(KilnCMS.Firing.FireWorker)

    KilnCMS.Repo.exists?(
      from(j in Oban.Job,
        where:
          j.queue == "firing" and j.worker == ^worker and j.state in @unfinished and
            fragment("? @> ?", j.args, type(^marker, :map))
      )
    )
  end

  defp deadline do
    DateTime.utc_now() |> DateTime.add(wait_seconds(), :second) |> DateTime.to_iso8601()
  end

  defp past?(deadline) do
    case DateTime.from_iso8601(deadline) do
      {:ok, at, _offset} -> DateTime.compare(DateTime.utc_now(), at) != :lt
      _unreadable -> true
    end
  end

  defp poll_seconds, do: config(:purge_poll_seconds, @default_poll_seconds)
  defp wait_seconds, do: config(:purge_wait_seconds, @default_wait_seconds)

  defp config(key, default) do
    :kiln_cms
    |> Application.get_env(KilnCMS.Firing.Sweep, [])
    |> Keyword.get(key, default)
  end
end
