defmodule KilnCMSWeb.SystemLive do
  @moduledoc """
  System info (`/editor/system`, admin-only) — which Kiln this instance is
  running, and whether a newer release exists upstream.

  ## Why this page reports instead of acting

  A deployment runs from an immutable image built off a pinned Kiln checkout
  (`projects/README.md`), so there is no source tree here to rewrite and no way
  to restart into a different one. An "update" button would be a lie on the
  deploy path this project actually uses.

  It would also be a bad idea on any path: applying an update means running
  migrations against the live database, and an admin panel that can rewrite
  application code and migrate production on one click is a serious escalation
  surface for anyone who takes over an admin session.

  So the page reports the gap and hands over the exact command. Applying it is
  `mix kiln.update`, run by someone with repository access.

  The check runs via `start_async` so a slow or blocked network never delays
  the render — the version panel is useful on its own.

  ## The plugins panel

  Same contract, same reason. A plugin is compile-time OTP code activated by a
  config line (D18, `docs/plugin-extensibility.md`), so what is installed is
  fixed for the life of the image: there is nothing to install from a browser,
  and an "install" button would be the same lie an "update" button would be.
  The panel reports `Kiln.Plugins.manifests/0` and names the commands. Each
  row also spells out what the plugin adds — its blocks, field types, pages
  and content types, in the labels it already shows editors — because a
  `summary/0` is optional and a row of counts alone doesn't say what a
  plugin does. It
  completes the answer this page exists to give — the version stamp says which
  Kiln is running, and this says what was built into it.

  Each row carries the plugin's health (#2244, `Kiln.Plugins.Health`): whether
  the package changed on Hex since this build, a security notice, a retired
  or long-unreleased package, an SDK this Kiln does not bundle. The page reads
  the cached answer and, on a cold cache, waits via `start_async` for the
  node's one plugin check (#2565: started here, or already running for
  Security posture or another admin's page), so it never waits on hex.pm
  itself. A check that could not finish reads as unknown, never OK. "Check plugins now" re-checks platform admin in its handler for
  the same reason `flush-cache` does: it makes outbound requests on the
  server's behalf.

  ## Security notices for the core

  The Updates card also says whether a security notice kilncms.dev publishes
  covers the running Kiln (#2522, `Kiln.SecurityNotices.Core`) or the plugin
  SDK it bundles (#2626, `Kiln.SecurityNotices.Sdk`), in the words
  of the `core.security_notices` posture check. It is read through
  `Kiln.SecurityNotices`, the fetch and cache the plugin health check shares,
  so the two make one request between them, and only while update checks are
  on. "Check now" asks again past the cache (at most once a minute), and
  re-checks platform admin for the same reason.
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  require Logger

  alias Kiln.Plugins
  alias Kiln.Plugins.Health
  alias Kiln.Plugins.Health.PluginStatus
  alias Kiln.Plugins.Health.Report
  alias Kiln.SecurityNotices
  alias Kiln.SecurityNotices.Core
  alias Kiln.SecurityNotices.Sdk
  alias Kiln.Updates
  alias Kiln.Version, as: Build
  alias KilnCMS.HTMLSanitizer
  alias KilnCMS.Security.Posture
  alias KilnCMS.Security.Posture.Checks.CoreSecurityNotices
  alias KilnCMS.Security.Posture.Checks.PluginHealth
  alias KilnCMSWeb.Tenant

  # #3140: the same health, as JSON, for a monitor (platform administrators'
  # keys only; `KilnCMSWeb.PluginHealthController`).
  @plugin_health_api_docs_url "https://github.com/The-Verscienta/kiln_cms/blob/main/docs/api.md#plugin-health-monitoring"

  @impl true
  def mount(_params, _session, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:ok,
       socket
       |> assign(:page_title, gettext("System"))
       |> assign(:build, Build.current())
       |> assign_tenancy_notices()
       |> assign_embed_overreach()
       |> assign(:plugins, Plugins.manifests())
       |> assign(:image_backends?, Kiln.ImageBackend.Registry.installed() != [])
       |> assign(:plugin_badges_docs_url, Posture.docs_url("check-your-installed-plugins"))
       |> assign(:core_notices_docs_url, Posture.docs_url("security-notices-for-kiln"))
       |> assign(:plugin_health_api_docs_url, @plugin_health_api_docs_url)
       |> assign(:update, :loading)
       |> assign(:flushed, nil)
       |> check_for_updates()
       |> assign_core_notices()
       |> assign_plugin_health()
       # None of these three is an Ash action a policy could refuse (ADR 0093):
       # the outbound checks and the cache flush are refused here while the
       # console shares an origin. The page's reads stay.
       |> KilnCMSWeb.ConsoleOriginComponents.gate_events(
         ~w(check-now check-plugins-now flush-cache)
       )}
    else
      # Not redundant: the `:live_admin_required` hook admits any ADMIN of this
      # site, and this page needs a PLATFORM admin (#419), so it refuses the rest
      # itself, to the same access-denied page (#2143).
      {:ok,
       socket
       |> push_navigate(to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  # Three standing tenancy notices, each the same predicate boot and the second
  # org's create ask — one count for all three. The gap is a node that has not
  # yet noticed a second org (#660, #1654); the other two are settings a
  # multi-org deployment should not keep (#1662, #1661).
  defp assign_tenancy_notices(socket) do
    count = Tenant.org_count()

    socket
    |> assign(:strict_host_gap, Tenant.gap?(count))
    |> assign(:strict_host_false_ignored, Tenant.false_ignored?(count))
    |> assign(:console_shares_origin, Tenant.console_shares_origin?(count))
  end

  # Stored form / site-wide embed allowlists the operator's ceiling is cutting
  # down (#1618) — counts only, never an origin or an org. `nil` when there is
  # nothing to show, including when the database could not answer.
  defp assign_embed_overreach(socket) do
    overreach =
      case KilnCMS.Forms.EmbedCeiling.stored_overreach() do
        %{forms: forms, sites: sites} = counts when forms + sites > 0 -> counts
        _none_or_unknown -> nil
      end

    socket
    |> assign(:embed_overreach, overreach)
    |> assign(:embed_lock_setting, KilnCMS.Forms.EmbedCeiling.setting())
    |> assign(:embed_ceiling_closed?, KilnCMS.Forms.EmbedCeiling.ceiling() == [])
  end

  defp check_for_updates(socket, opts \\ []) do
    if Updates.enabled?() do
      socket
      |> assign(:update, :loading)
      |> start_async(:update_check, fn -> Updates.check(opts) end)
    else
      assign(socket, :update, {:error, :disabled})
    end
  end

  # Only while update checks are on: `KILN_UPDATE_CHECK=false` asks nothing,
  # and the card already says checks are off. The cached answer when there is
  # one (a feed that is off always has one); otherwise it is fetched in the
  # background, like the update check.
  defp assign_core_notices(socket) do
    cond do
      not Updates.enabled?() -> assign(socket, :core_notices, :off)
      answer = SecurityNotices.cached() -> assign(socket, :core_notices, place(answer))
      true -> check_core_notices(socket, [])
    end
  end

  # Run directly in `start_async`, like the plugin check below:
  # `Kiln.SecurityNotices.fetch/1` runs its request in one task whose body
  # rescues and catches everything (a crash is stored as an answer), and
  # shuts that task down itself on a timeout, so no linked process can send
  # this one an exit signal. Anything raised here still arrives as
  # `{:exit, _}`.
  defp check_core_notices(socket, opts) do
    socket
    |> assign(:core_notices, :loading)
    |> start_async(:core_notices, fn -> place(SecurityNotices.fetch(opts)) end)
  end

  defp place({:ok, notices}),
    do:
      {:placed, Core.status(notices, Build.version()), Sdk.status(notices, Health.sdk_version())}

  defp place(other), do: other

  # The cached answer when there is one (a disabled check and a deployment
  # with nothing to check always have one); otherwise the check runs in the
  # background so a slow hex.pm never delays the page.
  defp assign_plugin_health(socket) do
    case Health.cached() do
      nil -> check_plugins(socket, [])
      %Report{} = report -> assign(socket, :plugin_health, report)
    end
  end

  # Run directly in `start_async`: `Health.check/1` does no fetching in this
  # process. It waits on the node's warmer through a monitor, never a link,
  # so neither a crash there nor this page going away reaches the other; and
  # it bounds its own wait, answering unknown past it. Anything raised here
  # still arrives as `{:exit, _}`.
  defp check_plugins(socket, opts) do
    socket
    |> assign(:plugin_health, :loading)
    |> start_async(:plugin_health, fn -> Health.check(opts) end)
  end

  @impl true
  def handle_async(:plugin_health, {:ok, %Report{} = report}, socket) do
    {:noreply, assign(socket, :plugin_health, report)}
  end

  # A crashed check must not read as a clean one: every row shows unknown.
  def handle_async(:plugin_health, {:exit, reason}, socket) do
    Logger.warning("Plugin health check crashed: #{KilnCMS.FetchError.describe(reason)}")
    {:noreply, assign(socket, :plugin_health, :failed)}
  end

  def handle_async(:core_notices, {:ok, answer}, socket) do
    {:noreply, assign(socket, :core_notices, answer)}
  end

  # Unknown, never "no notice": the same line as a feed that did not answer.
  def handle_async(:core_notices, {:exit, reason}, socket) do
    Logger.warning("Security notices check crashed: #{KilnCMS.FetchError.describe(reason)}")
    {:noreply, assign(socket, :core_notices, {:error, :crashed})}
  end

  def handle_async(:update_check, {:ok, result}, socket) do
    {:noreply, assign(socket, :update, result)}
  end

  # A crashed check must not take the page down — it degrades to the same
  # "couldn't reach upstream" state as a network failure.
  def handle_async(:update_check, {:exit, reason}, socket) do
    {:noreply, assign(socket, :update, {:error, reason})}
  end

  # Re-checked here, not just in `mount/3`, for the reason `check-plugins-now`
  # gives below: it asks GitHub (or kilncms.dev) and the notices feed on the
  # server's behalf, and takes no actor that a policy could refuse.
  @impl true
  def handle_event("check-now", _params, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:noreply, socket |> recheck_updates() |> recheck_core_notices()}
    else
      {:noreply, put_flash(socket, :error, gettext("You need admin access to do that."))}
    end
  end

  # Re-checked here, not just in `mount/3`, for the reason `flush-cache` gives
  # below: this handler makes outbound requests to hex.pm and the notices feed
  # on the server's behalf, and takes no actor that a policy could refuse. A
  # platform admin whose temporary grant expired after mount is refused too
  # (`platform_admin?/1` re-reads the grant's expiry). While a check is in
  # flight a second press is a no-op, as for "Check now"; `Kiln.Plugins.Health`
  # also floors forced checks at one round a minute. A press while the node
  # already has a round in flight (Security posture's, another admin's) joins
  # that round instead of asking again; if that round was not forced, the
  # notices it reads are the cached ones, not asked again past the cache.
  def handle_event("check-plugins-now", _params, socket) do
    cond do
      not KilnCMSWeb.LiveUserAuth.platform_admin?(socket) ->
        {:noreply, put_flash(socket, :error, gettext("You need admin access to do that."))}

      socket.assigns.plugin_health == :loading or not Health.enabled?() ->
        {:noreply, socket}

      true ->
        {:noreply, check_plugins(socket, force: true)}
    end
  end

  # Re-checked here, not just in `mount/3` (#483). Every other destructive handler
  # in this console funnels into an Ash action carrying the actor, so a mount-guard
  # mistake is still caught by policy — `flush_delivery/0` takes no actor and
  # checks nothing, which would make the mount guard the only line of defence.
  # That guard currently holds only because `mount/3` uses `push_navigate`, which
  # kills the channel; rendering a "no access" panel instead — an ordinary
  # refactor — would leave this reachable by anyone past the router gate. And the
  # router gate is a PER-ORG tier, while this is a global-admin action.
  #
  # The record of who flushed is a structured log line: there is no generic
  # audit-log resource, and the governance trail is content-scoped — a cache
  # flush is not a content event. The actor's id only, never their email: erasure
  # nulls `actor_id` on the audited tables to keep the what without the who
  # (`docs/data-flows.md`), and a plaintext address in log storage would outlive
  # that by design.
  @impl true
  def handle_event("flush-cache", _params, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      actor = socket.assigns[:current_user]
      dropped = KilnCMS.Cache.flush_delivery()

      Logger.warning(
        "Delivery cache flushed by user #{actor && actor.id}: " <>
          "#{dropped.published} published, #{dropped.artifacts} artifacts."
      )

      {:noreply,
       socket
       |> assign(:flushed, dropped)
       |> put_flash(:info, gettext("Delivery cache flushed."))}
    else
      {:noreply, put_flash(socket, :error, gettext("You need admin access to do that."))}
    end
  end

  # The button's `disabled` attribute is client-side only, and start_async
  # does not cancel an in-flight task — without these guards a scripted client
  # could stack unbounded concurrent requests, and a late-finishing orphan
  # would still write the cache after its result was discarded for display.
  # Each check has its own guard, so one still in flight does not stop the
  # other. `Kiln.Updates` and `Kiln.SecurityNotices` also floor forced checks
  # at one per minute.
  defp recheck_updates(socket) do
    if socket.assigns.update == :loading,
      do: socket,
      else: check_for_updates(socket, force: true)
  end

  defp recheck_core_notices(socket) do
    if socket.assigns.core_notices in [:loading, :off] or not Updates.enabled?(),
      do: socket,
      else: check_core_notices(socket, force: true)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:system}
    >
      <div class="space-y-8">
        <KilnCMSWeb.ConsoleOriginComponents.notice
          :if={@origin_refusal}
          id="console-origin-notice"
        />
        <div>
          <Layouts.console_crumb
            current_user={@current_user}
            current_org={@current_org}
            active={:system}
          />
          <h1 class="mt-1 text-2xl font-semibold">{gettext("System")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext("Which version of Kiln this site is running, and how to update it.")}
          </p>
        </div>

        <section
          :if={@strict_host_false_ignored}
          id="strict-host-false-ignored"
          class="card card-pad max-w-2xl border border-error/40 bg-error/10"
        >
          <h2 class="text-lg font-semibold text-error-ink">
            {gettext("TENANT_STRICT_HOST=false is being ignored")}
          </h2>

          <p class="mt-2 text-sm text-error-ink">
            {gettext(
              "This deployment has more than one organization, and Kiln no longer honours TENANT_STRICT_HOST=false there. A request whose Host header matches no organization is refused, not served the default organization's site — a bare hostname or IP address included."
            )}
          </p>

          <p class="mt-2 text-sm text-error-ink">
            {gettext(
              "Give every host that should reach a site to an organization, as a subdomain or a custom domain (the default organization can have one too), or redirect it to one at your proxy. The main host, the console host, the health checks and the payment webhook are never refused. Then remove TENANT_STRICT_HOST=false and restart."
            )}
          </p>
        </section>

        <section
          :if={@strict_host_gap}
          id="strict-host-gap"
          class="card card-pad max-w-2xl border border-warning/40 bg-warning/10"
        >
          <h2 class="text-lg font-semibold text-warning-ink">
            {gettext("Host matching is off, and this deployment has more than one organization")}
          </h2>

          <p class="mt-2 text-sm text-warning-ink">
            {gettext(
              "A request whose Host header matches no organization is served the default organization's content, branding and analytics — including a bare hostname, an IP address, or a Host a caller made up. With one organization that is the same site either way. With more than one it is another tenant's."
            )}
          </p>

          <p class="mt-2 text-sm text-warning-ink">
            {gettext(
              "Host matching turns on by itself once a second organization exists, but this server has not noticed the new organization yet. It will within 30 seconds, or on restart."
            )}
          </p>
        </section>

        <section
          :if={@console_shares_origin}
          id="console-shares-origin"
          class="card card-pad max-w-2xl border border-warning/40 bg-warning/10"
        >
          <h2 class="text-lg font-semibold text-warning-ink">
            {gettext("The console shares an origin with every organization's site")}
          </h2>

          <p class="mt-2 text-sm text-warning-ink">
            {gettext(
              "KILN_CONSOLE_HOST is unset, so the editor console answers on each organization's own host. Code an organization's admin adds to their site's head or footer runs on the same origin as the console, and can act as any editor who opens that site while signed in — a platform admin included."
            )}
          </p>

          <p class="mt-2 text-sm text-warning-ink">
            {gettext(
              "Set KILN_CONSOLE_HOST to a host no organization controls, such as console under your main host, point it and every subdomain of it at Kiln in DNS and TLS, and restart. Each organization's console then gets its own host, its slug followed by the console host. Otherwise, grant organization admin only to people you would trust with the console."
            )}
          </p>
        </section>

        <section
          :if={@embed_overreach}
          id="embed-overreach"
          class="card card-pad max-w-2xl border border-warning/40 bg-warning/10"
        >
          <h2 class="text-lg font-semibold text-warning-ink">
            {gettext("Some sites can no longer embed forms")}
          </h2>

          <p class="mt-2 text-sm text-warning-ink">
            {gettext(
              "%{forms} form allowlist(s) and %{sites} site-wide embed default(s) name sites outside EMBED_ORIGINS, which caps which sites may frame forms on this deployment. Those sites are dropped from what is served, so an iframe of the form on them is blank. The saved lists are unchanged.",
              forms: @embed_overreach.forms,
              sites: @embed_overreach.sites
            )}
          </p>

          <p :if={@embed_ceiling_closed?} class="mt-2 text-sm text-warning-ink">
            {gettext(
              "EMBED_ORIGINS is unset, so the cap is same-origin only: no other site may frame any form on this deployment."
            )}
          </p>

          <p :if={@embed_lock_setting == :auto} class="mt-2 text-sm text-warning-ink">
            {gettext(
              "EMBED_ORIGINS_LOCKED is unset, which turns the cap on once a second organization exists. Add the sites to EMBED_ORIGINS, or set EMBED_ORIGINS_LOCKED=false to let each site's own list stand, then restart."
            )}
          </p>

          <p :if={@embed_lock_setting == true} class="mt-2 text-sm text-warning-ink">
            {gettext(
              "EMBED_ORIGINS_LOCKED=true is set. Add the sites to EMBED_ORIGINS, or remove them from those lists, to make this go away."
            )}
          </p>
        </section>

        <section class="card card-pad max-w-2xl">
          <h2 class="text-lg font-semibold">{gettext("This instance")}</h2>

          <dl class="mt-4 grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 text-sm">
            <dt class="text-base-content/70">{gettext("Kiln version")}</dt>
            <dd class="font-mono">{@build.version}</dd>

            <dt class="text-base-content/70">{gettext("Build")}</dt>
            <dd class="font-mono">
              {if @build.git_sha, do: String.slice(@build.git_sha, 0, 7), else: gettext("unknown")}
            </dd>

            <dt class="text-base-content/70">{gettext("Built")}</dt>
            <dd>
              {if @build.built_at,
                do: Calendar.strftime(@build.built_at, "%Y-%m-%d %H:%M UTC"),
                else: gettext("unknown")}
            </dd>
          </dl>

          <p :if={is_nil(@build.git_sha)} class="mt-4 text-xs text-base-content/70">
            {gettext(
              "No build stamp. Pass --build-arg GIT_SHA and --build-arg BUILD_DATE when building the image to record exactly which commit is deployed."
            )}
          </p>
        </section>

        <section id="plugins" class="card card-pad max-w-2xl">
          <div class="flex items-start justify-between gap-4">
            <h2 class="text-lg font-semibold">{gettext("Plugins")}</h2>
            <button
              :if={plugin_checks_offered?(@plugin_health)}
              id="check-plugins-now"
              type="button"
              phx-click="check-plugins-now"
              class="btn btn-sm btn-ghost"
              disabled={@plugin_health == :loading or @origin_refusal != nil}
            >
              {gettext("Check plugins now")}
            </button>
          </div>

          <p class="mt-2 text-sm text-base-content/70">
            {gettext(
              "Plugins are compiled into the image this instance runs, so this list changes only with the next build. Installing one means adding its directory under projects/ and a config line to your project, then rebuilding and redeploying."
            )}
          </p>

          <p :if={@plugins != []} id="plugin-health-state" class="mt-2 text-xs text-base-content/70">
            {health_state_text(@plugin_health)}
          </p>

          <ul :if={@plugins != []} class="mt-4 divide-y divide-base-content/10">
            <.plugin_row
              :for={plugin <- @plugins}
              plugin={plugin}
              status={plugin_status(@plugin_health, plugin.module)}
              report_state={report_state(@plugin_health)}
            />
          </ul>

          <p :if={@plugins == []} class="mt-4 text-sm text-base-content/70">
            {gettext("No plugins are installed on this instance.")}
          </p>

          <.link
            :if={@image_backends?}
            id="image-backend-link"
            navigate={~p"/editor/system/image-backend"}
            class="mt-4 inline-flex items-center gap-1 text-sm hover:underline"
          >
            {gettext("Image backend status")}
            <.icon name="hero-arrow-right" class="size-3.5" />
          </.link>

          <p class="mt-4 text-xs text-base-content/70">
            {gettext(
              "The same list is available on the server as %{list}, and %{doctor} verifies an install.",
              list: "mix kiln.plugins.list",
              doctor: "mix kiln.plugins.doctor"
            )}
          </p>

          <p id="plugin-health-help" class="mt-1 text-xs text-base-content/70">
            <a
              id="plugin-badges-guide"
              href={@plugin_badges_docs_url}
              target="_blank"
              rel="noopener noreferrer"
              class="font-medium text-primary-ink hover:underline"
            >
              {gettext("What these badges mean")}
            </a>
          </p>

          <p id="plugin-health-api" class="mt-1 text-xs text-base-content/70">
            {gettext(
              "Monitoring? Platform administrators' API keys can read the same health as JSON at %{endpoint}.",
              endpoint: "GET /api/security/plugin-health"
            )}
            <a
              href={@plugin_health_api_docs_url}
              target="_blank"
              rel="noopener noreferrer"
              class="font-medium text-primary-ink hover:underline"
            >
              {gettext("How to set up a monitor")}
            </a>
          </p>
        </section>

        <section class="card card-pad max-w-2xl">
          <div class="flex items-start justify-between gap-4">
            <h2 class="text-lg font-semibold">{gettext("Updates")}</h2>
            <button
              :if={Updates.enabled?()}
              type="button"
              phx-click="check-now"
              class="btn btn-sm btn-ghost"
              disabled={@update == :loading or @origin_refusal != nil}
            >
              {gettext("Check now")}
            </button>
          </div>

          <div class="mt-4">
            <.update_status update={@update} />
          </div>

          <div
            :if={@core_notices != :off}
            id="core-security-notices"
            class="mt-4 border-t border-base-content/10 pt-4"
          >
            <h3 class="text-sm font-medium">{gettext("Security notices")}</h3>
            <.core_notices_status answer={@core_notices} />
            <p class="mt-1 text-xs text-base-content/70">
              <a
                id="core-security-notices-guide"
                href={@core_notices_docs_url}
                target="_blank"
                rel="noopener noreferrer"
                class="font-medium text-primary-ink hover:underline"
              >
                {gettext("How notices are matched")}
              </a>
            </p>
          </div>
        </section>

        <section class="card card-pad max-w-2xl">
          <h2 class="text-lg font-semibold">{gettext("Delivery cache")}</h2>

          <p class="mt-2 text-sm text-base-content/70">
            {gettext(
              "Published content and fired artifacts are cached in memory and invalidated automatically when you edit. Flush them by hand when something changed that Kiln cannot see — a config change, a template deploy, or an external source feeding a custom block."
            )}
          </p>

          <p class="mt-2 text-xs text-base-content/70">
            {gettext(
              "Every request re-reads the database until the cache warms again, so on a busy site this is a deliberate load spike. This clears the cache for every organization on this deployment, not just the one you are viewing. On a multi-node deployment it reaches every node; the count shown is from the node that served you."
            )}
          </p>

          <div class="mt-4 flex flex-wrap items-center gap-3">
            <button
              type="button"
              phx-click="flush-cache"
              data-confirm={
                gettext(
                  "Flush the delivery cache for every organization on every node? Reads will hit the database until it warms again."
                )
              }
              data-confirm-action={gettext("Flush delivery cache")}
              disabled={@origin_refusal != nil}
              class="btn btn-sm btn-default disabled:opacity-40"
            >
              {gettext("Flush delivery cache")}
            </button>

            <span :if={@flushed} class="text-xs text-base-content/70">
              {ngettext(
                "Dropped %{count} published entry and %{artifacts} artifact entries.",
                "Dropped %{count} published entries and %{artifacts} artifact entries.",
                @flushed.published,
                count: @flushed.published,
                artifacts: @flushed.artifacts
              )}
            </span>
          </div>
        </section>
      </div>
    </Layouts.console>
    """
  end

  attr :plugin, :map, required: true
  attr :status, :any, required: true, doc: "a PluginStatus, :loading or :unknown"

  attr :report_state, :atom,
    default: nil,
    doc: "the report's `state` (`:disabled` when checks are off), or nil while none is held"

  @doc false
  # Public so a test can render a manifest no configured plugin produces (an
  # unread one, #3846): the suite's plugins are compile-time config.
  def plugin_row(assigns) do
    assigns =
      assigns
      |> assign(:badge, plugin_badge(assigns.status, assigns.report_state))
      |> assign(:reasons, health_reasons(assigns.status))
      |> assign(:notices, health_notices(assigns.status))
      |> assign(:mismatch, health_mismatch(assigns.status))
      |> assign(:contributions, contributions(assigns.plugin))
      |> assign(:features, features(assigns.plugin))
      # A plugin's `homepage/0` is compile-time code, as trusted as core — but
      # it is still an href, and this project keeps one policy for those.
      |> assign(:homepage, HTMLSanitizer.safe_href(assigns.plugin.homepage))

    ~H"""
    <li class="py-3 first:pt-0 last:pb-0">
      <div class="flex flex-wrap items-baseline gap-x-2">
        <span class="font-mono text-sm">{@plugin.name}</span>
        <span :if={@plugin.version} class="font-mono text-xs text-base-content/70">
          v{@plugin.version}
        </span>
        <span class="text-xs text-base-content/70">{inspect(@plugin.module)}</span>
        <span :if={@badge} class="plugin-health self-center" data-health={elem(@badge, 2)}>
          <.badge variant={elem(@badge, 0)}>{elem(@badge, 1)}</.badge>
        </span>
      </div>

      <p
        :if={unread(@plugin, :unread)}
        class="plugin-unread mt-1 flex items-baseline gap-1.5 text-sm"
        data-unread={unread(@plugin, :unread)}
      >
        <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0 text-warning-ink" />
        <span>
          <span class="font-medium">{gettext("Couldn't be read")}</span>
          — {unread_text(unread(@plugin, :unread))} {gettext("What it adds is not listed.")}
        </span>
      </p>

      <p
        :if={!unread(@plugin, :unread) && unread(@plugin, :security_checks_unread)}
        class="plugin-checks-unread mt-1 flex items-baseline gap-1.5 text-sm"
        data-unread={unread(@plugin, :security_checks_unread)}
      >
        <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0 text-warning-ink" />
        <span>
          <span class="font-medium">{gettext("Security checks: couldn't be read")}</span>
          — {unread_text(unread(@plugin, :security_checks_unread))}
        </span>
      </p>

      <ul :if={@reasons != []} class="plugin-health-reasons mt-1 space-y-0.5 text-sm">
        <li :for={reason <- @reasons} class="flex items-baseline gap-1.5">
          <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0 text-warning-ink" />
          <span>{reason}</span>
        </li>
      </ul>

      <p :if={@mismatch} class="mt-1 text-xs text-base-content/70">
        {gettext("Locked %{locked}, Hex has %{registry}.",
          locked: @mismatch.locked,
          registry: @mismatch.registry
        )}
      </p>

      <p :if={@notices != []} class="mt-1 flex flex-wrap gap-x-3 text-xs">
        <.link
          :for={{id, href} <- @notices}
          href={href}
          target="_blank"
          rel="noopener noreferrer"
          class="text-base-content/70 hover:underline"
        >
          {gettext("Advisory %{id}", id: id)}
        </.link>
      </p>

      <p
        :if={match?(%PluginStatus{latest_version: v} when is_binary(v), @status)}
        class="mt-1 text-xs text-base-content/70"
      >
        {gettext("Latest on Hex: %{version}", version: @status.latest_version)}
      </p>

      <p :if={@plugin.summary} class="mt-1 text-sm text-base-content/70">{@plugin.summary}</p>

      <p
        :if={is_nil(@plugin.summary) && !unread(@plugin, :unread)}
        class="mt-1 text-sm italic text-base-content/70"
      >
        {gettext(
          "This plugin doesn't describe itself. Its author can add a one-line %{callback} — the list below says what it adds in the meantime.",
          callback: "summary/0"
        )}
      </p>

      <.link
        :if={@homepage}
        href={@homepage}
        target="_blank"
        rel="noopener noreferrer"
        class="mt-1 inline-block text-xs text-base-content/70 hover:underline"
      >
        {gettext("Documentation")}
      </.link>

      <dl :if={@contributions != []} class="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-xs">
        <div :for={{label, count} <- @contributions} class="flex items-baseline gap-1">
          <dt class="text-base-content/70">{label}</dt>
          <dd class="font-mono">{count}</dd>
        </div>
      </dl>

      <details :if={@features != []} class="group mt-2">
        <summary class="cursor-pointer list-none text-xs text-base-content/70 hover:text-base-content">
          <.icon
            name="hero-chevron-right"
            class="size-3 transition-transform group-open:rotate-90"
          />
          {gettext("What it adds")}
        </summary>

        <div class="mt-2 space-y-3 border-l border-base-content/10 pl-3">
          <section :for={{kind, items} <- @features}>
            <h3 class="text-xs font-medium text-base-content/70">{kind}</h3>
            <ul class="mt-1 space-y-1">
              <li :for={{title, detail} <- items} class="text-sm">
                <span>{title}</span>
                <span :if={detail} class="text-base-content/70"> — {detail}</span>
              </li>
            </ul>
          </section>
        </div>
      </details>

      <p
        :if={@contributions == [] && !unread(@plugin, :unread)}
        class="mt-2 text-xs text-base-content/70"
      >
        {gettext("Catalog metadata only — contributes nothing to this instance.")}
      </p>
    </li>
    """
  end

  # The button is offered only when pressing it could ask something: checks
  # on, and some plugin from Hex, git or a path.
  defp plugin_checks_offered?(:loading), do: Health.enabled?()
  defp plugin_checks_offered?(:failed), do: Health.enabled?()
  defp plugin_checks_offered?(%Report{state: state}), do: state in [:fresh, :partial]

  defp health_state_text(:loading), do: gettext("Checking plugins...")

  defp health_state_text(:failed),
    do:
      gettext("Hex or the notices feed could not be reached; these results are unknown, not OK.")

  defp health_state_text(%Report{state: :disabled}), do: gettext("Plugin checks are off.")

  defp health_state_text(%Report{state: :nothing_to_check}),
    do: gettext("No dependency plugins to check.")

  # The shared round left nothing cached before this page stopped waiting
  # (`Health.check/1`'s unknown report, the only `:partial` with no
  # `checked_at`): nothing was kept, and a reload asks again (#3185).
  defp health_state_text(%Report{state: :partial, checked_at: nil}),
    do: gettext("The plugin check didn't finish in time. Reload to try again.")

  # With the notices feed off, only Hex can have failed to answer.
  defp health_state_text(%Report{state: :partial, notices: :disabled}),
    do:
      gettext("Hex could not be reached; these results are unknown, not OK.") <>
        " " <> notices_off_text()

  defp health_state_text(%Report{state: :partial}),
    do:
      gettext("Hex or the notices feed could not be reached; these results are unknown, not OK.")

  defp health_state_text(%Report{state: :fresh, checked_at: at, notices: notices}) do
    checked =
      gettext("Checked %{time}.", time: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC"))

    if notices == :disabled, do: checked <> " " <> notices_off_text(), else: checked
  end

  # A check that ran with the notices feed off (#2567): say so, and name the
  # variable that turns it on. A fork or mirror whose KILN_UPDATE_FEED_URL is
  # its own site gets no default feed, and nothing else on the page says why.
  # Not for `:disabled` or `:nothing_to_check`: those reports carry
  # `notices: :disabled` because no check ran at all, whatever the feed is.
  defp notices_off_text do
    gettext("The security notices feed is turned off; only Hex's own advisories were checked.") <>
      " " <>
      gettext(
        "Set %{variable} to check plugins against a notices feed; a fork or mirror of the update feed has none by default.",
        variable: "KILN_SECURITY_NOTICES_URL"
      )
  end

  defp report_state(%Report{state: state}), do: state
  defp report_state(_loading_or_failed), do: nil

  # A row's status: its PluginStatus, `:loading` while the check runs, or
  # `:unknown` when it crashed or the report has no entry for the module.
  defp plugin_status(:loading, _module), do: :loading
  defp plugin_status(:failed, _module), do: :unknown

  defp plugin_status(%Report{plugins: plugins}, module),
    do: Enum.find(plugins, :unknown, &(&1.plugin == module))

  # `{variant, label, key}` — the key is a stable hook for tests and styling.
  #
  # With checks off (`report_state` `:disabled`) only the local SDK check ran,
  # so a plugin it found nothing wrong with was not checked, rather than
  # unknown or unverifiable (#2567). Display only: its `overall`, and the
  # plugin health API, are unchanged. A problem the SDK check found keeps its
  # badge, and a plugin built from this project keeps its own.
  @doc false
  # Public so a test can reach the rows the suite's compiled plugins cannot
  # produce (an SDK problem with checks off).
  def plugin_badge(:loading, _report_state), do: nil
  def plugin_badge(:unknown, _report_state), do: {"outline", gettext("Unknown"), "unknown"}

  def plugin_badge(%PluginStatus{overall: overall}, :disabled)
      when overall not in [:fail, :warn, :not_applicable],
      do: {"neutral", gettext("Not checked"), "not_checked"}

  def plugin_badge(%PluginStatus{overall: :not_applicable}, _report_state),
    do: {"neutral", gettext("Built from this project"), "not_applicable"}

  def plugin_badge(%PluginStatus{overall: :ok}, _report_state),
    do: {"success", gettext("OK"), "ok"}

  def plugin_badge(%PluginStatus{overall: :unverifiable}, _report_state),
    do: {"neutral", gettext("Can't verify"), "unverifiable"}

  def plugin_badge(%PluginStatus{overall: overall} = status, _report_state)
      when overall in [:fail, :warn] do
    variant = if overall == :fail, do: "error", else: "warning"
    {variant, problem_label(status), Atom.to_string(overall)}
  end

  def plugin_badge(%PluginStatus{}, _report_state),
    do: {"outline", gettext("Unknown"), "unknown"}

  # The first reason, in the order the rollup weighs them.
  defp problem_label(%PluginStatus{integrity: {:mismatch, _}}),
    do: gettext("Changed on Hex since this build")

  defp problem_label(%PluginStatus{advisories: {_state, [_ | _]}}), do: gettext("Security notice")

  defp problem_label(%PluginStatus{integrity: :not_found}), do: gettext("Not on Hex")

  defp problem_label(%PluginStatus{abandonment: [reason | _]}) do
    case reason do
      {:retired, _reason, _message} -> gettext("Retired")
      {:stale, _at} -> gettext("No recent release")
      _sdk -> gettext("Incompatible with this Kiln")
    end
  end

  defp problem_label(_status), do: gettext("Unknown")

  defp health_reasons(%PluginStatus{} = status), do: PluginHealth.reasons(status)
  defp health_reasons(_status), do: []

  defp health_notices(%PluginStatus{advisories: {_state, notices}}), do: notice_links(notices)

  defp health_notices(_status), do: []

  defp health_mismatch(%PluginStatus{
         integrity: {:mismatch, %{locked: locked, registry: registry}}
       }),
       do: %{locked: short_checksum(locked), registry: short_checksum(registry)}

  defp health_mismatch(_status), do: nil

  defp short_checksum(checksum) when is_binary(checksum), do: String.slice(checksum, 0, 12)
  defp short_checksum(_checksum), do: "?"

  # #3846: whether a manifest (`:unread`) or its security checks
  # (`:security_checks_unread`) could not be read, and why; nil when it was.
  # `Map.get`: a manifest built before #3846 has neither key.
  defp unread(manifest, key) do
    case Map.get(manifest, key) do
      why when why in [:timeout, :crashed] -> why
      _read -> nil
    end
  end

  defp unread_text(:timeout), do: gettext("it took too long to answer.")
  defp unread_text(:crashed), do: gettext("it failed when asked.")

  # The kinds a plugin actually contributes, as {label, count} pairs. The same
  # data `mix kiln.plugins.list` prints as a sentence; laid out as label/count
  # here so the labels translate without a plural rule per kind.
  defp contributions(manifest) do
    [
      {gettext("Domains"), length(manifest.domains)},
      {gettext("Blocks"), length(manifest.blocks)},
      {gettext("Field types"), length(manifest.field_types)},
      {gettext("Advisories"), length(manifest.advisories)},
      {gettext("Spam checks"), length(manifest.spam_checks)},
      {gettext("Image backends"), length(manifest.image_backends)},
      {gettext("Human-verification providers"), length(manifest.challenge_providers)},
      {gettext("Security checks"), length(manifest.security_checks)},
      {gettext("Nav items"), manifest.nav_items},
      {gettext("Admin routes"), manifest.admin_routes},
      {gettext("Editor routes"), manifest.editor_routes},
      {gettext("Public routes"), manifest.public_routes},
      {gettext("Plug routes"), manifest.plug_routes},
      {gettext("Background queues"), length(manifest.oban_queues)},
      {gettext("Supervised children"), manifest.children}
    ]
    |> Enum.reject(fn {_label, count} -> count == 0 end)
  end

  # What each contribution actually *is*, so an operator can tell what a
  # plugin does without reading its source: the counts above say "Blocks 1",
  # this says "Stat — a highlighted number with a caption". Every name here is
  # the one the plugin already shows editors (a block's inserter label, a
  # field type's picker label, a nav item's text), so the panel invents no copy
  # of its own. `{kind, [{title, detail | nil}]}`, empty kinds dropped.
  # An unread manifest holds nothing to describe, and asking the plugin again
  # (its routes, below) is what it could not answer.
  defp features(%{unread: why}) when why in [:timeout, :crashed], do: []

  defp features(manifest) do
    plugin = manifest.module

    [
      {gettext("Content types"), Enum.flat_map(manifest.domains, &domain_features/1)},
      {gettext("Blocks"), Enum.map(manifest.blocks, &block_feature/1)},
      {gettext("Field types"), Enum.map(manifest.field_types, &{&1.label(), &1.description()})},
      {gettext("Editor checks"), Enum.map(manifest.advisories, &{module_title(&1), nil})},
      {gettext("Spam checks"), Enum.map(manifest.spam_checks, &{module_title(&1), nil})},
      {gettext("Image backends"), Enum.map(manifest.image_backends, &image_backend_feature/1)},
      {gettext("Human-verification providers"),
       Enum.map(manifest.challenge_providers, &challenge_provider_feature/1)},
      {gettext("Console pages"), console_pages(plugin)},
      {gettext("Public pages"), Enum.map(plugin.public_routes(), &route_feature/1)},
      {gettext("Endpoints"), Enum.map(Kiln.Plugins.PlugRoute.of(plugin), &endpoint_feature/1)},
      {gettext("Background queues"),
       Enum.map(manifest.oban_queues, fn {queue, limit} ->
         {to_string(queue), ngettext("%{count} worker", "%{count} workers", limit)}
       end)}
    ]
    |> Enum.reject(fn {_kind, items} -> items == [] end)
  end

  defp domain_features(domain) do
    domain
    |> Ash.Domain.Info.resources()
    |> Enum.map(&{module_title(&1), nil})
  end

  defp block_feature(block) do
    Code.ensure_loaded(block)

    label =
      if function_exported?(block, :label, 0),
        do: block.label(),
        else: block |> Kiln.Block.Info.name() |> to_string() |> Phoenix.Naming.humanize()

    description = if function_exported?(block, :description, 0), do: block.description()

    {label, description}
  end

  # A nav item names its page; a route with no nav item (reached by a link the
  # plugin renders itself) is listed by its path alone.
  defp console_pages(plugin) do
    nav = Enum.map(plugin.nav_items(), &{&1.label, &1.path})
    named = Enum.map(nav, &elem(&1, 1))

    unnamed =
      (plugin.admin_routes() ++ plugin.editor_routes())
      |> Enum.map(&route_feature/1)
      |> Enum.reject(fn {path, _} -> path in named end)

    nav ++ unnamed
  end

  defp route_feature({path, _live_view, _action}), do: {path, nil}

  defp endpoint_feature({verb, path, _plug, _opts}),
    do: {path, verb |> to_string() |> String.upcase()}

  # Installed is not in use: say which backend new uploads actually go to, so
  # an operator who installed one and forgot its credentials can tell.
  defp image_backend_feature(backend) do
    detail =
      cond do
        Kiln.ImageBackend.Registry.active() == backend ->
          gettext("Receiving new image uploads")

        Kiln.ImageBackend.Registry.configured() == backend ->
          gettext("Selected but not configured")

        true ->
          gettext("Installed, not selected")
      end

    {module_title(backend), detail}
  end

  # Installed is not in use either: say which provider the operator named, by
  # the id they would name it with. Read from the memoised configuration, so
  # a provider whose callbacks raise shows as its module name instead. A
  # provider named without its site key or secret is off, like one nobody
  # named, so it is read from the settings to tell the two apart (#2508).
  defp challenge_provider_feature(provider) do
    id = KilnCMS.Challenge.Registry.id_of(provider)
    config = KilnCMS.Challenge.config()

    detail =
      cond do
        is_nil(id) ->
          gettext("Not a usable provider")

        config.provider == provider ->
          gettext("In use (CHALLENGE_PROVIDER=%{id})", id: id)

        KilnCMS.Challenge.selection() == {:selected, id, :keys_missing} ->
          gettext("Selected (CHALLENGE_PROVIDER=%{id}), but a site key or secret is missing",
            id: id
          )

        true ->
          gettext("Installed as %{id}, not selected", id: id)
      end

    {module_title(provider), detail}
  end

  # `Example.Catalog.TeamMember` → "Team member".
  defp module_title(module) do
    module |> Module.split() |> List.last() |> Macro.underscore() |> Phoenix.Naming.humanize()
  end

  # Kept out of the template: the <pre> has to hold its own newlines, which a
  # HEEx heredoc can't express without breaking its indentation rules.
  @update_command "mix kiln.update"
  # The newest release is itself a security fix, or it is not but one between
  # this build and it was. A GitHub answer, and a cached answer from a release
  # before this field existed, has no list.
  defp security_label(release) do
    fixes = Map.get(release, :security_fixes, [])

    cond do
      fixes == [] -> nil
      release.version in fixes -> gettext("Security fix")
      true -> gettext("Includes security fixes")
    end
  end

  # The command is the same everywhere; only *where* you run it varies, and
  # this instance genuinely cannot know that — the pin is a submodule or a
  # fetched ref at a path the project chose, and the image has no checkout to
  # look in. So the `cd` is shown only when the operator supplied it
  # (KILN_PIN_PATH); otherwise the prose says "your project's Kiln checkout"
  # rather than printing a path that is wrong on every non-reference layout.
  defp update_command do
    case Updates.pin_path() do
      nil -> @update_command
      path -> "cd #{path}\n#{@update_command}"
    end
  end

  attr :answer, :any, required: true

  defp core_notices_status(%{answer: :loading} = assigns) do
    ~H"""
    <p class="mt-1 text-sm text-base-content/70">{gettext("Checking security notices...")}</p>
    """
  end

  defp core_notices_status(%{answer: :disabled} = assigns) do
    ~H"""
    <p class="mt-1 text-sm text-base-content/70">
      {gettext(
        "The security notices feed is turned off (KILN_SECURITY_NOTICES_URL=false, or a fork or mirror of the update feed)."
      )}
    </p>
    """
  end

  defp core_notices_status(%{answer: {:error, :invalid_notices_url}} = assigns) do
    ~H"""
    <p class="mt-1 text-sm text-base-content/70">
      {gettext("KILN_SECURITY_NOTICES_URL is not an absolute http(s) URL, so no notice was checked.")}
    </p>
    """
  end

  # Placed: in the posture check's words, with each notice that covers this
  # version, or the bundled SDK's, linked through the one href policy this
  # project keeps.
  defp core_notices_status(%{answer: {:placed, core, sdk}} = assigns) do
    result = CoreSecurityNotices.result(core, sdk)

    assigns =
      assigns
      |> assign(:result, result)
      |> assign(:badge, core_notices_badge(result.status))
      |> assign(:links, notice_links(listed(core) ++ listed(sdk)))

    ~H"""
    <p class="mt-1 text-sm">
      <.badge :if={@badge} variant={elem(@badge, 0)} class="mr-2">{elem(@badge, 1)}</.badge>
      {@result.summary}
    </p>

    <ul :if={@result.details != []} class="mt-1 space-y-0.5 text-sm">
      <li :for={detail <- @result.details} class="flex items-baseline gap-1.5">
        <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0 text-warning-ink" />
        <span>{detail}</span>
      </li>
    </ul>

    <p :if={@links != []} class="mt-1 flex flex-wrap gap-x-3 text-xs">
      <.link
        :for={{id, href} <- @links}
        href={href}
        target="_blank"
        rel="noopener noreferrer"
        class="text-base-content/70 hover:underline"
      >
        {gettext("Advisory %{id}", id: id)}
      </.link>
    </p>
    """
  end

  defp core_notices_status(assigns) do
    ~H"""
    <p class="mt-1 text-sm text-base-content/70">
      {gettext(
        "Couldn't reach the security notices feed. This says nothing about whether a notice covers this version."
      )}
    </p>
    """
  end

  defp core_notices_badge(:fail), do: {"error", gettext("Security notice")}
  defp core_notices_badge(:unknown), do: {"outline", gettext("Unknown")}
  defp core_notices_badge(_pass), do: nil

  defp listed({:ok, status}), do: status.affected ++ status.unplaceable
  defp listed(_unknown_version), do: []

  # Advisory links, each through the one href policy this project keeps. A
  # notice naming both the core and the SDK is linked once.
  defp notice_links(notices) do
    notices
    |> Enum.uniq_by(& &1.id)
    |> Enum.flat_map(fn notice ->
      case HTMLSanitizer.safe_href(notice.url) do
        nil -> []
        href -> [{notice.id, href}]
      end
    end)
  end

  attr :update, :any, required: true

  defp update_status(%{update: :loading} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/70">{gettext("Checking for updates...")}</p>
    """
  end

  defp update_status(%{update: {:ok, :current}} = assigns) do
    ~H"""
    <p class="text-sm">
      <.badge variant="success" class="mr-2">{gettext("Up to date")}</.badge>
      {gettext("This is the newest released version of Kiln.")}
    </p>
    """
  end

  defp update_status(%{update: {:ok, {:behind, release}}} = assigns) do
    assigns =
      assigns
      |> assign(:release, release)
      |> assign(:highlights, Map.get(release, :highlights, []))
      |> assign(:security_label, security_label(release))
      |> assign(:update_command, update_command())

    ~H"""
    <div class="space-y-4">
      <p class="text-sm">
        <.badge variant="warning" class="mr-2">{gettext("Update available")}</.badge>
        <.link href={@release.url} target="_blank" rel="noopener" class="link">
          {@release.tag}
        </.link>
        <span :if={@release.published_at} class="text-base-content/70">
          {gettext("released")} {Calendar.strftime(@release.published_at, "%Y-%m-%d")}
        </span>
        <%!-- What the release feed says, and only that (#1877): the feed is
              unsigned, so this is a label and nothing reads it to decide.
              Whether THIS build is affected is the Security notices' answer. --%>
        <span :if={@security_label} id="update-security-fix" class="ml-2">
          <.badge variant="error">{@security_label}</.badge>
        </span>
      </p>

      <%!-- Only the kilncms.dev feed carries highlights (#1877); a GitHub answer
            has none, and the section is then left out rather than empty. --%>
      <div :if={@highlights != []}>
        <p class="text-sm text-base-content/70">{gettext("What's new in this release:")}</p>
        <ul class="mt-1 list-disc space-y-0.5 pl-5 text-sm">
          <li :for={highlight <- @highlights}>{highlight}</li>
        </ul>
      </div>

      <div>
        <p class="text-sm text-base-content/70">
          {gettext("Apply it from your project's Kiln checkout, then rebuild and redeploy:")}
        </p>
        <pre
          class="mt-2 rounded bg-base-200 p-3 text-xs overflow-x-auto"
          tabindex="0"
          role="group"
          aria-label={gettext("Update command")}
        ><code>{@update_command}</code></pre>
        <p class="mt-2 text-xs text-base-content/70">
          {gettext(
            "The command reports new migrations and any required upgrade steps before it changes the pin. It does not deploy."
          )}
        </p>
      </div>
    </div>
    """
  end

  defp update_status(%{update: {:error, :disabled}} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/70">
      {gettext(
        "Update checks are turned off (KILN_UPDATE_CHECK=false). Compare this instance's version against the upstream releases page manually."
      )}
    </p>
    """
  end

  defp update_status(%{update: {:error, :unknown_version}} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/70">
      {gettext("This build reports no usable version, so it can't be compared against upstream.")}
    </p>
    """
  end

  # Distinct from the catch-all below on purpose: nothing was requested, so
  # "couldn't reach" would send an operator to look at the network for a
  # problem that is one environment variable away.
  defp update_status(%{update: {:error, reason}} = assigns)
       when reason in [:invalid_repo, :invalid_releases_url] do
    ~H"""
    <p class="text-sm text-base-content/70">
      {gettext(
        "The update check is misconfigured: KILN_UPDATE_REPO must be owner/name, and KILN_UPDATE_RELEASES_URL a full http(s) URL. No check was made."
      )}
    </p>
    """
  end

  defp update_status(assigns) do
    ~H"""
    <p class="text-sm text-base-content/70">
      {gettext(
        "Couldn't reach the upstream release feed. This says nothing about whether an update exists."
      )}
    </p>
    """
  end
end
