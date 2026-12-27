defmodule KilnCMS.Security.AlertMail do
  @moduledoc """
  The words of a security alert (#2245): the email, and the one-line
  `headline/1` the bell row carries as its excerpt.

  Built from the alert's payload (the same map its webhooks carry,
  `KilnCMS.Security.Changes.DeliverAlert`), so the three channels cannot say
  different things. What that map leaves out, this leaves out: no email
  address, no user agent, no endpoint URL, and the client address only as the
  site's settings allow (`KilnCMS.Security.Alerts.display_ip/2`).

  Sent through the **instance** relay (`KilnCMS.Mail.enqueue!/2` without an
  `org_id`): a site's own relay is a setting a site admin can change, and an
  alert about that site must not depend on it — a changed relay is itself an
  alert (`mail_relay_changed`).

  A shortened security log retention (`security_log_retention_lowered`, and
  the platform admins' `site_security_log_retention_lowered`) names the site
  and both windows, and links to that site's security log.

  ## English, decided

  The email is English, like the other account mail
  (`SendRegistrationPending`, `KilnCMS.Accounts.ApiKeyReuse`), whatever
  locale the console that raised it was in (#2642). An account stores no
  preferred language, one admin may hold several sites in different
  locales, and the worker has no request. The labels it shares with the bell
  (`KilnCMS.Security.AlertText`) are gettext'd, so they are rendered under
  `Gettext.with_locale(KilnCMSWeb.Gettext, "en", ...)`; the prose only the
  email has (subject, body, footer) is plain English, not gettext, so the
  catalogs carry no es/fr text no reader would see.
  """
  import Swoosh.Email

  alias KilnCMS.Mail
  alias KilnCMS.Security.AlertText

  @doc """
  One line saying what happened: the bell's English excerpt, and the email's
  first paragraph. `KilnCMS.Security.AlertText.headline/1`, in English.
  """
  @spec headline(map()) :: String.t()
  def headline(data), do: english(fn -> AlertText.headline(AlertText.details(data)) end)

  defp label(kind), do: english(fn -> AlertText.kind_label(kind) end)

  # A notice names the kinds turned off as their checkboxes do (#3495).
  defp setting_label(kind), do: english(fn -> AlertText.setting_label(kind) end)

  # The labels are gettext'd for the bell (#2642); the email pins English.
  # A per-user locale needs more than this call: the subject, body and footer
  # prose below is plain English, not gettext (ADR 0029).
  defp english(fun), do: Gettext.with_locale(KilnCMSWeb.Gettext, "en", fun)

  @doc "The email's subject."
  @spec subject(map()) :: String.t()
  # A platform notice (#2811) is about the installation, not one site.
  def subject(%{
        phase: "notice",
        channel: "platform_notice",
        change: "all_sessions_revoked_everywhere"
      }),
      do: "Everyone was signed out on every site"

  def subject(%{
        phase: "notice",
        channel: "platform_notice",
        change: "second_factor_reset_from_server"
      }),
      do: "A two-step sign-in was reset on the server"

  # A site's security log retention shortened: the same subject for the
  # site's admins and, naming the site, for the platform admins.
  def subject(%{phase: "notice", change: change, site_name: site})
      when change in ["security_log_retention_lowered", "site_security_log_retention_lowered"],
      do: "The security log on #{site} now keeps events for less time"

  def subject(%{phase: "notice", channel: "platform_notice"}),
    do: "Platform security alerts were changed"

  def subject(%{phase: "notice", site_name: site}), do: "Security alerts on #{site} were changed"
  def subject(%{phase: "summary", site_name: site}), do: "Security alert summary for #{site}"
  def subject(%{site_name: site, kind: kind}), do: "Security alert on #{site}: #{label(kind)}"

  @doc """
  Queue the alert's email to `recipient` on the instance relay. Raises when
  it cannot be queued: the delivery runs in a transaction that is then
  retried, rather than stamped as sent.

  `mutable?` says whether the recipient could turn the email off (a site
  alert; not a platform alert or a notice), which the footer says.
  """
  @spec deliver!(map(), map(), boolean()) :: term()
  def deliver!(recipient, data, mutable?) do
    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to_string(recipient.email))
    |> subject(subject(data))
    |> html_body(body(data, mutable?))
    |> Mail.enqueue!(user_id: recipient.id)
  end

  defp link_text(%{phase: "notice", change: change})
       when change in ["all_sessions_revoked_everywhere", "second_factor_reset_from_server"],
       do: "Open the instance security log"

  defp link_text(%{phase: "notice", change: change})
       when change in ["security_log_retention_lowered", "site_security_log_retention_lowered"],
       do: "Open the security log"

  defp link_text(%{phase: "notice"}), do: "Open the security alerts settings"
  # Raised from the instance log, and linked to it (`DeliverAlert`).
  defp link_text(%{kind: "sign_in_velocity"}), do: "Open the instance security log"
  defp link_text(_data), do: "Open the security log"

  defp body(data, mutable?) do
    """
    <p>#{escape(headline(data))}</p>
    #{details(data)}
    <p><a href="#{escape(data.console_url)}">#{link_text(data)}</a></p>
    <p>#{footer(data, mutable?)}</p>
    """
  end

  defp details(%{phase: "notice", change: "all_sessions_revoked_everywhere"} = data) do
    case data[:count] do
      1 -> "<p>Signed out 1 session on every site.</p>"
      count when is_integer(count) -> "<p>Signed out #{count} sessions on every site.</p>"
      _unknown -> "<p>Every session on every site was signed out.</p>"
    end
  end

  # The account by address: the mail goes to platform admins only, who see
  # every account. Said as no one in particular when it is gone.
  defp details(%{phase: "notice", change: "second_factor_reset_from_server"} = data) do
    whose =
      case data[:account] do
        account when is_binary(account) -> "the account #{escape(account)}"
        _gone -> "an account"
      end

    "<p>Whoever runs the server reset the two-step sign-in of #{whose} with the release " <>
      "command KilnCMS.Release.reset_second_factor: its authenticator app, recovery codes " <>
      "and passkeys were removed and every session was signed out. If no one you know " <>
      "did this, someone has a shell on the server.</p>"
  end

  defp details(%{phase: "notice", change: change} = data)
       when change in ["security_log_retention_lowered", "site_security_log_retention_lowered"] do
    "<p>Security events on #{escape(data.site_name)} are now kept " <>
      "#{retention(data[:days])}; before, #{retention(data[:previous_days])}. Events older " <>
      "than that are deleted when the log is next pruned. If no one you know did this, read " <>
      "the security log now, while it still holds what happened.</p>"
  end

  defp details(%{phase: "notice"} = data) do
    kinds = Enum.map_join(List.wrap(data[:kinds]), ", ", &setting_label/1)

    if kinds == "",
      do: "<p>Fewer people may hear about security events on this site from now on.</p>",
      else: "<p>Turned off: #{escape(kinds)}.</p>"
  end

  # More than one means the settings were saved again since the first (#4017):
  # say the new ones don't work either, which a bare count would not.
  defp details(%{phase: "summary", kind: "form_check_unusable"} = data) do
    "<p>Between #{escape(data.window.started_at)} and #{escape(data.window.ends_at)} (UTC), " <>
      "this site's human-verification settings were saved again after the first alert and " <>
      "still couldn't be used. Unless they have been fixed since, entries to its forms that " <>
      "ask for the check are still being held in Spam. Open Human verification " <>
      "(/editor/human-verification) to check them; the security log says why each time " <>
      "(Human-verification settings can't be used).</p>"
  end

  defp details(%{phase: "summary"} = data) do
    "<p>#{data.count} in the window from #{escape(data.window.started_at)} " <>
      "to #{escape(data.window.ends_at)} (UTC). The first was alerted on its own.</p>"
  end

  # The failed sign-in signal's crossing, when it also put browser sign-ins
  # behind the check installation-wide (`SignInVelocityAlert`).
  defp details(%{kind: "sign_in_velocity", installation_challenge: true} = data) do
    "<p>At #{escape(data.occurred_at)} (UTC).</p>" <>
      "<p>Until failed sign-ins stay below the thresholds for a whole counting window, " <>
      "sign-ins in the browser are asked to prove they're human, except from a " <>
      "browser that signed in to that account before. Set " <>
      "KILN_SIGN_IN_INSTANCE_CHALLENGE=false to keep the alert without the check.</p>"
  end

  # A form's first wrong-host hold (#2503) names the fix, in the words of the
  # form's Entries tab.
  defp details(%{kind: "form_held_wrong_host"} = data) do
    form =
      case get_in(data, [:event, :metadata, "form_slug"]) do
        slug when is_binary(slug) -> "the form #{escape(slug)}"
        _gone -> "a form"
      end

    "<p>At #{escape(data.occurred_at)} (UTC), an entry to #{form} was held in Spam because " <>
      "its human-verification check was completed on a hostname the form doesn't accept. " <>
      "If a headless site sends this form, ask whoever runs the server to add its hostname " <>
      "to CHALLENGE_HOSTNAMES; if it doesn't, someone may be posting to the form from a site " <>
      "of their own. Held entries are deleted with the rest of Spam, so review them on the " <>
      "form's Entries tab before then. This alert is sent once per form; another form's " <>
      "first hold in the same 15 minutes is only counted in the summary, and the security " <>
      "log lists every form (Form entry held: verified on another host).</p>"
  end

  # A site's own human-verification settings that can't be used (#4017): what
  # is wrong, what it does to entries, and where to fix it.
  defp details(%{kind: "form_check_unusable"} = data) do
    metadata = get_in(data, [:event, :metadata]) || %{}

    form =
      case metadata["form_slug"] do
        slug when is_binary(slug) -> "the form #{escape(slug)}"
        _gone -> "a form"
      end

    "<p>At #{escape(data.occurred_at)} (UTC), a submission to #{form} couldn't be checked: " <>
      "#{unusable_reason(metadata["reason"])}</p>" <>
      "<p>Until this is fixed, every form on this site that asks for a human-verification " <>
      "check holds its entries in Spam, even when the visitor completed the check, and refuses " <>
      "submissions with a file. Held entries are deleted with the rest of Spam, so review them " <>
      "on each form's Entries tab before then. You are " <>
      "told again only if the settings are changed and saved and still can't be used (within " <>
      "the same 15 minutes, as a summary), or once the security log has deleted its event.</p>"
  end

  defp details(data) do
    "<p>At #{escape(data.occurred_at)} (UTC).</p>"
  end

  defp unusable_reason("secret_unreadable"),
    do:
      "the saved secret key can't be read, for example because the server's SECRET_KEY_BASE " <>
        "changed. Enter the secret key again under Human verification " <>
        "(/editor/human-verification)."

  defp unusable_reason("secret_refused"),
    do:
      "the provider refuses the saved secret key. Copy the secret key from your account with " <>
        "the provider and enter it again under Human verification (/editor/human-verification)."

  defp unusable_reason("provider_gone"),
    do:
      "the provider this site chose is no longer available here. Choose another one and enter " <>
        "its keys, or remove the site's keys to use the server's own, under Human verification " <>
        "(/editor/human-verification); or ask whoever runs the server to bring the provider " <>
        "back. Until then a form that requires a file is closed."

  defp unusable_reason(_newer),
    do:
      "the site's own human-verification settings can't be used. Open Human verification " <>
        "(/editor/human-verification) to see why."

  defp footer(%{channel: "platform"}, _mutable?),
    do: "You get this because you are a platform administrator. Platform alerts cannot be muted."

  defp footer(%{channel: "platform_notice"}, _mutable?),
    do:
      "You get this because you are a platform administrator. Notices like this cannot be muted."

  defp footer(%{phase: "notice", site_name: site}, _mutable?),
    do: "You get this because you administer #{escape(site)}. Notices like this cannot be muted."

  defp footer(%{site_name: site}, true),
    do:
      "You get this because you administer #{escape(site)}. You can turn these emails off " <>
        "under Your settings, Email notifications."

  defp footer(%{site_name: site}, _mutable?),
    do: "You get this because you administer #{escape(site)}."

  defp retention(0), do: "forever"
  defp retention(1), do: "for 1 day"
  defp retention(days) when is_integer(days), do: "for #{days} days"
  defp retention(_unknown), do: "for an unknown time"

  defp escape(text),
    do: text |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
