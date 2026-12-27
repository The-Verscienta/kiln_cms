defmodule KilnCMS.Accounts.User.Senders.SendStillShown do
  @moduledoc """
  Tells a site admin that a page still showed a document after it was withdrawn
  (`KilnCMS.Readback.StillShownNotice`, #3980).

  Sent with the in-app notice, once per check, and muted by the admin's
  `notify_on_webhook_failure`. In the past tense, with the time of the look: a
  mail cannot be taken back when the page changes.

  Names the endpoint by its masked URL only (ADR 0028) and links to the
  document's governance page on the site's own host, where every look is. The
  document's title is left out: what was withdrawn may be the title itself, and
  a mail is kept outside the site.

  Queued for the admin's account (`user_id:`), so `KilnCMS.Mail.DeliveryWorker`
  checks when it sends that the account is still mailable: not erased, and
  not held after a database restore (`KilnCMS.Accounts.mail_recipient/1`).

  Queued in the transaction that writes the notice. A mail that cannot be made
  (an address no mail can go to) is logged and the notice stands; a database
  error raises, and the job that tells the admins runs again.
  """
  require Logger

  import Swoosh.Email

  alias KilnCMS.Mail
  alias KilnCMS.Notifications.Link
  alias KilnCMSWeb.Plugs.ConsoleHost

  @spec deliver(KilnCMS.Accounts.User.t(), KilnCMS.Accounts.Organization.t(), %{
          required(:document_type) => String.t(),
          required(:document_id) => String.t(),
          required(:endpoint) => String.t(),
          required(:looked_at) => DateTime.t()
        }) :: :ok
  def deliver(admin, org, notice) do
    site = KilnCMS.Branding.for_org(org).site_name

    link =
      Link.editor_url(%{
        event: KilnCMS.Readback.StillShownNotice.event(),
        content_type: notice.document_type,
        content_id: notice.document_id,
        org: org
      })

    settings = ConsoleHost.org_url("/editor/settings#settings-email-notifications", org)

    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to_string(admin.email))
    |> subject("A withdrawn page was still shown on #{site}")
    |> html_body(body(notice, escape(site), link, settings))
    |> enqueue(org, admin)
  end

  defp enqueue(email, org, admin) do
    Mail.enqueue!(email, org_id: org.id, user_id: admin.id)
  rescue
    # Raised before any statement, so the transaction is whole. No message: it
    # can carry the address.
    ArgumentError ->
      Logger.warning("Could not make the still-shown mail for account #{admin.id}")
      :ok
  end

  defp body(notice, site, link, settings) do
    """
    <p>An item of the type <code>#{escape(notice.document_type)}</code> was withdrawn on #{site}.
    When Kiln last looked, on #{Calendar.strftime(notice.looked_at, "%Y-%m-%d %H:%M")} UTC, the
    page fed by the webhook to <code>#{escape(notice.endpoint)}</code> still showed it.</p>
    <p>That was the last look of this check. If the page has changed since, Kiln
    has not seen it: open the page to be sure.</p>
    <p><a href="#{link}">Open the governance page</a> to see which item
    it is, the page's address and what each look found.</p>
    <p>You get this because you administer #{site}. You can
    <a href="#{settings}">turn these emails off</a> under Your settings, Email
    notifications.</p>
    """
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
