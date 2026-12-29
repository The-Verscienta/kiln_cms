defmodule KilnCMS.Forms.AutoresponderWorker do
  @moduledoc """
  Mails a form's **submitter** their confirmation email (#468,
  `KilnCMS.Forms.Autoresponder`) — the twin of `KilnCMS.Forms.NotificationWorker`,
  which mails the admin instead. Queued by `KilnCMS.Forms.submit/3`'s internal
  record step only when `Autoresponder.eligible?/3` found somewhere to send
  it. Delivery + backoff mirror the other mail workers
  (`Mail.deliver_for_worker/2`).

  The job carries the form's and the submission's ids, never the submitted
  data or the submitter's address (#2992). It reads the submission back when
  it runs (`KilnCMS.Forms.delivery_submission/2`) and asks
  `Autoresponder.eligible?/3` again against the form as it is then: a
  submission deleted or marked spam since, an autoresponder switched off, or
  an email field removed or renamed since sends nothing. Nor does one whose
  form now names another answer as the recipient (an email field added or
  retyped above the first): the mail goes only to the address its budget was
  charged for (`Autoresponder.charged_for?/2`).

  A job queued by a release before 1.11 carried the `data` and the `to`
  address itself. This release no longer reads that shape (#3445): such a job
  is cancelled, so it is listed as a delivery failure on /editor/mail and the
  site's /editor/site-mail (#3888) rather than completing unsent, and both are dropped from its row
  (`KilnCMS.Jobs.PrivateArgs`). Upgrading from a release before 1.11 means
  stepping through one from 1.11 to 1.15.1 first (`docs/releasing.md`,
  "Rolling back past form mail jobs that carry ids").

  ## Suppressed addresses (#3051)

  Visitors type this address, so it is the mail most likely to reach a dead or
  complaining mailbox. An address on the instance-wide suppression list, or on
  the site's own (`KilnCMS.Mail.check_suppression/2`), is sent nothing: the
  job completes (it is not a delivery failure on /editor/mail) and logs at
  info level, naming the job, the form and the site, never the address. A
  list that cannot be read raises, so the job retries rather than sending past
  it.
  """
  require Logger

  use Oban.Worker, queue: :mail, max_attempts: 5

  import Swoosh.Email

  alias KilnCMS.{CMS, Forms}
  alias KilnCMS.Forms.Autoresponder
  alias KilnCMS.Jobs.PrivateArgs
  alias KilnCMS.Mail

  # The cancel reason of a pre-1.11 job, shown on /editor/mail (first line,
  # at most 240 characters with Oban's prefix; no address).
  @legacy_shape "queued by a release before 1.11, whose job args this release no longer " <>
                  "reads: confirmation not sent; the submission is on the form's Entries tab"

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"form_id" => form_id, "submission_id" => submission_id} = args} = job
      ) do
    tenant = tenant(args)

    with {:ok, form, fields} <- responding_form(form_id, tenant),
         {:ok, submission} <- Forms.delivery_submission(submission_id, tenant),
         {true, to} <- Autoresponder.eligible?(form, submission.data, fields),
         {:charged, _submission, true} <-
           {:charged, submission, Autoresponder.charged_for?(submission, to)},
         :ok <- Mail.check_suppression(to, org_id: tenant) do
      deliver(job, form, fields, to, submission.data, tenant)
    else
      :skip -> :ok
      false -> :ok
      {:charged, submission, false} -> other_address(job, submission, form_id, tenant)
      {:skip, :suppressed} -> suppressed(job, form_id, tenant)
      {:error, error} -> {:error, error}
    end
  end

  # Queued by a release before 1.11 (#2992), with the submitted data and the
  # address in the args. No longer read (#3445), on the same terms as
  # `NotificationWorker`'s: cancelled, and the data and address dropped.
  def perform(%Oban.Job{args: %{"data" => _data}} = job) do
    PrivateArgs.finishing(job, PrivateArgs.keys(__MODULE__), [unsent: true], fn ->
      {:cancel, @legacy_shape}
    end)
  end

  # The job above, run again: its cancel dropped the data and marked the row
  # `"unsent"` (`PrivateArgs.finishing/4`), but the node was lost before Oban
  # recorded it, and Lifeline re-queued the job (#3888). Still unsent, so
  # cancelled again.
  def perform(%Oban.Job{args: %{"unsent" => true}}), do: {:cancel, @legacy_shape}

  # A job holding neither shape and no marker: a legacy job whose `data` an
  # earlier release dropped before its node was lost. A release before 1.16
  # dropped it once the mail was sent, 1.16 to 1.18 when cancelling it unsent:
  # nothing tells them apart. `:ok`, not `{:cancel, _}`, so a sent mail is not
  # reported as failed; the warning is the trace left of an unsent one.
  def perform(%Oban.Job{id: id, args: args}) do
    Logger.warning(
      "form autoresponder job #{id} (form #{args["form_id"]}): submission no longer " <>
        "in the job, nothing sent; if a release before 1.11 queued it, its mail never went out"
    )

    :ok
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Mail.backoff_seconds(attempt)

  # `org_id` scopes the form/fields re-fetch to its site (epic #336), same
  # reasoning as NotificationWorker's re-fetch.
  defp tenant(args), do: args["org_id"] || KilnCMS.Accounts.default_org_id()

  # As the form pipeline's system actor, `authorize_with: :error` (#1659): a
  # refused read would filter to "form deleted" (or "no fields", which
  # renders every `[field:…]` token empty) and the visitor's confirmation
  # would silently never go out. A refusal fails the job, which retries.
  defp responding_form(form_id, tenant) do
    opts = [actor: Forms.system(), authorize_with: :error, tenant: tenant]

    case CMS.get_form(form_id, opts) do
      {:ok, %{autoresponder_enabled: true} = form} ->
        # A field whose type this release doesn't know is skipped (#2262).
        {:ok, form, form_id |> CMS.form_fields_for!(opts) |> Forms.input_fields()}

      {:error, %Ash.Error.Forbidden{} = error} ->
        {:error, error}

      # Form deleted or the autoresponder switched off since it was queued —
      # nothing to send. (Not an error: the visitor's submission still
      # succeeded; this is best-effort follow-up mail.)
      _ ->
        :skip
    end
  end

  # The form's fields changed since the submission, and the first email field
  # now holds an address no budget was charged for. Never the address itself.
  defp other_address(%Oban.Job{id: id}, submission, form_id, tenant) do
    reason =
      if is_nil(submission.limit_email),
        do: "the entry doesn't say which address was charged (stored by a release before 1.16)",
        else: "the form's email field changed since the submission"

    Logger.info(
      "form autoresponder job #{id} not sent: #{reason} (form #{form_id}, org #{tenant})"
    )

    :ok
  end

  # The submitter's address is on the instance-wide suppression list or the
  # site's own (#3051). Completed, not cancelled: a cancelled `mail` job is
  # listed as a delivery failure on /editor/mail. Info, not a warning: the
  # visitor typed this address, and a bounced one is the list working. Never
  # the address itself.
  defp suppressed(%Oban.Job{id: id}, form_id, tenant) do
    Logger.info(
      "form autoresponder job #{id} not sent: the submitter's address is suppressed " <>
        "(form #{form_id}, org #{tenant})"
    )

    :ok
  end

  defp deliver(%Oban.Job{id: id}, form, fields, to, data, tenant) do
    {subject, body} = Autoresponder.render(form, fields, data)

    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to)
    |> subject(subject)
    |> html_body(body)
    |> Mail.ensure_message_id("form-autoresponder-#{id}")
    # Through the site's own relay when it has one (#1322).
    |> Mail.deliver_for_worker(org_id: tenant)
  end
end
