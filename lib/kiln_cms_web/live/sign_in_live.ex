defmodule KilnCMSWeb.SignInLive do
  @moduledoc """
  `AshAuthentication.Phoenix.SignInLive` with the client's address attached, so
  the browser sign-in is charged the per-IP `:auth` bucket (#715).

  ## Why the limit cannot live where the event does

  `docs/threat-model.md` lists `/sign-in` under `:auth`, and the router does put
  `KilnCMSWeb.Plugs.RateLimit, :auth` on `:browser_auth`. But AshAuthentication's
  `sign_in_tokens_enabled?` defaults to true, so
  `AshAuthentication.Phoenix.Components.Password.SignInForm` handles `"submit"`
  **inside the LiveView** and calls `AshPhoenix.Form.submit/2` there. The
  credentials never travel through a form POST, so they never pass a pipeline.

  Nor can a hook catch the event on the way past. That form is a LiveComponent
  targeting `@myself`, and `Phoenix.LiveView.Diff.mount_component/3` gives a
  component socket a *fresh* `%Phoenix.LiveView.Lifecycle{}` — so a
  `:handle_event` hook attached by the LiveView never runs for it. There is no
  seam between the click and the password check.

  What there is, is the form's `context`, which the component tree threads from
  this view's `@context` assign down into `Form.for_action/3` and so onto the
  `Ash.Query`. So the limit is charged where the per-**account** budget already
  is — in `KilnCMS.Accounts.Preparations.ThrottleSignIn`, on the action itself —
  and this view's whole job is to tell it whose attempt it is. One attempt, one
  charge, on the same `:auth` bucket and the same address the HTTP form would
  have been keyed on.

  ## The alternative, and why not it

  Setting `sign_in_tokens_enabled? false` on the password strategy would make
  the form POST through `:browser_auth` — the pipeline that already carries
  `Plugs.RateLimit, :auth` — and would cover the register form the same way, in
  one DSL line rather than this. It was weighed and rejected on what it costs
  the page, not on difficulty: the token exchange is what lets the sign-in form
  render its own errors in place, and turning it off replaces that with a
  POST-redirect-flash round trip on every wrong password, on the surface where
  wrong passwords are most common. It also changes how `remember_me` is carried
  (`SignInForm.get_auth_path_params/2` passes it as a query param on the token
  exchange), which is live work in #699.

  ## Why a wrapper rather than a copy

  `sign_in_route`'s `live_view:` option is the supported way to swap the view,
  and everything below `mount/3` — the component tree, the overrides, the
  templates — is the library's. Delegating `render/1` and `handle_params/3`
  rather than restating them means an upstream change to the sign-in page
  arrives with the dependency instead of being silently frozen here.

  The one exception is the page template under `render/1` (`page/1`): it names
  `KilnCMSWeb.AuthSignIn` where upstream's names `Components.SignIn`, because
  that is the only way to draw the magic-link form with `autocomplete` on its
  email box (#2388). It is upstream's fifteen lines, and both it and
  `AuthSignIn` are held to upstream's by `KilnCMSWeb.AuthOverridesTest`, so a
  library change shows up there as a failure rather than being frozen here.

  It also picks up `use KilnCMSWeb, :live_view`, which the library's view cannot
  use, and with it `KilnCMSWeb.LiveRouteGuard` (#688) — so a url-less join to
  `/sign-in`, `/register` or `/reset` is now refused rather than mounting
  without its `live_session` hooks.

  ## Where the address comes from

  The socket's own handshake (`:peer_data` / `:x_headers`, declared on `/live` in
  the endpoint), resolved through `KilnCMSWeb.Plugs.ClientIp.resolve/2` so the
  trusted-proxy rule is the one rule the HTTP plug applies. Not from the session:
  that is signed at the *disconnected* render and replayable, so it would name
  whichever address fetched the page rather than the one submitting now.

  Only on a connected **root** mount — see `charge_here?/1`. The disconnected
  render is a plain HTTP request that already passed the `:auth` plug and has no
  submit to charge, so resolving an address for it would be work thrown away: a
  header scan and, behind a proxy, a CIDR parse per page load.

  When the address cannot be resolved the attempt is charged to
  `KilnCMSWeb.RateLimit`'s shared unknown-client bucket rather than exempted.
  The endpoint's `connect_info` makes that unreachable, so it would mean the
  transport was reconfigured — and the safe reading of "we do not know who this
  is" is not "so there is no limit".

  ## A browser that signed in before

  The known-device cookie (`KilnCMSWeb.KnownDeviceCookie`) is `HttpOnly`, so
  the socket never sees it. `KilnCMSWeb.Plugs.SecurityContext` reads it at the
  dead render and puts it in the human-verification context, which reaches
  this view through its session; `challenge_context/3` carries it into the
  map it rebuilds. The value is encrypted, which is what makes its place in
  the page's LiveView session safe.
  """
  use KilnCMSWeb, :live_view

  # `use KilnCMSWeb, :live_view` replaces `use AshAuthentication.Phoenix.Web,
  # :live_view`, and a module's `on_mount` list is compile-time — delegating
  # `mount/3` does not carry it over. This is the hook that list contained, and
  # it is load-bearing: the auth components report success by
  # `send(self(), {:put_flash, …})` (`Flash.put_flash!/3`), which nothing
  # receives without the `:handle_info` hook this attaches. Without it a
  # password-reset or magic-link request on these pages silently renders no
  # confirmation at all, and the LiveView logs "undefined handle_info" at debug.
  on_mount AshAuthentication.Phoenix.Utils.Flash

  # Titles `/sign-in`, `/register` and `/reset` from their `live_action`
  # (#559). They are one view in one live session, patched between, so the
  # hook retitles on `handle_params` as well as on mount.
  on_mount KilnCMSWeb.AuthPageTitle

  alias AshAuthentication.Phoenix.SignInLive, as: Upstream
  alias KilnCMS.Accounts.Preparations.ThrottleSignIn
  alias KilnCMSWeb.AuthOverrides
  alias KilnCMSWeb.Plugs.ClientIp
  alias KilnCMSWeb.RateLimit

  require Logger

  @impl true
  def mount(params, session, socket) do
    # A strict match on the two-tuple, deliberately. `mount/3` may legally
    # answer `{:ok, socket, opts}` and upstream marks this one `@doc false`, so
    # a release that started returning `temporary_assigns:` would break here —
    # but it would break at *compile* time, because Elixir's type checker knows
    # `Upstream.mount/3`'s return and rejects a clause for a shape it cannot
    # produce. Writing the tolerant `case` is therefore not an option, and the
    # strict match is the thing that makes the upgrade loud rather than a
    # `MatchError` on the production sign-in page.
    {:ok, socket} = Upstream.mount(params, session, socket)

    # A site's own identity provider (#1561), drawn under the library's forms.
    #
    # The org is resolved here, from the socket's host, by the same hook the
    # router lists — because that listing never takes effect: `sign_in_route`
    # de-duplicates its `on_mount` list *by module*, so of the three
    # `KilnCMSWeb.LiveUserAuth` hooks only the first (`:restore_locale`) runs,
    # and `:current_org` is never assigned on this page. Only the org is taken
    # from the hook's socket; this page's assigns are left as they were.
    {:cont, resolved} =
      KilnCMSWeb.LiveUserAuth.on_mount(:assign_current_org, params, session, socket)

    socket =
      socket
      |> assign(:site_sso, KilnCMS.Accounts.SiteSso.sign_in_option(resolved.assigns.current_org))
      |> assign(:passkey?, passkey_host?(resolved))
      |> close_registration(resolved.assigns.current_org)

    # The client and org the sign-in action's audit hook records (#2241).
    socket =
      update(
        socket,
        :context,
        &Map.merge(&1, KilnCMS.Security.AuthEvents.context(socket, resolved.assigns.current_org))
      )

    # Human verification (#2249): the door, the host, and the page's hints for
    # the forms — see `challenge_context/2`.
    socket = update(socket, :context, &Map.merge(&1, challenge_context(socket, params, &1)))

    if charge_here?(socket) do
      {:ok, update(socket, :context, &Map.merge(&1, client_ip_context(socket)))}
    else
      {:ok, socket}
    end
  end

  # The one `handle_params/3` in the app that passes its `uri` on rather than
  # discarding it, because upstream's signature takes it. Upstream discards it
  # today — but "a dependency ignores this argument" is not a property we
  # control across upgrades, and the argument is a URL the client chose (#687).
  # `vouch_uri/2` keeps the path and re-roots it on the authority the server
  # vouched for at mount, so a `live_patch` naming another org's host cannot
  # hand AshAuthentication that host.
  @impl true
  def handle_params(
        _params,
        _uri,
        %{assigns: %{live_action: :register, registration_closed?: true}} = socket
      ) do
    {:noreply,
     socket
     |> put_flash(:error, gettext("Registration is closed on this site."))
     |> push_navigate(to: ~p"/sign-in")}
  end

  def handle_params(params, uri, socket),
    do: Upstream.handle_params(params, KilnCMSWeb.LiveUserAuth.vouch_uri(socket, uri), socket)

  # A site that closed registration (`SiteRegistration` `registration_closed`)
  # offers no register form: `AuthOverrides.RegistrationClosed` takes the form
  # and its link off the page, and `handle_params/3` above sends `/register`
  # itself to `/sign-in`. Only a setting read as closed does: an unreadable one
  # leaves the form up, and the action answers that registration is
  # unavailable for a moment, which is true and worth retrying.
  defp close_registration(socket, org) do
    closed? = KilnCMS.Accounts.RegistrationPolicy.closed(org) == {:ok, true}

    socket
    |> assign(:registration_closed?, closed?)
    |> update(:overrides, fn overrides ->
      if closed?, do: [AuthOverrides.RegistrationClosed | overrides], else: overrides
    end)
  end

  # Upstream's page, then — on `/sign-in` only — the site's own single sign-on
  # (#1561): a button when the site has a usable provider with a verified
  # domain, or a line saying it is unavailable when the site has one that cannot
  # be used. Never a substitute provider in its place.
  @impl true
  def render(assigns) do
    ~H"""
    {page(assigns)}
    <.passkey_sign_in :if={@live_action == :sign_in and @passkey?} />
    <.site_sso :if={@live_action == :sign_in} option={@site_sso} />
    <.unlock_link :if={@live_action == :sign_in} />
    """
  end

  @doc false
  # Upstream's page template (`AshAuthentication.Phoenix.SignInLive.render/1`)
  # with `Components.SignIn` swapped for `KilnCMSWeb.AuthSignIn` (#2388), which
  # draws the magic-link form with `autocomplete` on its email box. Settings are
  # read under upstream's name, and `KilnCMSWeb.AuthOverridesTest` checks that
  # this hands its component exactly what upstream's hands `Components.SignIn`.
  def page(assigns) do
    ~H"""
    <div class={AuthOverrides.override_for(@overrides, Upstream, :root_class)}>
      <.live_component
        module={KilnCMSWeb.AuthSignIn}
        otp_app={@otp_app}
        live_action={@live_action}
        path={@path}
        auth_routes_prefix={@auth_routes_prefix}
        resources={@resources}
        reset_path={@reset_path}
        register_path={@register_path}
        id={AuthOverrides.override_for(@overrides, Upstream, :sign_in_id, "sign-in")}
        overrides={@overrides}
        current_tenant={@current_tenant}
        context={@context}
        gettext_fn={@gettext_fn}
      />
    </div>
    """
  end

  # The way out of a sign-in pause (#2250). Always drawn, and worded as a
  # question, never as "your account is locked": a pause answers exactly like a
  # wrong password, and a link shown only to a paused account would say which
  # accounts are paused.
  defp unlock_link(assigns) do
    ~H"""
    <p
      id="sign-in-unlock-link"
      class="mx-auto -mt-8 w-full max-w-sm pb-12 text-center text-sm text-base-content/70 lg:max-w-md"
    >
      {gettext("Paused after too many attempts?")}
      <a href={~p"/sign-in/unlock"} class="link">{gettext("Email me an unlock link")}</a>
    </p>
    """
  end

  # The passkey affordance (#331), server-rendered since #1681. It used to be
  # built by app.js with `innerHTML` after the LiveView root, which meant
  # English-only copy, a `location.pathname === "/sign-in"` test that missed a
  # locale-prefixed URL, and markup no test could see.
  #
  # Drawn only on a host where the ceremony can run (#2827,
  # `passkey_host?/1`): a passkey belongs to the main host, and a browser
  # refuses it on a site's own host, so a button there could only fail.
  #
  # Progressive enhancement is kept: the block ships `hidden`, and the
  # `PasskeySignIn` hook (assets/js/passkeys.js) reveals it only where
  # `PublicKeyCredential` exists — a browser without WebAuthn, or with
  # JavaScript off, never sees a button that cannot work.
  #
  # `phx-update="ignore"` on the hook's element, and the `hidden` on a CHILD of
  # it: LiveView patches an ignored container's own attributes but never its
  # children, so a render that reaches this block cannot put back the `hidden`
  # the hook removed, or wipe the failure line it wrote. Defensive today — the
  # form's own events patch only the library's LiveComponent, so nothing
  # re-renders this block now (a mutant without it passes the e2e spec) — but a
  # root re-render, such as a flash on this view, would.
  defp passkey_sign_in(assigns) do
    ~H"""
    <div
      id="passkey-sign-in"
      phx-hook="PasskeySignIn"
      phx-update="ignore"
      class="auth-card -mt-8 pb-12"
    >
      <div data-role="passkey" hidden>
        <%!-- Deliberately NOT worded "Sign in …": the accessible name must not
              collide with the password form's submit for /sign in/i selectors
              (e2e strict mode). --%>
        <button type="button" class="btn btn-default btn-block" data-role="passkey-sign-in">
          <.icon name="hero-key" class="size-4" />
          {gettext("Use a passkey")}
        </button>
        <p
          class="auth-muted mt-2 text-center text-xs"
          role="status"
          data-role="passkey-status"
          data-error-text={gettext("Passkey sign-in failed. Use another method.")}
        >
        </p>
      </div>
    </div>
    """
  end

  attr :option, :any, required: true

  defp site_sso(%{option: {:ok, _label}} = assigns) do
    ~H"""
    <div id="site-sso" class="mx-auto -mt-8 w-full max-w-sm pb-12 lg:max-w-md">
      <.button href={~p"/auth/site-sso"} class="w-full" id="site-sso-sign-in">
        <.icon name="hero-finger-print" class="size-4" />
        {site_sso_label(@option)}
      </.button>
    </div>
    """
  end

  defp site_sso(%{option: :unavailable} = assigns) do
    ~H"""
    <p
      id="site-sso-unavailable"
      role="status"
      class="mx-auto -mt-8 w-full max-w-sm pb-12 text-center text-sm text-base-content/70 lg:max-w-md"
    >
      {gettext("This site's single sign-on is unavailable right now. Sign in another way.")}
    </p>
    """
  end

  defp site_sso(assigns), do: ~H""

  defp site_sso_label({:ok, label}) when is_binary(label),
    do: gettext("Sign in with %{provider}", provider: label)

  defp site_sso_label(_option), do: gettext("Sign in with single sign-on")

  # What the sign-in and registration forms need to know about human
  # verification before anyone submits (#2249):
  #
  #   * whether to show the widget from the first render — the caller's own
  #     address is already past its threshold (`Gate.*_preshow?/1`, read from
  #     the security context above, so only on a connected mount), or the form
  #     POST was refused for want of one and redirected here with
  #     `?challenge=1`;
  #   * which other ways in this page offers, so the fallback line names only
  #     those (`ChallengeComponents.fallback_text/2`).
  #
  # The action reads only `surface` from it — never a host: the join URL is the
  # client's to choose, so no host from this socket may vouch for a token.
  #
  # The map replaces the one `KilnCMSWeb.Plugs.SecurityContext` wrote at the
  # dead render, which reaches this view through its session. So the
  # known-device cookie that plug found (`:known_device_cookie`) is carried
  # over here by hand, or the sign-in submitted from this page would never
  # see it.
  defp challenge_context(socket, params, context) do
    asked? = params_challenge?(params)

    carried =
      context
      |> Map.get(KilnCMS.Challenge.context_key(), %{})
      |> Map.take([:known_device_cookie])

    KilnCMS.Challenge.context(
      :browser,
      Map.merge(carried, %{
        preshow_sign_in: asked? or KilnCMS.Challenge.Gate.sign_in_preshow?(context),
        preshow_register: asked? or KilnCMS.Challenge.Gate.registration_preshow?(context),
        fallback: fallback_options(socket)
      })
    )
  end

  defp params_challenge?(%{"challenge" => "1"}), do: true
  defp params_challenge?(_params), do: false

  # A passkey only where this page draws its button (the block reveals itself
  # where WebAuthn exists); a sign-in link only while the magic-link strategy
  # is compiled in; the site's own single sign-on only when it has a usable one.
  defp fallback_options(socket) do
    passkey = if socket.assigns.passkey?, do: [:passkey], else: []

    magic_link =
      if match?({:ok, _}, AshAuthentication.Info.strategy(KilnCMS.Accounts.User, :magic_link)),
        do: [:magic_link],
        else: []

    site_sso = if match?({:ok, _}, socket.assigns[:site_sso]), do: [:site_sso], else: []

    passkey ++ magic_link ++ site_sso
  end

  # Whether a passkey ceremony can run on this page's host (#2827): the main
  # host or a console host, never a site's own. Read from the socket
  # `:assign_current_org` vouched for, not this page's, whose `host_uri` on a
  # connected mount is still the client's claim. A socket with no host (a
  # nested `live_render`) offers none.
  defp passkey_host?(resolved),
    do:
      KilnCMS.Accounts.WebAuthn.ceremony_host?(KilnCMSWeb.SecondFactorGate.socket_host(resolved))

  # A connected ROOT mount, which is the only socket that has a handshake to
  # read. `get_connect_info/2` raises `raise_root_and_mount_only!` when
  # `socket.private[:connect_info]` is absent, and a nested `live_render` child
  # has no `connect_info` of its own — upstream's moduledoc advertises rendering
  # this page that way, so the raise is reachable by a plugin panel or a custom
  # landing page. Degrading to "no address in context" there is right rather
  # than merely safe: a nested child's join was already charged by whatever
  # served its parent.
  defp charge_here?(socket), do: connected?(socket) and is_nil(socket.parent_pid)

  defp client_ip_context(socket) do
    x_headers = Phoenix.LiveView.get_connect_info(socket, :x_headers) || []

    peer_address =
      case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
        %{address: address} -> address
        _none -> nil
      end

    x_headers
    |> ClientIp.resolve(peer_address)
    |> warn_if_unresolved()
    |> RateLimit.client_key()
    |> ThrottleSignIn.client_ip_context()
  end

  # An unresolvable address shares one node-wide bucket, so this is the shape of
  # a total sign-in outage: `:auth` is 40/min, and if `connect_info` ever stops
  # carrying `:peer_data` the 41st attempt from *anyone* is refused. The
  # endpoint's declaration makes that unreachable today, which is exactly why it
  # would be an endpoint edit that broke it — so say so out loud rather than
  # leaving an operator to diagnose a silent, global refusal.
  defp warn_if_unresolved(nil) do
    Logger.warning("""
    A /live socket connected with no resolvable client address, so its sign-in \
    attempts share one node-wide rate-limit bucket with every other such socket \
    — which will refuse legitimate sign-ins once that bucket is spent. The \
    endpoint's `/live` `connect_info` must carry `:peer_data` and `:x_headers` \
    (see KilnCMSWeb.Endpoint).\
    """)

    nil
  end

  defp warn_if_unresolved(address), do: address
end
