defmodule KilnCMS.Mail.DeliveryWorker do
  @moduledoc """
  Delivers one queued email to one recipient.

  Enqueued by `KilnCMS.Mail.enqueue!/1` (one job per recipient). Rebuilds the
  Swoosh email from the job's sealed args (`KilnCMS.Mail.open_args/1`) and
  delivers it via `KilnCMS.Mail.deliver_for_worker/2`: a permanent (5xx) reject
  of the message cancels the job; transient failures, and the relay refusing
  our AUTH, TLS or sender, raise and retry on the greylist-aware backoff.

  Once the job is finished — delivered, cancelled, or failing its last attempt
  — the message is dropped from its args (`KilnCMS.Mail.forget_body/1`, #1843):
  a password reset's link has no business sitting in `oban_jobs` for the week
  until the Pruner deletes the row.

  ## Account mail is checked when it is sent (#3035)

  A job can wait hours for a retry, and the account it was queued for can be
  erased meanwhile. Account mail names its account (`"user_id"`), and is sent
  only while that account still exists, is not erased or held after a
  database restore, and holds the address the job is addressed to
  (`KilnCMS.Accounts.mail_recipient/1`). Otherwise the
  job drops its recipient and message (`KilnCMS.Mail.forget_message/1`) and
  completes: nothing went wrong, so it is not a delivery failure on
  /editor/mail. A job erasure withheld (`KilnCMS.Mail.withhold_pending/1`,
  `"withheld"`) completes the same way. The log line names the job and the
  reason, never the address. An account that cannot be read retries.

  A job with a `null` `"user_id"` is mail to an address with no account behind
  it (an invitation, a newsletter confirmation), and is sent.

  A job with no `"user_id"` key was queued by a release before 1.11, and says
  nothing of who it was for: the account may have been erased since. It is
  never sent (#3045). It is cancelled, so it is listed as a delivery failure
  on /editor/mail (and the site's /editor/site-mail) rather than completing
  unsent, and its address and message are dropped from its row. Upgrading
  from a release before 1.11 means stepping through one that still sends
  these jobs first (`docs/releasing.md`, "Account mail that names its
  account").

  ## The suppression lists are checked when it is sent (#3446)

  `KilnCMS.Mail.enqueue!/2` drops a suppressed recipient, but a hard bounce
  can be recorded while the job waits or retries. So every job, account mail
  or not, asks `KilnCMS.Mail.check_suppression/2` again before it sends: the
  instance-wide list, and the list of the site the mail is sent for
  (`"org_id"`, none for account mail). A suppressed address is skipped as an
  account that no longer holds it is: the job drops its recipient and message
  and completes, logged with the job id and the reason, never the address.

  No kind of mail is exempt, as none is at enqueue: a sign-in link or password
  reset to an address that hard-bounced is not sent, whether the bounce came
  before it was queued or after. An admin clears the suppression from
  /editor/mail to resume.

  A list that cannot be read raises, so the job fails and retries, as the
  workflow, task, form and automation mail workers do: mail is never sent past
  a list nobody read. On the last attempt the message is dropped first.
  """
  use Oban.Worker, queue: :mail, max_attempts: 8

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Jobs.PrivateArgs
  alias KilnCMS.Mail

  # The cancel reason of a pre-1.11 job, shown on /editor/mail and
  # /editor/site-mail (first line, at most 240 characters with Oban's prefix;
  # no address).
  @legacy_shape "queued by a release before 1.11, whose job args this release no longer " <>
                  "reads: mail not sent by this release; ask for the link or invitation again"

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"withheld" => reason}} = job) do
    Logger.info("Mail job #{job.id} not sent: withheld (#{inspect(reason)})")
    :ok
  end

  # A job the legacy clause below cancelled, run again: the cancel dropped the
  # message and marked the row (`PrivateArgs.finishing/4`), but the node was
  # lost before Oban recorded it. Still unsent, so cancelled again.
  def perform(%Oban.Job{args: %{"unsent" => true}}), do: {:cancel, @legacy_shape}

  def perform(%Oban.Job{args: %{"user_id" => user_id}} = job) when is_binary(user_id) do
    case recipient(user_id, job.args) do
      :ok ->
        send_unless_suppressed(job)

      {:skip, reason} ->
        skip(job, reason)

      {:error, error} ->
        # The message has to go now if this is the last attempt, as `deliver/2`
        # drops it when a delivery raises on its last one.
        if job.attempt >= job.max_attempts, do: Mail.forget_message(job)

        # The error's module only: an Ash error can quote the query.
        {:error, "could not read the recipient's account: #{error_tag(error)}"}
    end
  end

  # Mail to an address with no account behind it.
  def perform(%Oban.Job{args: %{"user_id" => nil}} = job), do: send_unless_suppressed(job)

  # No account id to check: queued by a release before 1.11 (#3035). Never
  # sent (#3045), as the account it was for may be erased. Cancelled, not
  # completed, so the unsent mail is listed as a delivery failure. The address
  # goes with the message: erasure does not look for these rows.
  def perform(%Oban.Job{args: args} = job)
      when is_map_key(args, "sealed") or is_map_key(args, "html_body") or
             is_map_key(args, "text_body") do
    PrivateArgs.finishing(job, Mail.message_keys(), [unsent: true], fn ->
      {:cancel, @legacy_shape}
    end)
  end

  # The same, but its message is already gone: the release that queued it
  # dropped the message once it was done with it, and the node was lost before
  # Oban recorded the outcome. The mail may have gone out, so it is not marked
  # unsent. Nothing is left to send.
  def perform(%Oban.Job{} = job) do
    Mail.forget_message(job)
    {:cancel, Mail.describe_open_error(:body_unavailable)}
  end

  defp send_unless_suppressed(%Oban.Job{args: args} = job) do
    case not_suppressed(args["to"], args["org_id"], job) do
      :ok -> open_and_deliver(job)
      {:skip, reason} -> skip(job, reason)
    end
  end

  # The instance-wide list, and the site's own for mail sent for a site
  # (`Mail.check_suppression/2`). A list that cannot be read raises, which
  # fails the job and retries it; on its last attempt Oban discards the job
  # after this, so the message must go now or it never does. A job with no
  # address (it cannot be opened either) is left to `open_and_deliver/1`.
  defp not_suppressed([_name, address], org_id, job) when is_binary(address) do
    Mail.check_suppression(address, org_id: org_id)
  catch
    kind, reason ->
      if job.attempt >= job.max_attempts, do: Mail.forget_message(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp not_suppressed(_to, _org_id, _job), do: :ok

  # Not sent, and nothing went wrong: the job drops its recipient and message
  # and completes, so /editor/mail does not list it as a delivery failure.
  # The log names the job and the reason, never the address.
  defp skip(job, reason) do
    Mail.forget_message(job)
    Logger.info("Mail job #{job.id} not sent: #{reason}")
    :ok
  end

  # The account still holds the address the job is addressed to. Compared case
  # insensitively: the address column is citext.
  defp recipient(user_id, args) do
    with {:ok, user} <- Accounts.mail_recipient(user_id) do
      if same_address?(args["to"], to_string(user.email)),
        do: :ok,
        else: {:skip, :address_mismatch}
    end
  end

  defp same_address?([_name, address], current) when is_binary(address),
    do: String.downcase(address) == String.downcase(current)

  defp same_address?(_to, _current), do: false

  defp error_tag(%{__struct__: module}), do: inspect(module)

  defp open_and_deliver(%Oban.Job{args: args} = job) do
    case Mail.open_args(args) do
      {:ok, email} ->
        deliver(email, job)

      {:error, reason} ->
        Mail.forget_body(job)
        {:cancel, Mail.describe_open_error(reason)}
    end
  end

  # `org_id` is the site the mail was queued for (`Mail.enqueue!/2`); none
  # for account mail, which uses the operator's relay.
  defp deliver(email, %Oban.Job{args: args} = job) do
    outcome = Mail.deliver_for_worker(email, org_id: args["org_id"])
    # `:ok` or `{:cancel, _}`: either way this job is done with the message.
    Mail.forget_body(job)
    outcome
  catch
    # A raise, an exit or a throw alike: on the last attempt Oban discards
    # the job after this, so the message must go now or it never does.
    kind, reason ->
      if job.attempt >= job.max_attempts, do: Mail.forget_body(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Mail.backoff_seconds(attempt)

  # Cap each attempt so a tarpitting relay can't hold a :mail slot for gen_smtp's
  # hardcoded 20-min read timeout (see `Mail.attempt_timeout/0`).
  @impl Oban.Worker
  def timeout(_job), do: Mail.attempt_timeout()
end
