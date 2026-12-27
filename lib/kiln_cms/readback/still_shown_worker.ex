defmodule KilnCMS.Readback.StillShownWorker do
  @moduledoc """
  Tells a site's admins about one withdrawal whose page still showed the
  document (`KilnCMS.Readback.StillShownNotice`, #3980).

  Queued by the write that settles the check, in its transaction
  (`KilnCMS.CMS.ReadbackCheck`), and not `unique`: that write happens once. The
  job carries ids only, and everything is read again when it runs.

  Twenty attempts on the mail backoff (`KilnCMS.Mail.backoff_seconds/1`), as
  `KilnCMS.Backups.ReportWorker` has and for its reason: during a rolling deploy
  a node of the previous release may pick the job up and fail it.
  """
  use Oban.Worker, queue: :mail, max_attempts: 20

  alias KilnCMS.Readback.StillShownNotice

  @doc "Queue the job when `check` settled with something to tell. For its write."
  @spec enqueue_if_due(struct()) :: :ok
  def enqueue_if_due(check) do
    if StillShownNotice.due?(check),
      do: %{check_id: check.id, org_id: check.org_id} |> new() |> Oban.insert!()

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"check_id" => check_id, "org_id" => org_id}}),
    do: StillShownNotice.announce(check_id, org_id)

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: KilnCMS.Mail.backoff_seconds(attempt)
end
