defmodule KilnCMSWeb.AdminAllowlistLive do
  @moduledoc """
  The site's admin allowlist (#2248): the IP addresses and ranges this site's
  console and sign-in may be reached from. Empty means off.

  Org-scoped like `/editor/ip-blocks`, and gated the same two ways: the
  `:admin_routes` live session's `:live_admin_required` hook, and the
  `KilnCMS.CMS.SiteAdminAllowlist` org-admin policy. Every client-bound event
  re-checks the policy too, because the socket outlives the mount-time check.

  ## Your address

  The page shows the address the HTTP gate admitted this page from (stamped
  into its LiveView session, `KilnCMSWeb.AdminAllowlist`) and, when it differs,
  the address the page's socket arrived from — a dual-stack network can show
  IPv4 to one and IPv6 to the other, and both gates check their own. Both go to
  the save as context, and the save refuses a list that does not admit both
  (`KilnCMS.CMS.Changes.RefuseAdminLockout`). "Add my address" adds each: the
  address itself for IPv4, its `/64` for IPv6.

  ## Also restrict sign-in

  A checkbox in the same form (#2493), on by default: whether the list gates
  the sign-in pages and the headless `POST /api/auth/sign_in` too. Turned off,
  members sign in from anywhere and the console stays behind the list. The
  form always sends it, and every save (Turn off included) writes it: `:save`
  is an upsert that resets an omitted `restrict_sign_in` to its default.

  ## Confirming a narrowing save (#2494)

  A save that would shut out anyone the active list admits (turning it on,
  turning "Also restrict sign-in" on, or leaving out a network) is held as
  **pending** (`KilnCMS.CMS.Changes.DeferNarrowingAdminAllowlist`): the active
  list keeps applying, and a banner shows the new one for 10 minutes. Its
  **Confirm** button is a plain form `POST /editor/admin-allowlist/confirm`
  (`KilnCMSWeb.AdminAllowlistController`), so the address checked against the
  new list is the HTTP request's; it carries the pending list's `pending_at`,
  so a list another admin saved in between is not confirmed unseen, and a signed
  token with the address of this page's socket
  (`KilnCMSWeb.AdminAllowlistConfirmation`, #3941), so the server checks both of
  your addresses. The token exists only once the page is connected. The button
  is disabled when the new list leaves out one of your addresses (the socket's
  too: the console's live pages check both). **Discard** drops the pending
  list. Any org admin may do either; the page hears every write
  (`AdminAllowlist.page_topic/1`), so another admin's pending list shows
  without a reload. A save that ends a list still waiting says so (#3941).

  An address in private or carrier-grade NAT space is usually a proxy's, so the
  page warns that listing it admits everyone behind it; and when a forwarding
  header arrived that nothing trusts, it says so and refuses to save a list. It
  does the same when the proxy in front names nobody on the page's socket
  (`KilnCMSWeb.Plugs.ClientIp.socket_access/2`, `:refused`): the console's live
  pages would be refused under any list, so neither Save nor Confirm goes ahead.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RefuseAdminLockout
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security.AdminAllowlist
  alias KilnCMS.Security.Cidr
  alias KilnCMSWeb.AdminAllowlist, as: Gate
  alias KilnCMSWeb.AdminAllowlistConfirmation
  alias KilnCMSWeb.Plugs.ClientIp

  @impl true
  def mount(_params, session, socket) do
    org_id = socket.assigns.current_org.id
    stamped = Gate.stamped_ip(session, org_id)
    seen = with {:ok, ip} <- ClientIp.socket_access_from(socket), do: ip
    {_resolved, untrusted?} = ClientIp.from_socket(socket)

    if connected?(socket),
      do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, AdminAllowlist.page_topic(org_id))

    {:ok,
     socket
     |> assign(:page_title, gettext("Admin allowlist"))
     |> assign(:client_ip, stamped)
     |> assign(:socket_ip, if(is_tuple(seen) and seen != stamped, do: seen))
     |> assign(:socket_refused?, seen == :refused)
     # What the confirm token vouches for, unfolded: `:socket_ip` is nil both
     # when the two agree and when the socket can't tell the client.
     |> assign(:live_address, if(connected?(socket), do: {:seen, seen}))
     |> assign(:untrusted_forwarding?, untrusted?)
     |> assign(:disabled?, AdminAllowlist.disabled?())
     |> load_list()}
  end

  # Another write to the list (#2494), this page's own included: refresh what
  # is active and pending, and leave the form as the admin is editing it.
  @impl true
  def handle_info(:admin_allowlist_saved, socket), do: {:noreply, load_row(socket)}

  # Anything else (a message an on_mount hook passes on) is not this page's.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("validate", %{"allowlist" => %{"cidrs" => text} = params}, socket)
      when is_binary(text) do
    {:noreply, assign(socket, :form, list_form(text, restrict_param(params)))}
  end

  def handle_event("save", %{"allowlist" => %{"cidrs" => text} = params}, socket)
      when is_binary(text) do
    restrict? = restrict_param(params)
    socket = assign(socket, :form, list_form(text, restrict?))
    save(socket, entries(text), restrict?, gettext("Admin allowlist saved."))
  end

  def handle_event("add_mine", _params, socket) do
    if can_save?(socket) do
      text = socket.assigns.form[:cidrs].value || ""

      missing =
        socket.assigns
        |> own_addresses()
        |> Enum.map(&Cidr.client_range/1)
        |> Enum.reject(&(is_nil(&1) or &1 in entries(text)))

      {:noreply,
       assign(
         socket,
         :form,
         list_form(Enum.join(entries(text) ++ missing, "\n"), form_restrict(socket))
       )}
    else
      {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  def handle_event("discard_pending", _params, socket) do
    with true <- can_save?(socket),
         {:ok, [row | _]} <-
           CMS.list_site_admin_allowlist(
             actor: socket.assigns.current_user,
             tenant: socket.assigns.current_org
           ),
         {:ok, _row} <-
           CMS.discard_site_admin_allowlist_pending(row,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.current_org,
             context: socket.assigns.security_context
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("The new list was discarded. The current list still applies."))
       |> load_list()}
    else
      false ->
        {:noreply, put_flash(socket, :error, forbidden_message())}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, error_message(error))}

      _no_row ->
        {:noreply, load_list(socket)}
    end
  end

  # Keeps "Also restrict sign-in" as the form shows it: the next list turned
  # on starts from the site's last choice.
  def handle_event("turn_off", _params, socket) do
    save(socket, [], form_restrict(socket), gettext("Admin allowlist turned off."))
  end

  defp save(socket, entries, restrict?, success) do
    if can_save?(socket) do
      context =
        Map.merge(socket.assigns.security_context, %{
          client_ip: socket.assigns.client_ip,
          socket_ip:
            if(socket.assigns.socket_refused?, do: :refused, else: socket.assigns.socket_ip),
          untrusted_forwarding?: socket.assigns.untrusted_forwarding?
        })

      # Both columns, always: see "Also restrict sign-in".
      case CMS.save_site_admin_allowlist(%{cidrs: entries, restrict_sign_in: restrict?},
             actor: socket.assigns.current_user,
             tenant: socket.assigns.current_org,
             context: context
           ) do
        {:ok, row} ->
          {:noreply, socket |> put_flash(:info, saved_flash(row, success)) |> load_list()}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, error_message(error))}
      end
    else
      {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  # A narrowing save is held, not applied: say so instead of "saved". Either
  # way it ended the list that was waiting, if one was: say that too (#3941).
  defp saved_flash(row, success) do
    dropped? = SiteAdminAllowlist.dropped_pending?(row)

    cond do
      SiteAdminAllowlist.pending(row) && dropped? ->
        held_message() <>
          " " <> gettext("It replaces the list that was waiting for confirmation.")

      SiteAdminAllowlist.pending(row) ->
        held_message()

      dropped? ->
        success <>
          " " <>
          gettext("The new list that was waiting for confirmation was dropped, not applied.")

      true ->
        success
    end
  end

  defp held_message,
    do:
      gettext(
        "Saved, but not applied yet: the new list leaves out networks the current one allows. Confirm it within 10 minutes from a network on the new list, or it lapses and the current list stays."
      )

  defp can_save?(socket) do
    CMS.can_save_site_admin_allowlist?(socket.assigns.current_user, %{cidrs: []},
      tenant: socket.assigns.current_org
    )
  end

  defp load_list(socket) do
    socket = load_row(socket)

    assign(
      socket,
      :form,
      list_form(Enum.join(socket.assigns.cidrs, "\n"), socket.assigns.restrict_sign_in?)
    )
  end

  # The active list and the pending one (#2494), without touching the form.
  defp load_row(socket) do
    {cidrs, restrict?, pending} =
      case CMS.list_site_admin_allowlist(
             actor: socket.assigns.current_user,
             tenant: socket.assigns.current_org
           ) do
        {:ok, [row | _]} ->
          {row.cidrs, row.restrict_sign_in != false, pending_of(row)}

        _none_or_refused ->
          {[], true, nil}
      end

    socket
    |> assign(:cidrs, cidrs)
    |> assign(:restrict_sign_in?, restrict?)
    |> assign(:pending, pending)
    |> then(&assign(&1, :confirm_token, confirm_token(&1.assigns)))
  end

  # What the banner needs: the pending list, and the row's `pending_at` for
  # the Confirm form to send back.
  defp pending_of(row) do
    with %{} = pending <- SiteAdminAllowlist.pending(row) do
      Map.put(pending, :saved_at, row.pending_at)
    end
  end

  # Signed when the page is rendered with a pending list, for the list it shows.
  defp confirm_token(%{pending: %{saved_at: saved_at}, live_address: {:seen, ip}} = assigns) do
    AdminAllowlistConfirmation.sign(
      assigns.current_user.id,
      assigns.current_org.id,
      saved_at,
      ip
    )
  end

  defp confirm_token(_nothing_pending_or_not_connected), do: nil

  defp list_form(text, restrict?),
    do: to_form(%{"cidrs" => text, "restrict_sign_in" => restrict?}, as: :allowlist)

  # Only an explicit "false" opens sign-in; a missing or unexpected value keeps
  # the stricter default.
  defp restrict_param(params), do: Map.get(params, "restrict_sign_in") not in ["false", false]

  defp form_restrict(socket),
    do: socket.assigns.form[:restrict_sign_in].value not in ["false", false]

  defp entries(text) do
    text
    |> String.split(["\n", "\r", ",", " ", "\t"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Your addresses the pending list leaves out: the HTTP request's and the
  # socket's, since the console's live pages check both.
  defp pending_excludes(%{pending: %{cidrs: cidrs}} = assigns),
    do: assigns |> own_addresses() |> Enum.reject(&AdminAllowlist.would_admit?(cidrs, &1))

  defp pending_excludes(_assigns), do: []

  defp own_addresses(%{client_ip: client_ip, socket_ip: socket_ip}),
    do: Enum.reject([client_ip, socket_ip], &is_nil/1)

  defp forbidden_message,
    do: gettext("You don't have permission to change this site's admin allowlist.")

  # The resource's messages are English strings fixed in its changes, so they
  # are mapped here, keyed on field + message, to gettext sentences. A message
  # that is not one of ours (a framework constraint) falls back to the
  # shared formatter, with the page's labels (#3865).
  defp error_message(%Ash.Error.Forbidden{} = error),
    do: ash_error_message(error, forbidden: forbidden_message())

  defp error_message(error) do
    errors = error |> Ash.Error.to_error_class() |> Map.get(:errors, [])

    case Enum.map(errors, &localised_error/1) do
      [] -> ash_error_message(error, fallback: gettext("The admin allowlist could not be saved."))
      messages -> messages |> Enum.uniq() |> Enum.join(" ")
    end
  end

  defp localised_error(error) do
    vars = Map.new(Map.get(error, :vars) || [])

    case {Map.get(error, :field), Map.get(error, :message)} do
      {:cidrs, "%{entry} is not an IP address or range"} ->
        gettext("%{entry} is not an IP address or range.", entry: vars[:entry])

      {:cidrs, "%{entry} is too broad"} ->
        gettext("%{entry} is too broad: use at least /8 for IPv4 or /16 for IPv6.",
          entry: vars[:entry]
        )

      {:cidrs, "%{entry} includes loopback"} ->
        gettext("%{entry} includes loopback (127.0.0.0/8 or ::1), which can't be listed.",
          entry: vars[:entry]
        )

      {:cidrs, "at most %{max} entries"} ->
        gettext("The list can hold at most %{max} entries.", max: vars[:max])

      {:cidrs, message} ->
        lockout_error(message, vars) || labelled_message(error)

      _other ->
        labelled_message(error)
    end
  end

  defp labelled_message(error) do
    ash_error_message(error,
      fallback: gettext("The admin allowlist could not be saved."),
      labels: %{
        cidrs: gettext("Allowed addresses and ranges"),
        restrict_sign_in: gettext("Also restrict sign-in"),
        pending_cidrs: false
      }
    )
  end

  # `RefuseAdminLockout`'s refusals, or nil for a message that is not one.
  defp lockout_error(message, vars) do
    [untrusted, unnamed, unknown, excluded, excluded_both] = RefuseAdminLockout.messages()

    case message do
      ^untrusted ->
        untrusted_message()

      ^unnamed ->
        unnamed_message()

      ^unknown ->
        gettext(
          "Your address could not be determined, so this list can't be checked against it. Reload the page and try again."
        )

      ^excluded ->
        gettext(
          "This list doesn't include your current address, %{ip}. Add it, or a range that contains it, so you aren't locked out.",
          ip: vars[:ip]
        )

      ^excluded_both ->
        gettext(
          "This list must include both of your current addresses, %{ip} and %{socket_ip}. Add them, or ranges that contain them, so you aren't locked out.",
          ip: vars[:ip],
          socket_ip: vars[:socket_ip]
        )

      _other ->
        nil
    end
  end

  defp untrusted_message do
    Enum.join(
      [
        gettext(
          "Kiln is seeing a proxy's address, not yours: a forwarding header arrived that nothing is configured to trust. Either Kiln runs behind a proxy that TRUSTED_PROXIES (or CLIENT_IP_HEADER) does not name, or a proxy on your side added the header. Fix that before turning on the admin allowlist."
        ),
        gettext(
          "If visitors connect to Kiln directly, with no proxy, load balancer or CDN in front of it, the fix is TRUSTED_PROXIES=none."
        )
      ],
      " "
    )
  end

  defp unnamed_message,
    do:
      gettext(
        "The proxy in front of Kiln didn't say where this page's live connection comes from, so any list would lock you out of the console. Check that TRUSTED_PROXIES lists only your proxies' own addresses, and that TRUSTED_PROXY_HEADER names the header your proxy writes. Then reload the page."
      )

  defp ip_text(ip), do: ip |> :inet.ntoa() |> to_string()

  defp family_note({_, _, _, _}),
    do:
      gettext(
        "You're connected over IPv4. If your network also uses IPv6, add its range too, or you may be refused when your browser switches."
      )

  defp family_note({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: family_note({0, 0, 0, 0})

  defp family_note(_ipv6),
    do:
      gettext(
        "You're connected over IPv6. If your network also uses IPv4, add its address too, or you may be refused when your browser switches."
      )

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:addresses, own_addresses(assigns))
      |> assign(:shared?, Enum.any?(own_addresses(assigns), &Cidr.shared_space?/1))
      |> assign(:pending_excludes, pending_excludes(assigns))

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:admin_allowlist}
    >
      <.header>
        {gettext("Admin allowlist")}
        <:subtitle>
          {gettext(
            "The networks this site's console and sign-in can be reached from, such as your office or VPN. Applies to this site only."
          )}
        </:subtitle>
      </.header>

      <p id="admin-allowlist-status" class="mt-6 text-sm font-medium">
        <%= cond do %>
          <% @cidrs == [] -> %>
            {gettext("Off: people can sign in from any network.")}
          <% @restrict_sign_in? -> %>
            {ngettext(
              "On: %{count} network can open the console and sign in.",
              "On: %{count} networks can open the console and sign in.",
              length(@cidrs)
            )}
          <% true -> %>
            {ngettext(
              "On: %{count} network can open the console. Anyone can sign in from any network.",
              "On: %{count} networks can open the console. Anyone can sign in from any network.",
              length(@cidrs)
            )}
        <% end %>
      </p>

      <section
        :if={@pending}
        id="admin-allowlist-pending"
        class="mt-6 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm"
      >
        <p class="font-medium text-warning-ink">
          {gettext("A new list is waiting for confirmation")}
        </p>
        <p id="admin-allowlist-pending-summary" class="mt-1">
          <%= if @pending.restrict_sign_in do %>
            {ngettext(
              "It allows %{count} network to open the console and sign in.",
              "It allows %{count} networks to open the console and sign in.",
              length(@pending.cidrs)
            )}
          <% else %>
            {ngettext(
              "It allows %{count} network to open the console; anyone can sign in.",
              "It allows %{count} networks to open the console; anyone can sign in.",
              length(@pending.cidrs)
            )}
          <% end %>
          {gettext(
            "The current list applies until someone confirms the new one from a network on it. If nobody does by %{time} UTC, it lapses.",
            time: Calendar.strftime(@pending.expires_at, "%H:%M")
          )}
        </p>
        <ul id="admin-allowlist-pending-entries" class="mt-2 font-mono text-xs">
          <li :for={entry <- @pending.cidrs}>{entry}</li>
        </ul>
        <p
          :if={@pending_excludes != []}
          id="admin-allowlist-pending-excluded"
          class="mt-2 text-warning-ink"
        >
          {gettext(
            "The new list doesn't include your address %{ip}, so you can't confirm it from here.",
            ip: Enum.map_join(@pending_excludes, ", ", &ip_text/1)
          )}
        </p>
        <div class="mt-3 flex flex-wrap items-center gap-3">
          <%!-- A real POST, not a LiveView event: see "Confirming a narrowing save". --%>
          <.form
            for={%{}}
            id="admin-allowlist-confirm-form"
            action={~p"/editor/admin-allowlist/confirm"}
            method="post"
          >
            <input
              type="hidden"
              name="pending_at"
              value={DateTime.to_iso8601(@pending.saved_at)}
            />
            <input
              :if={@confirm_token}
              type="hidden"
              id="admin-allowlist-live-address"
              name="live_address"
              value={@confirm_token}
            />
            <.button
              id="admin-allowlist-confirm"
              variant="primary"
              disabled={
                @pending_excludes != [] or @addresses == [] or is_nil(@confirm_token) or
                  @socket_refused?
              }
            >
              {gettext("Confirm new list")}
            </.button>
          </.form>
          <.button
            id="admin-allowlist-discard"
            type="button"
            variant="ghost"
            phx-click="discard_pending"
          >
            {gettext("Discard")}
          </.button>
        </div>
      </section>

      <div
        :if={@disabled?}
        id="admin-allowlist-disabled"
        class="mt-6 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm text-warning-ink"
      >
        {gettext(
          "This server isn't enforcing the admin allowlist (KILN_ADMIN_ALLOWLIST_DISABLED is set). The list is saved but not applied."
        )}
      </div>

      <div
        :if={@untrusted_forwarding? or @socket_refused?}
        id="admin-allowlist-proxy-warning"
        class="mt-6 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm text-warning-ink"
      >
        <p class="font-medium">{gettext("Kiln can't see your real address.")}</p>
        <p class="mt-1">
          {if @untrusted_forwarding?, do: untrusted_message(), else: unnamed_message()}
        </p>
      </div>

      <section id="admin-allowlist-you" class="mt-6 rounded-lg bg-base-200 p-4 text-sm">
        <p :if={@addresses == []} id="admin-allowlist-unknown">
          {gettext("Your address could not be determined yet.")}
        </p>
        <p :for={ip <- @addresses} class="admin-allowlist-address">
          <%= if @cidrs == [] or AdminAllowlist.would_admit?(@cidrs, ip) do %>
            {gettext("Your address: %{ip} (included)", ip: ip_text(ip))}
          <% else %>
            {gettext("Your address: %{ip} (not included)", ip: ip_text(ip))}
          <% end %>
        </p>
        <p :if={@addresses != []} class="mt-1 text-base-content/70">
          {family_note(hd(@addresses))}
        </p>
        <p :if={@shared?} id="admin-allowlist-shared-warning" class="mt-2 text-warning-ink">
          {gettext(
            "This looks like a private or shared address, which may be your proxy's or your provider's: adding it admits everyone behind it."
          )}
        </p>
      </section>

      <.form
        for={@form}
        id="admin-allowlist-form"
        phx-change="validate"
        phx-submit="save"
        class="mt-8 max-w-2xl space-y-4"
      >
        <.input
          field={@form[:cidrs]}
          type="textarea"
          rows="8"
          label={gettext("Allowed addresses and ranges")}
          placeholder="203.0.113.7&#10;198.51.100.0/24&#10;2001:db8:1:2::/64"
          hint={
            gettext(
              "One per line: an IPv4 or IPv6 address, or a range like 198.51.100.0/24. Leave empty to turn the allowlist off."
            )
          }
        />
        <.input
          field={@form[:restrict_sign_in]}
          type="checkbox"
          id="admin-allowlist-restrict-sign-in"
          label={gettext("Also restrict sign-in")}
        />
        <p id="admin-allowlist-restrict-sign-in-hint" class="-mt-2 text-sm text-base-content/70">
          {gettext(
            "On: signing in, on this site's sign-in pages and through the API, works only from the networks above. Off: members can sign in from anywhere, and the console still opens only from the networks above."
          )}
        </p>
        <div class="flex flex-wrap items-center gap-3">
          <.button
            id="admin-allowlist-save"
            phx-disable-with={gettext("Saving…")}
            disabled={@untrusted_forwarding? or @socket_refused?}
          >
            {gettext("Save")}
          </.button>
          <.button
            :if={@addresses != []}
            id="admin-allowlist-add-mine"
            type="button"
            variant="ghost"
            phx-click="add_mine"
          >
            <.icon name="hero-plus" class="size-4" /> {gettext("Add my address")}
          </.button>
          <.button
            :if={@cidrs != []}
            id="admin-allowlist-turn-off"
            type="button"
            variant="ghost"
            phx-click="turn_off"
            data-confirm={
              gettext(
                "Turn the admin allowlist off? Anyone will be able to sign in from any network."
              )
            }
            data-confirm-action={gettext("Turn off")}
            data-confirm-danger
          >
            {gettext("Turn off")}
          </.button>
        </div>
      </.form>

      <div class="mt-10 max-w-2xl space-y-3 rounded-lg bg-base-200 p-4 text-sm text-base-content/70">
        <p :if={not @restrict_sign_in?} id="admin-allowlist-scope">
          {gettext(
            "From any other network, the console answers \"Not available from this network\", and open console pages are sent away as soon as you save. The public site, sign-in, API keys, existing app tokens, previews and media are not affected, except that the monitoring endpoints under /api/security (GET /api/security/posture and GET /api/security/plugin-health) also answer only to listed networks."
          )}
        </p>
        <p :if={@restrict_sign_in?} id="admin-allowlist-scope">
          {gettext(
            "From any other network, the console and every sign-in page answer \"Not available from this network\", and open console pages are sent away as soon as you save. The public site, API keys, existing app tokens, previews and media are not affected, except that the monitoring endpoints under /api/security (GET /api/security/posture and GET /api/security/plugin-health) also answer only to listed networks."
          )}
        </p>
        <p :if={@restrict_sign_in?} id="admin-allowlist-members">
          {gettext(
            "This also applies to members and readers who sign in to this site, and to sign-in through the API: a website's own sign-in form or a mobile app that signs people in only works from listed networks too. Turn off \"Also restrict sign-in\" to let them sign in from anywhere."
          )}
        </p>
        <p :if={not @restrict_sign_in?} id="admin-allowlist-members-open">
          {gettext(
            "Sign-in is not restricted: members, readers, and apps that sign people in through the API can sign in from any network. Signing in from elsewhere still doesn't open the console. Anyone with an admin's password can get an API token from anywhere, so use two-factor sign-in."
          )}
        </p>
        <p id="admin-allowlist-recovery-hint">
          {gettext("Locked out? An operator can widen or clear the list from the server.")}
          <a
            id="admin-allowlist-recovery-link"
            href={docs_url("admin-allowlist.md#recovering-from-a-lock-out")}
            target="_blank"
            rel="noopener"
            class="link inline-flex items-center gap-1 font-medium text-primary-ink"
          >
            {gettext("Recovering from a lock-out")}
            <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
            <span class="sr-only">{gettext("(opens in a new tab)")}</span>
          </a>
        </p>
      </div>
    </Layouts.console>
    """
  end
end
