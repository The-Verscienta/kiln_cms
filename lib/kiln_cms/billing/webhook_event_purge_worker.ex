defmodule KilnCMS.Billing.WebhookEventPurgeWorker do
  @moduledoc """
  Deletes recorded provider webhook events past their retention (#3303).

  Scheduled from `KilnCMS.Application` (`KILN_BILLING_WEBHOOK_PURGE_CRON`),
  daily by default. Calls `KilnCMS.Billing.purge_webhook_events/1`, which
  deletes `:processed` and `:ignored` rows older than
  `KilnCMS.Billing.WebhookEvent.retention_days/0` and keeps every unsettled or
  given-up row. It runs whether or not billing is configured: rows recorded
  before an admin cleared the credentials still hold customer data.

  On the `:billing_maintenance` queue, which a node of the previous release
  does not poll (it has no module for this worker) and which keeps the purge
  and the reconcile off the webhook sweeper's queue. `max_attempts: 1`, since the
  purge is idempotent and tomorrow's run replaces a failed one; a failure
  (a lost grant included) raises, so it shows in the job's error and
  telemetry rather than as "purged 0".
  """
  use Oban.Worker,
    queue: :billing_maintenance,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended]
    ]

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, deleted} = KilnCMS.Billing.purge_webhook_events()

    if deleted > 0 do
      Logger.info("billing: purged #{deleted} webhook events past retention")
    end

    :ok
  end
end
