defmodule KilnCMSWeb.InboxLive do
  @moduledoc """
  The notification inbox (`/editor/inbox`, #1320) — everything the console has
  told this editor about, newest first, with mark-read and mark-all-read.

  The list the bell's dropdown is a window onto: same rows, same deep links,
  no cap. Rows are read under the signed-in user as the actor, and
  `KilnCMS.Notifications.Notification`'s read policy is self-only with no admin
  bypass, so this page cannot show anybody else's inbox.

  ## Every row is a link into the work

  A notification whose only content is its own text is a worse email. So each
  row navigates to the thing it concerns, via
  `KilnCMS.Notifications.Link.editor_path/1`: the document for a lifecycle
  event, and for a comment or a block-anchored task the document plus
  `?comment=<block_id>`, which `ContentEditorLive` reads at mount to open that
  block's thread. That param is the console's only durable block anchor —
  heading `id`s exist solely in public delivery, and the editor's own block
  cards are keyed by position — see that module.

  ## Read items stay

  `?filter=unread` narrows to what is outstanding, but `all` is the default:
  the inbox is a record of what happened, and a list that empties itself takes
  each item's deep link with it. Marking read is therefore reversible from the
  same row.

  ## Other sites, as a count and a link

  The list is one site's. A push is not: it reaches every device of a user's
  and opens the site the device subscribed on, so this page also says which of
  their other sites have something unread
  (`KilnCMS.Notifications.unread_on_other_sites/2`), never what it is.
  """
  use KilnCMSWeb, :live_view

  @behaviour KilnCMSWeb.LiveNotifications

  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.Link
  alias KilnCMSWeb.NotificationText

  # One page's worth. Deliberately not paginated: an editor's notification
  # history is read at the top or not at all, and a "load more" on a list
  # whose whole job is to be dismissed is a control nobody presses. The window
  # is generous enough that hitting the end means the backlog is real.
  @window 100

  # No load here: `handle_params/3` always runs straight after `mount/3` and
  # has to read the filter anyway, so a read in both was two identical pairs
  # of queries on every page load.
  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Inbox"))
     |> assign(:filter, :all)
     # The console this page is read on, which a row's link is compared
     # against (`Link.destination/2`): the same URI the bell compares.
     |> assign(:host_uri, socket.host_uri)
     |> load_other_sites()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> assign(:filter, filter_param(params["filter"])) |> load_notifications()}
  end

  # `all` is the default because a filter that hides rows by default hides
  # what happened — the same call `TaskLive` makes about its own scopes.
  defp filter_param("unread"), do: :unread
  defp filter_param(_all_or_unknown), do: :all

  # Called by `KilnCMSWeb.LiveNotifications`' hook when a notification lands or
  # is read in another session, instead of a `handle_info/2` clause — see that
  # module on why the hook halts.
  @impl KilnCMSWeb.LiveNotifications
  def notifications_changed(socket), do: socket |> load_notifications() |> load_other_sites()

  @impl true
  def handle_event("mark-read", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, mark(socket, id, &Notifications.mark_notification_read/2)}
  end

  def handle_event("mark-unread", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, mark(socket, id, &Notifications.mark_notification_unread/2)}
  end

  # No reload after the sweep — see `mark/3`.
  def handle_event("mark-all-read", _params, socket) do
    case Notifications.mark_all_read(socket.assigns.current_user, socket.assigns.current_org) do
      {:ok, marked} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           ngettext(
             "Marked %{count} notification read",
             "Marked %{count} notifications read",
             marked
           )
         )}

      {:error, _errors} ->
        {:noreply,
         put_flash(socket, :error, gettext("Some notifications could not be marked read."))}
    end
  end

  # The guards above are half of #764; the other half — the catch-all that
  # turns an unmatched shape into a no-op instead of a FunctionClauseError —
  # is injected into every Kiln LiveView by `KilnCMSWeb.MalformedEvent`, so
  # this module deliberately has none of its own.

  # The id comes from the client, so it is looked up rather than trusted: the
  # read is authorized as this user, and the resource's self-only policy means
  # another user's id simply is not found.
  #
  # Both calls carry the tenant. Under strict tenancy a tenant-less read of
  # this org-scoped resource is refused outright, and the `else` below would
  # have turned every click into a silent no-op.
  #
  # And no reload afterwards. A successful mark is announced on this user's
  # topic (`KilnCMS.Notifications.Changes.Announce`), and this page is
  # subscribed to it like every console page — so the list *and* the bell
  # re-read once, from that. A reload here as well was the same two queries
  # again a moment later.
  defp mark(socket, id, fun) do
    actor = socket.assigns.current_user
    tenant = socket.assigns.current_org

    with {:ok, notification} <- Notifications.get_notification(id, actor: actor, tenant: tenant),
         {:ok, _updated} <- fun.(notification, actor: actor, tenant: tenant) do
      socket
    else
      _refused -> socket
    end
  end

  defp load_notifications(socket) do
    user = socket.assigns.current_user
    org = socket.assigns.current_org

    platform_alerts = Notifications.unread_platform_alert_count(user, org)

    socket
    |> assign(:notifications, visible(user, org, socket.assigns.filter))
    |> assign(:unread_count, Notifications.unread_count(user, org))
    |> assign(:platform_alert_count, platform_alerts)
    |> assign(:platform_alerts_url, platform_alerts > 0 && Link.platform_alerts_url())
  end

  # One count per other site, so not on the disconnected render, nor when the
  # filter changes: at mount, and when this user's notifications change on any
  # site (the topic is the user's, not the site's). `:unknown` until then, so
  # an empty list doesn't claim there is nothing anywhere.
  defp load_other_sites(socket) do
    %{current_user: user, current_org: org} = socket.assigns

    assign(
      socket,
      :other_sites,
      if(connected?(socket), do: Notifications.unread_on_other_sites(user, org), else: :unknown)
    )
  end

  # The unread filter reads the unread action rather than filtering the window
  # in memory: a backlog longer than `@window` would otherwise hide the oldest
  # unread items behind newer read ones, which is precisely the case the filter
  # exists for.
  defp visible(user, org, :unread), do: Notifications.recent_unread(user, org, @window)
  defp visible(user, org, :all), do: Notifications.recent(user, org, @window)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:inbox}
      container_class="mx-auto max-w-3xl"
    >
      <div class="space-y-4">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <h1 class="text-2xl font-semibold">{gettext("Inbox")}</h1>
          <button
            :if={@unread_count > 0}
            type="button"
            phx-click="mark-all-read"
            class="btn btn-sm btn-default"
          >
            {gettext("Mark all read")}
          </button>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <.link
            :for={
              {value, label} <- [
                {:all, gettext("All")},
                {:unread, unread_label(@unread_count)}
              ]
            }
            patch={filter_path(value)}
            class={[
              "rounded-full border px-2.5 py-0.5 text-xs",
              @filter == value && "border-primary bg-primary/10 text-primary-ink",
              @filter != value && "border-base-content/20 hover:bg-base-200"
            ]}
          >
            {label}
          </.link>
        </div>

        <%!-- Platform alerts, outside the default console: a count and a
              link there, never a row (#2642; see
              `Notifications.unread_platform_alert_count/2`). --%>
        <a
          :if={@platform_alert_count > 0}
          id="inbox-platform-alerts"
          href={@platform_alerts_url}
          class="card flex items-center gap-3 p-4 hover:bg-base-200"
        >
          <.icon name="hero-shield-exclamation" class="size-5 shrink-0 text-warning-ink" />
          <span class="min-w-0 flex-1 space-y-0.5">
            <span class="block text-sm font-medium">
              {KilnCMSWeb.NotificationBell.platform_alerts_label(@platform_alert_count)}
            </span>
            <span class="block text-xs text-base-content/70">
              {gettext("Open them in the default site's console")}
            </span>
          </span>
          <.icon name="hero-arrow-top-right-on-square" class="size-4 shrink-0" />
        </a>

        <.other_sites other_sites={@other_sites} />

        <.empty_state
          :if={@notifications == []}
          id="inbox-empty"
          icon={empty_icon(@filter)}
          title={empty_title(@filter)}
        >
          {empty_message(@filter, @other_sites)}
          <:action :if={@filter == :unread}>
            <.link patch={filter_path(:all)} class="btn btn-sm btn-default">
              {gettext("Show all notifications")}
            </.link>
          </:action>
        </.empty_state>
        <div :if={@notifications != []} class="card divide-y divide-base-content/10">
          <.row
            :for={notification <- @notifications}
            notification={notification}
            host_uri={@host_uri}
          />
        </div>
      </div>
    </Layouts.console>
    """
  end

  attr :other_sites, :any,
    required: true,
    doc: "what `KilnCMS.Notifications.unread_on_other_sites/2` answered, or `:unknown`"

  # A plain `href`: each link is another console's host.
  defp other_sites(%{other_sites: {:named, sites}} = assigns) do
    assigns =
      assign(
        assigns,
        :sites,
        for(%{org: org} = site <- sites, do: Map.put(site, :url, Link.unread_inbox_url(org)))
      )

    ~H"""
    <ul id="inbox-other-sites" class="card divide-y divide-base-content/10">
      <li :for={site <- @sites}>
        <a
          id={"inbox-other-site-#{site.org.id}"}
          href={site.url}
          class="flex items-center gap-3 p-4 transition-colors hover:bg-base-200"
        >
          <.icon name="hero-building-office-2" class="size-5 shrink-0 text-base-content/70" />
          <span class="min-w-0 flex-1 space-y-0.5">
            <span class="block text-sm font-medium break-words">
              {ngettext("%{count} unread on %{site}", "%{count} unread on %{site}", site.count,
                site: site.org.name
              )}
            </span>
            <%!-- Two sites can share a name; no two share a host. --%>
            <span class="block truncate text-xs text-base-content/70">
              {URI.parse(site.url).host}
            </span>
          </span>
          <.icon name="hero-arrow-top-right-on-square" class="size-4 shrink-0" />
        </a>
      </li>
    </ul>
    """
  end

  defp other_sites(%{other_sites: :unnamed} = assigns) do
    ~H"""
    <p id="inbox-other-sites" class="card flex items-center gap-3 p-4 text-sm">
      <.icon name="hero-building-office-2" class="size-5 shrink-0 text-base-content/70" />
      {gettext(
        "You have unread notifications on another of your sites. Open that site's inbox to read them."
      )}
    </p>
    """
  end

  defp other_sites(assigns), do: ~H""

  attr :notification, :map, required: true

  attr :host_uri, :any,
    required: true,
    doc: "the page's `socket.host_uri`, for `Link.destination/2`"

  # The whole row is the link, with the read toggle beside it rather than
  # inside it: a button nested in an anchor is not a control any assistive
  # technology can describe, and clicking "mark unread" must not also navigate.
  defp row(assigns) do
    # A row on this same console navigates live; one on another console (a
    # registration notice read on another site's host) is a full page load.
    assigns =
      case Link.destination(assigns.notification, assigns.host_uri) do
        {:navigate, path} -> assign(assigns, navigate: path, href: nil)
        {:external, url} -> assign(assigns, navigate: nil, href: url)
      end

    ~H"""
    <div class={[
      "flex items-start gap-3 p-4",
      is_nil(@notification.read_at) && "bg-primary/5"
    ]}>
      <span
        class={[
          "mt-1.5 size-2 shrink-0 rounded-full",
          if(is_nil(@notification.read_at), do: "bg-primary", else: "bg-transparent")
        ]}
        aria-hidden="true"
      ></span>

      <.link
        navigate={@navigate}
        href={@href}
        class="min-w-0 flex-1 space-y-0.5"
      >
        <p class="flex flex-wrap items-baseline gap-x-2">
          <span class="text-sm font-medium">{NotificationText.headline(@notification)}</span>
          <%!-- `CoreComponents.ago/1` — the shared coarse "how long ago" the
                backup panel and the push-device list already use. The exact
                time rides along in `datetime` for anyone who needs it. --%>
          <time
            datetime={DateTime.to_iso8601(@notification.inserted_at)}
            class="text-xs text-base-content/50"
          >
            {ago(@notification.inserted_at)}
          </time>
        </p>
        <p class="truncate text-sm text-base-content/70">{@notification.title}</p>
        <%!-- A security row's excerpt is said in the reader's language
              from its `details` (#2642); every other row's is as stored. --%>
        <p
          :if={NotificationText.excerpt(@notification)}
          class="line-clamp-2 text-xs text-base-content/70 italic"
        >
          {NotificationText.excerpt(@notification)}
        </p>
      </.link>

      <button
        type="button"
        phx-click={if is_nil(@notification.read_at), do: "mark-read", else: "mark-unread"}
        phx-value-id={@notification.id}
        class="shrink-0 rounded-md px-2 py-1 text-xs text-base-content/60 hover:bg-base-200 hover:text-base-content"
      >
        {if is_nil(@notification.read_at), do: gettext("Mark read"), else: gettext("Mark unread")}
      </button>
    </div>
    """
  end

  defp filter_path(:unread), do: ~p"/editor/inbox?filter=unread"
  defp filter_path(_all), do: ~p"/editor/inbox"

  defp unread_label(0), do: gettext("Unread")
  defp unread_label(count), do: gettext("Unread (%{count})", count: count)

  defp empty_icon(:unread), do: "hero-check-circle"
  defp empty_icon(_all), do: "hero-inbox"

  defp empty_title(:unread), do: gettext("Nothing unread.")
  defp empty_title(_all), do: gettext("Your inbox is empty")

  defp empty_message(:unread, :none), do: gettext("You are all caught up.")
  defp empty_message(:unread, _elsewhere), do: gettext("You are all caught up on this site.")

  defp empty_message(_all, _other_sites),
    do: gettext("Review requests, comments, mentions and task assignments land here.")
end
