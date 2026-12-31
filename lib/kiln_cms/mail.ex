defmodule KilnCMS.Mail do
  @moduledoc """
  Entry point for outbound email delivery.

  Application code builds a `Swoosh.Email` and hands it to `enqueue!/1`, which
  inserts one `KilnCMS.Mail.DeliveryWorker` Oban job per recipient on the
  `:mail` queue instead of delivering inline. Queueing keeps the SMTP dialog
  out of the triggering request/Ash action (registration no longer blocks on
  relay latency), and is a prerequisite for direct-to-MX delivery
  (`docs/direct-email-delivery-plan.md`), where greylisting rejects first
  attempts by design and delivery must retry over minutes to hours.

  One job per recipient keeps retry state independent per recipient domain:
  one domain greylisting must not re-send to a domain that already accepted.

  `deliver_for_worker/2` is the shared delivery step for mail workers
  (`DeliveryWorker`, `KilnCMS.Notifications.WorkflowMailWorker`): it maps SMTP
  outcomes onto Oban semantics — a permanent (5xx) reject of the message
  cancels the job and emits a `[:kiln_cms, :mail, :bounced]` telemetry event,
  and suppresses the address only when the reject is about the recipient;
  transient failures (4xx, connection/DNS errors), and permanent refusals of
  our own side (relay AUTH, TLS, the sender), raise so Oban retries with
  `backoff_seconds/1`.

  Mail sent on behalf of a site carries that site's `org_id` (`enqueue!/2`,
  `deliver_for_worker/2`), and goes out through the site's own SMTP relay when
  it has one switched on (`KilnCMS.Mail.SiteRelay`, #1322). Mail with no site
  — account mail — always uses the operator's.

  Also the Ash domain for instance-wide mail settings (`KilnCMS.Mail.Settings`
  — the DKIM key reference and direct-delivery state). `dkim_config/0`
  resolves the signing key through `KilnCMS.Keys` for the DirectMX adapter.
  """
  use Ash.Domain

  require Ecto.Query
  require Logger

  alias KilnCMS.ErrorSummary
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Mail.RelayAlert
  alias KilnCMS.Mail.SiteRelay
  alias KilnCMS.Mailer

  resources do
    resource KilnCMS.Mail.Settings do
      define :init_settings, action: :init
      define :list_settings, action: :read
      define :generate_dkim, action: :generate_dkim
      define :rotate_dkim, action: :rotate_dkim

      define :configure_dkim_key_source,
        action: :configure_key_source,
        args: [:provider, {:optional, :config}]

      define :trust_dkim_key, action: :trust_dkim, args: [:key_id]

      define :set_mail_server_ip, action: :set_server_ip
      define :record_mail_verification, action: :record_verification
    end

    resource KilnCMS.Mail.SuppressedRecipient do
      define :suppress_recipient, action: :suppress
      define :list_suppressed_recipients, action: :read
      define :get_suppressed_recipient, action: :read, get_by: [:email]
      define :unsuppress_recipient, action: :destroy
      # Erasure's (#3036): `forget_suppressions/2`, with no actor.
      define :forget_erased_suppressions, action: :forget_erased, args: [:email]
    end

    # Per-site (#1562): written from a site's own relay's rejects, consulted
    # only for that site's mail. Every call carries the site as `tenant:`.
    resource KilnCMS.Mail.SiteSuppressedRecipient do
      define :suppress_site_recipient, action: :suppress
      define :list_site_suppressed_recipients, action: :read
      define :get_site_suppressed_recipient, action: :read, get_by: [:email]
      define :unsuppress_site_recipient, action: :destroy
      # Erasure's (#3036): `forget_suppressions/2`, with no actor.
      define :forget_erased_site_suppressions, action: :forget_erased, args: [:email]
    end
  end

  defmodule TransientDeliveryError do
    @moduledoc """
    Raised inside mail workers for retryable delivery failures (4xx SMTP
    replies, connection resets, DNS errors, the relay refusing our AUTH, TLS or
    sender) so Oban re-attempts the job.
    """
    defexception [:message]
  end

  defmodule MailerCrashError do
    @moduledoc """
    Raised inside mail workers when the Swoosh adapter itself crashed — raised
    an exception or exited — instead of answering `{:error, reason}` (#1843).

    The message names only what crashed (`"mailer crashed: noproc"`, or the
    exception's module), never the term the crash carried: an exit from
    `GenServer.call/3` quotes its whole message, which for a mailer is the
    `%Swoosh.Email{}` with its rendered body — and that body holds the
    sign-in link of a password reset or a confirmation. The job retries like a
    transient failure. Unlike `TransientDeliveryError` it is not filtered from
    Sentry: an adapter that crashes is a bug, not a greylist.
    """
    defexception [:message]
  end

  # What a job error says when the operator has configured no outgoing mail
  # server (#1843): the stock `Swoosh.Adapters.Local` in a release, whose
  # storage process isn't running. An admin reads it on /editor/mail, so it
  # says what to do rather than what crashed.
  @not_configured_message "No outgoing mail server is configured — see Mail settings " <>
                            "(set MAIL_MODE or SMTP_HOST and restart)"

  # Greylisting windows are minutes; the tail covers relay/MX outages. Jobs
  # run `max_attempts: 8`, so the last attempt lands ~16h after the first.
  @backoff_seconds [60, 300, 900, 3600, 7200, 14_400, 28_800]

  @doc """
  Queue an email for delivery, one Oban job per `:to` recipient.

  Attachments and cc/bcc are rejected: no caller needs them today, and the
  per-recipient job split would silently change cc/bcc semantics. Lift the
  restriction deliberately when a real use case arrives.

  `org_id:` names the site the mail is sent for, so it goes out through that
  site's relay (`KilnCMS.Mail.SiteRelay`), and that site's own suppression list
  applies to it as well as the instance-wide one (`suppressed?/2`). Leave it
  out for account mail, which only the instance-wide list can stop.

  `user_id:` names the account the mail is for (#3035): account mail passes
  it, and `KilnCMS.Mail.DeliveryWorker` then sends only while that account
  still holds the address the job was queued to, so an account erased while
  its mail waits for a retry is sent nothing. Leave it out for mail to an
  address that has no account behind it (an invitation, a newsletter
  confirmation). It names one recipient, so it raises with more than one `to`.
  """
  @spec enqueue!(Swoosh.Email.t(), keyword()) :: :ok
  def enqueue!(%Swoosh.Email{} = email, opts \\ []) do
    org_id = Keyword.get(opts, :org_id)
    user_id = Keyword.get(opts, :user_id)

    if user_id != nil and length(email.to) > 1 do
      raise ArgumentError,
            "user_id: names one account; the email has #{length(email.to)} recipients"
    end

    if email.attachments != [] do
      raise ArgumentError, "KilnCMS.Mail does not support attachments yet"
    end

    if email.cc != [] or email.bcc != [] do
      raise ArgumentError, "KilnCMS.Mail does not support cc/bcc yet"
    end

    if email.provider_options != %{} do
      # Provider options don't survive the Oban args round-trip; reject them
      # explicitly (like attachments/cc/bcc) rather than dropping them silently.
      raise ArgumentError, "KilnCMS.Mail does not support provider_options yet"
    end

    if email.to == [] do
      raise ArgumentError, "email has no recipients"
    end

    Enum.each(email.to, fn {_name, address} ->
      unless valid_address?(address) do
        raise ArgumentError, "invalid recipient address: #{inspect(address)}"
      end
    end)

    email.to
    # Drop recipients that previously hard-bounced: re-attempting a dead
    # address wastes retries and signals spamminess. An admin clears the
    # suppression from /editor/mail (a site's own list, from /editor/site-mail)
    # to resume.
    |> Enum.reject(fn {_name, address} -> suppressed_or_unreadable?(address, org_id) end)
    |> Enum.each(fn recipient ->
      email
      |> serialize(recipient)
      # Always written, `nil` included: a job with the key was queued by a
      # release that checks the recipient at send time, and one without it
      # was queued before (#3035; see `withhold_pending/2`).
      |> Map.put("user_id", user_id)
      |> maybe_put_org(org_id)
      |> DeliveryWorker.new()
      |> Oban.insert!()
    end)

    :ok
  end

  @doc """
  Recent mail jobs that ended in a permanent failure (`cancelled` = hard 5xx)
  or exhausted retries (`discarded`), newest first — for the admin delivery
  panel. Returns maps with the recipient **domain** (never the full address),
  state, timestamp, the already-redacted reason, and `unsent`: true for a job
  cancelled without a delivery attempt because this release no longer reads
  its args (#3888), which is not a bounce.
  """
  @spec recent_delivery_failures(pos_integer()) :: [map()]
  def recent_delivery_failures(limit \\ 20) do
    Ecto.Query.from(j in Oban.Job,
      where: j.queue == "mail" and j.state in ["cancelled", "discarded"],
      order_by: [desc: j.attempted_at],
      limit: ^limit
    )
    |> KilnCMS.Repo.all()
    |> Enum.map(&summarize_failure/1)
  end

  @doc """
  `recent_delivery_failures/1` for one site (#1562): that site's mail and
  newsletter jobs that were hard-bounced (a permanent reject, not a job cancelled
  for another reason, such as a subscriber who unsubscribed in the meantime),
  gave up, or were cancelled unsent because their args are of a shape this
  release no longer reads (#3888), newest first — for the delivery panel on
  `/editor/site-mail`.

  Same map shape: the recipient **domain**, never the address. A newsletter job
  carries a subscriber id rather than an address, so its domain is looked up
  from that site's subscribers, in one read.
  """
  @spec recent_site_delivery_failures(Ash.UUID.t(), pos_integer()) :: [map()]
  def recent_site_delivery_failures(org_id, limit \\ 20) when is_binary(org_id) do
    jobs =
      Ecto.Query.from(j in Oban.Job,
        where:
          j.queue in ["mail", "newsletter"] and j.state in ["cancelled", "discarded"] and
            fragment("?->>'org_id'", j.args) == ^org_id,
        order_by: [desc: j.attempted_at],
        # Headroom for the non-bounce cancels filtered out below.
        limit: ^(limit * 4)
      )
      |> KilnCMS.Repo.all()
      |> Enum.filter(&delivery_failure?/1)
      |> Enum.take(limit)

    domains = subscriber_domains(jobs, org_id)

    Enum.map(jobs, fn job ->
      job
      |> summarize_failure()
      |> Map.update!(:domain, fn
        "unknown" -> Map.get(domains, job.args["subscriber_id"], "unknown")
        domain -> domain
      end)
    end)
  end

  # A cancelled job is a delivery failure only when the relay rejected the
  # message (`cancel_permanent/5`'s reason) or its worker marked it unsent
  # (`KilnCMS.Jobs.PrivateArgs`, "Unsent mail"); workers also cancel for
  # reasons that aren't about delivery at all. A discarded job ran out of
  # retries.
  defp delivery_failure?(%{state: "discarded"}), do: true
  defp delivery_failure?(%{args: %{"unsent" => true}}), do: true

  defp delivery_failure?(job),
    do: String.contains?(last_error(job.errors) || "", "permanent delivery failure")

  defp subscriber_domains(jobs, org_id) do
    ids = for %{args: %{"subscriber_id" => id}} <- jobs, is_binary(id), uniq: true, do: id

    if ids == [] do
      %{}
    else
      # authorize?: false — a system read, scoped to the site by `tenant:`,
      # that turns ids into domains only — the caller is the site's own admin
      # page, whose mount guard is the org-admin tier.
      KilnCMS.Newsletter.list_subscribers!(
        tenant: org_id,
        authorize?: false,
        query: [filter: [id: [in: ids]], select: [:id, :email]]
      )
      |> Map.new(&{&1.id, domain_of(to_string(&1.email))})
    end
  end

  defp summarize_failure(job) do
    %{
      domain: failure_domain(job.args),
      state: job.state,
      unsent: job.args["unsent"] == true,
      at: job.attempted_at,
      reason: failure_reason(job)
    }
  end

  # A marked job Lifeline discarded, its attempts used up, never recorded its
  # cancel: its last error is nil or an earlier attempt's, neither of them why
  # the mail was not sent.
  defp failure_reason(%{state: "discarded", args: %{"unsent" => true}}),
    do: "not sent: its job args are of a shape this release no longer reads"

  defp failure_reason(job), do: job.errors |> last_error() |> display_error()

  @display_limit 240

  # A rendered `%Swoosh.Email{}` in an error text: an adapter crash recorded
  # before #1843 quoted the whole message, sign-in links included.
  @email_dump ~r/%Swoosh\.Email\{|html_body|text_body/

  @url ~r{\b[a-z][a-z0-9+.\-]*://[^\s"'<>]+}i

  @doc """
  A stored job error made safe to show an admin (#1843): its first line only,
  with every URL and email address removed, at most #{@display_limit}
  characters. An error that quotes a rendered email — what an adapter crash
  recorded before 1.0 — is withheld whole.

  Defence in depth: the delivery path no longer records such text, but rows
  written by an older release, or by a worker that is not the mail pipeline's,
  may still hold it. A sign-in link in a password reset or a newsletter
  confirmation is a credential, so no URL is shown at all.
  """
  @spec display_error(String.t() | nil) :: String.t() | nil
  def display_error(nil), do: nil

  def display_error(error) when is_binary(error) do
    line =
      error
      |> String.split("\n", trim: true)
      |> Enum.find("", &(String.trim(&1) != ""))
      |> String.trim()

    if Regex.match?(@email_dump, error) do
      "mail delivery crashed; the details held the message and were removed"
    else
      line
      |> String.replace(@url, "[link removed]")
      |> redact_addresses()
      |> truncate(@display_limit)
    end
  end

  defp truncate(text, limit) do
    if String.length(text) > limit, do: String.slice(text, 0, limit - 1) <> "…", else: text
  end

  defp failure_domain(%{"to" => [_name, address]}) when is_binary(address), do: domain_of(address)
  defp failure_domain(_args), do: "unknown"

  defp last_error(errors) when is_list(errors) do
    case List.last(errors) do
      %{"error" => error} -> error
      _other -> nil
    end
  end

  defp last_error(_errors), do: nil

  @doc """
  Whether mail to `address` should be skipped because it hard-bounced
  (case-insensitive).

  With no `org_id:` (account mail) only the instance-wide list counts —
  `KilnCMS.Mail.SuppressedRecipient`, the operator's relay's word. With
  `org_id:` (mail sent for that site) the site's own list counts too —
  `KilnCMS.Mail.SiteSuppressedRecipient`, its relay's word. No site's list is
  consulted for another site's mail or for account mail, so a site's relay can
  only ever stop its own site's mail.
  """
  @spec suppressed?(String.t(), keyword()) :: boolean()
  def suppressed?(address, opts \\ []) do
    # Bang variants return the record or nil directly; the non-bang ones wrap
    # it in `{:ok, _}`, which would read as "always suppressed".
    #
    # Asked as `system/0` (#1659), with `authorize_with: :error`. A refused
    # read would otherwise filter to "no row", which is "not suppressed": a
    # lost grant would quietly resume mail to every address that ever hard
    # bounced, which is exactly the spam signal the list exists to stop. With
    # `:error` it raises instead, so this function never answers "not
    # suppressed" unless the list was actually read.
    instance =
      get_suppressed_recipient!(address,
        actor: system(),
        authorize_with: :error,
        not_found_error?: false
      )

    not is_nil(instance) or site_suppressed?(address, Keyword.get(opts, :org_id))
  end

  @doc """
  `suppressed?/2` as a `with` step for a mail worker that sends through
  `deliver_for_worker/2` rather than `enqueue!/2`: `:ok` when `address` may be
  mailed, `{:skip, :suppressed}` when it is on the instance-wide list or (with
  `org_id:`) on that site's own.

  A list that cannot be read raises, as `suppressed?/2` does, so the job
  fails and retries: that is the closed side for a job. The worker decides
  what a skip means (it completes, so it is not listed as a delivery failure
  on /editor/mail) and logs it without the address.
  """
  @spec check_suppression(String.t(), keyword()) :: :ok | {:skip, :suppressed}
  def check_suppression(address, opts \\ []) do
    if suppressed?(address, opts), do: {:skip, :suppressed}, else: :ok
  end

  # `enqueue!/2`'s filter. A suppression list that cannot be read is treated
  # as naming the address: the recipient is dropped and the drop is LOGGED.
  # Not sending is the closed side (#1659); raising instead would fail the
  # caller's own action (a registration, a password reset) over a mail-side
  # fault. The mail workers that send through `deliver_for_worker/2` (this
  # queue's own `DeliveryWorker`, again at send, #3446; form notifications and
  # autoresponders, automation email, workflow and task mail) ask
  # `check_suppression/2`, and `KilnCMS.Newsletter.MailWorker` asks
  # `suppressed?/2`, letting the raise retry the job, which is the closed side
  # there.
  defp suppressed_or_unreadable?(address, org_id) do
    suppressed?(address, org_id: org_id)
  rescue
    error in Ash.Error.Forbidden ->
      Logger.error(
        "Suppression list unreadable, not sending to one recipient" <>
          if(org_id, do: " for org #{org_id}", else: "") <> ": " <> Exception.message(error)
      )

      true
  end

  defp site_suppressed?(_address, nil), do: false

  defp site_suppressed?(address, org_id) do
    # The pipeline's system lookup, failing closed as above; `tenant:` keeps
    # it to this one site's list.
    record =
      get_site_suppressed_recipient!(address,
        tenant: org_id,
        actor: system(),
        authorize_with: :error,
        not_found_error?: false
      )

    not is_nil(record)
  end

  # Suppress every recipient of a hard-bounced message, on the list of the
  # relay that said so: the instance-wide one for the operator's relay, the
  # site's own for a site's relay. Best-effort: a failure to record must not
  # mask the delivery outcome, so the result is ignored and any unexpected
  # raise is swallowed.
  defp suppress_recipients(email, reason, relay, org_id) do
    Enum.each(email.to, fn {_name, address} ->
      case suppress_one(%{email: address, reason: reason}, relay, org_id) do
        {:ok, _record} ->
          :ok

        # Best-effort, but not silent: an address that should have been
        # suppressed and was not will be mailed again.
        {:error, error} ->
          Logger.error(
            "Hard bounce not recorded on the #{relay} suppression list: " <>
              Exception.message(error)
          )
      end
    end)
  rescue
    _error -> :ok
  end

  # Written as `system/0` (#1659): only the pipeline writes the site list, on
  # its relay's reject naming the recipient (no person may `:suppress` there);
  # the instance list admits the platform admin as well.
  defp suppress_one(attrs, :operator, _org_id),
    do: suppress_recipient(attrs, actor: system())

  defp suppress_one(attrs, :site, org_id) when is_binary(org_id),
    do: suppress_site_recipient(attrs, tenant: org_id, actor: system())

  @doc """
  Deliver an email from inside an Oban worker, translating the outcome into
  Oban return values: `:ok` on success, `{:cancel, reason}` on a permanent
  (5xx) reject of the message, raises `TransientDeliveryError` otherwise so the
  job retries.

  A permanent reject suppresses the recipient only when it is about the
  recipient — a 5xx to `RCPT`/`DATA` whose enhanced status names a dead mailbox
  or domain (`5.1.1`, `5.2.1`, ...) — on the instance-wide list when the
  operator's relay said so, on the site's own list
  (`KilnCMS.Mail.SiteSuppressedRecipient`) when the site's relay did. A
  permanent refusal of our side — the relay
  rejecting AUTH (a rotated `SMTP_PASSWORD`) or STARTTLS, or the sender — says
  nothing about the recipient: it retries, raising one aggregated
  `KilnCMS.Mail.RelayAlert`, so the operator can fix the relay before the mail
  is lost.

  `org_id:` names the site the mail is sent for, routing it through that site's
  relay when it has one (`KilnCMS.Mail.SiteRelay`). A site relay that is set
  but unusable raises `TransientDeliveryError` — the mail is held and retried,
  never sent through the operator's relay instead. Every other key is mailer
  config merged over the resolved one (tests inject failing adapters).
  """
  @spec deliver_for_worker(Swoosh.Email.t(), keyword()) :: :ok | {:cancel, String.t()}
  def deliver_for_worker(%Swoosh.Email{} = email, opts \\ []) do
    {org_id, config} = Keyword.pop(opts, :org_id)

    case route(email, org_id, config) do
      {:held, reason} ->
        raise TransientDeliveryError,
          message: "site relay unusable, holding: #{SiteRelay.describe_error(reason)}"

      # No outgoing mail server at all (#1843): held, and retried on the usual
      # schedule, so mail queued before the operator sets one up still goes
      # out once they do (within the retry window).
      :not_configured ->
        raise TransientDeliveryError, message: @not_configured_message

      {_relay, _email, {:ok, _receipt}} ->
        :ok

      {relay, _email, {:error, {:mailer_crashed, what}}} ->
        Logger.error("Mail adapter for the #{relay} relay crashed: #{what}")
        raise MailerCrashError, message: "mailer crashed: #{what}"

      {relay, email, {:error, reason}} ->
        handle_failure(email, reason, relay, org_id)
    end
  end

  defp handle_failure(email, reason, relay, org_id) do
    safe_reason =
      redact_reason(reason) <> KilnCMS.Crypto.TLS.refusal_hint(tls_link(relay), reason)

    case failure_class(reason) do
      :recipient -> cancel_permanent(email, safe_reason, true, relay, org_id)
      :message -> cancel_permanent(email, safe_reason, false, relay, org_id)
      :relay -> retry_relay_refused(email, safe_reason, relay)
      :transient -> retry_transient(email, reason, safe_reason, relay)
    end
  end

  # The `KilnCMS.Crypto.TLS` link a relay's connections serve, for the hint a
  # failed handshake gets under KILN_CRYPTO_PROFILE=pq_required.
  defp tls_link(:site), do: :mail_site

  defp tls_link(_operator) do
    if Application.get_env(:kiln_cms, KilnCMS.Mailer, [])[:adapter] == KilnCMS.Mailer.DirectMX,
      do: :mail_direct,
      else: :mail
  end

  # One delivery attempt through whichever relay the site resolves to: the
  # operator's (`Mailer.deliver/2`, over the app config) or the site's
  # (`Swoosh.Mailer.deliver/2`, over nothing — see `SiteRelay`'s moduledoc for
  # why the operator's config must not sit underneath it).
  #
  # The adapter call is guarded (`guard_crash/1`): whatever it raises or exits
  # with comes back as a body-free `{:error, {:mailer_crashed, what}}`, never
  # as the crash term itself, which is what Oban, Sentry and the logger would
  # otherwise record (#1843).
  defp route(email, org_id, config) do
    case SiteRelay.route(email, org_id) do
      {:operator, email} ->
        route_operator(email, config)

      {:site, email, site_config} ->
        site_config = Keyword.merge(site_config, config)
        {:site, email, guard_crash(fn -> Swoosh.Mailer.deliver(email, site_config) end)}

      {:error, reason} ->
        {:held, reason}
    end
  end

  defp route_operator(email, config) do
    if operator_unconfigured?(config),
      do: :not_configured,
      else: {:operator, email, guard_crash(fn -> Mailer.deliver(email, config) end)}
  end

  # The one place a mail adapter runs. A crash's own term is dropped here, in
  # this process, before anything can format it: an exit from a
  # `GenServer.call/3` quotes the call's message — for `Swoosh.Adapters.Local`
  # that is `{:push, %Swoosh.Email{}}`, rendered body and sign-in link
  # included — and an exception's message (a `MatchError`, a `KeyError`) can
  # quote the email just the same. What survives is the exit reason's tag
  # (`noproc`, `timeout`) or the exception's module name.
  defp guard_crash(deliver) do
    deliver.()
  rescue
    exception -> {:error, {:mailer_crashed, inspect(exception.__struct__)}}
  catch
    :exit, reason -> {:error, {:mailer_crashed, exit_tag(reason)}}
    :throw, _value -> {:error, {:mailer_crashed, "throw"}}
  end

  @doc """
  A body-free name for an exit reason — `"noproc"`, `"timeout"`, `"shutdown"`
  — for a log line or a job error that must not quote the term (#1843): the
  exit of a `GenServer.call/3` carries the call's whole message.
  """
  @spec exit_tag(term()) :: String.t()
  def exit_tag({reason, {module, function, args}})
      when is_atom(module) and is_atom(function) and is_list(args),
      do: exit_tag(reason)

  # A task or process that raised: `{%Exception{}, stacktrace}`, as
  # `handle_async/3` sees it. The exception's module, never its message.
  def exit_tag({%{__struct__: module, __exception__: true}, stacktrace})
      when is_list(stacktrace),
      do: inspect(module)

  def exit_tag(%{__struct__: module, __exception__: true}), do: inspect(module)

  def exit_tag(reason) when is_atom(reason), do: Atom.to_string(reason)

  def exit_tag(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: exit_tag(elem(reason, 0))

  def exit_tag(_reason), do: "exit"

  # "No outgoing mail server" (#1843): the operator's adapter is still the
  # stock `Swoosh.Adapters.Local` (or none) and there is no mailbox for it to
  # write to — a release sets `config :swoosh, local: false`, so the storage
  # process never starts, and every delivery would exit `:noproc`. Dev and the
  # e2e build run the mailbox, so they still deliver into it.
  defp operator_unconfigured?(config) do
    mailer = Keyword.merge(Application.get_env(:kiln_cms, Mailer, []), config)

    Keyword.get(mailer, :adapter) in [nil, Swoosh.Adapters.Local] and
      Keyword.get(mailer, :storage_driver, Swoosh.Adapters.Local.Storage.Memory) ==
        Swoosh.Adapters.Local.Storage.Memory and not local_mailbox_running?()
  end

  defp local_mailbox_running? do
    Application.get_env(:swoosh, :local, true) != false and
      :global.whereis_name(Swoosh.Adapters.Local.Storage.Memory) != :undefined
  end

  # A hard 5xx: log + emit a bounce event + (when it names the recipient)
  # suppress the address on the list of whichever relay said so, then cancel.
  defp cancel_permanent(email, safe_reason, suppress?, relay, org_id) do
    # Log so a systematic 5xx (e.g. a content filter rejecting every message) is
    # visible in server logs and Sentry, not just as `cancelled` rows in
    # `oban_jobs` — a cancel is otherwise silent (no job exception, and Sentry's
    # Oban integration ignores `{:cancel, _}`).
    Logger.warning(
      "Mail permanently rejected for #{Enum.join(recipient_domains(email), ", ")}, " <>
        "cancelling#{if suppress?, do: " and suppressing the recipient"}: #{safe_reason}"
    )

    :telemetry.execute(
      [:kiln_cms, :mail, :bounced],
      %{count: 1},
      # Recipient domains only, and the reason is scrubbed of any address: 5xx
      # reject texts routinely echo the recipient, and this metadata (and the
      # cancel reason below) may reach Sentry/OTLP exporters.
      %{recipient_domains: recipient_domains(email), reason: safe_reason}
    )

    # Remember the dead address so future sends skip it (enqueue!) — only when
    # the reject actually says the address is dead (`5.1.1`, `5.2.1`, ...). A
    # refusal of our side of the conversation says nothing about the
    # recipient, and a guess here silently stops a person's mail until an
    # admin notices.
    #
    # *Which* list is decided by whose word it is. The operator's relay writes
    # the instance-wide list, which stops the address everywhere, account mail
    # included. A site's relay is a server that site chose, and it may answer
    # 550 to any address it likes; believing it instance-wide would let one
    # site stop every site from reaching an address, password resets included.
    # So its reject goes on that site's own list (#1562), which only that
    # site's mail ever consults.
    if suppress?, do: suppress_recipients(email, safe_reason, relay, org_id)

    {:cancel, "permanent delivery failure: #{safe_reason}"}
  end

  # The relay refused *us* — AUTH, STARTTLS, the sender — permanently, as gen_smtp
  # sees it. Nothing is wrong with the recipient, and every other queued job is
  # about to hit the same wall, so raise one aggregated alert and retry: the
  # operator fixing the password or sender within the ~16h retry window gets
  # the mail out, where cancelling would lose it.
  #
  # The alert is the operator's, so only for the operator's relay, as with
  # `retry_transient/4`. A site's relay refusing its own password is that
  # site's to fix, and alerting on it would also spend the alert's cooldown, so
  # the operator's own relay failing in the next 15 minutes would go unreported.
  defp retry_relay_refused(email, safe_reason, relay) do
    if relay == :operator, do: RelayAlert.notify_refused(recipient_domain(email), safe_reason)

    raise TransientDeliveryError, message: "relay refused delivery, retrying: #{safe_reason}"
  end

  # A retryable failure: raise so Oban retries. A connection-class failure (DNS,
  # refused/timed-out TCP, no reachable MX) means the relay/MX itself is down —
  # not one greylisted recipient — so surface it once, aggregated, rather than
  # one alert per attempt per recipient. Greylisting (4xx) stays quiet.
  #
  # Only for the operator's relay. A site's relay being down is that site's to
  # fix, and one tenant's typo must not page the operator as an outage — it
  # retries like any other transient failure.
  defp retry_transient(email, reason, safe_reason, relay) do
    if relay == :operator and connection_class?(reason),
      do: RelayAlert.notify(recipient_domain(email))

    raise TransientDeliveryError, message: "transient delivery failure: #{safe_reason}"
  end

  ## Mail settings / DKIM

  @doc """
  The settings singleton, or nil before first use. Read as `system/0`
  (#1659): the platform-admin policy guards the UI path, while the delivery
  pipeline and DNS checks read config with no actor of their own.

  Raises `Ash.Error.Forbidden` if the grant is ever lost, rather than
  answering `nil`: `nil` means "not set up yet", and `dkim_config/0` would
  read it as "no DKIM key" and send every message unsigned.
  """
  @spec get_settings() :: KilnCMS.Mail.Settings.t() | nil
  def get_settings do
    # The row is a singleton (unique `singleton` column), so a bare read
    # returns at most one record. `Settings` admits this actor for `:read` and
    # `:init` only; the write path to the DKIM key reference and relay
    # config stays platform-admin.
    case list_settings!(actor: system(), authorize_with: :error) do
      [settings | _rest] -> settings
      [] -> nil
    end
  end

  @doc "The settings singleton, created on first call."
  @spec ensure_settings!() :: KilnCMS.Mail.Settings.t()
  def ensure_settings! do
    get_settings() || create_settings!()
  end

  defp create_settings! do
    # As `system/0` (#1659), admitted for `:init` by name. `:init` accepts no
    # attributes: it inserts the empty singleton, which the identity makes a
    # no-op on a race. Nothing caller-supplied reaches it.
    init_settings!(%{}, actor: system())
  rescue
    # Lost a concurrent-creation race on the singleton identity: the row
    # exists now, so read it.
    e in [Ash.Error.Invalid, Ash.Error.Unknown] ->
      get_settings() || reraise(e, __STACKTRACE__)
  end

  @doc """
  DKIM signing options for `KilnCMS.Mailer.DirectMX`, in the shape gen_smtp's
  MIME encoder expects (`[s: selector, d: domain, private_key: ...]`), with
  the key material resolved through `KilnCMS.Keys` and the domain taken from
  the configured From address.

  `nil` — unsigned sends — when no key is configured, and (with a logged
  warning) when a configured key can't be resolved: losing the signature
  hurts deliverability, losing the email loses a password reset.

  Computed fresh per call from a single settings read. There is deliberately
  no process-global cache: an outbound mail job is already an async network
  round-trip, so one indexed read plus a key resolution is negligible against
  the SMTP dialog — and a cache invites a rotation race (a stale selector/key
  cached after invalidation), pins an error-produced `nil` until restart, and
  goes stale on other cluster nodes. Correctness beats the microseconds.
  """
  @spec dkim_config() :: keyword() | nil
  def dkim_config do
    with %{dkim_selector: selector} = settings when is_binary(selector) <- get_settings(),
         domain when is_binary(domain) <- sending_domain() do
      # Resolve the key from the same row we just read, so the selector and the
      # key material are always from one consistent snapshot.
      case KilnCMS.Keys.fetch_for(settings) do
        {:ok, pem} ->
          [s: selector, d: domain, private_key: {:pem_plain, pem}]

        {:error, reason} ->
          Logger.warning(
            "DKIM key configured but unresolvable, sending unsigned: " <>
              KilnCMS.Keys.describe_error(reason)
          )

          nil
      end
    else
      _not_configured -> nil
    end
  end

  @doc """
  The domain mail is sent from (and DKIM-signed for) — the domain of the
  configured From address, or nil when `:email_from` is unset.
  """
  @spec sending_domain() :: String.t() | nil
  def sending_domain do
    case Application.get_env(:kiln_cms, :email_from) do
      {_name, address} -> domain_of(address)
      _unset -> nil
    end
  end

  @doc """
  The lowercased domain part of an email address. Single source of truth so
  every consumer (DKIM `d=`, Message-ID, DirectMX per-domain grouping, bounce
  telemetry) normalizes case identically — otherwise mixed-case addresses
  split into distinct telemetry buckets and produce case-varying Message-IDs.
  """
  @spec domain_of(String.t()) :: String.t()
  def domain_of(address) when is_binary(address),
    do: address |> String.split("@") |> List.last() |> String.downcase()

  @doc """
  The mailbox an address delivers to, for keying a per-address mail budget:
  trimmed, lower-cased, with any `+tag` dropped from the local part and any
  trailing dot from the domain. `Ada+1@Example.com.` -> `ada@example.com`.

  Gmail ignores dots in the local part and answers to `googlemail.com` as
  well, so for those two domains the dots are dropped and the domain becomes
  `gmail.com`: `A.da@googlemail.com` -> `ada@gmail.com`. Every other
  domain keeps its dots, since elsewhere `a.b@` and `ab@` can be two people.

  A local part that is all tag (`+x@`), or all dots on a Gmail domain, is
  kept whole, and anything without exactly one `@` is only trimmed and
  lower-cased.

  For budget keys only: a subscriber row, an invitation or an account stores
  the address as it was given, never this form.

  One copy, so the budgets that fold the tag (the newsletter confirmation
  mail, a site's invitations, a form's autoresponder) agree on what one
  mailbox is.
  """
  @spec canonical_mailbox(String.t() | Ash.CiString.t()) :: String.t()
  def canonical_mailbox(address) do
    normalized = address |> to_string() |> String.trim() |> String.downcase()

    case String.split(normalized, "@") do
      [local, domain] ->
        [mailbox | _tag] = String.split(local, "+", parts: 2)
        mailbox = if mailbox == "", do: local, else: mailbox
        fold_provider(mailbox, String.trim_trailing(domain, "."))

      _other ->
        normalized
    end
  end

  # The domains whose mailboxes ignore dots in the local part (see
  # `canonical_mailbox/1`), and the one they all deliver to.
  @dotless_domains ~w(gmail.com googlemail.com)

  defp fold_provider(mailbox, domain) when domain in @dotless_domains do
    case String.replace(mailbox, ".", "") do
      "" -> mailbox <> "@gmail.com"
      dotless -> dotless <> "@gmail.com"
    end
  end

  defp fold_provider(mailbox, domain), do: mailbox <> "@" <> domain

  @doc """
  Deliver synchronously, bypassing the queue — the admin "send test email"
  path, where the operator wants the SMTP outcome (receipt or error) now
  instead of a retrying background job.

  `org_id:` sends through that site's relay, as `deliver_for_worker/2` would;
  a site relay that is set but unusable answers `{:error, {:site_relay, reason}}`,
  no outgoing mail server at all `{:error, :mailer_not_configured}`, and an
  adapter that crashed `{:error, {:mailer_crashed, what}}` (#1843).
  """
  @spec deliver_now(Swoosh.Email.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def deliver_now(%Swoosh.Email{} = email, opts \\ []) do
    case route(email, Keyword.get(opts, :org_id), []) do
      {:held, reason} -> {:error, {:site_relay, reason}}
      :not_configured -> {:error, :mailer_not_configured}
      {_relay, _email, result} -> result
    end
  end

  @doc """
  Whether mail for the site `org_id` (`nil` for account mail) has a relay
  that could take it, asked without sending (#2247).

  `false` only when the answer will not change by retrying: the site has no
  relay of its own and the deployment has no outgoing mail server, or the
  site's relay is set but its password can no longer be decrypted (it must
  be re-entered). Everything else is `true`, including a relay whose settings
  could not be read just now or whose host did not resolve: those are the
  transient failures `deliver_for_worker/2` holds and retries, and a caller
  that skips a step when mail is unavailable must not skip it for one.

  The same decisions `deliver_now/2` makes before it connects, so the two
  agree: see `no_relay?/1` for the failures it maps them to.
  """
  @spec relay_available?(Ash.UUID.t() | nil) :: boolean()
  def relay_available?(org_id) do
    case resolve_relay(org_id) do
      :operator -> not operator_unconfigured?([])
      {:site, _config, _from} -> true
      {:error, reason} -> not no_relay?({:site_relay, reason})
    end
  end

  defp resolve_relay(org_id) when is_binary(org_id), do: SiteRelay.resolve(org_id)
  defp resolve_relay(_account_mail), do: :operator

  @doc """
  Whether a `deliver_now/2` failure means there is no working relay at all,
  rather than one that failed this time (#2247): `:mailer_not_configured`, or
  a site relay whose password cannot be decrypted. A site relay that could not
  be read (`{:site_relay, :unavailable}`), a refused host, a refused
  connection or a 4xx are not: retrying may succeed.
  """
  @spec no_relay?(term()) :: boolean()
  def no_relay?(:mailer_not_configured), do: true
  def no_relay?({:site_relay, :credentials_unreadable}), do: true
  def no_relay?(_reason), do: false

  @doc """
  What a `deliver_now/2` failure was about, for a person rather than a log
  (#1779): the admin "send test email" panel maps this to a sentence and keeps
  the raw term (see `redact_failure/1`) for the log only.

    * `:recipient` — the receiving server refused that address;
    * `:relay` — the relay refused us (session, AUTH, sender, SPF/DKIM/DMARC);
    * `:message` — any other permanent refusal;
    * `:connection` — never reached an SMTP dialog (DNS, connect, dropped);
    * `:site_relay` — the site's own relay is set but unusable;
    * `:not_configured` — the deployment has no outgoing mail server;
    * `:crashed` — the mail adapter crashed (the log has what it was);
    * `:transient` — anything else temporary (a 4xx, greylisting).

  The same classification the mail worker acts on, so the panel and the queue
  cannot disagree about whose fault a failure is.
  """
  @spec failure_kind(term()) ::
          :recipient
          | :relay
          | :message
          | :connection
          | :site_relay
          | :not_configured
          | :crashed
          | :transient
  def failure_kind({:site_relay, _reason}), do: :site_relay
  def failure_kind(:mailer_not_configured), do: :not_configured
  def failure_kind({:mailer_crashed, _what}), do: :crashed

  def failure_kind(reason) do
    case failure_class(reason) do
      :transient -> if connection_class?(reason), do: :connection, else: :transient
      class -> class
    end
  end

  @doc """
  An error term as a log-safe string: inspected, with anything address-shaped
  scrubbed (a 5xx reject text often quotes the recipient).
  """
  @spec redact_failure(term()) :: String.t()
  def redact_failure(reason), do: redact_reason(reason)

  @doc """
  Retry delay for mail workers: `attempt` is 1-based; attempts past the table
  reuse its last entry.
  """
  @spec backoff_seconds(pos_integer()) :: pos_integer()
  def backoff_seconds(attempt) when is_integer(attempt) and attempt >= 1 do
    Enum.at(@backoff_seconds, attempt - 1, List.last(@backoff_seconds))
  end

  @doc """
  Per-attempt wall-clock ceiling for mail workers (`Oban.Worker.timeout/1`).

  gen_smtp bounds the TCP *connect* at 5s, but its per-command read timeout is
  a hardcoded 20 minutes with no config seam — so a relay that accepts the
  connection and then tarpits (greylist tarpitting, a wedged MX, a firewall
  dropping mid-stream) would hold a `:mail` queue slot for up to that long. A
  60s ceiling turns any such hang into a fast failed attempt that retries on
  `backoff_seconds/1`, so one bad relay can't starve the queue. Generous for a
  healthy dialog (connect + STARTTLS + DATA complete in well under a second).
  """
  @spec attempt_timeout() :: pos_integer()
  def attempt_timeout, do: :timer.seconds(60)

  @doc """
  Rebuild a `Swoosh.Email` from `serialize/2` output (Oban args, so keys are
  strings and address tuples became two-element lists). Raises when the job
  carries no readable message; `open_args/1` is the non-raising form.
  """
  @spec from_args(map()) :: Swoosh.Email.t()
  def from_args(args) do
    case open_args(args) do
      {:ok, email} -> email
      {:error, reason} -> raise ArgumentError, describe_open_error(reason)
    end
  end

  @doc """
  Rebuild a `Swoosh.Email` from a mail job's args (#1843).

  The subject and bodies travel **sealed** (`"sealed"`, encrypted with
  `KilnCMS.Keys.Vault`): a password reset, a magic link, an account or
  newsletter confirmation carries a sign-in link, and job args are written to
  `oban_jobs`, to every log line Oban's logger prints for the job, and to the
  `extra` of any Sentry event the job raises. Only the addresses and headers
  stay readable, for the delivery panel's recipient domain.

  Args queued by a release before 1.0 hold the subject and bodies in plain
  text, and still open.

    * `{:error, :body_unreadable}` — the seal no longer opens under any
      `secret_key_base` this deployment knows (rotated without
      `PREVIOUS_SECRET_KEY_BASE`);
    * `{:error, :body_unavailable}` — the job carries no message at all, as a
      finished job does once `forget_body/1` has run.
  """
  @spec open_args(map()) ::
          {:ok, Swoosh.Email.t()} | {:error, :body_unreadable | :body_unavailable}
  def open_args(%{"sealed" => sealed} = args) when is_binary(sealed) do
    with {:ok, ciphertext} <- Base.decode64(sealed),
         {:ok, json} <- Vault.decrypt(ciphertext),
         {:ok, %{"subject" => _} = content} <- Jason.decode(json) do
      {:ok, build_email(args, content)}
    else
      _unreadable -> {:error, :body_unreadable}
    end
  end

  # Queued before 1.0: the message in the clear.
  def open_args(%{"subject" => _subject} = args) do
    if is_binary(args["html_body"]) or is_binary(args["text_body"]),
      do: {:ok, build_email(args, args)},
      else: {:error, :body_unavailable}
  end

  def open_args(_args), do: {:error, :body_unavailable}

  @doc "A sentence for a job `open_args/1` refused — the cancel reason an admin reads."
  @spec describe_open_error(:body_unreadable | :body_unavailable) :: String.t()
  def describe_open_error(:body_unreadable),
    do:
      "message could not be opened: it was sealed under a SECRET_KEY_BASE this " <>
        "deployment no longer has (set PREVIOUS_SECRET_KEY_BASE)"

  def describe_open_error(:body_unavailable),
    do: "message no longer available: the job carries no subject or body"

  defp build_email(%{"from" => from, "to" => to} = args, content) do
    import Swoosh.Email

    new()
    |> from(address(from))
    |> to(address(to))
    |> subject(content["subject"])
    |> maybe(&reply_to/2, address(args["reply_to"]))
    |> maybe(&html_body/2, content["html_body"])
    |> maybe(&text_body/2, content["text_body"])
    |> headers(args["headers"] || %{})
  end

  # Every key a mail job's message has ever travelled under.
  @body_keys ~w(sealed html_body text_body)

  @doc """
  Drop the message from a finished mail job's args (#1843), so a delivered,
  cancelled or abandoned mail does not sit in `oban_jobs` until the Pruner
  deletes the row. The addresses stay, for the delivery panel.

  Best-effort: a failure is logged and swallowed, because the caller has
  already delivered the mail and a raise would make Oban send it again. A job
  that was never inserted (`id: nil`, as in `Oban.Testing.perform_job/3`) is
  left alone.
  """
  @spec forget_body(Oban.Job.t()) :: :ok
  def forget_body(%Oban.Job{id: nil}), do: :ok

  def forget_body(%Oban.Job{id: id}) do
    Ecto.Query.from(j in Oban.Job,
      where: j.id == ^id,
      update: [set: [args: fragment("? - ?::text[]", j.args, ^@body_keys)]]
    )
    |> KilnCMS.Repo.update_all([])

    :ok
  rescue
    error ->
      Logger.warning(
        "Could not drop the message from mail job #{id}: #{inspect(error.__struct__)}"
      )

      :ok
  end

  @finished_states ~w(completed cancelled discarded)

  # What a withheld or skipped account mail job loses: the recipient and the
  # whole message, the clear `subject` of a job queued before 1.0 included.
  @message_keys ["to", "subject" | @body_keys]

  @doc """
  Drop the recipient and the message from a mail job's args (#3035): an
  account mail job `KilnCMS.Mail.DeliveryWorker` decided not to send, because
  the account it was queued for no longer holds the address, or any mail job
  whose address was suppressed while it waited (#3446). Unlike
  `forget_body/1`, the address goes too, as erasure would have taken it.

  Best-effort, as `forget_body/1`; a job never inserted is left alone.
  """
  @spec forget_message(Oban.Job.t()) :: :ok
  def forget_message(%Oban.Job{id: nil}), do: :ok

  def forget_message(%Oban.Job{id: id}) do
    Ecto.Query.from(j in Oban.Job,
      where: j.id == ^id,
      update: [set: [args: fragment("? - ?::text[]", j.args, ^@message_keys)]]
    )
    |> KilnCMS.Repo.update_all([])

    :ok
  rescue
    error ->
      Logger.warning(
        "Could not drop the message from mail job #{id}: #{inspect(error.__struct__)}"
      )

      :ok
  end

  @doc """
  Withhold every account mail job not yet finished that is for the account
  `user_id`, or addressed to `address` (#3035) — a step of erasure
  (`KilnCMS.Accounts.Changes.AnonymizeUser`), run in its transaction.

  The job loses its recipient and its message, and gains
  `"withheld" => "erased"`: `KilnCMS.Mail.DeliveryWorker` completes such a
  job without sending anything, and the release before this one, which reads
  no `"withheld"`, finds no message and cancels it ("message no longer
  available"). Nothing is delivered either way.

  Two shapes are matched, in every state but the finished ones (`executing`
  and `suspended` included: Oban's ack never rewrites a job's args, so a
  running attempt that fails retries as withheld):

    * a job with a `"user_id"` key (queued by this release or later) whose
      `user_id` is the account's. Its address is not consulted: the worker
      checks it again when it runs, which is what catches a job queued with
      the old address after this has run;
    * a job with no `"user_id"` key (queued by an earlier release) addressed,
      case insensitively, to `address`. Those jobs say nothing of who they
      were for, so this also withholds mail to the address that was never
      the account's (an invitation, a newsletter confirmation to a row added
      by hand). It is needed for one release, until no job of that shape is
      left waiting.

  A job whose `"user_id"` is `null` is mail to an address with no account
  behind it (`enqueue!/2`), and is left alone.
  """
  @spec withhold_pending(String.t() | nil, String.t()) :: :ok
  def withhold_pending(address, user_id) when is_binary(user_id) do
    for_account = Ecto.Query.dynamic([j], fragment("?->>'user_id'", j.args) == ^user_id)

    match =
      if is_binary(address) do
        address = String.downcase(address)

        Ecto.Query.dynamic(
          [j],
          ^for_account or
            (not fragment("jsonb_exists(?, 'user_id')", j.args) and
               fragment("lower(?->'to'->>1)", j.args) == ^address)
        )
      else
        for_account
      end

    Ecto.Query.from(j in Oban.Job,
      where:
        j.queue == "mail" and j.worker == "KilnCMS.Mail.DeliveryWorker" and
          j.state not in ^@finished_states,
      where: ^match,
      update: [
        set: [
          args:
            fragment(
              "(? - ?::text[]) || jsonb_build_object('withheld', 'erased')",
              j.args,
              ^@message_keys
            )
        ]
      ]
    )
    |> KilnCMS.Repo.update_all([])

    :ok
  end

  @doc """
  Drop the recipient from every finished job on the `mail` queue addressed to
  `address`, or queued for the account `user_id` (#3019, #3035) — a step of
  erasure (`KilnCMS.Accounts.Changes.AnonymizeUser`).

  Account mail (`enqueue!/2`) keeps its recipient in a finished job's args,
  for the delivery panel, until the Pruner deletes the row; a workflow or task
  mail job queued before #3019 keeps it too. Both address shapes are matched,
  case insensitively: `["name", "address"]` and a bare address. Only the
  `"to"` key goes; the delivery panel lists such a failure as "unknown".

  A job still waiting to run is `withhold_pending/2`'s, for account mail;
  workflow and task mail check the recipient again when they run.
  """
  @spec forget_recipient(String.t() | nil, String.t() | nil) :: :ok
  def forget_recipient(address, user_id \\ nil)

  def forget_recipient(nil, nil), do: :ok

  def forget_recipient(address, user_id) do
    Ecto.Query.from(j in Oban.Job,
      where: j.queue == "mail" and j.state in ^@finished_states,
      where: ^recipient_match(address, user_id),
      update: [set: [args: fragment("? - 'to'", j.args)]]
    )
    |> KilnCMS.Repo.update_all([])

    :ok
  end

  defp recipient_match(address, user_id) do
    by_address =
      if is_binary(address) do
        address = String.downcase(address)

        Ecto.Query.dynamic(
          [j],
          fragment("lower(?->'to'->>1)", j.args) == ^address or
            fragment("lower(?->>'to')", j.args) == ^address
        )
      end

    by_account =
      if is_binary(user_id),
        do: Ecto.Query.dynamic([j], fragment("?->>'user_id'", j.args) == ^user_id)

    case {by_address, by_account} do
      {nil, by_account} -> by_account
      {by_address, nil} -> by_address
      {by_address, by_account} -> Ecto.Query.dynamic(^by_address or ^by_account)
    end
  end

  @doc """
  Delete `address` from the instance-wide suppression list and from the list
  of every site in `org_ids` (#3036) — a step of erasure
  (`KilnCMS.Accounts.Changes.AnonymizeUser`), run in its transaction.

  Every row is a hard bounce the pipeline recorded; none says "do not contact"
  on anyone's behalf. Once the account is erased its address is a tombstone,
  so nothing of the account's can be mailed, and keeping the rows would only
  keep the address. If the address is mailed again (typed in fresh, or a
  newsletter row added by hand), the relay that bounced it can bounce it once
  more, and that suppresses it again.

  Both lists match case insensitively (`ci_string`). The deletes run with no
  actor, through `:forget_erased`, which refuses any request that carries
  one; the query is not authorized as a read, which no actor-less caller
  passes, so the address bounds what goes: `:forget_erased` requires it and
  filters on it in the action, whatever the query passed to it says. Site lists are
  tenant-scoped, so they are visited one org at a time.

  A failure is logged with the list it happened in (never the address), then
  raised unchanged, so the erasure rolls back and can be run again. A failed
  statement aborts the Postgres transaction, so the sweep stops there.

  `nil` (an account with no address left) is a no-op.
  """
  @spec forget_suppressions(String.t() | nil, [Ash.UUID.t()]) :: :ok
  def forget_suppressions(address, org_ids \\ KilnCMS.Accounts.list_org_ids())

  def forget_suppressions(nil, _org_ids), do: :ok

  def forget_suppressions(address, org_ids) when is_binary(address) and is_list(org_ids) do
    forget_suppressions_in!(address, nil)
    Enum.each(org_ids, &forget_suppressions_in!(address, &1))
  end

  # `nil` is the instance-wide list; an org id, that site's.
  #
  # Logs a failure with the list it happened in, then re-raises it unchanged.
  # Inside a transaction Ash reports a failed bulk write by rolling back (a
  # throw, not an exception), and that has to keep travelling up to a caller
  # that ends the transaction; catching it here is only to say where it began.
  # The log names the kind of error and never its message, which can quote the
  # filter and so the address.
  defp forget_suppressions_in!(address, org_id) do
    require Ash.Query

    bulk_options = [
      authorize_query?: false,
      strategy: [:atomic, :atomic_batches, :stream],
      return_records?: false,
      return_errors?: true
    ]

    if org_id do
      KilnCMS.Mail.SiteSuppressedRecipient
      |> Ash.Query.filter(email == ^address)
      |> forget_erased_site_suppressions!(address, tenant: org_id, bulk_options: bulk_options)
    else
      KilnCMS.Mail.SuppressedRecipient
      |> Ash.Query.filter(email == ^address)
      |> forget_erased_suppressions!(address, bulk_options: bulk_options)
    end

    :ok
  catch
    kind, reason ->
      Logger.error(
        "mail forget_suppressions failed for #{suppression_list(org_id)}: " <>
          ErrorSummary.describe(kind, reason)
      )

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp suppression_list(nil), do: "the instance list"
  defp suppression_list(org_id), do: "org #{org_id}"

  @doc false
  # The keys `forget_body/1` drops, shared with `KilnCMS.Mail.Scrub`.
  @spec body_keys() :: [String.t()]
  def body_keys, do: @body_keys

  @doc false
  # The keys `forget_message/1` drops: the recipient, the subject and the
  # message. Shared with `KilnCMS.SentryFilter` (#3668).
  @spec message_keys() :: [String.t()]
  def message_keys, do: @message_keys

  @doc """
  Stamp a `Message-ID` header on `email` unless it already has one.

  Receivers score messages without a Message-ID as spam, and gen_smtp
  otherwise auto-fills one from the local (container) hostname, which won't
  match the From domain. Pass `token` to make the ID stable across retries
  that rebuild the same email (e.g. a worker keying on its Oban job id);
  omit it for a fresh random ID.
  """
  @spec ensure_message_id(Swoosh.Email.t(), String.t() | nil) :: Swoosh.Email.t()
  def ensure_message_id(%Swoosh.Email{headers: headers} = email, token \\ nil) do
    if Map.has_key?(headers, "Message-ID") do
      email
    else
      Swoosh.Email.header(email, "Message-ID", message_id(email, token))
    end
  end

  defp serialize(email, recipient) do
    # Stamp the Message-ID here (at enqueue time) so Oban retries of the same
    # job re-send the same message rather than a "new" one; each recipient's
    # job is a distinct message and gets its own ID.
    email = ensure_message_id(email)

    %{
      "from" => address_args(email.from),
      "to" => address_args(recipient),
      "reply_to" => address_args(email.reply_to),
      "headers" => email.headers,
      # Sealed (#1843; see `open_args/1`). Leaving `"subject"` out of the
      # clear also makes a release before 1.0 refuse the job (its `from_args/1`
      # matches on it) and retry, rather than send an empty message, while a
      # rolling deploy runs both.
      "sealed" =>
        seal(%{
          "subject" => email.subject,
          "html_body" => email.html_body,
          "text_body" => email.text_body
        })
    }
  end

  defp seal(content), do: content |> Jason.encode!() |> Vault.encrypt() |> Base.encode64()

  defp message_id(email, token) do
    id = token || Ecto.UUID.generate()
    "<#{id}@#{message_domain(email)}>"
  end

  # Prefer the From domain (the domain a DKIM signature and SPF align to);
  # fall back to the configured sending domain, then a last-resort literal so
  # a from-less email still gets a syntactically valid ID instead of crashing.
  defp message_domain(%Swoosh.Email{from: {_name, address}}) when is_binary(address),
    do: domain_of(address)

  defp message_domain(_email), do: sending_domain() || "localhost"

  @doc """
  Whether `address` passes the recipient check `enqueue!/2` applies: exactly one
  "@" with non-empty local and domain parts, and no space in the domain. Guards
  against a malformed recipient becoming the SMTP relay in DirectMX (where the
  whole string would be MX-looked-up and retried for hours as a "transient" DNS
  failure). Public so a form can refuse an address `enqueue!/2` would raise on.
  """
  @spec valid_address?(term()) :: boolean()
  def valid_address?(address) when is_binary(address) do
    case String.split(address, "@") do
      [local, domain] -> local != "" and domain != "" and not String.contains?(domain, " ")
      _ -> false
    end
  end

  def valid_address?(_address), do: false

  # Scrub anything address-shaped from an inspected error term so recipient
  # PII in 5xx reject texts doesn't leak into telemetry, logs, or the stored
  # Oban cancel reason. Keeps the structure/SMTP status useful for debugging.
  # An adapter that posts to a mail service's API answers with the HTTP
  # client's error, which can quote the header that holds the API key.
  defp redact_reason(reason),
    do: reason |> KilnCMS.FetchError.strip_client() |> inspect() |> redact_addresses()

  defp redact_addresses(text),
    do: String.replace(text, ~r/[\w.!#$%&'*+\/=?^`{|}~-]+@[\w.-]+/, "[address redacted]")

  defp maybe_put_org(args, nil), do: args
  defp maybe_put_org(args, org_id), do: Map.put(args, "org_id", org_id)

  defp address_args(nil), do: nil
  defp address_args({name, address}), do: [name, address]

  defp address(nil), do: nil
  defp address([name, address]), do: {name, address}

  defp maybe(email, _fun, nil), do: email
  defp maybe(email, fun, value), do: fun.(email, value)

  defp headers(email, headers) do
    Enum.reduce(headers, email, fn {name, value}, acc ->
      Swoosh.Email.header(acc, name, value)
    end)
  end

  defp recipient_domains(email) do
    email.to
    |> Enum.map(fn {_name, address} -> domain_of(address) end)
    |> Enum.uniq()
  end

  # enqueue!/1 splits one job per recipient, so a delivery targets a single
  # domain; join defensively in case a caller delivered a multi-recipient email.
  defp recipient_domain(email), do: email |> recipient_domains() |> Enum.join(", ")

  # gen_smtp reports hard rejects as a `:permanent_failure` marker nested at
  # varying depths depending on where in the dialog the 5xx arrived, so walk
  # the term rather than enumerate shapes. Opening the session — banner, EHLO,
  # STARTTLS, AUTH, all before any address is sent — fails as
  # `{:no_more_hosts, {:permanent_failure, host, why}}`; the mail transaction
  # (MAIL FROM, RCPT TO, DATA) as `{:send, {:permanent_failure, host, why}}`.
  # `why` is the reply text, or an atom for a failed AUTH (`:auth_failed`) and
  # a TLS stack that isn't running (`:ssl_not_started`).
  @session_markers ~w(no_more_hosts auth_failed ssl_not_started)a

  # What a delivery failure is about, which decides what the worker does:
  #
  #   * `:recipient` — the receiving server refused this address: a 5xx to the
  #     mail transaction whose enhanced status names a dead mailbox or domain.
  #     Cancel and suppress.
  #   * `:relay` — the relay refused our side: the session (banner, EHLO,
  #     STARTTLS, AUTH) or the sender (MAIL FROM, SPF/DKIM/DMARC). Retry and
  #     alert; the recipient is fine.
  #   * `:message` — any other 5xx: content policy, size, a bare `550` with no
  #     enhanced status to say whose fault it is. Retrying won't change the
  #     answer, so cancel — but don't suppress on a guess.
  #   * `:transient` — no permanent marker at all (4xx, network). Retry.
  #
  # Anything unrecognised falls to the side that doesn't suppress: a missed
  # suppression costs one more doomed send later, a wrong one costs a person
  # all their mail.
  defp failure_class(reason) do
    cond do
      not has_marker?(reason, [:permanent_failure]) -> :transient
      has_marker?(reason, @session_markers) -> :relay
      true -> reply_class(permanent_reply(reason))
    end
  end

  # The reply text of a permanent failure, wherever gen_smtp nested it.
  defp permanent_reply({:permanent_failure, _host, reply}) when is_binary(reply), do: reply
  defp permanent_reply({:permanent_failure, reply}) when is_binary(reply), do: reply

  defp permanent_reply(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> permanent_reply()

  defp permanent_reply(term) when is_list(term), do: Enum.find_value(term, &permanent_reply/1)
  defp permanent_reply(_term), do: nil

  # A transaction reject can't say which command it answered, so read the
  # RFC 3463 enhanced status code, which RFC 2034 puts straight after the reply
  # code ("550 5.1.1 ..." or, multiline, "550-5.1.1 ...").
  @enhanced_status ~r/\A5\d\d[ -]5\.(\d{1,3})\.(\d{1,3})(?![\d.])/

  # The address is dead: bad mailbox (5.1.1), bad or null-MX domain (5.1.2,
  # 5.1.10), unusable syntax (5.1.3), moved (5.1.6), disabled (5.2.1). Not
  # 5.2.2 (mailbox full) — that one clears on its own.
  @recipient_statuses [{1, 1}, {1, 2}, {1, 3}, {1, 6}, {1, 10}, {2, 1}]

  # Our side: a bad sender address (5.1.7, 5.1.8), AUTH trouble (5.7.8
  # credentials invalid, 5.7.9 mechanism too weak, 5.7.11 encryption required,
  # 5.7.13 account disabled, 5.7.14 trust required), and SPF/DKIM/DMARC failing
  # the sender (5.7.20–5.7.26, RFC 7372).
  @relay_statuses [{1, 7}, {1, 8}, {7, 8}, {7, 9}, {7, 11}, {7, 13}, {7, 14}] ++
                    for(detail <- 20..26, do: {7, detail})

  # 530 authentication required, 535 credentials invalid, 538 encryption
  # required for AUTH (RFC 4954) — for relays that send no enhanced status —
  # and the reply texts relays use to refuse a sender or an unauthenticated
  # relay attempt at MAIL FROM / RCPT TO.
  @relay_reply ~r/\A53[058][ -]|\bsender\b|\brelay(ing)? (access )?(denied|not permitted)/i

  defp reply_class(reply) when is_binary(reply) do
    status = enhanced_status(reply)

    cond do
      status in @recipient_statuses -> :recipient
      status in @relay_statuses or Regex.match?(@relay_reply, reply) -> :relay
      true -> :message
    end
  end

  defp reply_class(_no_reply_text), do: :message

  defp enhanced_status(reply) do
    case Regex.run(@enhanced_status, reply, capture: :all_but_first) do
      [subject, detail] -> {String.to_integer(subject), String.to_integer(detail)}
      nil -> nil
    end
  end

  # A transient failure is "connection-class" when delivery never reached an
  # SMTP dialog — DNS resolution, TCP connect, or the connection dropping —
  # rather than an SMTP-level 4xx (greylisting, which gen_smtp marks
  # `:temporary_failure`). gen_smtp nests `:network_failure` and the underlying
  # posix atom at varying depths (`{:retries_exceeded, {:network_failure, host,
  # {:error, :nxdomain}}}`, `{:network_failure, {:error, :econnrefused}}`, ...),
  # so walk the term. Keyed on `:network_failure` (present for every socket/DNS
  # error, absent from a `:temporary_failure` greylist) plus the posix atoms as
  # defence in depth.
  @connection_class_markers ~w(
    network_failure
    nxdomain econnrefused econnreset ehostunreach enetunreach etimedout ehostdown
  )a

  defp connection_class?(reason), do: has_marker?(reason, @connection_class_markers)

  # Whether any of `markers` appears anywhere in a (nested) gen_smtp error term.
  defp has_marker?(marker, markers) when is_atom(marker), do: marker in markers

  defp has_marker?(term, markers) when is_tuple(term),
    do: term |> Tuple.to_list() |> has_marker?(markers)

  defp has_marker?(term, markers) when is_list(term),
    do: Enum.any?(term, &has_marker?(&1, markers))

  defp has_marker?(_term, _markers), do: false

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor the mail pipeline runs as (#1659): the settings singleton's read
  and first-use insert, and both suppression lists' lookups and writes.

  A `KilnCMS.SystemActor`, admitted by action name on `Mail.Settings` (`read`,
  `init`), `Mail.SuppressedRecipient` and `Mail.SiteSuppressedRecipient`
  (`read`, `suppress`); see `docs/policy-matrix.md`, "The system actor". It
  may not edit the settings (the DKIM key, the server IP) nor clear a
  suppression.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:mail)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process, so a test can take the grant away and prove that a suppression
  # lookup fails CLOSED (the recipient is not mailed) and that a settings read
  # raises rather than reading as "no DKIM key". Process-local, and nothing on
  # a request path calls it; code that could call it could equally pass any
  # actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end
end
