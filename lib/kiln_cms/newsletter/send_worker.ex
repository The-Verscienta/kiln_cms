defmodule KilnCMS.Newsletter.SendWorker do
  @moduledoc """
  Fan-out coordinator for a newsletter campaign.

  Enqueued once per `send_as_newsletter/2` call. Resolves the confirmed
  subscribers for the campaign's segment, stamps the recipient count, and
  enqueues one `KilnCMS.Newsletter.MailWorker` job per recipient — so the
  triggering request never blocks on delivery and each recipient retries
  independently. Runs on the dedicated `:newsletter` queue so a large blast
  can't starve transactional `:mail`.

  ## Safe to re-run

  A second run of the same send — a retry after a crash part-way through the
  fan-out, or a rescue by `Oban.Lifeline` after a deploy killed it (#1718) —
  re-enqueues only the recipients the first run did not reach: `MailWorker`
  is `unique` on `{newsletter_send_id, subscriber_id}` across every job
  state, so a recipient who already has a job (queued, delivered, or
  cancelled) is not mailed twice.

  ## The total is the jobs, not the latest read

  `total_recipients` is stamped at `mark_sent` from the `MailWorker` jobs the
  campaign holds, after every job is in (#3685). A re-run keeps the jobs an
  earlier run enqueued, so a subscriber who left in between is still counted
  (their job ends as a skip) and one confirmed in between is added with their
  new job: `sent_count + failed_count + skipped_count` adds up to the total
  once every job has run, however many times the fan-out ran.

  ## A deleted segment fails the campaign

  A campaign's segment may be deleted between queueing and fan-out: by hand
  in the console, or with its membership tier, which cascades to the tier's
  segment. The foreign key is nilified, and a `nil` segment means "every
  confirmed subscriber", so resolving it would mail a members-only post to
  everyone (#3586). A campaign that recorded a `segment_name` but has no
  `segment_id` is therefore failed (`:mark_segment_gone`) before any
  recipient is read, and the job is cancelled.

  ## Authorization

  Runs as `KilnCMS.Newsletter.system/0` (#1659), admitted on `NewsletterSend`
  for the read and the `mark_*` bookkeeping (`mark_segment_gone` included) and on `Subscriber` for the
  `:confirmed` read. Both reads fail closed: a refusal is logged and retried,
  never read as "no such send" or "no subscribers".
  """
  use Oban.Worker, queue: :newsletter, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  require Logger

  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.MailWorker

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"newsletter_send_id" => send_id, "org_id" => tenant}})
      when is_binary(tenant) do
    # The enqueuer carries the campaign's org (newsletter.ex); under strict
    # tenancy (#419) the send lookup itself needs it.
    #
    # As `Newsletter.system/0` (#1659), failing CLOSED: a refused read under
    # the filter answers `nil`, which is "send not found" and would cancel the
    # campaign for good. `authorize_with: :error` makes it a Forbidden, which
    # is logged and retried.
    case Newsletter.get_send(send_id,
           actor: Newsletter.system(),
           authorize_with: :error,
           not_found_error?: false,
           tenant: tenant
         ) do
      {:ok, nil} -> {:cancel, "newsletter send #{send_id} not found"}
      {:ok, send} -> fan_out(send)
      {:error, error} -> retry("read newsletter send #{send_id}", error)
    end
  end

  # A job with no `org_id` was enqueued by a release before 0.12, which ran it
  # against the default org with a deprecation warning. 1.0 removed that
  # fallback (#1543): the job is cancelled with a logged error, never retried.
  def perform(%Oban.Job{args: args}),
    do: KilnCMS.Deprecations.cancel_legacy_job(__MODULE__, args)

  # The campaign targeted a segment (it recorded the name) that has since been
  # deleted (the id was nilified): fail closed before the recipient read,
  # which would answer every confirmed subscriber for `nil` (#3586).
  defp fan_out(%{segment_id: nil, segment_name: name} = send) when is_binary(name),
    do: segment_gone(send)

  # The whole fan-out runs under the campaign's own site (epic #336): the
  # recipient set is that org's confirmed subscribers, and each per-recipient
  # job carries the org so `MailWorker` settles under it.
  defp fan_out(send) do
    # The recipient list is the decision this job exists to make, so it fails
    # CLOSED (#1659): a refused read under the filter answers `[]`, and `[]`
    # would stamp zero recipients and mark the campaign `:sent` having mailed
    # nobody, with no way to send it again. With `:error` the job logs and
    # retries, and the campaign stays where it was.
    case Newsletter.confirmed_subscribers(send.segment_id,
           actor: Newsletter.system(),
           authorize_with: :error,
           tenant: send.org_id
         ) do
      {:ok, []} when is_binary(send.segment_name) -> recheck_segment(send)
      {:ok, recipients} -> dispatch(send, recipients)
      {:error, error} -> retry("fan out newsletter send #{send.id}", error)
    end
  end

  # No recipient in the segment the campaign was read with. That is also what
  # the read answers when the segment was deleted after the campaign was read,
  # so read the campaign again (#3586): a nilified segment is a deleted one,
  # and fails the campaign rather than recording it sent to nobody.
  defp recheck_segment(send) do
    case Newsletter.get_send(send.id,
           actor: Newsletter.system(),
           authorize_with: :error,
           not_found_error?: false,
           tenant: send.org_id
         ) do
      {:ok, nil} -> {:cancel, "newsletter send #{send.id} not found"}
      {:ok, %{segment_id: nil} = fresh} -> segment_gone(fresh)
      {:ok, fresh} -> dispatch(fresh, [])
      {:error, error} -> retry("re-read newsletter send #{send.id}", error)
    end
  end

  defp dispatch(send, recipients) do
    org = send.org_id

    case Newsletter.mark_sending(send, provisional_total(send, recipients),
           actor: Newsletter.system(),
           tenant: org
         ) do
      {:ok, send} ->
        Enum.each(recipients, fn subscriber ->
          %{"newsletter_send_id" => send.id, "subscriber_id" => subscriber.id, "org_id" => org}
          |> MailWorker.new()
          |> Oban.insert!()
        end)

        # "Sent" here means fully dispatched to the queue; per-recipient
        # outcomes accrue in sent_count/failed_count/skipped_count as the mail
        # jobs run. A failure here retries the job, which enqueues nobody twice
        # (see "Safe to re-run").
        case Newsletter.mark_sent(send, %{total_recipients: enqueued_count(send)},
               actor: Newsletter.system(),
               tenant: org
             ) do
          {:ok, _send} -> :ok
          {:error, error} -> retry("mark newsletter send #{send.id} sent", error)
        end

      {:error, error} ->
        retry("fan out newsletter send #{send.id}", error)
    end
  end

  # The first fan-out shows the resolved count while it enqueues. A re-run
  # leaves the total as it was: the reconciled count is stamped by
  # `mark_sent` once every job is in, and a fresh recipient read is not it
  # (#3685).
  defp provisional_total(%{status: :pending}, recipients),
    do: %{total_recipients: length(recipients)}

  defp provisional_total(_send, _recipients), do: %{}

  # The campaign's total is the number of per-recipient jobs it holds, not
  # the size of the latest recipient read (#3685). A re-run keeps the jobs an
  # earlier run enqueued (`MailWorker` is unique over every state), so a
  # subscriber who left in between still has a job, which ends in
  # `skipped_count`, and one confirmed in between gets a new job; counting
  # the jobs keeps `sent + failed + skipped` adding up to the total in both
  # cases. `Oban.Job` is Oban's own Ecto schema, not an Ash resource; `@>`
  # is jsonb containment, which Oban's index on `args` serves.
  defp enqueued_count(send) do
    worker = inspect(MailWorker)

    from(j in Oban.Job,
      where:
        j.worker == ^worker and
          fragment("? @> ?", j.args, ^%{"newsletter_send_id" => send.id}),
      select: count(j.id)
    )
    |> KilnCMS.Repo.one()
  end

  # Fail the campaign for its deleted segment. The write is a compare-and-swap
  # on `:pending`/`:sending`; losing it means the campaign already went out or
  # was already failed, so there is nothing left to do and the job is
  # cancelled. Any other error retries, and never falls through to the
  # recipient read.
  defp segment_gone(%{status: status} = send) when status in [:pending, :sending] do
    case Newsletter.mark_segment_gone(send, actor: Newsletter.system(), tenant: send.org_id) do
      {:ok, _send} ->
        {:cancel, "segment deleted"}

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} ->
        {:cancel, "segment deleted"}

      {:error, error} ->
        retry("fail newsletter send #{send.id} for its deleted segment", error)
    end
  end

  # Already sent or failed: a re-run has nothing left to do, and must never
  # resolve the recipients again.
  defp segment_gone(_send), do: {:cancel, "segment deleted"}

  defp retry(what, error) do
    Logger.error(
      "Newsletter.SendWorker could not #{what}, will retry: " <> Exception.message(error)
    )

    {:error, error}
  end
end
