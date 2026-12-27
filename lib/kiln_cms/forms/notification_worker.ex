defmodule KilnCMS.Forms.NotificationWorker do
  @moduledoc """
  Mails a form's `notify_email` about one accepted submission (queued by
  `KilnCMS.Forms.submit/3`, off the visitor's request path): a table of the
  answers, or only a link to them (below). Every value is visitor-supplied, so
  the whole table is HTML-escaped. Delivery + backoff
  mirror the workflow mails (`Mail.deliver_for_worker/2`).

  The job carries the form's and the submission's ids, never the submitted
  data (#2992): it reads the submission back when it runs
  (`KilnCMS.Forms.delivery_submission/2`). A submission deleted or marked
  spam in the meantime sends nothing.

  A job queued by a release before 1.11 carried the `data` itself. This
  release no longer reads that shape (#3445): such a job is cancelled, so it
  is listed as a delivery failure on /editor/mail and the site's
  /editor/site-mail (#3888) rather than completing unsent, and its `data` is dropped from its row (`KilnCMS.Jobs.PrivateArgs`).
  The submission itself is stored and on the form's Entries tab. Upgrading
  from a release before 1.11 means stepping through one from 1.11 to 1.15.1
  first (`docs/releasing.md`, "Rolling back past form mail jobs that carry
  ids").

  ## Without the contents (#3826)

  When `KilnCMS.Forms.NotificationContents.include?/2` says no, the mail says
  only that a site has a new form submission and links to the form's Entries
  tab, which the site's admins can open. It holds no answer, field name or
  submitter address, and not the form's name either: "HIV clinic intake" in a
  subject line says as much as an answer. `link_mail/2` is never given the
  submission, so it can't put one in.

  The link needs the site's own host, so this mail reads the organization. If
  that fails the job fails and retries. The mail with the answers reads
  nothing more than before.

  ## Suppressed addresses (#3051)

  A `notify_email` on the instance-wide suppression list, or on the site's
  own (`KilnCMS.Mail.check_suppression/2`), is sent nothing: the job
  completes (it is not a delivery failure on /editor/mail) and logs a warning
  naming the job, the form and the site, never the address. A list that
  cannot be read raises, so the job retries rather than sending past it.
  """
  require Logger

  use Oban.Worker, queue: :mail, max_attempts: 5

  import Swoosh.Email

  alias KilnCMS.{Accounts, CMS, Forms, Mail}
  alias KilnCMS.Forms.NotificationContents
  alias KilnCMS.Jobs.PrivateArgs
  alias KilnCMSWeb.Plugs.ConsoleHost

  # The cancel reason of a pre-1.11 job, shown on /editor/mail (first line,
  # at most 240 characters with Oban's prefix; no address).
  @legacy_shape "queued by a release before 1.11, whose job args this release no longer " <>
                  "reads: notification not sent; the submission is on the form's Entries tab"

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"form_id" => form_id, "submission_id" => submission_id} = args} = job
      ) do
    tenant = tenant(args)

    with {:ok, form} <- notifying_form(form_id, tenant),
         {:ok, submission} <- Forms.delivery_submission(submission_id, tenant),
         :ok <- Mail.check_suppression(form.notify_email, org_id: tenant),
         {:ok, mail} <- compose(form, submission) do
      deliver(job, form, mail, tenant)
    else
      :skip -> :ok
      {:skip, :suppressed} -> suppressed(job, form_id, tenant)
      {:error, error} -> {:error, error}
    end
  end

  # Queued by a release before 1.11 (#2992), with the submitted data in the
  # args. No longer read (#3445): cancelled, not completed, so the unsent mail
  # is listed as a delivery failure on /editor/mail instead of vanishing, and
  # the data is dropped from the row like any finished job's.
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
      "form notification job #{id} (form #{args["form_id"]}): submission no longer " <>
        "in the job, nothing sent; if a release before 1.11 queued it, its mail never went out"
    )

    :ok
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Mail.backoff_seconds(attempt)

  # `org_id` scopes the form re-fetch to its site (epic #336); pre-#336 jobs
  # carry none — a nil tenant reads globally, finding the row by its unique id.
  defp tenant(args), do: args["org_id"] || KilnCMS.Accounts.default_org_id()

  # As the form pipeline's system actor, `authorize_with: :error` (#1659): a
  # refused read would filter to "form deleted" and the submission's
  # notification would silently never go out. A refusal fails the job,
  # which retries.
  defp notifying_form(form_id, tenant) do
    case CMS.get_form(form_id, actor: Forms.system(), authorize_with: :error, tenant: tenant) do
      {:ok, %{notify_email: to} = form} when is_binary(to) and to != "" -> {:ok, form}
      {:error, %Ash.Error.Forbidden{} = error} -> {:error, error}
      # Form deleted or notifications switched off since — nothing to send.
      _ -> :skip
    end
  end

  # `notify_email` is on the instance-wide suppression list or the site's own
  # (#3051). Completed, not cancelled: a cancelled `mail` job is listed as a
  # delivery failure on /editor/mail, and this is the list doing its job. A
  # warning, not info: an admin typed this address and is no longer told about
  # submissions. Never the address itself.
  defp suppressed(%Oban.Job{id: id}, form_id, tenant) do
    Logger.warning(
      "form notification job #{id} not sent: form #{form_id}'s notify address is " <>
        "suppressed (org #{tenant}); clear it on /editor/mail or /editor/site-mail"
    )

    :ok
  end

  defp compose(form, submission) do
    if NotificationContents.include?(form) do
      {:ok, contents_mail(form, submission.data)}
    else
      with {:ok, org} <-
             Accounts.get_organization(form.org_id,
               actor: Accounts.system(),
               authorize_with: :error
             ) do
        {:ok, link_mail(form, org)}
      end
    end
  end

  defp contents_mail(form, data) do
    new()
    |> subject("New submission: #{form.name}")
    |> html_body(body(form, data))
  end

  # Takes no submission, on purpose, and names no form: see the moduledoc.
  defp link_mail(form, org) do
    url = ConsoleHost.org_url("/editor/forms/#{form.id}?tab=entries", org)

    new()
    |> subject("New form submission on #{org.name}")
    |> html_body("""
    <p><strong>#{h(org.name)}</strong> received a new form submission.</p>
    <p><a href="#{h(url)}">View it in Kiln</a></p>
    <p>The answers are not in this email. To read them, sign in as an administrator of the site.</p>
    """)
  end

  defp deliver(%Oban.Job{id: id}, form, mail, tenant) do
    mail
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(form.notify_email)
    |> Mail.ensure_message_id("form-#{id}")
    # Through the site's own relay when it has one (#1322).
    |> Mail.deliver_for_worker(org_id: tenant)
  end

  defp body(form, data) do
    rows =
      Enum.map_join(data, "", fn {key, value} ->
        "<tr><td style=\"padding:4px 12px 4px 0\"><strong>#{h(key)}</strong></td>" <>
          "<td style=\"padding:4px 0\">#{h(value)}</td></tr>"
      end)

    """
    <p>The form <strong>#{h(form.name)}</strong> received a new submission:</p>
    <table>#{rows}</table>
    """
  end

  defp h(value) do
    value |> Forms.display_value() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end
end
