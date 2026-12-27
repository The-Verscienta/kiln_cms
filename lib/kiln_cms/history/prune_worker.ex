defmodule KilnCMS.History.PruneWorker do
  @moduledoc """
  Deletes block events past their retention (`KilnCMS.History.prune/1`).

  Scheduled from `KilnCMS.Application` (`KILN_DOCUMENT_EVENT_PRUNE_CRON`),
  daily by default. For every org and every document in it, the events below
  the document's newest snapshot older than
  `KilnCMS.History.retention_days/0` (90 days;
  `KILN_DOCUMENT_EVENT_RETENTION_DAYS`, `0` keeps everything) are deleted.
  That snapshot and everything after it stay.

  ## Beside a save

  A save records its events under the content row's lock
  (`KilnCMS.CMS.Changes.RecordBlockEvents`), which this job never takes, so
  the two do run at once. They do not meet. The recorder reads one event, the
  document's newest, for its sequence number and head, and appends after it.
  The prune deletes only below a snapshot, so the newest event of a document
  is never among its rows, and the snapshot it prunes behind is older than
  the window, while a save's events are new. `KilnCMS.History.replay/3` of
  the current state reads from the document's newest snapshot on, which is
  that snapshot or a later one. Only a replay cut off before it can see a log
  that is partly gone, and after the prune that cut-off folds to what is
  left.

  Queued on `:default` with `max_attempts: 1`: the prune is idempotent, and
  tomorrow's run replaces a failed one. A failure (one org's, or a lost
  grant) raises after the other orgs are pruned, so it shows in the job's
  error and telemetry rather than as "pruned 0". Unique, so a run that
  outlasts a day is not joined by a second.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended]
    ]

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, deleted} = KilnCMS.History.prune()

    if deleted > 0 do
      Logger.info("history: pruned #{deleted} block events past retention")
    end

    :ok
  end
end
