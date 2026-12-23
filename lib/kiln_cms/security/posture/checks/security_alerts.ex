defmodule KilnCMS.Security.Posture.Checks.SecurityAlerts do
  @moduledoc """
  `core.security_alerts_reach_someone` (#2640): whether the site's security
  alerts (`KilnCMS.Security.Alerts`, #2245) reach anyone — by bell, by email,
  or by a webhook subscribed to them.

  It reads what delivery reads (`KilnCMS.Security.Changes.DeliverAlert`): the
  site's alert settings, its recipients (`Alerts.site_recipients/1`: the
  member admins, or the platform admins when the site has none, OC-1 on
  #2245), who of them has not muted the email, and the active webhook
  endpoints subscribed to an alert kind the site has on.

  A webhook-only kind (`Alerts.webhook_only_kinds/0`: `registration_pending`)
  has no bell row or email of its own: its admins hear of it through the
  registration notice (`KilnCMS.Notifications.Registrations`), which goes to
  the site's admins by a **standing** tier (a standing platform admin, or a
  member whose standing role there is admin) whatever `notify_admins` says. A
  temporary admin never gets it, and it has no fallback beyond those
  standing admins: unlike the bell and email, a site with no standing admin
  (member or platform) leaves it to webhooks. So such a kind reaches someone when an endpoint
  subscribes to it, or when that notice has a recipient
  (`Registrations.recipients/1`, the roster delivery reads); the bell and
  email facts say nothing about it.

    * **warn** when alerts are turned off for the whole deployment
      (`config :kiln_cms, KilnCMS.Security.Alerts, enabled: false`), when the
      site turned every kind off, or when no kind it has on would reach
      anyone: bell and email off (or no admins at all, not even platform
      admins), no subscribed endpoint, and no registration notice recipient
      for a webhook-only kind. Also when some kind the site has on reaches
      nobody: with no bell or email, a kind no endpoint subscribes to, or a
      webhook-only kind with neither an endpoint nor a notice recipient. An
      endpoint for one kind does not carry the others.
    * **pass**, saying how, when they go only by webhook (every kind the site
      has on has an endpoint subscribed to it), only to the platform
      admins (the site has no admins of its own), or only by bell (every
      recipient muted the email: the bell still rings). A site whose only
      kinds on are webhook-only passes as reaching its administrators when
      the registration notice has a recipient, and as going only by webhook
      otherwise.
    * **unknown** when the settings or the endpoints cannot be read: an
      unreadable row is not the site's choice, and a refused endpoint read is
      not "no endpoints".

  The facts are counts and flags only. Who the recipients are is never in
  them, and a platform admin's identity never reaches a site's report.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  require Ash.Query

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.Notifications.Registrations
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Security.Posture
  alias KilnCMS.Webhooks

  @impl Kiln.Security.Check
  def id, do: "core.security_alerts_reach_someone"

  @impl Kiln.Security.Check
  def title, do: gettext("Security alerts reach someone")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "Security alerts tell someone about lockouts, new administrators, removed second factors and sign-in changes. An alert that reaches nobody tells nobody."
      )

  @impl Kiln.Security.Check
  def scope, do: :site

  @impl Kiln.Security.Check
  def timeout, do: 3000

  @impl Kiln.Security.Check
  def run(%{org_id: org_id}) do
    opts = [docs_url: Posture.docs_url("security-alerts")]

    if Alerts.enabled?() do
      with {:ok, settings} <- Alerts.read_settings(org_id),
           kinds = Enum.filter(Alerts.site_kinds(), &Alerts.enabled?(settings, &1)),
           {:ok, endpoints} <- subscribed_endpoints(org_id, kinds) do
        report(org_id, settings, kinds, endpoints, opts)
      else
        :error ->
          unknown(gettext("The site's security alert settings could not be read."), opts)

        {:error, :endpoints} ->
          unknown(gettext("The site's webhook endpoints could not be read."), opts)
      end
    else
      warn(
        gettext("Security alerts are turned off for this whole deployment."),
        Keyword.put(opts, :facts, %{deployment_enabled: false})
      )
    end
  end

  defp report(org_id, settings, kinds, endpoints, opts) do
    facts = facts(org_id, settings, kinds, endpoints)
    opts = Keyword.put(opts, :facts, facts)

    case verdict(facts) do
      {status, summary, nil} -> result(status, summary, opts)
      {status, summary, fix} -> result(status, summary, Keyword.put(opts, :fix_path, fix))
    end
  end

  # Counts and flags only: who the recipients are never leaves this function.
  defp facts(org_id, settings, kinds, {endpoints, uncovered}) do
    member_admins = length(Scoping.site_member_admins(org_id))
    recipients = if settings.notify_admins, do: Alerts.site_recipients(org_id), else: []
    webhook_only = Enum.filter(kinds, &(&1 in Alerts.webhook_only_kinds()))
    unwebhooked = Enum.filter(webhook_only, &(&1 in uncovered))

    notice_recipients =
      if webhook_only == [], do: 0, else: length(Registrations.recipients(org_id))

    %{
      deployment_enabled: true,
      enabled_kinds: length(kinds),
      webhook_only_kinds: length(webhook_only),
      notify_admins: settings.notify_admins,
      member_admins: member_admins,
      fallback: member_admins == 0 and recipients != [],
      bell_recipients: length(recipients),
      email_recipients:
        Enum.count(recipients, &(&1.notify_on_security_alert and &1.email != nil)),
      subscribed_endpoints: endpoints,
      # The kinds bell or email would carry that no endpoint subscribes to.
      uncovered_kinds: Enum.count(uncovered, &(&1 not in webhook_only)),
      registration_notice_recipients: notice_recipients,
      # The webhook-only kinds that reach nobody: no endpoint, no notice recipient.
      unheard_webhook_only_kinds: if(notice_recipients == 0, do: length(unwebhooked), else: 0)
    }
  end

  # How many of the kinds the site has on reach nobody.
  defp unheard(facts) do
    bell_unheard = if facts.bell_recipients == 0, do: facts.uncovered_kinds, else: 0
    bell_unheard + facts.unheard_webhook_only_kinds
  end

  # Where an unheard kind is fixed: the alert settings when it is the site's
  # own `notify_admins` that silences bell and email, the team otherwise (no
  # admins, or no standing admin for the registration notice).
  defp unheard_fix(%{notify_admins: false, bell_recipients: 0, uncovered_kinds: n}) when n > 0,
    do: "/editor/security-alerts"

  defp unheard_fix(_facts), do: "/editor/team"

  # The table in the moduledoc, top to bottom: `{status, summary, fix_path}`.
  defp verdict(%{enabled_kinds: 0}),
    do:
      {:warn, gettext("Every security alert is turned off on this site."),
       "/editor/security-alerts"}

  defp verdict(facts) do
    case unheard(facts) do
      0 -> reached_verdict(facts)
      all when all == facts.enabled_kinds -> unheard_verdict(:all, facts)
      _some -> unheard_verdict(:some, facts)
    end
  end

  defp unheard_verdict(:all, facts),
    do: {:warn, gettext("Security alerts on this site reach nobody."), unheard_fix(facts)}

  defp unheard_verdict(:some, facts),
    do:
      {:warn,
       gettext(
         "Some security alerts on this site reach nobody: no webhook carries them, and no administrator gets them."
       ), unheard_fix(facts)}

  # Every kind on reaches someone. Only webhook-only kinds on: bell and email
  # carry none of them, so they say nothing about how.
  defp reached_verdict(%{webhook_only_kinds: n, enabled_kinds: n} = facts) do
    if facts.registration_notice_recipients > 0,
      do: reached_verdict(:administrators),
      else: reached_verdict(%{bell_recipients: 0})
  end

  defp reached_verdict(%{bell_recipients: 0}),
    do:
      {:pass, gettext("Security alerts on this site go out only by webhook."),
       "/editor/security-alerts"}

  defp reached_verdict(%{fallback: true}),
    do:
      {:pass,
       gettext(
         "Security alerts on this site go to the platform admins: this site has no admins of its own."
       ), "/editor/team"}

  defp reached_verdict(%{email_recipients: 0}),
    do:
      {:pass,
       gettext(
         "Security alerts on this site reach its administrators by bell only: each of them muted the email."
       ), "/editor/settings"}

  defp reached_verdict(_facts_or_administrators),
    do: {:pass, gettext("Security alerts on this site reach its administrators."), nil}

  defp result(:warn, summary, opts), do: warn(summary, opts)
  defp result(:pass, summary, opts), do: pass(summary, opts)

  # `{endpoints, uncovered}`: how many active endpoints of the site would carry
  # an alert of a kind it has on, and which of those kinds no endpoint
  # carries. Read as the webhook pipeline's own actor, as delivery reads them,
  # with `authorize_with: :error`: a refused read is an error, not "none".
  defp subscribed_endpoints(_org_id, []), do: {:ok, {0, []}}

  defp subscribed_endpoints(org_id, kinds) do
    events = MapSet.new(kinds, &"security.#{&1}")

    case CMS.list_webhook_endpoints(
           actor: Webhooks.system(),
           authorize_with: :error,
           tenant: org_id,
           query: Ash.Query.filter(CMS.WebhookEndpoint, active == true)
         ) do
      {:ok, endpoints} ->
        # Per endpoint, the alert events it would carry.
        carried =
          Enum.map(endpoints, fn endpoint ->
            endpoint.events
            |> List.wrap()
            |> Enum.filter(
              &(MapSet.member?(events, &1) and CMS.WebhookEndpoint.receives?(endpoint, &1, false))
            )
            |> MapSet.new()
          end)

        covered = Enum.reduce(carried, MapSet.new(), &MapSet.union/2)
        subscribed = Enum.count(carried, &(MapSet.size(&1) > 0))

        {:ok, {subscribed, Enum.reject(kinds, &MapSet.member?(covered, "security.#{&1}"))}}

      {:error, _reason} ->
        {:error, :endpoints}
    end
  end
end
