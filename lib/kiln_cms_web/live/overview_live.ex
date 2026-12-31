defmodule KilnCMSWeb.OverviewLive do
  @moduledoc """
  Console home (`/editor/overview`) — the site at a glance, laid out as a
  fixed 3×3 grid: content in the centre tile (carrying the content-health
  nudges), and eight supporting domain tiles around it, each with one
  headline number plus a link into its surface.

  Editor/admin only; numbers that only admin policies can read render as “—”
  for editors.
  """
  use KilnCMSWeb, :live_view

  require Ash.Query

  import KilnCMSWeb.BackupComponents,
    only: [freshness_lines: 1, offsite_headline: 1, retention_lines: 1, status_facts: 1, until: 1]

  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Backups.Setup
  alias KilnCMS.Branding
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.EditorialSettings
  alias KilnCMS.CMS.StarterContent

  alias KilnCMS.CMS.{
    Category,
    FieldDefinition,
    Form,
    FormSubmission,
    MediaItem,
    Tag,
    WebhookDelivery
  }

  alias KilnCMS.I18n

  require Logger

  # Published this long ago with no edit since → the centre tile's "stale"
  # nudge (same heuristic family as translation staleness: updated_at only).
  @stale_days 90
  # "Coming up": scheduled publish/unpublish transitions within the next week.
  @window_days 7

  # Only what the metrics need — never the blocks tree or embeddings.
  @row_fields [:id, :state, :slug, :locale, :updated_at, :scheduled_at, :unpublish_at]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:actor, socket.assigns.current_user)
     |> assign(:admin?, KilnCMSWeb.LiveUserAuth.effective_tier(socket) == :admin)
     # A separate, stricter question from `:admin?` — see the backup strip in
     # `render/1`. Backups are instance-wide, so the panel this strip links to
     # takes a platform admin (#1160); gating the strip on the per-org tier
     # would advertise a page the reader cannot open.
     |> assign(:platform_admin?, KilnCMSWeb.LiveUserAuth.platform_admin?(socket))
     |> assign_backup_warning()
     |> assign_backup_setup_link()
     |> assign_provenance_warning()
     |> assign_blocked_experiments()
     |> assign(:page_title, gettext("Home"))
     |> load_metrics()
     |> assign_getting_started()
     |> assign_publishing_choice()
     |> gate_provenance_key()}
  end

  # Generating the signing key is platform-admin power, refused while the
  # console shares an origin (ADR 0093). Asked for platform admins only, so
  # nobody else's home page pays for the refusal's organization count.
  defp gate_provenance_key(%{assigns: %{platform_admin?: true}} = socket),
    do: KilnCMSWeb.ConsoleOriginComponents.gate_events(socket, ~w(generate_provenance_key))

  defp gate_provenance_key(socket), do: assign(socket, :origin_refusal, nil)

  # "How do you publish?" — asked of an admin whose site never answered. `/setup`
  # asks it, but a seeded deploy never sees `/setup`, keeps the fail-closed
  # default (editors submit for review) and the console reads like a newsroom to
  # someone working alone. Keyed on the ROW, not the value: once anyone has
  # chosen — here, in `/setup`, or on Team — either answer is deliberate and the
  # card is gone for good.
  defp assign_publishing_choice(socket) do
    %{admin?: admin?, current_org: org} = socket.assigns
    assign(socket, :ask_publishing?, admin? and not EditorialSettings.chosen?(org))
  end

  # Same write, actor and policy as Team's switch (`TeamLive`, the OrgAdmin write
  # policy on the settings row) — this card only offers it earlier. "solo" is
  # the wizard's default answer (editors may publish), "team" is review first.
  @impl true
  def handle_event("choose_publishing", %{"mode" => mode}, socket)
      when mode in ["solo", "team"] do
    %{actor: actor, current_org: org} = socket.assigns

    case EditorialSettings.save(%{editors_can_publish: mode == "solo"}, actor: actor, tenant: org) do
      {:ok, settings} ->
        message =
          if settings.editors_can_publish,
            do: gettext("Done — you publish directly. Anyone you add as an editor can too."),
            else: gettext("Done — editors submit for review and an admin publishes.")

        {:noreply,
         socket
         |> assign(:ask_publishing?, false)
         |> put_flash(:info, message)}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ash_error_message(error,
             fallback: gettext("Your choice could not be saved."),
             labels: %{editors_can_publish: gettext("Publishing")}
           )
         )}
    end
  end

  # A pushed payload is client-chosen; give the guard above somewhere to fall.
  def handle_event("choose_publishing", _params, socket), do: {:noreply, socket}

  # The checklist's "Create one" (step 2), for a site with no Home page — one
  # that skipped `/setup` (seeded, or upgraded from before it made one), or
  # whose starter page was deleted.
  # The strip's button (#1929). The write is the platform-admin-only
  # `:generate` action run as this user, so the policy is the gate however the
  # event arrives; `ensure_key/1` also declines when a key already resolves.
  def handle_event("generate_provenance_key", _params, socket) do
    case KilnCMS.Provenance.ensure_key(socket.assigns.actor) do
      {:ok, _done} ->
        {:noreply,
         socket
         |> assign_provenance_warning()
         |> put_flash(
           :info,
           gettext(
             "Signing key generated. New publishes are signed; re-fire existing content to sign it too."
           )
         )}

      # The strip has stopped offering the button by now; a stale page still
      # gets an answer that says what to do instead.
      {:error, :stored_key_undecryptable} ->
        {:noreply,
         socket
         |> assign_provenance_warning()
         |> put_flash(
           :error,
           gettext(
             "A signing key is already stored but can't be decrypted, so a new one can't be generated."
           )
         )}

      {:error, :unverified_stored_key} ->
        {:noreply,
         socket
         |> assign_provenance_warning()
         |> put_flash(
           :error,
           gettext(
             "A signing key is already stored but refused, so a new one can't be generated."
           )
         )}

      {:error, :unconfirmed_mail_key} ->
        {:noreply,
         socket
         |> assign_provenance_warning()
         |> put_flash(:error, KilnCMSWeb.ContentSigningPhrases.mail_key_unconfirmed())}

      # The button is not rendered for a revoked key; an event that arrives
      # anyway is declined before anything is written.
      {:error, {:revoked_key_id, _key_id}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "The signing key is revoked, and generating a key does not replace it. Mount a new key with KILN_PROVENANCE_KEY_FILE."
           )
         )}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ash_error_message(error, fallback: gettext("The signing key could not be generated."))
         )}
    end
  end

  def handle_event("create_home", _params, socket) do
    %{actor: actor, current_org: org} = socket.assigns
    brand = Branding.for_org(org)
    site_name = if Branding.branded?(brand), do: brand.site_name

    case StarterContent.ensure_home_page(actor, org, site_name: site_name) do
      {:ok, page} ->
        {:noreply, push_navigate(socket, to: ~p"/editor/content/page/#{page.id}")}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ash_error_message(error,
             fallback: gettext("The home page could not be created."),
             labels: %{title: gettext("Title"), slug: gettext("Slug")}
           )
         )}
    end
  end

  # First-run checklist. Admins only — step 3 is Publish, which only an admin
  # can do — and only until the site has published anything. Derived from
  # state rather than stored: there is no "dismissed" flag to persist, and it
  # leaves on its own the moment the first thing goes live.
  defp assign_getting_started(socket) do
    %{admin?: admin?, by_state: by_state, actor: actor, current_org: org} = socket.assigns

    if admin? and Map.get(by_state, :published, 0) == 0 do
      home = StarterContent.home_page(actor, org)

      assign(socket, :getting_started, %{
        named?: Branding.branded?(Branding.for_org(org)),
        home: home,
        written?: written?(home)
      })
    else
      assign(socket, :getting_started, nil)
    end
  end

  # "Written" = edited since it was created. Create stamps the two timestamps
  # separately, so a sub-second gap is not an edit.
  defp written?(nil), do: false
  defp written?(page), do: DateTime.diff(page.updated_at, page.inserted_at, :second) >= 2

  defp load_metrics(socket) do
    actor = socket.assigns.actor
    # Every count/aggregate scopes to the current site (epic #336); Ash ignores
    # the tenant on the still-global resources (API keys, analytics).
    org = socket.assigns.current_org
    admin? = socket.assigns.admin?
    now = DateTime.utc_now()

    # The dynamic half of the registry is per-org (epic #336), so it has to be
    # asked for THIS site's types — the arity-0 default resolves the default
    # org, which on a multi-site install is the wrong site's custom types.
    types = ContentTypes.all_for_org(org.id)

    rows = content_rows(types, actor, org)
    by_state = Enum.frequencies_by(rows, fn {_kind, r} -> r.state end)

    socket
    |> assign(:total, length(rows))
    |> assign(:by_state, by_state)
    |> assign(:stale, stale_count(rows, now))
    |> assign(:upcoming, upcoming_count(rows, now))
    |> assign(:coverage, coverage(rows))
    |> assign(:media_count, count(MediaItem, actor, org))
    |> assign(:views, total_views(actor, org))
    |> assign(:taxonomy_terms, count(Category, actor, org) + count(Tag, actor, org))
    |> assign(:can_add_terms?, CMS.can_create_category?(actor, %{}, tenant: org))
    |> assign(:types_count, length(types))
    |> assign(:plugins_count, length(Kiln.Plugins.all()))
    |> assign(:fields_count, if(admin?, do: count(FieldDefinition, actor, org)))
    |> assign(:webhooks, if(admin?, do: webhook_health(actor, org)))
    |> assign(:forms, if(admin?, do: form_activity(actor, org)))
    # Platform admins only, like the backup strip: API keys are instance-wide,
    # and the tile links to a console that turns a per-org admin away.
    |> assign(:keys_count, if(socket.assigns.platform_admin?, do: keys_count(actor, org)))
    |> assign(
      :my_open_tasks,
      length(CMS.list_tasks_for_assignee!(actor.id, actor: actor, tenant: org))
    )
    # Editorial discussion, org-wide: blocks somebody is still waiting on an
    # answer about, and block-anchored work nobody has closed out. One row per
    # unresolved *thread root*, so this counts blocks needing attention rather
    # than comments written. Read as the actor: an editor's counts cover only
    # the types their editorial read scope (`readable_types`) does.
    |> assign(
      :unresolved_threads,
      length(CMS.list_unresolved_threads!(actor: actor, tenant: org))
    )
    |> assign(:open_block_tasks, open_block_task_count(actor, org))
  end

  defp open_block_task_count(actor, org) do
    CMS.list_tasks!(actor: actor, tenant: org, query: [filter: [status: :open]])
    |> Enum.count(&(not is_nil(&1.block_id)))
  end

  # One narrow-select fetch per content type; every content-shaped metric
  # (state counts, schedule window, staleness, translation coverage) is then
  # computed in memory from the same rows.
  defp content_rows(types, actor, org) do
    for ct <- types,
        row <- ContentTypes.list!(ct, actor: actor, tenant: org, query: [select: @row_fields]) do
      {ct.type, row}
    end
  end

  defp stale_count(rows, now) do
    Enum.count(rows, fn {_kind, r} ->
      r.state == :published and DateTime.diff(now, r.updated_at, :day) >= @stale_days
    end)
  end

  defp upcoming_count(rows, now) do
    horizon = DateTime.add(now, @window_days, :day)

    Enum.count(rows, fn {_kind, r} ->
      (r.state in [:draft, :in_review] and in_window?(r.scheduled_at, now, horizon)) or
        (r.state == :published and in_window?(r.unpublish_at, now, horizon))
    end)
  end

  defp in_window?(nil, _now, _horizon), do: false

  defp in_window?(at, now, horizon),
    do: DateTime.after?(at, now) and DateTime.before?(at, horizon)

  # Site-wide translation coverage: of every {kind, slug} group, the share
  # with a variant in each configured locale. nil on single-locale sites (and
  # on empty sites), which the Translations tile renders as “—”.
  defp coverage(rows) do
    locales = I18n.locales()

    with true <- length(locales) > 1,
         groups when map_size(groups) > 0 <-
           Enum.group_by(rows, fn {kind, r} -> {kind, r.slug} end, fn {_kind, r} -> r.locale end) do
      covered = Enum.count(groups, fn {_key, ls} -> Enum.all?(locales, &(&1 in ls)) end)
      total = map_size(groups)
      %{pct: round(covered * 100 / total), covered: covered, total: total}
    else
      _ -> nil
    end
  end

  defp webhook_health(actor, org) do
    endpoints = CMS.list_webhook_endpoints!(actor: actor, tenant: org)

    failed_24h =
      WebhookDelivery
      |> Ash.Query.filter(status == :failed and inserted_at >= ago(1, :day))
      |> count(actor, org)

    %{
      total: length(endpoints),
      active: Enum.count(endpoints, & &1.active),
      disabled: Enum.count(endpoints, &(&1.auto_disabled_at != nil)),
      failed_24h: failed_24h
    }
  end

  defp form_activity(actor, org) do
    recent =
      FormSubmission
      |> Ash.Query.filter(inserted_at >= ago(^@window_days, :day))
      |> count(actor, org)

    %{forms: count(Form, actor, org), recent: recent}
  end

  # While the console shares an origin a platform admin can't read other
  # accounts' keys (ADR 0093), so a count would say 0 and mean "hidden":
  # `:hidden` says that instead.
  defp keys_count(actor, org) do
    if KilnCMS.Accounts.ConsoleOrigin.withholds?(actor),
      do: :hidden,
      else: count(ApiKey, actor, org)
  end

  defp count(query, actor, org) do
    case Ash.count(query, actor: actor, tenant: org) do
      {:ok, n} -> n
      _ -> 0
    end
  end

  # SUM over zero rows yields nil (see AnalyticsLive.total_views/1 for why
  # this is a pattern match rather than `|| 0`). `tenant` is a no-op until
  # Analytics.ContentView is org-scoped (PR 4d); harmless under the guard.
  defp total_views(actor, org) do
    case Ash.sum(KilnCMS.Analytics.ContentView, :views, actor: actor, tenant: org) do
      {:ok, total} when is_integer(total) -> total
      _ -> 0
    end
  end

  attr :number, :integer, required: true
  attr :done, :boolean, default: false
  slot :title, required: true
  slot :inner_block, required: true

  defp getting_started_step(assigns) do
    ~H"""
    <li class="flex gap-3">
      <span :if={@done} class="mt-0.5 shrink-0 text-success">
        <.icon name="hero-check-circle-solid" class="size-5" />
        <span class="sr-only">{gettext("Done:")}</span>
      </span>
      <span
        :if={!@done}
        class="mt-0.5 grid size-5 shrink-0 place-items-center rounded-full border border-base-content/25 text-xs tabular-nums text-base-content/70"
        aria-hidden="true"
      >
        {@number}
      </span>
      <div class="min-w-0">
        <p>{render_slot(@title)}</p>
        <p class="text-xs text-base-content/60">{render_slot(@inner_block)}</p>
      </div>
    </li>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :tiles, tiles(assigns))

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:overview}
    >
      <div class="space-y-5">
        <div>
          <h1 class="text-xl font-semibold tracking-tight">{gettext("Home")}</h1>
          <%!-- A status line, not a tagline: what the site holds right now, in
                numbers every reader of this page may see (content the actor
                can read, and the media library — never the admin-only tiles). --%>
          <p id="overview-summary" class="text-sm text-base-content/60">
            {summary_line(@by_state, @total, @media_count)}
          </p>
        </div>

        <%!-- Publishing mode — see `assign_publishing_choice/1`. Above the
              backup notice and the checklist: it changes what the editor's
              Publish button does, so it is worth answering before anything is
              written. --%>
        <section
          :if={@ask_publishing?}
          id="overview-publishing-choice"
          class="card card-pad space-y-3"
          aria-labelledby="overview-publishing-choice-heading"
        >
          <div>
            <h2 id="overview-publishing-choice-heading" class="text-sm font-semibold">
              {gettext("How do you publish?")}
            </h2>
            <p class="text-xs text-base-content/60">
              {gettext(
                "Right now editors submit their work for review and only an admin can publish. Pick what fits this site."
              )}
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <button
              type="button"
              id="overview-publishing-solo"
              phx-click="choose_publishing"
              phx-value-mode="solo"
              class="btn btn-sm btn-primary"
            >
              {gettext("Just me — publish directly")}
            </button>
            <button
              type="button"
              id="overview-publishing-team"
              phx-click="choose_publishing"
              phx-value-mode="team"
              class="btn btn-sm"
            >
              {gettext("I have a team — review before publishing")}
            </button>
          </div>
          <%!-- Team is a platform-admin screen, so an admin of one site is
                told who can change it rather than linked to a page that turns
                them away. --%>
          <p :if={@platform_admin?} class="text-xs text-base-content/60">
            {gettext("Either way, you can change it later on the Team page.")}
            <.link
              id="overview-publishing-team-link"
              navigate={~p"/editor/team"}
              class="font-medium text-primary-ink hover:underline"
            >
              {gettext("Open Team")} <span aria-hidden="true">→</span>
            </.link>
          </p>
          <p :if={!@platform_admin?} class="text-xs text-base-content/60">
            {gettext("Either way, a platform admin can change it later on the Team page.")}
          </p>
        </section>

        <%!-- Stale-backup warning (#484). A strip above the grid rather than a
              ninth tile: the grid is a fixed 3×3 with the centre taken, so
              there is no ninth position — and this is an alert, which wants to
              be read before the eight steady-state numbers rather than
              alongside them.

              Platform-admin only, matching `/editor/backups` — and note that
              is a STRICTER test than `@admin?`, which is the per-org tier
              (#1160). A backup covers the whole instance, so an admin of one
              site can neither take one nor open the panel this strip links to;
              showing it to them would report on someone else's infrastructure
              and lead to a page that turns them away. An editor can't act on
              it either and shouldn't be told the deployment is unprotected.
              Absent entirely when backups are healthy — a permanent green
              banner is one nobody reads, and its absence is what makes the red
              one land. --%>
        <%!-- …except on a deployment where no backup was EVER recorded. That
              is every fresh install on day one, and a red alarm there reads as
              "something broke" before anything could have. It is still said
              (backups are not optional before launch), in a neutral tone and
              with the next step. `Backups.stale?(nil)` stays true — other
              callers rely on "never" counting as stale — so the branch is
              here, on `@backup_state`. A backup that ran and failed, or went
              stale, is the red strip below. --%>
        <%!-- #1772: without an in-app schedule, scheduled backups are the
              operator's cron job (`scripts/backup.sh`, docs/backups.md), so the
              copy says who sets the schedule, and the strip is a plain box with
              two links — the panel, and the guide. With in-app schedules (part
              of #2219, the Schedule tab) the copy says when the next one backs
              up the components in question (`@backup_next_at`) and links to
              the tab; schedules that exist but can't run here (none of them
              covers those components here, or the scheduler is off) keep the
              sentence that names both the tab and cron. --%>
        <.overview_strip
          :if={@platform_admin? and @backup_state == :never}
          id="overview-backup-setup"
          tone_class="border-base-content/20 bg-base-200/40"
          icon="hero-information-circle"
          icon_class="text-base-content/60"
        >
          <span class="block text-sm font-medium">
            {gettext("Backups aren't set up yet — turn them on before you go live.")}
          </span>
          <span :if={!@backup_scheduled?} class="block text-xs text-base-content/70">
            {gettext(
              "Scheduled backups are a cron job set up by whoever runs this server. You can take the first one now from Backups."
            )}
          </span>
          <span
            :if={@backup_scheduled? and @backup_next_at}
            data-role="backup-next"
            class="block text-xs text-base-content/70"
          >
            {gettext("First scheduled backup: %{when}. You can take one now from Backups.",
              when: until(@backup_next_at)
            )}
          </span>
          <span
            :if={@backup_scheduled? and is_nil(@backup_next_at)}
            class="block text-xs text-base-content/70"
          >
            {gettext(
              "Scheduled backups run from the in-app schedules on the Schedule tab of Backups or from a cron job set up by whoever runs this server. You can take the first one now from Backups."
            )}
          </span>
          <.backup_facts facts={@backup_facts} />
          <.backup_strip_links
            scheduled?={@backup_scheduled?}
            setup?={true}
            offsite?={offsite_to_fix?(@backup_facts)}
          />
        </.overview_strip>

        <.overview_strip
          :if={@platform_admin? and @backup_state == :alarm}
          id="overview-backup-warning"
          tone_class="border-error/30 bg-error/5"
          icon="hero-exclamation-triangle"
          icon_class="text-error"
        >
          <span
            :for={line <- @backup_headline}
            data-role="backup-headline"
            class="block text-sm font-medium"
          >
            {line}
          </span>
          <%!-- #3005: the schedule lines are about a backup that didn't
                happen. When the alarm is only retention or the off-site copy,
                they'd send the reader to a schedule that is working. --%>
          <span
            :if={@backup_overdue? and !@backup_scheduled?}
            data-role="backup-schedule"
            class="block text-xs text-base-content/70"
          >
            {gettext(
              "Scheduled backups run from the server's cron job — ask whoever runs this server to check it, or take one now from Backups."
            )}
          </span>
          <span
            :if={@backup_overdue? and @backup_scheduled? and @backup_next_at}
            data-role="backup-next"
            class="block text-xs text-base-content/70"
          >
            {gettext("Next scheduled backup: %{when}. You can also take one now from Backups.",
              when: until(@backup_next_at)
            )}
          </span>
          <span
            :if={@backup_overdue? and @backup_scheduled? and is_nil(@backup_next_at)}
            data-role="backup-schedule"
            class="block text-xs text-base-content/70"
          >
            {gettext(
              "Scheduled backups run from the in-app schedules on the Schedule tab of Backups or from the server's cron job — check both, or take one now from Backups."
            )}
          </span>
          <.backup_facts facts={@backup_facts} />
          <.backup_strip_links
            scheduled?={@backup_scheduled?}
            offsite?={offsite_to_fix?(@backup_facts)}
          />
        </.overview_strip>

        <%!-- Unsigned content (#1929): provenance is on but no key resolves,
              so artifacts are served `unsigned`. A warning, not an error:
              nothing is refused. Names the one variable to set, and offers the
              zero-ops alternative /setup takes on a new install. --%>
        <.overview_strip
          :if={@provenance_unsigned?}
          id="overview-provenance-warning"
          tone_class="border-warning/30 bg-warning/5"
          icon="hero-finger-print"
          icon_class="text-warning-ink"
        >
          <%!-- A stored key no SECRET_KEY_BASE opens (#3699): the row is a
                singleton, so Generate would only fail on its identity.
                Says what does work instead. --%>
          <%= if @provenance_unverified? do %>
            <span class="block text-sm font-medium">
              {gettext("Published content is served unsigned: the stored signing key is refused.")}
            </span>
            <span id="overview-provenance-unverified" class="block text-xs text-base-content/70">
              {KilnCMSWeb.ContentSigningPhrases.rsa_unverified()}
            </span>
          <% end %>
          <%= if @provenance_undecryptable? do %>
            <span class="block text-sm font-medium">
              {gettext(
                "Published content is served unsigned: the generated signing key can't be decrypted."
              )}
            </span>
            <span
              id="overview-provenance-undecryptable"
              class="block text-xs text-base-content/70"
            >
              {gettext(
                "SECRET_KEY_BASE has changed since the key was generated. Set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt. If it is lost, mount a new key with KILN_PROVENANCE_KEY_FILE, then re-fire existing content to sign it with the new key."
              )}
            </span>
          <% end %>
          <%= if @provenance_mail_key? do %>
            <span class="block text-sm font-medium">
              {gettext("Published content is served unsigned: the mail signing key is refused.")}
            </span>
            <span id="overview-provenance-mail-key" class="block text-xs text-base-content/70">
              {KilnCMSWeb.ContentSigningPhrases.mail_key_unconfirmed()}
            </span>
          <% end %>
          <%= if not @provenance_undecryptable? and not @provenance_unverified? and
                not @provenance_mail_key? do %>
            <span class="block text-sm font-medium">
              {gettext("Published content is served unsigned: there is no provenance signing key.")}
            </span>
            <span class="block text-xs text-base-content/70">
              {gettext(
                "Mount a key and set KILN_PROVENANCE_KEY_FILE to its path, or generate one here. Then re-fire existing content to sign it."
              )}
            </span>
          <% end %>
          <span class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs font-medium">
            <button
              :if={
                is_nil(@origin_refusal) and not @provenance_undecryptable? and
                  not @provenance_unverified? and not @provenance_mail_key?
              }
              type="button"
              id="overview-provenance-generate"
              phx-click="generate_provenance_key"
              phx-disable-with={gettext("Generating…")}
              class="underline"
            >
              {gettext("Generate a key")}
            </button>
            <a
              href="https://github.com/The-Verscienta/kiln_cms/blob/main/docs/provenance.md"
              target="_blank"
              rel="noopener"
              class="underline"
            >
              {gettext("How provenance works")}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
          </span>
        </.overview_strip>

        <%!-- The key that would sign is revoked (KILN_PROVENANCE_REVOKED_KEY_IDS),
              so artifacts are served `unsigned`. No "Generate" button: only a
              mounted key replaces it. --%>
        <.overview_strip
          :if={@provenance_revoked_key}
          id="overview-provenance-revoked"
          tone_class="border-warning/30 bg-warning/5"
          icon="hero-finger-print"
          icon_class="text-warning-ink"
        >
          <span class="block text-sm font-medium">
            {gettext(
              "Published content is served unsigned: the signing key %{key_id} is revoked.",
              key_id: @provenance_revoked_key
            )}
          </span>
          <span class="block text-xs text-base-content/70">
            {gettext(
              "Mount a new key and set KILN_PROVENANCE_KEY_FILE to its path. Then re-fire existing content to sign it with the new key."
            )}
          </span>
          <span class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs font-medium">
            <a
              href="https://github.com/The-Verscienta/kiln_cms/blob/main/docs/provenance.md"
              target="_blank"
              rel="noopener"
              class="underline"
            >
              {gettext("How provenance works")}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
          </span>
        </.overview_strip>

        <%!-- Both signatures are required of a manifest and there is no
              ML-DSA-65 key to make the second with (#3829), so what is
              published now reads `unverifiable`. --%>
        <.overview_strip
          :if={@provenance_both_advice}
          id="overview-provenance-both-signatures"
          tone_class="border-warning/30 bg-warning/5"
          icon="hero-finger-print"
          icon_class="text-warning-ink"
        >
          <span class="block text-sm font-medium">
            {gettext(
              "Newly published content can't be verified: two signatures are required, and there is no ML-DSA-65 key to make the second."
            )}
          </span>
          <span class="block text-xs text-base-content/70">
            {@provenance_both_advice}
          </span>
          <span class="block text-xs text-base-content/70">
            {gettext(
              "Until then, you can set KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES to false. Once there is a key, re-fire what was published without one."
            )}
          </span>
          <span class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs font-medium">
            <.link
              id="overview-provenance-content-signing"
              navigate={~p"/editor/content-signing"}
              class="underline"
            >
              {gettext("Content signing")}
            </.link>
            <a
              href="https://github.com/The-Verscienta/kiln_cms/blob/main/docs/provenance.md#require-both-signatures"
              target="_blank"
              rel="noopener"
              class="underline"
            >
              {gettext("How provenance works")}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
          </span>
        </.overview_strip>

        <%!-- An experiment that cannot convert (#1008). Distinct from the
              backup strip above and deliberately a *warning*, not an error: the
              site is fine, the measurement is not. Admin-only for the same
              reason — the fixes are a config flag or a deleted goal document,
              neither of which an editor can act on. That gate lives in
              `assign_blocked_experiments/1`, where it also saves an editor the
              queries; the list is empty for them, so there is nothing to
              re-check here.

              Absent when every running experiment is healthy, and absent
              entirely on a site with none. --%>
        <.overview_strip
          :if={@experiments_off? or @blocked_experiments != []}
          id="overview-experiment-warning"
          tone_class="border-warning/30 bg-warning/5"
          icon="hero-beaker"
          icon_class="text-warning-ink"
        >
          <%!-- The deployment switch is site-wide, so it is said once, here,
                rather than repeated under every experiment (#1008 review). --%>
          <span :if={@experiments_off?} class="block text-sm font-medium">
            {gettext("Experiments are switched off for this deployment, so no arm is served.")}
          </span>
          <%!-- NOT "cannot convert": the reasons below do not share an outcome
                — some mean nothing converts, and `:goal_is_self` means a goal
                that would convert its own impression if delivery let it. What
                they share is that the numbers are not a result. --%>
          <span :if={@blocked_experiments != []} class="block text-sm font-medium">
            {ngettext(
              "%{count} running experiment is not producing usable results.",
              "%{count} running experiments are not producing usable results.",
              length(@blocked_experiments)
            )}
          </span>
          <ul class="mt-1 space-y-0.5 text-xs text-base-content/70">
            <li :for={{name, reason} <- @blocked_experiments}>
              <span class="font-medium">{name}</span> — {blocked_headline(reason)}
            </li>
          </ul>
        </.overview_strip>

        <%!-- First-run checklist — see `assign_getting_started/1`. Above the
              grid because until something is published it is the only thing
              on this page that matters. --%>
        <section
          :if={@getting_started}
          id="overview-getting-started"
          class="card card-pad space-y-3"
          aria-labelledby="overview-getting-started-heading"
        >
          <div>
            <h2 id="overview-getting-started-heading" class="text-sm font-semibold">
              {gettext("Get your site live")}
            </h2>
            <p class="text-xs text-base-content/60">
              {gettext("Nothing is published yet. Four steps put your home page on the web.")}
            </p>
          </div>
          <ol class="space-y-3 text-sm">
            <.getting_started_step number={1} done={@getting_started.named?}>
              <:title>
                <.link
                  navigate={~p"/editor/branding"}
                  class="font-medium text-primary-ink hover:underline"
                >
                  {gettext("Name your site")}
                </.link>
              </:title>
              {gettext("The name and colour visitors see in your site's header.")}
            </.getting_started_step>
            <.getting_started_step number={2} done={@getting_started.written?}>
              <:title>
                <.link
                  :if={@getting_started.home}
                  id="overview-open-home"
                  navigate={~p"/editor/content/page/#{@getting_started.home.id}"}
                  class="font-medium text-primary-ink hover:underline"
                >
                  {gettext("Write your home page")}
                </.link>
                <span :if={is_nil(@getting_started.home)} class="font-medium">
                  {gettext("Write your home page")}
                </span>
              </:title>
              <span :if={@getting_started.home}>
                {gettext("A draft is waiting — replace the starter text with your own.")}
              </span>
              <span :if={is_nil(@getting_started.home)}>
                {gettext("Your site has no home page yet.")}
                <button
                  type="button"
                  id="overview-create-home"
                  phx-click="create_home"
                  class="font-medium text-primary-ink hover:underline"
                >
                  {gettext("Create one")}
                </button>
              </span>
            </.getting_started_step>
            <.getting_started_step number={3}>
              <:title>
                <span class="font-medium">{gettext("Publish it")}</span>
              </:title>
              {gettext(
                "Press Publish in the editor. Until then, only people signed in to the console can see it."
              )}
            </.getting_started_step>
            <.getting_started_step number={4}>
              <:title>
                <a
                  href={~p"/"}
                  target="_blank"
                  rel="noopener"
                  class="font-medium text-primary-ink hover:underline"
                >
                  {gettext("View your site")}
                </a>
              </:title>
              {gettext(
                "Once it's published, your home page is what visitors see at your site's address."
              )}
            </.getting_started_step>
          </ol>
        </section>

        <div class="grid gap-4 lg:grid-cols-3">
          <div
            id="overview-center"
            class="card card-pad flex flex-col gap-2 border-primary/30 bg-primary/5 lg:col-start-2 lg:row-start-2"
          >
            <div class="text-base-content/50">
              <.icon name="hero-document-text" class="h-3.5 w-3.5" />
            </div>
            <p class="text-xs font-medium uppercase tracking-wide text-base-content/70">
              {gettext("Content")}
            </p>
            <p id="overview-total" class="text-3xl font-semibold tabular-nums">{@total}</p>
            <p class="text-xs text-base-content/60">
              {gettext("%{published} published · %{in_review} in review · %{draft} drafts",
                published: Map.get(@by_state, :published, 0),
                in_review: Map.get(@by_state, :in_review, 0),
                draft: Map.get(@by_state, :draft, 0)
              )}
            </p>
            <ul class="mt-1 space-y-1 text-xs">
              <li :if={@my_open_tasks > 0}>
                <.link navigate={~p"/editor/tasks"} class="text-primary-ink hover:underline">
                  {ngettext(
                    "%{count} task assigned to you",
                    "%{count} tasks assigned to you",
                    @my_open_tasks,
                    count: @my_open_tasks
                  )}
                </.link>
              </li>
              <li :if={@open_block_tasks > 0}>
                <.link
                  navigate={~p"/editor/tasks?view=team&scope=block"}
                  class="text-primary-ink hover:underline"
                >
                  {ngettext(
                    "%{count} open task anchored to a block",
                    "%{count} open tasks anchored to a block",
                    @open_block_tasks,
                    count: @open_block_tasks
                  )}
                </.link>
              </li>
              <%!-- No link: an unresolved thread is reached through the block
                    it annotates, and there is no list of threads to send
                    anyone to. The number is the signal. --%>
              <li :if={@unresolved_threads > 0} class="text-base-content/60">
                {ngettext(
                  "%{count} block with an unresolved discussion",
                  "%{count} blocks with unresolved discussions",
                  @unresolved_threads,
                  count: @unresolved_threads
                )}
              </li>
              <%!-- Admins are the ones who approve, so to them the same count
                    is work waiting on them; to an editor it is status. --%>
              <li :if={Map.get(@by_state, :in_review, 0) > 0}>
                <.link
                  navigate={~p"/editor?status=in_review"}
                  class="text-primary-ink hover:underline"
                >
                  {if @admin?,
                    do:
                      ngettext(
                        "%{count} item needs your approval",
                        "%{count} items need your approval",
                        Map.get(@by_state, :in_review, 0)
                      ),
                    else:
                      gettext("%{count} waiting for review",
                        count: Map.get(@by_state, :in_review, 0)
                      )}
                </.link>
              </li>
              <li :if={@stale > 0}>
                <.link
                  navigate={~p"/editor?status=published"}
                  class="text-primary-ink hover:underline"
                >
                  {gettext("%{count} published untouched for %{days}+ days",
                    count: @stale,
                    days: 90
                  )}
                </.link>
              </li>
              <li :if={@upcoming > 0}>
                <.link navigate={~p"/editor/calendar"} class="text-primary-ink hover:underline">
                  {gettext("%{count} scheduled this week", count: @upcoming)}
                </.link>
              </li>
              <li :if={@webhooks && @webhooks.failed_24h > 0}>
                <.link navigate={~p"/editor/webhooks"} class="text-primary-ink hover:underline">
                  {gettext("%{count} webhook failures in 24h", count: @webhooks.failed_24h)}
                </.link>
              </li>
              <%!-- Quiet only when none of the lines above is showing, block
                    tasks and unresolved discussions included (#2764). --%>
              <li
                :if={
                  @my_open_tasks == 0 and @open_block_tasks == 0 and @unresolved_threads == 0 and
                    Map.get(@by_state, :in_review, 0) == 0 and
                    @stale == 0 and @upcoming == 0 and
                    (is_nil(@webhooks) or @webhooks.failed_24h == 0)
                }
                class="text-base-content/50"
              >
                {gettext("All quiet.")}
              </li>
            </ul>
            <div class="mt-auto flex flex-wrap items-center gap-3 pt-2">
              <.link navigate={~p"/editor"} class="btn btn-sm btn-primary">
                {gettext("Continue editing")}
              </.link>
              <.link
                navigate={~p"/editor?status=draft"}
                class="text-xs font-medium text-primary-ink hover:underline"
              >
                {gettext("View drafts")} <span aria-hidden="true">→</span>
              </.link>
            </div>
          </div>

          <.tile :for={tile <- @tiles} tile={tile} />
        </div>

        <%!-- Healthy backups (part of #2231): one quiet line under the grid,
              not a strip. The "no permanent green banner" rule (#484, #1772)
              stands: no border, no box, muted text, read only by whoever looks
              for it. The strips above are what speak up; this answers "are we
              backed up?" without a visit to Backups. Platform admins only,
              like the strips. --%>
        <p
          :if={@platform_admin? and @backup_state == :ok and @backup_facts != []}
          id="overview-backup-status"
          class="flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-base-content/70"
        >
          <.icon name="hero-shield-check" class="size-4 shrink-0 text-success-ink" />
          <span class="font-medium text-base-content/80">{gettext("Backups")}</span>
          <%= for fact <- @backup_facts do %>
            <span aria-hidden="true">·</span>
            <span data-role="backup-fact" data-fact={fact.key}>{fact.text}</span>
          <% end %>
          <.link
            :if={@backup_unprotected?}
            navigate={~p"/editor/backups/setup"}
            data-role="open-setup"
            class="font-medium text-primary-ink hover:underline"
          >
            {gettext("Finish setting up backups")} <span aria-hidden="true">→</span>
          </.link>
          <.link
            navigate={~p"/editor/backups"}
            data-role="open-backups"
            class="font-medium text-primary-ink hover:underline"
          >
            {gettext("Open Backups")} <span aria-hidden="true">→</span>
          </.link>
        </p>
      </div>
    </Layouts.console>
    """
  end

  attr :tile, :map, required: true

  defp tile(assigns) do
    ~H"""
    <div id={"overview-#{@tile.key}"} class={["card card-pad flex flex-col gap-2", @tile.pos]}>
      <div class="text-base-content/50">
        <.icon name={@tile.icon} class="h-3.5 w-3.5" />
      </div>
      <p class="text-xs font-medium uppercase tracking-wide text-base-content/70">{@tile.title}</p>
      <%= cond do %>
        <% tile_state(@tile) == :restricted -> %>
          <%!-- An admin-only feature seen by an editor (#1825): say what it
                is and who runs it, rather than a bare "—" under an icon. --%>
          <p class="text-sm text-base-content/80">{@tile.description}</p>
          <p class="text-xs text-base-content/60">
            {gettext("Admins manage this. Ask one if you need a change.")}
          </p>
        <% tile_state(@tile) == :empty -> %>
          <p class="text-sm font-medium">{@tile.empty}</p>
          <p class="text-xs text-base-content/60">{@tile.description}</p>
          <.link
            navigate={@tile.path}
            class="mt-auto pt-1 text-xs font-medium text-primary-ink hover:underline"
          >
            {@tile.cta} <span aria-hidden="true">→</span>
          </.link>
        <% true -> %>
          <%!-- One line on purpose: the tests match the number as `>N<`. --%>
          <p :if={number?(@tile)} class="text-3xl font-semibold tabular-nums">{@tile.value || "—"}</p>
          <p :if={@tile.subtitle} class="text-xs text-base-content/60">{@tile.subtitle}</p>
          <p
            :if={@tile[:description]}
            class={[
              if(@tile.value,
                do: "text-xs text-base-content/60",
                else: "text-sm text-base-content/80"
              )
            ]}
          >
            {@tile.description}
          </p>
          <%!-- A part of the tile with nothing in it yet (#1841): said in
                words, with the first step for someone who may take it. --%>
          <div :if={@tile[:note]} id={"overview-#{@tile.key}-note"} class="text-xs">
            <p class="font-medium text-base-content/80">{@tile.note.text}</p>
            <.link
              :if={@tile.note[:path]}
              navigate={@tile.note.path}
              class="font-medium text-primary-ink hover:underline"
            >
              {@tile.note.cta} <span aria-hidden="true">→</span>
            </.link>
          </div>
          <%!-- A tile may name where its link goes (#1841); the generic "Open"
                takes the tile's title as its accessible name instead. --%>
          <.link
            :if={@tile.path}
            navigate={@tile.path}
            aria-label={!@tile[:link_label] && gettext("Open %{title}", title: @tile.title)}
            class="mt-auto pt-1 text-xs font-medium text-primary-ink hover:underline"
          >
            {@tile[:link_label] || gettext("Open")} <span aria-hidden="true">→</span>
          </.link>
      <% end %>
    </div>
    """
  end

  # `:restricted` — the tile's number is admin-only and this viewer is not one
  # (the metric is `nil` and the tile says so); `:empty` — nothing set up yet,
  # so the tile offers the first step instead of a lone 0.
  defp tile_state(%{restricted?: true}), do: :restricted
  defp tile_state(%{value: 0, empty: empty}) when is_binary(empty), do: :empty
  defp tile_state(_tile), do: :value

  # The big number, or "—" when there is none and nothing better to say.
  defp number?(tile), do: not is_nil(tile.value) or !tile[:description]

  # The eight outer tiles: grid positions are fixed per domain, values come
  # from the metrics. `value: nil` renders as “—” (coverage on a single-locale
  # site) unless the tile carries a `description` to show instead; an
  # admin-only number seen by an editor is `restricted?` and says who runs the
  # feature (#1825). An `empty` sentence replaces a 0 with the first step.
  @tile_order [
    :translations,
    :analytics,
    :media,
    :webhooks,
    :forms,
    :structure,
    :calendar,
    :settings
  ]

  # Only the name and the reason atom reach the socket — never the experiment
  # structs, which carry every variant's patch. The English sentence
  # `Health.blocked_reason/1` also returns is for the terminal; this surface
  # phrases its own so the strip translates (#1008).
  #
  # `experiments_off?` is the site-wide half, kept separate from the per-row
  # reasons: `Health` deliberately no longer folds the deployment switch into a
  # per-experiment verdict, because doing so said the same thing on every row
  # and hid the real reasons behind it.
  defp assign_blocked_experiments(socket) do
    if socket.assigns.admin? do
      org_id = socket.assigns.current_org.id

      # Back through `Experiments.blocked/1` rather than re-deriving it here
      # (#1114): it is the single entry point, and it short-circuits when the
      # deployment switch is off so a disabled site pays neither the
      # running-set load nor a lookup per experiment. `switched_off?/1` is the
      # site-wide half, and reads the same cache.
      socket
      |> assign(
        :blocked_experiments,
        Enum.map(KilnCMS.Experiments.blocked(org_id), &blocked_row/1)
      )
      |> assign(:experiments_off?, KilnCMS.Experiments.switched_off?(org_id))
    else
      socket
      |> assign(:blocked_experiments, [])
      |> assign(:experiments_off?, false)
    end
  rescue
    # The overview must render even when the experiments layer cannot answer.
    # Same posture as `Experiments.running/1`, and logged for the same reason.
    error ->
      Logger.warning("Overview could not check experiment health: #{Exception.message(error)}")

      socket
      |> assign(:blocked_experiments, [])
      |> assign(:experiments_off?, false)
  end

  # Restored to the function it documents — a later insertion split it from
  # `assign_backup_warning/1` and left this reading as though the experiment
  # check were the cheap one (#1008 review).
  #
  # Reads the backup manifest (one small file) and a few run rows per
  # component (#2219). Computed at mount rather than per render, and only the
  # two values the strip needs, so the whole `Backups.status/0` map isn't held
  # in the socket for a banner that is usually absent.

  # Where backups stand, under a strip's headline (part of #2231): the
  # schedule, the last verified backup and the off-site copy, from
  # `BackupComponents.status_facts/1`. A fact that needs fixing is marked;
  # the links below the facts are where to fix it.
  attr :facts, :list, required: true

  defp backup_facts(assigns) do
    ~H"""
    <ul
      :if={@facts != []}
      data-role="backup-facts"
      class="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-xs text-base-content/70"
    >
      <li
        :for={fact <- @facts}
        data-role="backup-fact"
        data-fact={fact.key}
        data-ok={to_string(fact.ok?)}
        class="inline-flex items-center gap-1"
      >
        <.icon
          :if={fact.ok? == false}
          name="hero-exclamation-circle"
          class="size-3.5 shrink-0 text-warning-ink"
        />
        <.icon
          :if={fact.ok? == true}
          name="hero-check-circle"
          class="size-3.5 shrink-0 text-success-ink"
        />
        <span class={fact.ok? == false && "font-medium text-base-content"}>{fact.text}</span>
      </li>
    </ul>
    """
  end

  # The off-site fact needs fixing: the strip links to the Destinations tab.
  defp offsite_to_fix?(facts), do: Enum.any?(facts, &(&1.key == :offsite and &1.ok? == false))

  # The two ways forward from a backup strip (#1772): the panel (back up now,
  # read the manifest) and the operator guide that owns the schedule.
  @backup_guide_url "https://github.com/The-Verscienta/kiln_cms/blob/main/docs/backups.md"

  # With in-app schedules (part of #2219), a third: the Schedule tab. On the
  # never-backed-up strip only, the setup page first (part of #2231): the
  # alarm strip is about a backup that broke, which setup doesn't fix.
  attr :scheduled?, :boolean, default: false
  attr :setup?, :boolean, default: false
  attr :offsite?, :boolean, default: false

  defp backup_strip_links(assigns) do
    assigns = assign(assigns, :guide_url, @backup_guide_url)

    ~H"""
    <span class="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-xs font-medium">
      <.link
        :if={@setup?}
        navigate={~p"/editor/backups/setup"}
        data-role="open-setup"
        class="underline"
      >
        {gettext("Set up backups")}
      </.link>
      <.link navigate={~p"/editor/backups"} data-role="open-backups" class="underline">
        {gettext("Open Backups")}
      </.link>
      <.link
        :if={@scheduled?}
        navigate={~p"/editor/backups/schedules"}
        data-role="open-schedule"
        class="underline"
      >
        {gettext("Open the schedule")}
      </.link>
      <.link
        :if={@offsite?}
        navigate={~p"/editor/backups/destinations"}
        data-role="open-destinations"
        class="underline"
      >
        {gettext("Check off-site destinations")}
      </.link>
      <a
        href={@guide_url}
        target="_blank"
        rel="noopener"
        data-role="backup-guide"
        class="underline"
      >
        {gettext("How scheduled backups are set up")}
        <span class="sr-only">{gettext("(opens in a new tab)")}</span>
      </a>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :icon, :string, required: true

  attr :tone_class, :string,
    required: true,
    doc: """
    Border/background utilities, passed as a LITERAL from the call site. Not
    built from a tone name: Tailwind's JIT only emits a class it can see spelled
    out in source, so an interpolated `border-<tone>/30` would compile to markup with no CSS
    behind it (#1116).
    """

  attr :icon_class, :string, required: true
  attr :navigate, :string, default: nil
  slot :inner_block, required: true

  # An alert strip above the overview grid.
  #
  # A strip rather than a ninth tile: the grid is a fixed 3×3 with the centre
  # taken, and an alert wants to be read before the eight steady-state numbers
  # rather than alongside them.
  #
  # Rendered as a link when `navigate` is given and a plain `div` otherwise —
  # which is the one place the two strips legitimately differ, so the hover
  # state belongs to the navigable variant only rather than being an
  # inconsistency to reconcile.
  defp overview_strip(assigns) do
    ~H"""
    <.link
      :if={@navigate}
      id={@id}
      navigate={@navigate}
      class={["flex items-start gap-3 rounded-lg border p-4", @tone_class]}
    >
      <.icon name={@icon} class={["mt-0.5 size-5 shrink-0", @icon_class]} />
      <span class="min-w-0">{render_slot(@inner_block)}</span>
    </.link>
    <div
      :if={is_nil(@navigate)}
      id={@id}
      class={["flex items-start gap-3 rounded-lg border p-4", @tone_class]}
    >
      <.icon name={@icon} class={["mt-0.5 size-5 shrink-0", @icon_class]} />
      <div class="min-w-0">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  # Only the name and the reason atom reach the socket — never the experiment
  # struct, which carries every variant's patch. The English sentence
  # `blocked_reason/1` also returns is for the terminal; this surface phrases
  # its own so the strip translates.
  defp blocked_row({experiment, {reason, _sentence}}), do: {experiment.name, reason}

  # One phrase per reason atom, shared with the experiments panel (#1087) —
  # `KilnCMSWeb.ExperimentPhrases`, so the two surfaces cannot grow separate lists.
  defp blocked_headline(reason), do: KilnCMSWeb.ExperimentPhrases.blocked_headline(reason)

  # Provenance is on by default (#1929), and an install upgraded without a key
  # serves every artifact `unsigned`. Platform-admin only, like the backup
  # strip: the key is instance-wide, and neither the variable nor the button is
  # something an org admin can act on.
  #
  # A revoked key is its own strip with no "Generate" button: the generated key
  # cannot replace a mounted one, and is the revoked one when nothing is mounted.
  defp assign_provenance_warning(socket) do
    status =
      if socket.assigns.platform_admin? and KilnCMS.Provenance.enabled?(),
        do: KilnCMS.Provenance.key_status(),
        else: :available

    revoked_key =
      case status do
        {:revoked, key_id} -> key_id
        _other -> nil
      end

    socket
    |> assign(
      :provenance_unsigned?,
      status in [:missing, :undecryptable, :unverified, :unconfirmed_mail_key]
    )
    |> assign(:provenance_undecryptable?, status == :undecryptable)
    |> assign(:provenance_unverified?, status == :unverified)
    |> assign(:provenance_mail_key?, status == :unconfirmed_mail_key)
    |> assign(:provenance_revoked_key, revoked_key)
    |> assign(
      :provenance_both_advice,
      if(socket.assigns.platform_admin?,
        do: both_signatures_advice(KilnCMS.Provenance.both_signatures_problem())
      )
    )
  end

  # What to do about it, or nil when there is nothing wrong. Rotating is offered
  # only for a stored key that can be: a mounted one can't.
  defp both_signatures_advice(nil), do: nil

  defp both_signatures_advice(problem) do
    rotatable? = is_nil(KilnCMS.Provenance.MlDsaKey.state().rotation_refusal)
    KilnCMSWeb.ContentSigningPhrases.ml_dsa_advice(problem, rotatable?)
  end

  # Platform admins only (#2219): the strips are theirs alone, and the status
  # reads the run history as well as the manifest, which nobody else's home
  # page should pay for. `backup_overdue?` is some component never backed up,
  # failed or stale (a component never backed up is stale): only then do the
  # alarm's schedule lines apply (#3005).
  defp assign_backup_warning(%{assigns: %{platform_admin?: true}} = socket) do
    status = KilnCMS.Backups.status()

    socket
    |> assign(:backup_state, backup_state(status))
    |> assign(:backup_overdue?, status.stale? or status.failed?)
    |> assign(:backup_headline, backup_headline(status))
    |> assign(:backup_scheduled?, backup_scheduled?(status))
    |> assign(:backup_next_at, backup_next_at(status))
    |> assign(:backup_facts, status_facts(status))
  end

  defp assign_backup_warning(socket) do
    socket
    |> assign(:backup_state, :ok)
    |> assign(:backup_overdue?, false)
    |> assign(:backup_headline, [])
    |> assign(:backup_scheduled?, false)
    |> assign(:backup_next_at, nil)
    |> assign(:backup_facts, [])
  end

  # The quiet line's "Finish setting up backups" link (#3847): a backup ran
  # and nothing alarms, but the setup page wouldn't say "protected" yet (no
  # off-site copy, an untested destination, a component off any schedule).
  # Asked only where the line shows. The read is `Setup.read_input/2`, the
  # setup page's own, with the destinations read as this admin; it reads the
  # manifest again and a few rows, so it runs in a task after the connected
  # mount, with a timeout. Until it answers, and when it times out or
  # crashes, the line stays as it was. "Not now" for off-site copies lives
  # only in the setup page's URL, so here it is never chosen: a local-only
  # setup shows the link too.
  @setup_timeout_ms 5_000

  defp assign_backup_setup_link(
         %{assigns: %{platform_admin?: true, backup_state: :ok, backup_facts: [_ | _]}} = socket
       ) do
    socket = socket |> assign(:backup_unprotected?, false) |> assign(:setup_ref, nil)

    if connected?(socket) do
      user = socket.assigns.current_user
      reader = setup_reader()
      ref = make_ref()
      Process.send_after(self(), {:setup_timeout, ref}, setup_timeout_ms())

      socket
      |> assign(:setup_ref, ref)
      |> start_async(:backup_setup, fn -> reader.(user) end)
    else
      socket
    end
  end

  defp assign_backup_setup_link(socket),
    do: socket |> assign(:backup_unprotected?, false) |> assign(:setup_ref, nil)

  # A result that lands after the timeout, or for an admin no longer one, is
  # dropped.
  @impl true
  def handle_async(:backup_setup, {:ok, data}, %{assigns: %{setup_ref: ref}} = socket)
      when not is_nil(ref) do
    socket = assign(socket, :setup_ref, nil)

    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket),
      do: {:noreply, assign(socket, :backup_unprotected?, unprotected?(data))},
      else: {:noreply, assign(socket, :backup_unprotected?, false)}
  end

  def handle_async(:backup_setup, _result, socket),
    do: {:noreply, assign(socket, :setup_ref, nil)}

  @impl true
  def handle_info({:setup_timeout, ref}, %{assigns: %{setup_ref: ref}} = socket)
      when not is_nil(ref) do
    {:noreply, socket |> assign(:setup_ref, nil) |> cancel_async(:backup_setup)}
  end

  def handle_info({:setup_timeout, _stale}, socket), do: {:noreply, socket}

  defp unprotected?(data) do
    input = %{
      status: data.status,
      cron: data.cron,
      destinations: data.destinations,
      env_remote?: data.env_remote?,
      offsite_later?: false,
      offsite_alarm?: offsite_headline(data.status.offsite) != nil
    }

    Setup.protected(Setup.steps(input), input) != :yes
  end

  # `config :kiln_cms, KilnCMSWeb.OverviewLive, setup_reader: ...,
  # setup_timeout_ms: ...`: seams for the tests.
  defp setup_reader, do: Keyword.get(overview_config(), :setup_reader, &Setup.read_input/1)

  defp setup_timeout_ms,
    do: Keyword.get(overview_config(), :setup_timeout_ms, @setup_timeout_ms)

  defp overview_config, do: Application.get_env(:kiln_cms, __MODULE__, [])

  # When the next scheduled backup of the components the strip is about (one
  # never backed up, failed or stale) is, or nil unless EVERY one of them has
  # a schedule that runs here: not `status.next_at`, which may be a schedule
  # of a healthy component, and not the one component that is scheduled when
  # another isn't (that one is the sentence naming the tab and cron).
  defp backup_next_at(status) do
    next_ats =
      status.components
      |> Enum.filter(fn {_component, cs} -> cs.never? or cs.failed? or cs.stale? end)
      |> Enum.map(fn {_component, cs} -> cs.next_at end)

    if next_ats != [] and Enum.all?(next_ats, &match?(%DateTime{}, &1)),
      do: Enum.min(next_ats, DateTime),
      else: nil
  end

  # An enabled in-app backup schedule exists (part of #2219).
  defp backup_scheduled?(%{schedules: schedules}) when is_list(schedules),
    do: Enum.any?(schedules, & &1.schedule.enabled)

  defp backup_scheduled?(_status), do: false

  # Per component (#2219).
  #
  # `:never` — no component has ever been backed up or tried: a deployment
  # that has not had its first backup, which on day one is expected rather
  # than an incident.
  #
  # `:alarm` — any component that failed, went stale or was never backed up
  # while another was. NOT `stale?` alone: a backup that failed five minutes
  # ago is not stale — it is recent and worthless — and gating on age let the
  # overview stay clean while `/editor/backups` said "The last backup failed".
  # Same trap as `BackupLive.alarming?/1`; it needed fixing in both places.
  # A backup that reached only some of its off-site destinations is the alarm
  # too (#2220), however fresh, and so is retention that was skipped or
  # stopped part-way (#2487): the backups pile up behind a green strip. So is
  # a destination no backup has reached lately (#2229). The alarm is
  # `Setup.alarm?/2`, the one predicate the Backups tab's red headline and
  # the setup page's "protected" ask too (part of #2231).
  defp backup_state(status) do
    cond do
      Enum.all?(status.components, fn {_component, cs} -> cs.never? end) -> :never
      Setup.alarm?(status, offsite_headline(status.offsite) != nil) -> :alarm
      true -> :ok
    end
  end

  # "71 published · 1 draft · 3 media items". Published, drafts and media are
  # always counted (a zero is information); "in review" only when there is
  # something in it. An empty site says so in words instead of a row of zeros.
  defp summary_line(by_state, total, media_count) do
    published = Map.get(by_state, :published, 0)
    in_review = Map.get(by_state, :in_review, 0)
    drafts = Map.get(by_state, :draft, 0)

    if total == 0 and media_count == 0 do
      gettext("Nothing written or uploaded yet.")
    else
      [
        ngettext("%{count} published", "%{count} published", published),
        in_review > 0 && ngettext("%{count} in review", "%{count} in review", in_review),
        ngettext("%{count} draft", "%{count} drafts", drafts),
        ngettext("%{count} media item", "%{count} media items", media_count)
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" · ")
    end
  end

  # One line per component that needs attention, naming it (#2219).
  # Then the off-site line, when the last backup was partly off-site (#2220),
  # one per destination no backup has reached lately (#2229), and one per
  # place where retention was skipped or stopped (#2487).
  defp backup_headline(status) do
    components =
      for component <- status.expected,
          cs = status.components[component],
          cs.failed? or cs.stale?,
          do: component_headline(backup_component(component), cs)

    offsite =
      case offsite_headline(status.offsite) do
        nil -> []
        line -> [line]
      end

    components ++
      offsite ++
      Enum.map(freshness_lines(status), & &1.text) ++
      Enum.map(retention_lines(status), & &1.text)
  end

  defp backup_component(:db), do: gettext("database")
  defp backup_component(:media), do: gettext("media")

  defp component_headline(component, %{failed?: true}),
    do: gettext("The last %{component} backup failed.", component: component)

  defp component_headline(component, %{last_good: %{at: at}}) do
    # Hours below a day: `DateTime.diff(:day)` truncates, so a deployment with
    # `BACKUP_STALE_AFTER_HOURS` under 24 rendered "The last backup was 0 days
    # ago" — a sentence that reads as a bug rather than a warning.
    hours = DateTime.diff(DateTime.utc_now(), at, :hour)

    if hours < 24 do
      ngettext(
        "The last %{component} backup was %{count} hour ago.",
        "The last %{component} backup was %{count} hours ago.",
        hours,
        count: hours,
        component: component
      )
    else
      days = div(hours, 24)

      ngettext(
        "The last %{component} backup was %{count} day ago.",
        "The last %{component} backup was %{count} days ago.",
        days,
        count: days,
        component: component
      )
    end
  end

  defp component_headline(component, _never),
    do: gettext("No %{component} backup has been recorded.", component: component)

  defp tiles(assigns), do: Enum.map(@tile_order, &tile_spec(&1, assigns))

  defp tile_spec(:translations, assigns) do
    %{
      key: :translations,
      icon: "hero-language",
      pos: "lg:col-start-1 lg:row-start-1",
      title: gettext("Translations"),
      value: assigns.coverage && "#{assigns.coverage.pct}%",
      subtitle:
        if(assigns.coverage,
          do:
            gettext("%{covered} of %{total} fully translated",
              covered: assigns.coverage.covered,
              total: assigns.coverage.total
            ),
          else: gettext("single-locale site")
        ),
      path: length(I18n.locales()) > 1 && ~p"/editor/translations"
    }
  end

  defp tile_spec(:analytics, assigns) do
    %{
      key: :analytics,
      icon: "hero-chart-bar",
      pos: "lg:col-start-2 lg:row-start-1",
      title: gettext("Analytics & search"),
      value: assigns.views,
      subtitle: gettext("recorded content views"),
      path: ~p"/editor/analytics"
    }
  end

  defp tile_spec(:media, assigns) do
    %{
      key: :media,
      icon: "hero-photo",
      pos: "lg:col-start-3 lg:row-start-1",
      title: gettext("Media"),
      value: assigns.media_count,
      subtitle: gettext("items in the library"),
      path: ~p"/media"
    }
  end

  defp tile_spec(:webhooks, assigns) do
    %{
      key: :webhooks,
      icon: "hero-bolt",
      pos: "lg:col-start-1 lg:row-start-2",
      title: gettext("Webhooks"),
      # The same sentence the sidebar's Webhooks entry carries (ConsoleNav).
      description: gettext("Signed POSTs to other services when content changes."),
      restricted?: is_nil(assigns.webhooks),
      value: assigns.webhooks && assigns.webhooks.active,
      subtitle:
        assigns.webhooks &&
          gettext("%{failed} failed in 24h · %{disabled} auto-disabled",
            failed: assigns.webhooks.failed_24h,
            disabled: assigns.webhooks.disabled
          ),
      # Keyed on endpoints *existing*, not on active ones: a site whose only
      # endpoint was auto-disabled has something to fix, not nothing set up.
      empty: assigns.webhooks && assigns.webhooks.total == 0 && gettext("No webhooks yet"),
      cta: gettext("Add a webhook"),
      path: assigns.webhooks && ~p"/editor/webhooks"
    }
  end

  defp tile_spec(:forms, assigns) do
    %{
      key: :forms,
      icon: "hero-clipboard-document-list",
      pos: "lg:col-start-3 lg:row-start-2",
      title: gettext("Forms"),
      # The same sentence the sidebar's Forms entry carries (ConsoleNav).
      description: gettext("Public forms and the submissions they collect."),
      restricted?: is_nil(assigns.forms),
      value: assigns.forms && assigns.forms.forms,
      subtitle:
        assigns.forms && gettext("%{count} submissions this week", count: assigns.forms.recent),
      empty: gettext("No forms yet"),
      cta: gettext("Create a form"),
      path: assigns.forms && ~p"/editor/forms"
    }
  end

  defp tile_spec(:structure, assigns) do
    %{
      key: :structure,
      icon: "hero-cube",
      pos: "lg:col-start-1 lg:row-start-3",
      title: gettext("Structure"),
      value: assigns.types_count,
      subtitle:
        if(assigns.fields_count,
          do:
            gettext("content types · %{fields} fields · %{terms} taxonomy terms",
              fields: assigns.fields_count,
              terms: assigns.taxonomy_terms
            ),
          else: gettext("content types · %{terms} taxonomy terms", terms: assigns.taxonomy_terms)
        ),
      # No terms yet is said, not left as a "0" to puzzle over (#1841).
      note:
        assigns.taxonomy_terms == 0 &&
          %{
            text: gettext("No taxonomy terms yet"),
            cta: gettext("Add terms"),
            path: assigns.can_add_terms? && ~p"/editor/taxonomy"
          },
      # `fields_count` is the admin-only number, so it doubles as "this viewer
      # can open the types screen", the same split the path makes.
      link_label:
        if(assigns.fields_count,
          do: gettext("Manage content types"),
          else: gettext("Manage taxonomy")
        ),
      path: if(assigns.fields_count, do: ~p"/editor/types", else: ~p"/editor/taxonomy")
    }
  end

  defp tile_spec(:calendar, assigns) do
    %{
      key: :calendar,
      icon: "hero-calendar-days",
      pos: "lg:col-start-2 lg:row-start-3",
      title: gettext("Calendar"),
      value: assigns.upcoming,
      subtitle: gettext("transitions in the next 7 days"),
      path: ~p"/editor/calendar"
    }
  end

  defp tile_spec(:settings, assigns) do
    %{
      key: :settings,
      icon: "hero-cog-6-tooth",
      pos: "lg:col-start-3 lg:row-start-3",
      title: gettext("Settings & keys"),
      # Shown in place of the platform-admin-only key count (#1825); the
      # sentence the sidebar's Settings entry already carries.
      description:
        is_nil(assigns.keys_count) && gettext("Every settings screen, and what each one is for."),
      value: if(assigns.keys_count == :hidden, do: "—", else: assigns.keys_count),
      subtitle: keys_subtitle(assigns),
      path: if(assigns.keys_count, do: ~p"/editor/api-keys", else: ~p"/editor/settings")
    }
  end

  defp keys_subtitle(%{keys_count: nil}), do: nil

  defp keys_subtitle(%{keys_count: :hidden} = assigns),
    do:
      gettext("API keys hidden while the console shares an origin · %{count} plugins active",
        count: assigns.plugins_count
      )

  defp keys_subtitle(assigns),
    do: gettext("API keys · %{count} plugins active", count: assigns.plugins_count)
end
