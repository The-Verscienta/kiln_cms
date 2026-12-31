defmodule KilnCMSWeb.AccountLive do
  @moduledoc """
  The member's own page (`/account`).

  It is served on every site's host as well as on console hosts, so what it
  draws on a site's host can be read by that site's injected code. The
  registrations it lists are therefore that site's only; the account's
  registrations on every site are listed on a console host
  (`visible_memberships/1`), and nowhere when `KILN_CONSOLE_HOST` is unset. The data
  export it links to follows the same rule (`KilnCMSWeb.AccountController`).

  **The first signed-in-but-not-editor LiveView in the codebase.** Every
  `/editor/*` screen gates on an editorial tier, so before this a `:viewer` — the
  role every self-registered reader lands on — could reach nothing at all.

  It introduces no new authorization surface: `update_profile` and
  `change_password` are already self-scoped by policy on
  `KilnCMS.Accounts.User`, so this is a member-appropriate front end for actions a
  viewer may already run. `/editor/settings` stays editor-gated; opening it would
  mean auditing its 2FA, recovery-code and passkey cards for a reader account,
  which is a separate decision. A reader sets up a second factor, and lists and
  removes their own passkeys, on `/account/two-factor`
  (`KilnCMSWeb.TwoFactorSetupLive`, #2247, #2900), which is served on the main
  and console hosts only.

  ## Closing the return-from-checkout race

  A member landing back here may arrive before the provider's webhook does. When
  the membership is still `:incomplete`, the checkout session is retrieved
  **server-side** and applied through the same path the webhook uses — but only
  after verifying the session's metadata names *this* user. `session_id` comes
  from the query string and is therefore attacker-suppliable; the ownership check
  is what makes acting on it safe. Nothing is ever granted from the query
  parameters themselves.

  ## The newsletter card (issue #586)

  `KilnCMS.Newsletter.TierSync` links an activating member's subscriber row as
  **`:pending`** — a purchase is not consent to marketing email. Nothing in the
  shipped app then moved that row to `:confirmed`, so a paying member sat in
  their tier's segment receiving nothing, permanently. This card is the missing
  control.

  Wiring it up needed a policy fix, not just markup. `:resubscribe`,
  `:unsubscribe` and `:for_user` were already scoped to `user_id ==
  ^actor(:id)`, but as ordinary policies those self-grants were AND-narrowed to
  nothing by the resource's blanket admin policy — a member is not an admin — so
  the reads filtered to `[]` and the writes came back forbidden. They are a
  `bypass` on `KilnCMS.Newsletter.Subscriber` now. The grant itself is unchanged
  and still self-only; every call here passes the member as actor rather than
  `authorize?: false`, so the policy — not this module — is what confines them
  to their own row.

  The card appears only when a subscriber row already exists for this site.
  Opt-in from scratch is the public `POST /newsletter/subscribe` endpoint's job;
  offering it here would mean granting a non-admin the `:subscribe` action,
  which is a separate decision.
  """
  use KilnCMSWeb, :live_view

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ConfirmationResend
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Billing
  alias KilnCMS.Newsletter
  alias KilnCMSWeb.Plugs.ConsoleHost
  alias KilnCMSWeb.SecondFactorGate

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, :every_site?, every_site?(session, socket))
    tier = KilnCMSWeb.LiveUserAuth.effective_tier(socket)
    registrations = registrations(socket)

    {:ok,
     socket
     |> assign(:page_title, gettext("Your account"))
     |> assign(:reconciling?, false)
     |> assign(:editorial_tier, tier)
     |> assign(:registrations, registrations)
     |> assign(:confirm_first?, confirm_first?(socket.assigns.current_user, registrations))
     |> assign_two_factor_setup()
     |> load_memberships()
     |> load_subscriber()}
  end

  # Where two-step sign-in is set up (#2247): this host's page on the main
  # host or a console host, the main host's anywhere else — the page is not
  # served on a tenant site host, so the link says which host it opens on.
  defp assign_two_factor_setup(socket) do
    host = SecondFactorGate.socket_host(socket)
    url = SecondFactorGate.setup_href(host)

    socket
    |> assign(:two_factor_setup_url, url)
    |> assign(
      :two_factor_setup_host,
      if(SecondFactorGate.setup_host?(host), do: nil, else: URI.parse(url).host)
    )
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, maybe_reconcile(socket, params)}
  end

  # Only worth a provider round trip when we're actually waiting on the webhook.
  defp maybe_reconcile(socket, %{"checkout" => "success", "session_id" => session_id})
       when is_binary(session_id) do
    if socket.assigns.reconciling? or not pending?(socket) do
      socket
    else
      socket
      |> assign(:reconciling?, true)
      |> start_async(:reconcile, fn -> retrieve_session(session_id) end)
    end
  end

  defp maybe_reconcile(socket, %{"checkout" => "success"}) do
    put_flash(socket, :info, gettext("Thanks for joining!"))
  end

  defp maybe_reconcile(socket, _params), do: socket

  # Checked against the FULL set, not the displayed one: `:incomplete` rows are
  # hidden from the list (an abandoned checkout isn't a membership), so asking
  # the display list whether anything is pending would always answer "no" and the
  # reconcile would never fire.
  defp pending?(socket),
    do: Enum.any?(socket.assigns.all_memberships, &(&1.status == :incomplete))

  defp retrieve_session(session_id) do
    with {:ok, config} <- Billing.credentials() do
      Billing.provider().retrieve_checkout_session(session_id, config)
    end
  end

  @impl true
  def handle_async(:reconcile, {:ok, {:ok, session}}, socket) do
    {:noreply,
     socket
     |> assign(:reconciling?, false)
     |> apply_session(session)
     |> load_memberships()}
  end

  def handle_async(:reconcile, {:ok, {:error, reason}}, socket) do
    # The webhook is the durable path; a failed reconcile just means the page
    # shows "activating" a moment longer.
    Logger.warning("account: checkout reconcile failed: #{inspect(Billing.failure(reason))}")

    {:noreply,
     socket
     |> assign(:reconciling?, false)
     |> put_flash(:info, gettext("Thanks for joining! Your membership is being activated."))}
  end

  def handle_async(:reconcile, {:exit, _reason}, socket) do
    {:noreply, assign(socket, :reconciling?, false)}
  end

  # The ownership gate: act on the session only if its metadata names this user.
  defp apply_session(socket, session) do
    user = socket.assigns.current_user
    metadata = session["metadata"] || %{}

    if metadata["user_id"] == user.id do
      # Wrapped in an event envelope so it travels the SAME path a webhook
      # would, rather than a second, divergent activation route.
      KilnCMS.Billing.Subscriptions.apply(%{
        "id" => "checkout_return:" <> to_string(session["id"]),
        "type" => "checkout.session.completed",
        "data" => %{"object" => session}
      })

      put_flash(socket, :info, gettext("Thanks for joining!"))
    else
      Logger.warning("account: checkout session metadata does not name the signed-in user")
      socket
    end
  end

  defp load_memberships(socket) do
    user = socket.assigns.current_user
    all = Billing.memberships_for_user!(user.id, actor: user, tenant: org_id(socket))

    socket
    |> assign(:all_memberships, all)
    # An abandoned checkout leaves an `:incomplete` row; it is not a membership
    # and must not be displayed as one.
    |> assign(:memberships, Enum.reject(all, &(&1.status == :incomplete)))
  end

  # --- a new confirmation email (#2607) -------------------------------------

  # Only where the page offers it: an event from a page that never showed the
  # control does nothing. The budget is charged in `ConfirmationResend`, not
  # here, so replaying the event from a page that does show it is refused
  # there once the address's budget is spent.
  @impl true
  def handle_event("resend_confirmation", _params, %{assigns: %{confirm_first?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("resend_confirmation", _params, socket) do
    user = socket.assigns.current_user

    # `ConfirmationResend` asks about every site's rows, and its answer would
    # tell of one elsewhere once this host's own has been decided.
    if confirm_first?(user, registrations(socket)),
      do: resend_confirmation(socket),
      else: {:noreply, assign(socket, :confirm_first?, false)}
  end

  # --- asking to be considered again (#2515) --------------------------------

  # A confirmed applicant whose registration the expiry turned away (they
  # confirmed by a reset, a magic link or single sign-on, which do not
  # re-queue it on their own). The row is re-read as the user, so only one of
  # their own is found, and only one this host may show
  # (`visible_memberships/1`); the action's policy admits only the applicant
  # (`user_id == actor.id`) or the system: an id from another account, or a
  # replayed event, finds nothing or is refused.
  def handle_event("requeue_registration", %{"id" => id}, socket) when is_binary(id) do
    user = socket.assigns.current_user

    with %{} = membership <- Enum.find(visible_memberships(socket), &(&1.id == id)),
         {:ok, _waiting} <- Registrations.requeue_own(membership, user) do
      registrations = registrations(socket)

      {:noreply,
       socket
       |> assign(:registrations, registrations)
       |> assign(:confirm_first?, confirm_first?(user, registrations))
       |> put_flash(
         :info,
         gettext(
           "You're back on the waiting list. An administrator will decide your registration."
         )
       )}
    else
      error ->
        Logger.info("account: registration not re-queued: #{requeue_refusal(error)}")
        registrations = registrations(socket)

        {:noreply,
         socket
         |> assign(:registrations, registrations)
         |> assign(:confirm_first?, confirm_first?(user, registrations))
         |> put_flash(:error, requeue_refused_message(error))}
    end
  end

  def handle_event("requeue_registration", _params, socket), do: {:noreply, socket}

  # --- newsletter (issue #586) -----------------------------------------------

  def handle_event("newsletter_subscribe", _params, socket) do
    {:noreply,
     set_consent(
       socket,
       &Newsletter.resubscribe_subscriber/2,
       gettext("You're subscribed to the newsletter.")
     )}
  end

  def handle_event("newsletter_unsubscribe", _params, socket) do
    {:noreply,
     set_consent(
       socket,
       &Newsletter.unsubscribe_subscriber/2,
       gettext("You've been unsubscribed.")
     )}
  end

  # Guards the events against a client that fires them with no row loaded; the
  # buttons only render when there is one.
  defp set_consent(%{assigns: %{subscriber: nil}} = socket, _action, _flash), do: socket

  defp set_consent(socket, action, flash) do
    subscriber = socket.assigns.subscriber

    # The row's OWN org, not the socket's: `:for_user` reads across sites
    # (`multitenancy :bypass`), so re-scoping the write to the request's tenant
    # would be a guess. Actor, not `authorize?: false` — the self-scoping policy
    # is the check.
    case action.(subscriber, actor: socket.assigns.current_user, tenant: subscriber.org_id) do
      {:ok, _updated} ->
        socket |> load_subscriber() |> put_flash(:info, flash)

      {:error, reason} ->
        Logger.warning("account: newsletter consent update failed: #{inspect(reason)}")
        put_flash(socket, :error, gettext("Couldn't update your newsletter preference."))
    end
  end

  # The member's subscriber row for THIS site, if they have one. `:for_user`
  # spans organizations by design (one account, one row per site it belongs to),
  # so the current org is filtered for here rather than passed as a tenant.
  defp load_subscriber(socket) do
    user = socket.assigns.current_user
    org_id = org_id(socket) || KilnCMS.Accounts.default_org_id()

    subscriber =
      user.id
      |> Newsletter.subscribers_for_user!(actor: user)
      |> Enum.find(&(&1.org_id == org_id))

    assign(socket, :subscriber, subscriber)
  end

  defp newsletter_line(%{status: :confirmed}),
    do: gettext("You're receiving the newsletter at this address.")

  defp newsletter_line(%{status: :pending}),
    do:
      gettext(
        "You're on the list but haven't confirmed yet, so nothing is being sent. Subscribe to start receiving it."
      )

  defp newsletter_line(_subscriber),
    do: gettext("You're not receiving the newsletter.")

  defp requeue_refused_message({:error, error}) do
    if RegistrationRefused.reason(error) == :closed,
      do:
        gettext(
          "Registration is closed on that site, so nobody is being added to its waiting list."
        ),
      else: gettext("That registration can't go back on the waiting list.")
  end

  defp requeue_refused_message(_not_found),
    do: gettext("That registration can't go back on the waiting list.")

  defp requeue_refusal({:error, error}),
    do: to_string(RegistrationRefused.reason(error) || "refused")

  defp requeue_refusal(_not_found), do: "not one of the account's registrations"

  defp resend_confirmation(socket) do
    case ConfirmationResend.request(socket.assigns.current_user, socket.assigns.current_org) do
      {:ok, %{email: email, lifetime: lifetime}} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           gettext("We've sent a new confirmation link to %{email}. It works for %{lifetime}.",
             email: email,
             lifetime: lifetime_text(lifetime)
           )
         )}

      {:error, :already_confirmed} ->
        {:noreply,
         socket
         |> assign(:confirm_first?, false)
         |> put_flash(:info, gettext("Your email address is already confirmed."))}

      # The registration was decided, or the account erased or held, since
      # the page loaded: none of these passes with time, so the page offers
      # nothing any more, as a reload would show.
      {:error, reason} when reason in [:not_pending, :erased, :restore_held, :not_found] ->
        {:noreply, assign(socket, :confirm_first?, false)}

      {:error, :closed} ->
        {:noreply,
         socket
         |> assign(:confirm_first?, false)
         |> put_flash(
           :error,
           gettext(
             "Registration is closed on the site you signed up on, so your email address can't be confirmed. Ask an administrator of the site for an invitation."
           )
         )}

      {:error, :throttled} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("You've asked for several emails in the last hour. Try again later.")
         )}

      # The attempt was charged to the address's budget, so the reset is
      # offered rather than "try again" alone.
      {:error, :send_failed} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "We couldn't send a new confirmation email. Try again later, or reset your password to confirm your address."
           )
         )}
    end
  end

  defp org_id(socket), do: socket.assigns.current_org && socket.assigns.current_org.id

  # The account's registrations that have not been let in (#2251), of the ones
  # this host may show. `:pending` first, each as `%{id, status, site}`;
  # `status` is `:expired` for a row the site's expiry turned away (#2515),
  # which the applicant can put back in the queue.
  defp registrations(socket) do
    socket
    |> visible_memberships()
    |> Enum.filter(&(&1.status in [:pending, :rejected]))
    |> Enum.sort_by(&(&1.status != :pending))
    |> Enum.map(
      &%{
        id: &1.id,
        status: if(Registrations.expired?(&1), do: :expired, else: &1.status),
        site: KilnCMS.Branding.for_org(&1.organization_id).site_name
      }
    )
  end

  # The account's memberships this page may speak of. A site's host serves that
  # site's injected code, which reads the page as the member does, so there it
  # is the row on that site and no other: which other sites someone applied to,
  # and whether they were turned away, is not this site's to know. Injected
  # code never runs on a console host, so every site's row is listed there.
  # The main host is the default site's own host and gets no exception.
  #
  # A sign-up is queued on the site it was made on (ADR 0118), so the applicant
  # finds it where they registered. One made on an open site before 1.18.0 may
  # wait on the default site instead, and is shown on that site's host. Read as
  # the user: their own rows, which the membership's self-read admits.
  defp visible_memberships(socket) do
    user = socket.assigns.current_user

    case Accounts.list_memberships_for_user(user.id, actor: user) do
      {:ok, memberships} ->
        if socket.assigns.every_site? do
          memberships
        else
          org_id = org_id(socket) || Accounts.default_org_id()
          Enum.filter(memberships, &(&1.organization_id == org_id))
        end

      _unreadable ->
        []
    end
  end

  # Both the page and the connection have to be a console host's: the page's
  # as signed when it was served, the connection's as `LiveUserAuth` vouches
  # for it. Either alone can be had from a site's page
  # (`ConsoleHost.served_on_console_host?/1`).
  defp every_site?(session, socket) do
    ConsoleHost.served_on_console_host?(session) and
      ConsoleHost.console_host_name?(SecondFactorGate.socket_host(socket))
  end

  # A pending registration waits on the applicant, not on an administrator,
  # while the address is unconfirmed: approving one is refused (#2516). So
  # does one the expiry turned away (#2515): confirming through the link puts
  # it back in the queue. `confirmed_at` is not public, but it is selected on
  # the session's user like every other attribute.
  defp confirm_first?(%{confirmed_at: nil}, registrations),
    do: Enum.any?(registrations, &(&1.status in [:pending, :expired]))

  defp confirm_first?(_user, _registrations), do: false

  defp confirmed?(%{confirmed_at: %DateTime{}}), do: true
  defp confirmed?(_user), do: false

  # The link's lifetime, from the strategy's own setting.
  defp lifetime_text({count, :days}),
    do: ngettext("%{count} day", "%{count} days", count, count: count)

  defp lifetime_text({count, :hours}),
    do: ngettext("%{count} hour", "%{count} hours", count, count: count)

  defp lifetime_text({count, :minutes}),
    do: ngettext("%{count} minute", "%{count} minutes", count, count: count)

  defp lifetime_text({count, :seconds}),
    do: ngettext("%{count} second", "%{count} seconds", count, count: count)

  defp status_variant(:active), do: "success"
  defp status_variant(:comped), do: "info"
  defp status_variant(:past_due), do: "warning"
  defp status_variant(_status), do: "neutral"

  defp status_label(:active), do: gettext("Active")
  defp status_label(:comped), do: gettext("Complimentary")
  defp status_label(:past_due), do: gettext("Payment overdue")
  defp status_label(:canceled), do: gettext("Cancelled")
  defp status_label(_status), do: gettext("Pending")

  defp period_line(%{status: :canceled}), do: nil

  defp period_line(%{cancel_at_period_end: true, current_period_end: at}) when not is_nil(at),
    do: gettext("Access ends on %{date}", date: on_date(at))

  defp period_line(%{current_period_end: at}) when not is_nil(at),
    do: gettext("Renews on %{date}", date: on_date(at))

  defp period_line(_membership), do: nil

  defp on_date(at), do: Calendar.strftime(at, "%-d %B %Y")

  defp manageable?(memberships),
    do: Enum.any?(memberships, &(&1.provider_customer_id not in [nil, ""]))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.public current_org={@current_org} locale={@locale} current_user={@current_user}>
      <Layouts.flash_group flash={@flash} />
      <%!-- A reminder during the grace period of this site's two-step sign-in
            requirement (#2247), from the status the gate assigned on mount. --%>
      <Layouts.second_factor_banner
        status={@second_factor_status}
        setup_url={@two_factor_setup_url}
      />

      <div class="space-y-8">
        <header class="space-y-1">
          <h1 class="text-3xl font-semibold">{gettext("Your account")}</h1>
          <p class="text-base-content/70">{@current_user.email}</p>
        </header>

        <%!-- Registrations an administrator has not let in (#2251): this
              site's, or every site's on a console host. Rejected is said
              neutrally, with no reason. --%>
        <div
          :if={@registrations != []}
          id="registration-status"
          role="status"
          class="flex gap-3 rounded-lg border border-base-300 bg-base-200/60 p-4 text-sm"
        >
          <.icon name="hero-clock" class="mt-0.5 size-5 shrink-0" />
          <div class="space-y-1">
            <div :for={registration <- @registrations} id={"registration-#{registration.id}"}>
              <%= case registration.status do %>
                <% :pending -> %>
                  <p>
                    {gettext(
                      "Waiting for approval on %{site}. Until an administrator there approves your registration, you can only read what's public on that site.",
                      site: registration.site
                    )}
                  </p>
                <% :expired -> %>
                  <%!-- Turned away by the site's expiry, not by an
                        administrator (#2515). Unconfirmed: confirming
                        through the link puts it back in the queue. Confirmed
                        some other way: the applicant asks here. --%>
                  <p :if={not confirmed?(@current_user)}>
                    {gettext(
                      "Your registration on %{site} expired because your email address wasn't confirmed. Confirm it to be considered again.",
                      site: registration.site
                    )}
                  </p>
                  <div :if={confirmed?(@current_user)} class="space-y-2">
                    <p>
                      {gettext(
                        "Your registration on %{site} expired before your address was confirmed.",
                        site: registration.site
                      )}
                    </p>
                    <button
                      id={"requeue-registration-#{registration.id}"}
                      type="button"
                      phx-click="requeue_registration"
                      phx-value-id={registration.id}
                      phx-disable-with={gettext("Asking…")}
                      class="btn btn-default btn-sm"
                    >
                      {gettext("Ask to be considered again")}
                    </button>
                  </div>
                <% _rejected -> %>
                  <p>
                    {gettext("Your registration on %{site} wasn't approved.",
                      site: registration.site
                    )}
                  </p>
              <% end %>
            </div>
            <%!-- An administrator can't approve an unconfirmed account
                  (`KilnCMS.Accounts.Changes.DecideRegistration`). A magic-link
                  sign-in confirms one, and so never shows this (#2594). A
                  password reset always does too: every unconfirmed account
                  registered with a password, so it stays as the way out for
                  whoever no longer knows it: a new confirmation link (#2607)
                  still asks for the sign-up password. --%>
            <div :if={@confirm_first?} id="confirm-first" class="space-y-1 pt-1">
              <p class="font-medium">
                {gettext(
                  "Confirm your email address first: an administrator can't approve your registration until you do."
                )}
              </p>
              <div class="flex flex-wrap items-center gap-x-3 gap-y-2 pt-1">
                <button
                  id="resend-confirmation"
                  type="button"
                  phx-click="resend_confirmation"
                  phx-disable-with={gettext("Sending…")}
                  class="btn btn-default btn-sm"
                >
                  {gettext("Send a new confirmation email")}
                </button>
                <.link href={~p"/reset"} class="link font-medium">
                  {gettext("Reset your password to confirm it.")}
                </.link>
              </div>
            </div>
          </div>
        </div>

        <%!-- Editors and admins only. Nothing is said to anyone else: this is
              the page every self-registered reader, member and newsletter
              subscriber lands on, and telling each of them they lack editorial
              access (and to ask for it) treats every reader as a would-be
              editor. --%>
        <section
          :if={@editorial_tier in [:editor, :admin]}
          class="card card-pad space-y-3"
        >
          <h2 class="text-lg font-medium">{gettext("Editorial workspace")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext("Jump back into the console to write and publish.")}
          </p>
          <.link navigate={~p"/editor/overview"} class="btn btn-primary btn-sm">
            {gettext("Open editor home")}
          </.link>
        </section>

        <section class="card card-pad space-y-4">
          <h2 class="text-lg font-medium">{gettext("Membership")}</h2>

          <%= cond do %>
            <% @reconciling? -> %>
              <p class="text-sm text-base-content/70">{gettext("Activating your membership…")}</p>
            <% @memberships == [] -> %>
              <.empty_state icon="hero-credit-card" title={gettext("No membership yet")}>
                {gettext("Join to read members-only writing.")}
                <:action>
                  <.link navigate={~p"/membership"} class="btn btn-primary">
                    {gettext("See plans")}
                  </.link>
                </:action>
              </.empty_state>
            <% true -> %>
              <ul class="divide-y divide-base-300">
                <li
                  :for={membership <- @memberships}
                  class="flex flex-wrap items-center justify-between gap-3 py-3"
                >
                  <div>
                    <p class="font-medium">
                      {(membership.tier && membership.tier.name) || gettext("Membership")}
                    </p>
                    <p :if={period_line(membership)} class="text-sm text-base-content/70">
                      {period_line(membership)}
                    </p>
                  </div>
                  <.badge variant={status_variant(membership.status)}>
                    {status_label(membership.status)}
                  </.badge>
                </li>
              </ul>

              <div class="flex flex-wrap gap-2">
                <form :if={manageable?(@memberships)} method="post" action={~p"/billing/portal"}>
                  <input
                    type="hidden"
                    name="_csrf_token"
                    value={Phoenix.Controller.get_csrf_token()}
                  />
                  <button type="submit" class="btn btn-default">
                    {gettext("Manage billing")}
                  </button>
                </form>
                <.link navigate={~p"/membership"} class="btn btn-ghost">
                  {gettext("See all plans")}
                </.link>
              </div>
          <% end %>
        </section>

        <section :if={@subscriber} class="card card-pad space-y-3">
          <h2 class="text-lg font-medium">{gettext("Newsletter")}</h2>
          <p class="text-sm text-base-content/70">{newsletter_line(@subscriber)}</p>

          <div>
            <button
              :if={@subscriber.status != :confirmed}
              type="button"
              phx-click="newsletter_subscribe"
              class="btn btn-primary btn-sm"
            >
              {gettext("Subscribe")}
            </button>
            <button
              :if={@subscriber.status == :confirmed}
              type="button"
              phx-click="newsletter_unsubscribe"
              class="btn btn-default btn-sm"
            >
              {gettext("Unsubscribe")}
            </button>
          </div>
        </section>

        <section id="two-factor-setup" class="card card-pad space-y-2">
          <h2 class="text-lg font-medium">{gettext("Two-step sign-in")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext(
              "Add an authenticator app or a passkey, so your password alone can't open your account."
            )}
          </p>
          <p :if={@two_factor_setup_host} class="text-sm text-base-content/70">
            {gettext("This opens on %{host}, where you sign in again.",
              host: @two_factor_setup_host
            )}
          </p>
          <div>
            <.link
              id="two-factor-setup-link"
              href={@two_factor_setup_url}
              class="btn btn-default btn-sm"
            >
              {gettext("Set up two-step sign-in")}
            </.link>
          </div>
        </section>

        <section class="card card-pad space-y-2">
          <h2 class="text-lg font-medium">{gettext("Your data")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext("Download everything this site stores about your account.")}
          </p>
          <div>
            <.link href={~p"/editor/account/export.json"} class="btn btn-default btn-sm">
              {gettext("Export my data")}
            </.link>
          </div>
        </section>
      </div>
    </Layouts.public>
    """
  end
end
