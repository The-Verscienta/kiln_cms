defmodule KilnCMSWeb.ApiKeyLive do
  @moduledoc """
  API keys (`/editor/api-keys`) — mint and revoke keys for headless / third-party
  access to the delivery API and the `/mcp` authoring endpoint. Admin-only,
  mirroring the `ApiKey` policy.

  A key authenticates as its owning user, inheriting that user's read scope. Its
  `access` scope bounds what it may do with that identity: `:read` keys (the
  default) can never mutate content; `:read_write` keys may author content
  within the owner's role (built for LLM/automation clients on `/mcp`). The
  plaintext key is shown **once**, right after minting — it's only stored
  hashed, so it can't be retrieved again.

  A read + write key may be given the **Live writes** capability at mint
  (off by default, never changed after): without it the key is not offered
  the MCP tools that change the public site at once (renaming tags and
  categories, writing links). The checkbox shows only while Read + write is
  the chosen scope, and the key list marks a key that has it.

  A drafts-only key may be given a **rotation window** at mint: until that date
  the service can exchange the key for a fresh one itself (`POST
  /api/keys/rotate`). The list shows each key's window and where it came from,
  and a key retired by rotation reads "Rotated", not "Revoked".

  Any key may be bound to its own **networks** at mint (#2494): the IPv4 and
  IPv6 addresses and ranges it may be used from, one per line, with the admin
  allowlist's rules. Empty (the default) means anywhere; never changed after.
  From elsewhere the key is refused as an invalid key
  (`KilnCMS.Security.ApiKeyNetwork`). The list marks a bound key with how many
  networks it has.

  While the form names networks and the page's connection arrived with a
  forwarding header no trusted proxy vouches for
  (`KilnCMSWeb.Plugs.ClientIp.from_socket/1`), the form warns that the key
  would be judged on the proxy's address (#3942). It only warns: the header may
  be the visitor's own, and the setting may be about to change. A proxy that
  sends only the RFC 7239 `Forwarded:` header is noticed through the marker the
  endpoint adds (`KilnCMSWeb.Plugs.ClientIp.mark_forwarding/1`).

  A key whose scope this release does not know (minted by a newer release,
  #2604) lists as "Unrecognized scope" and "Not accepted": it does not sign in
  here, would sign in again on a release that knows the scope, and can be
  revoked like any other.
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  alias KilnCMS.Accounts
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.ConsoleOriginComponents
  alias KilnCMSWeb.Plugs.ClientIp

  import KilnCMSWeb.RoleDisplay, only: [role_label: 1]

  # Offered key lifetimes (days). Keys always expire — no immortal credentials.
  @durations [{"30 days", 30}, {"90 days", 90}, {"1 year", 365}]

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user

    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {_client_ip, untrusted?} = ClientIp.from_socket(socket)

      {:ok,
       socket
       |> assign(:actor, actor)
       |> assign(:page_title, gettext("API keys"))
       |> assign(:durations, @durations)
       |> assign(:rotation_windows, rotation_windows())
       |> assign_users(actor)
       |> assign(:new_key, nil)
       |> assign_form(%{})
       |> assign(:untrusted_forwarding?, untrusted?)
       # Minting is refused while the console shares an origin (ADR 0093);
       # revoking is not (`KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`).
       |> ConsoleOriginComponents.gate_events(~w(mint))
       |> load_keys()}
    else
      # Not redundant: the `:live_admin_required` hook admits any ADMIN of this
      # site, and this page needs a PLATFORM admin (#419), so it refuses the rest
      # itself, to the same access-denied page (#2143).
      {:ok,
       socket
       |> push_navigate(to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  @impl true
  def handle_event(
        "mint",
        %{"user_id" => user_id, "name" => name, "days" => days} = params,
        socket
      )
      when is_binary(user_id) and user_id != "" and is_binary(name) and is_binary(days) do
    actor = socket.assigns.actor
    access = access_scope(params["access"])
    expires_at = DateTime.add(DateTime.utc_now(), duration_days(days, access), :day)

    # A refused mint leaves the form as it was sent; a successful one empties it.
    socket = assign_form(socket, params)

    attrs = %{
      access: access,
      rotatable_until: rotatable_until(params["rotate_days"], access),
      live_writes: live_writes(params["live_writes"], access),
      allowed_cidrs: networks(params["allowed_cidrs"])
    }

    case Accounts.mint_api_key(user_id, String.trim(name), expires_at, attrs,
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, key} ->
        {:noreply,
         socket
         |> assign(:new_key, Ash.Resource.get_metadata(key, :plaintext_api_key))
         |> assign_form(%{})
         |> load_keys()
         |> put_flash(:info, gettext("API key created — copy it now, it won't be shown again."))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, mint_error(error, access))}
    end
  end

  # Changes nothing but what the form shows; the mint re-checks it all itself.
  def handle_event("mint_form_changed", params, socket),
    do: {:noreply, assign_form(socket, params)}

  def handle_event("mint", params, socket),
    do:
      {:noreply,
       put_flash(
         assign_form(socket, params),
         :error,
         gettext("Choose which user the key acts as, and give it a name.")
       )}

  def handle_event("dismiss_new_key", _params, socket),
    do: {:noreply, assign(socket, :new_key, nil)}

  def handle_event("revoke", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor

    socket =
      with {:ok, key} <- Accounts.get_api_key(id, actor: actor),
           {:ok, _} <-
             Accounts.revoke_api_key(key, actor: actor, context: socket.assigns.security_context) do
        socket |> load_keys() |> put_flash(:info, gettext("Key revoked."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't revoke that key."))
      end

    {:noreply, socket}
  end

  # What the form holds, bound back to every field. The Live writes option and
  # the proxy warning come and go as the form changes, and each such patch sets
  # a field that is not focused to its rendered value: an unbound one would
  # silently go back to its default, so a key could be minted for another
  # account or without its networks (#3942).
  defp assign_form(socket, params) do
    values =
      if is_map(params),
        do: for({name, value} <- params, is_binary(value), into: %{}, do: {name, value}),
        else: %{}

    socket
    |> assign(:mint_values, values)
    # The Live writes option shows only for Read + write.
    |> assign(:mint_access, access_scope(values["access"]))
    # The proxy warning shows only while the form names networks.
    |> assign(:binds_networks?, networks(values["allowed_cidrs"]) != [])
  end

  defp chosen?(values, field, option, default),
    do: Map.get(values, field, to_string(default)) == to_string(option)

  # The key's networks (#2494), as typed: one per line (commas and spaces
  # separate too). The mint normalises and checks each entry.
  defp networks(text) when is_binary(text),
    do: text |> String.split(["\n", "\r", ",", " ", "\t"], trim: true) |> Enum.reject(&(&1 == ""))

  defp networks(_none), do: []

  # A refused entry is named (the resource's fixed templates, matched here to
  # translated sentences); anything else is the generic message for the scope.
  defp mint_error(error, access) do
    errors = error |> Ash.Error.to_error_class() |> Map.get(:errors, [])

    case for(%{field: :allowed_cidrs} = e <- errors, do: network_error(e)) do
      [] -> generic_mint_error(access)
      messages -> messages |> Enum.uniq() |> Enum.join(" ")
    end
  end

  defp network_error(error) do
    vars = Map.new(Map.get(error, :vars) || [])

    case Map.get(error, :message) do
      "%{entry} is not an IP address or range" ->
        gettext("%{entry} is not an IP address or range.", entry: vars[:entry])

      "%{entry} is too broad" ->
        gettext("%{entry} is too broad: use at least /8 for IPv4 or /16 for IPv6.",
          entry: vars[:entry]
        )

      "%{entry} includes loopback" ->
        gettext("%{entry} includes loopback (127.0.0.0/8 or ::1), which can't be listed.",
          entry: vars[:entry]
        )

      "at most %{max} entries" ->
        gettext("A key can be limited to at most %{max} networks.", max: vars[:max])

      _other ->
        gettext("Check the key's networks.")
    end
  end

  defp generic_mint_error(:draft_write),
    do:
      gettext(
        "Couldn't create that key. A drafts-only key needs a name and an owner who is not an editor or admin."
      )

  defp generic_mint_error(_access), do: gettext("Couldn't create that key. Give it a name.")

  defp assign_users(socket, actor) do
    users = Accounts.list_users!(actor: actor)

    socket
    |> assign(:users, users)
    |> assign(:actor_listed?, Enum.any?(users, &(&1.id == actor.id)))
  end

  defp owner_label(%{id: id} = user, %{id: id}),
    do: gettext("%{email} (%{role}) — you", email: user.email, role: role_label(user.role))

  defp owner_label(user, _actor), do: "#{user.email} (#{role_label(user.role)})"

  defp load_keys(socket) do
    keys =
      Accounts.list_all_api_keys!(
        actor: socket.assigns.actor,
        load: [:user, :valid, :rotated_to],
        query: [sort: [created_at: :desc]]
      )

    assign(socket, :keys, keys)
  end

  defp duration_days(days, access) do
    n =
      case Integer.parse(to_string(days)) do
        {n, _} when n in [30, 90, 365] -> n
        _ -> 30
      end

    # A draft-write key has a lifetime ceiling (#2273); clamp rather than let a
    # 365-day pick fail the mint with an error that blames the name.
    if access == :draft_write,
      do: min(n, KilnCMS.Accounts.Validations.DraftWriteKey.max_ttl_days()),
      else: n
  end

  # Self-rotation windows offered for a drafts-only key, capped at the
  # configured ceiling. 0 = no self-rotation (the default).
  defp rotation_windows do
    max = KilnCMS.Accounts.Validations.DraftWriteKey.max_rotation_days()

    [{gettext("Off"), 0}] ++
      for {label, days} <- [
            {gettext("90 days"), 90},
            {gettext("180 days"), 180},
            {gettext("1 year"), 365}
          ],
          days <= max,
          do: {label, days}
  end

  # Only a drafts-only key can rotate; any other scope gets no window rather
  # than a refused mint, since the field sits on the shared form.
  defp rotatable_until(days, :draft_write) do
    allowed = for {_label, n} <- rotation_windows(), n > 0, do: n

    case Integer.parse(to_string(days)) do
      {n, ""} -> if n in allowed, do: DateTime.add(DateTime.utc_now(), n, :day)
      _ -> nil
    end
  end

  defp rotatable_until(_days, _access), do: nil

  # Only a read + write key can carry the capability; a box left ticked when
  # the scope was changed afterwards grants nothing rather than refusing the
  # mint, since the browser may still send it.
  defp live_writes("true", :read_write), do: true
  defp live_writes(_value, _access), do: false

  # Anything but an explicit opt-in falls back to read-only.
  defp access_scope("read_write"), do: :read_write
  defp access_scope("draft_write"), do: :draft_write
  defp access_scope(_), do: :read

  defp access_label(:read_write), do: gettext("Read + write")
  defp access_label(:draft_write), do: gettext("Drafts only")
  defp access_label(:read), do: gettext("Read-only")

  # A scope a newer release minted (#2604): named as stored, never as a scope
  # this release knows, since it may grant less than read.
  defp access_label(%UnknownAtom{value: scope}),
    do: gettext("Unrecognized scope (%{scope})", scope: scope)

  defp status(%{revoked_at: at, rotated_to: %KilnCMS.Accounts.ApiKey{}}) when not is_nil(at),
    do: {:rotated, gettext("Rotated")}

  defp status(%{revoked_at: at}) when not is_nil(at), do: {:revoked, gettext("Revoked")}
  defp status(%{valid: true}), do: {:active, gettext("Active")}

  # Unrevoked and unexpired, but refused at sign-in because this release does
  # not know its scope. "Expired" would be wrong: a release that knows the
  # scope signs it in again. Not for an erased owner's key, which no release
  # signs in, so the hint would be false: that falls through like any other
  # key refused for its owner.
  defp status(%{access: %UnknownAtom{}, expires_at: expires_at, user: %{anonymized_at: nil}}) do
    if DateTime.after?(expires_at, DateTime.utc_now()),
      do: {:unrecognized, gettext("Not accepted")},
      else: {:expired, gettext("Expired")}
  end

  defp status(_), do: {:expired, gettext("Expired")}

  defp status_hint(:unrecognized),
    do:
      gettext(
        "This release does not know the key's scope, so the key does not sign in here. A release that knows the scope will accept it again: revoke it if that is not wanted."
      )

  defp status_hint(_kind), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:api_keys}
    >
      <div class="space-y-8">
        <ConsoleOriginComponents.notice :if={@origin_refusal} id="console-origin-notice">
          {gettext("Creating keys is off. You see your own keys only, and can still revoke those.")}
        </ConsoleOriginComponents.notice>
        <div>
          <h1 class="mt-1 text-2xl font-semibold">{gettext("API keys")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext(
              "Grant headless / third-party access to the delivery API and the MCP authoring endpoint. A key acts as its owning user; read-only keys can never modify content, while read + write keys can author content within the owner's role. For public-only access, mint a read-only key on a viewer account; for an LLM author, mint a read + write key on an editor account."
            )}
          </p>
        </div>

        <div
          :if={@new_key}
          id="new-key-banner"
          class="rounded-lg border border-success/30 bg-success/10 p-4 space-y-2"
        >
          <p class="text-sm font-medium">
            {gettext("Copy this key now — it won't be shown again.")}
          </p>
          <div class="flex items-center gap-2">
            <code class="grow break-all rounded bg-base-100 px-2 py-1 text-sm">{@new_key}</code>
            <button
              type="button"
              phx-click="dismiss_new_key"
              class="rounded px-2 py-1 text-xs hover:bg-base-200"
            >
              {gettext("Dismiss")}
            </button>
          </div>
        </div>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Create a key")}</h2>
          <form
            id="new-api-key-form"
            phx-change="mint_form_changed"
            phx-submit="mint"
            class="grid gap-4 rounded-lg border border-base-content/15 p-4 sm:grid-cols-2"
          >
            <label class="text-sm">
              <span class="mb-1 block font-medium">{gettext("Name")}</span>
              <input
                type="text"
                name="name"
                value={@mint_values["name"]}
                required
                placeholder={gettext("e.g. marketing-site")}
                class="w-full rounded border border-base-content/30 px-2 py-1.5 text-sm"
              />
            </label>
            <label class="text-sm">
              <span class="mb-1 block font-medium">{gettext("Acts as")}</span>
              <%!-- The owner defaults to the signed-in admin, never to whoever sorts
                    first in the user list (#1771): a key authenticates as its
                    owner, so minting for someone else must be a visible,
                    deliberate choice. --%>
              <select
                id="new-api-key-owner"
                name="user_id"
                required
                aria-describedby="new-api-key-owner-hint"
                class="w-full rounded border border-base-content/30 px-2 py-1.5 text-sm"
              >
                <option
                  value=""
                  disabled
                  selected={!@actor_listed? and @mint_values["user_id"] in [nil, ""]}
                >
                  {gettext("Choose a user…")}
                </option>
                <option
                  :for={user <- @users}
                  value={user.id}
                  selected={chosen?(@mint_values, "user_id", user.id, @actor.id)}
                >
                  {owner_label(user, @actor)}
                </option>
              </select>
              <span id="new-api-key-owner-hint" class="mt-1 block text-xs text-base-content/70">
                {gettext(
                  "The key authenticates as this account and gets its role. It defaults to you; pick another user only to mint a key on their behalf."
                )}
              </span>
            </label>
            <label class="text-sm">
              <span class="mb-1 block font-medium">{gettext("Expires in")}</span>
              <select
                name="days"
                class="w-full rounded border border-base-content/30 px-2 py-1.5 text-sm"
              >
                <option
                  :for={{label, days} <- @durations}
                  value={days}
                  selected={chosen?(@mint_values, "days", days, 30)}
                >
                  {label}
                </option>
              </select>
            </label>
            <label class="text-sm">
              <span class="mb-1 block font-medium">{gettext("Access")}</span>
              <select
                name="access"
                class="w-full rounded border border-base-content/30 px-2 py-1.5 text-sm"
              >
                <%!-- Bound to `@mint_access`, so the select and the Live writes
                      option below always show the same scope. --%>
                <option value="read" selected={@mint_access == :read}>
                  {gettext("Read-only (delivery)")}
                </option>
                <option value="read_write" selected={@mint_access == :read_write}>
                  {gettext("Read + write (MCP authoring)")}
                </option>
                <option value="draft_write" selected={@mint_access == :draft_write}>
                  {gettext("Drafts only (headless service)")}
                </option>
              </select>
            </label>
            <div :if={@mint_access == :read_write} class="text-sm sm:col-span-2">
              <label class="flex items-start gap-2">
                <input
                  type="checkbox"
                  id="new-api-key-live-writes"
                  name="live_writes"
                  value="true"
                  checked={@mint_values["live_writes"] == "true"}
                  aria-describedby="new-api-key-live-writes-hint"
                  class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
                />
                <span class="font-medium">
                  {gettext(
                    "Live writes over MCP (rename tags and categories, link from published pages)"
                  )}
                </span>
              </label>
              <span
                id="new-api-key-live-writes-hint"
                class="mt-1 block text-xs text-warning-ink"
              >
                {gettext(
                  "These changes reach readers at once, with no draft and no review, and a model can be steered by text it reads in your content. Leave this off unless the key's client needs it. It can't be turned on later: mint a new key instead."
                )}
              </span>
            </div>
            <label class="text-sm">
              <span class="mb-1 block font-medium">{gettext("Self-rotation")}</span>
              <select
                id="new-api-key-rotation"
                name="rotate_days"
                aria-describedby="new-api-key-rotation-hint"
                class="w-full rounded border border-base-content/30 px-2 py-1.5 text-sm"
              >
                <option
                  :for={{label, days} <- @rotation_windows}
                  value={days}
                  selected={chosen?(@mint_values, "rotate_days", days, 0)}
                >
                  {label}
                </option>
              </select>
              <span id="new-api-key-rotation-hint" class="mt-1 block text-xs text-base-content/70">
                {gettext(
                  "Drafts-only keys only. Until this date the service can swap the key for a fresh one itself; after it, mint a new key. Other scopes ignore it."
                )}
              </span>
            </label>
            <div class="sm:col-span-2">
              <label class="block text-sm">
                <span class="mb-1 block font-medium">{gettext("Allowed networks (optional)")}</span>
                <textarea
                  id="new-api-key-networks"
                  name="allowed_cidrs"
                  rows="3"
                  placeholder="203.0.113.7&#10;198.51.100.0/24"
                  aria-describedby="new-api-key-networks-hint"
                  class="w-full rounded border border-base-content/30 px-2 py-1.5 font-mono text-sm"
                >{Phoenix.HTML.Form.normalize_value("textarea", @mint_values["allowed_cidrs"])}</textarea>
                <span id="new-api-key-networks-hint" class="mt-1 block text-xs text-base-content/70">
                  {gettext(
                    "One IPv4 or IPv6 address or range per line, such as the server that will call the API. From anywhere else the key is refused as if it were invalid. Leave empty to allow any network. It can't be changed later: mint a new key instead."
                  )}
                </span>
              </label>
              <%!-- The live region is always there, so a screen reader hears the
                    warning when typing a network brings it up. --%>
              <div role="status">
                <div
                  :if={@untrusted_forwarding? and @binds_networks?}
                  id="new-api-key-proxy-warning"
                  class="mt-2 rounded-lg border border-warning/40 bg-warning/10 p-3 text-sm text-warning-ink"
                >
                  <p class="font-medium">{gettext("Kiln may not see the caller's real address.")}</p>
                  <p class="mt-1">
                    {gettext(
                      "Your connection to this page arrived with a forwarding header, but not from a proxy that TRUSTED_PROXIES lists, and CLIENT_IP_HEADER is not in effect. If API calls come through the same proxy, Kiln checks this key against the proxy's address: the key is refused everywhere, or accepted from anywhere if its networks include the proxy."
                    )}
                  </p>
                  <p class="mt-1">
                    {gettext(
                      "On Fly.io, Railway or DigitalOcean App Platform, set CLIENT_IP_HEADER. Behind your own proxy, set TRUSTED_PROXIES. If your host supports neither, leave the networks empty."
                    )}
                  </p>
                  <p class="mt-1">
                    <a
                      id="new-api-key-proxy-guide-link"
                      href={docs_url("deploy-platforms.md#client-addresses-and-rate-limiting")}
                      target="_blank"
                      rel="noopener"
                      class="link inline-flex items-center gap-1 font-medium"
                    >
                      {gettext("Client addresses and rate limiting")}
                      <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
                      <span class="sr-only">{gettext("(opens in a new tab)")}</span>
                    </a>
                  </p>
                </div>
              </div>
            </div>
            <div class="flex items-end">
              <.button type="submit" variant="primary" disabled={@origin_refusal != nil}>
                {gettext("Create key")}
              </.button>
            </div>
          </form>
        </section>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Keys")} ({length(@keys)})</h2>

          <.empty_state :if={@keys == []} icon="hero-key" title={gettext("No API keys yet")}>
            {gettext("Mint a key above to grant headless or MCP access.")}
          </.empty_state>

          <div :if={@keys != []} class="overflow-x-auto">
            <table class="w-full text-left text-sm">
              <thead>
                <tr class="border-b border-base-content/15 text-xs uppercase tracking-wide text-base-content/70">
                  <th class="py-2 pr-3">{gettext("Name")}</th>
                  <th class="py-2 pr-3">{gettext("User")}</th>
                  <th class="py-2 pr-3">{gettext("Access")}</th>
                  <th class="py-2 pr-3">{gettext("Status")}</th>
                  <th class="py-2 pr-3">{gettext("Last used")}</th>
                  <th class="py-2 pr-3">{gettext("Expires")}</th>
                  <th class="py-2"></th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-content/5">
                <tr :for={key <- @keys} id={"api-key-#{key.id}"}>
                  <td class="py-2 pr-3">
                    <span class="font-medium">{key.name}</span>
                    <span
                      :if={key.rotatable_until}
                      class="block text-xs text-base-content/70"
                    >
                      {gettext("Rotates itself until %{date}",
                        date: Calendar.strftime(key.rotatable_until, "%Y-%m-%d")
                      )}
                    </span>
                    <span
                      :if={key.rotated_from_id}
                      class="block text-xs text-base-content/70"
                      title={key.rotated_from_id}
                    >
                      {gettext("Rotated from %{id}", id: String.slice(key.rotated_from_id, 0, 8))}
                    </span>
                  </td>
                  <td class="py-2 pr-3 text-base-content/70">{key.user && key.user.email}</td>
                  <td class="py-2 pr-3">
                    <span class={[
                      "rounded px-1.5 py-0.5 text-xs font-medium",
                      key.access == :read_write && "bg-warning/15 text-warning-ink",
                      key.access != :read_write && "bg-base-200 text-base-content/70"
                    ]}>
                      {access_label(key.access)}
                    </span>
                    <span
                      :if={key.live_writes}
                      title={
                        gettext(
                          "May rename tags and categories and write links over MCP, live at once."
                        )
                      }
                      class="ml-1 rounded bg-warning/15 px-1.5 py-0.5 text-xs font-medium text-warning-ink"
                    >
                      {gettext("Live writes")}
                    </span>
                    <span
                      :if={key.allowed_cidrs != []}
                      title={Enum.join(key.allowed_cidrs, ", ")}
                      class="ml-1 rounded bg-base-200 px-1.5 py-0.5 text-xs font-medium text-base-content/70"
                    >
                      {ngettext("%{count} network", "%{count} networks", length(key.allowed_cidrs))}
                    </span>
                  </td>
                  <td class="py-2 pr-3">
                    <% {kind, label} = status(key) %>
                    <span
                      title={status_hint(kind)}
                      class={[
                        "rounded px-1.5 py-0.5 text-xs font-medium",
                        kind == :active && "bg-success/15 text-success-ink",
                        kind == :revoked && "bg-error/15 text-error-ink",
                        kind == :rotated && "bg-base-200 text-base-content/70",
                        kind == :expired && "bg-base-200 text-base-content/70",
                        kind == :unrecognized && "bg-warning/15 text-warning-ink"
                      ]}
                    >
                      {label}
                    </span>
                  </td>
                  <td
                    class="whitespace-nowrap py-2 pr-3 text-base-content/70"
                    title={
                      key.last_used_at &&
                        gettext("Recorded at most once an hour. %{at}",
                          at: Calendar.strftime(key.last_used_at, "%Y-%m-%d %H:%M UTC")
                        )
                    }
                  >
                    {if key.last_used_at,
                      do: Calendar.strftime(key.last_used_at, "%Y-%m-%d"),
                      else: gettext("Never")}
                  </td>
                  <td class="whitespace-nowrap py-2 pr-3 text-base-content/70">
                    {Calendar.strftime(key.expires_at, "%Y-%m-%d")}
                  </td>
                  <td class="py-2 text-right">
                    <button
                      :if={is_nil(key.revoked_at)}
                      type="button"
                      phx-click="revoke"
                      phx-value-id={key.id}
                      data-confirm={gettext("Revoke this key? Clients using it will stop working.")}
                      data-confirm-action={gettext("Revoke key")}
                      data-confirm-danger
                      class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
                    >
                      {gettext("Revoke")}
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.console>
    """
  end
end
