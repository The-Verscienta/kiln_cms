defmodule KilnCMSWeb.SetupLive do
  @moduledoc """
  First-run setup wizard at `/setup` (#1317).

  Three steps — the admin account, the site's identity, a review — ending in
  one call to `KilnCMS.Accounts.Bootstrap.create_first_admin/1` and, with the
  created admin as the actor, an ordinary branding save. The wizard holds no
  privilege of its own: every write runs with authorization on, and the mount
  gate here is only UX — the enforceable gates (the `:bootstrap_admin` policy
  and the advisory lock) live in the core and hold for callers this LiveView
  never sees.

  Renders only while `Bootstrap.bootstrapped?/0` is false; afterwards `/setup`
  redirects home, permanently. Dev/CI never see it — `mix setup` seeds an
  admin. The wizard deliberately does not sign the operator in: creating a
  session cookie from a LiveView means minting tokens outside the normal
  password flow, and the operator typed this password five seconds ago — the
  finish screen sends them to `/sign-in`, second factors and all.
  """
  use KilnCMSWeb, :live_view

  require Logger

  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.Accounts.BreachedPassword
  alias KilnCMS.Branding
  alias KilnCMS.CMS
  alias KilnCMS.CMS.EditorialSettings
  alias KilnCMS.CMS.StarterContent
  alias KilnCMS.CMS.Validations.BrandTokens
  alias KilnCMS.StorableText
  alias KilnCMSWeb.AuthPasswordInput

  @impl true
  def mount(_params, _session, socket) do
    if Bootstrap.bootstrapped?() do
      {:ok, redirect(socket, to: ~p"/")}
    else
      {:ok,
       socket
       |> assign(:page_title, gettext("Set up your site"))
       |> assign(:brand, Layouts.brand_or_unbranded(socket.assigns))
       |> assign(:step, 1)
       |> assign(:admin, %{
         "email" => "",
         "name" => "",
         "password" => "",
         "password_confirmation" => ""
       })
       |> assign(:site, %{
         "site_name" => "",
         "brand_color" => "",
         "theme" => "standard",
         "editors_publish" => "true"
       })
       |> assign(:breach_hint, BreachedPassword.enabled?())
       |> assign(:admin_error, nil)
       |> assign(:site_error, nil)
       |> assign(:preview, nil)}
    end
  end

  @impl true
  def handle_event("validate_admin", %{"admin" => params}, socket) when is_map(params) do
    {:noreply, socket |> assign(:admin, params) |> assign(:admin_error, nil)}
  end

  def handle_event("continue_admin", %{"admin" => params}, socket) when is_map(params) do
    params = Map.merge(socket.assigns.admin, params)

    case admin_problem(params) do
      nil -> {:noreply, socket |> assign(:admin, params) |> assign(:step, 2)}
      problem -> {:noreply, socket |> assign(:admin, params) |> assign(:admin_error, problem)}
    end
  end

  def handle_event("validate_site", %{"site" => params}, socket) when is_map(params) do
    {:noreply,
     socket |> assign(:site, params) |> assign(:site_error, nil) |> assign_preview(params)}
  end

  def handle_event("continue_site", %{"site" => params}, socket) when is_map(params) do
    params = Map.merge(socket.assigns.site, params)
    socket = socket |> assign(:site, params) |> assign_preview(params)

    case site_problem(params) do
      nil -> {:noreply, socket |> assign(:site_error, nil) |> assign(:step, 3)}
      problem -> {:noreply, assign(socket, :site_error, problem)}
    end
  end

  def handle_event("back", %{"to" => to}, socket) when to in ["1", "2"] do
    {:noreply, assign(socket, :step, String.to_integer(to))}
  end

  # The site name is checked again here: a change event can replace it after
  # step two's Continue, and the admin would be created before branding and
  # the starter page refused it.
  def handle_event("finish", _params, socket) do
    case site_problem(socket.assigns.site) do
      nil -> finish(socket)
      problem -> {:noreply, socket |> assign(:step, 2) |> assign(:site_error, problem)}
    end
  end

  defp finish(socket) do
    admin = socket.assigns.admin

    case Bootstrap.create_first_admin(%{
           email: admin["email"],
           name: presence(admin["name"]),
           password: admin["password"],
           password_confirmation: admin["password_confirmation"]
         }) do
      {:ok, user, notices} ->
        save_branding(socket, user)
        save_publishing(socket, user)
        create_starter_home(socket, user)

        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext(
             "Your site is ready — sign in with the account you just created. A draft home page is waiting for you."
           )
         )
         |> put_breach_warning(notices)
         |> redirect(to: ~p"/sign-in")}

      {:error, :already_bootstrapped} ->
        # Someone else finished first (a race, or a second tab). Nothing to do
        # here — the instance has its admin.
        {:noreply, redirect(socket, to: ~p"/")}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:step, 1)
         |> assign(
           :admin_error,
           ash_error_message(error,
             fallback: gettext("The account could not be created."),
             labels: %{
               email: gettext("Email"),
               name: gettext("Display name"),
               password: gettext("Password")
             }
           )
         )}
    end
  end

  # `:error`, not `:info`: the info flash dismisses itself, and this is a nudge
  # to act on. It rides the redirect to /sign-in with the "site is ready" note.
  defp put_breach_warning(socket, notices) do
    if :password_breach in notices,
      do: put_flash(socket, :error, KilnCMS.Accounts.PasswordNotice.message()),
      else: socket
  end

  # Lightweight step gate so obvious problems surface next to the fields rather
  # than at Finish. The action re-validates all of it — this duplicates only
  # what makes for a decent form, and the bounds match `:bootstrap_admin`'s.
  defp admin_problem(params) do
    cond do
      not String.contains?(params["email"] || "", "@") ->
        gettext("Enter the email address you will sign in with.")

      String.length(params["password"] || "") < 8 ->
        gettext("The password needs at least 8 characters.")

      params["password"] != params["password_confirmation"] ->
        gettext("The passwords don't match.")

      true ->
        nil
    end
  end

  # The site name goes into the branding row and the starter Home page, and
  # Postgres can't store U+0000 or invalid UTF-8 in either.
  defp site_problem(params) do
    if StorableText.storable?(params["site_name"]),
      do: nil,
      else: dgettext("errors", "is invalid")
  end

  # Branding is optional and its absence must not fail the bootstrap: the admin
  # exists either way, and an error here is recoverable in the console. Runs as
  # the created admin — a platform admin passes the org-admin write policy on
  # every org, so no bypass is needed.
  defp save_branding(socket, user) do
    attrs =
      %{
        "site_name" => presence(socket.assigns.site["site_name"]),
        "brand_color" => presence(socket.assigns.site["brand_color"]),
        "theme" => socket.assigns.site["theme"]
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    if map_size(Map.drop(attrs, ["theme"])) > 0 or attrs["theme"] != "standard" do
      case CMS.save_site_branding(attrs,
             actor: user,
             tenant: socket.assigns.current_org,
             context: socket.assigns.security_context
           ) do
        {:ok, _row} ->
          :ok

        {:error, error} ->
          # Recoverable in the console, so it must not fail the bootstrap —
          # but "who finds out?": the operator does, in the log, not nobody.
          Logger.warning("first-run branding save failed: #{Exception.message(error)}")
      end
    end

    :ok
  end

  # "Who can publish?" — the one site that is ASKED (an upgraded install keeps
  # admin review; see `KilnCMS.CMS.EditorialSettings`). Written as the new admin
  # through the ordinary settings save. A failure leaves the safe answer —
  # editors submit for review — which Team can change, so it is logged, not
  # fatal.
  defp save_publishing(socket, user) do
    editors_publish? = socket.assigns.site["editors_publish"] != "false"

    case EditorialSettings.save(%{editors_can_publish: editors_publish?},
           actor: user,
           tenant: socket.assigns.current_org
         ) do
      {:ok, _settings} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "first-run publishing setting save failed, editors submit for review " <>
            "until it is set under Team: #{Exception.message(error)}"
        )
    end
  end

  # Something to write on first sign-in (see `KilnCMS.CMS.StarterContent`): a
  # draft Home page, which the site root serves once it is published. Same rule
  # as branding — the admin exists either way and the Overview checklist can
  # create the page later, so a failure is logged rather than fatal.
  defp create_starter_home(socket, user) do
    case StarterContent.ensure_home_page(user, socket.assigns.current_org,
           site_name: presence(socket.assigns.site["site_name"])
         ) do
      {:ok, _page} ->
        :ok

      {:error, error} ->
        Logger.warning("first-run home page create failed: #{Exception.message(error)}")
    end
  end

  defp assign_preview(socket, params) do
    case Branding.Color.derive(BrandTokens.normalize_color(params["brand_color"]) || "") do
      {:ok, color} -> assign(socket, :preview, color)
      :error -> assign(socket, :preview, nil)
    end
  end

  defp presence(nil), do: nil

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp theme_options do
    labels = %{
      standard: gettext("Standard — the stock look"),
      editorial: gettext("Editorial — serif, narrower reading column"),
      studio: gettext("Studio — wide, bold display headings"),
      monograph: gettext("Monograph — condensed display type, full-bleed images")
    }

    Enum.map(Branding.themes(), fn theme ->
      {Map.get(labels, theme, Phoenix.Naming.humanize(theme)), Atom.to_string(theme)}
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />

    <%!-- The banner and brand row are the page's `<header>` landmark, as in
          `Layouts.auth/1`, so nothing sits outside a landmark (#2390). --%>
    <header class="mx-auto w-full max-w-xl px-4 pt-12 sm:px-6">
      <div :if={KilnCMS.Environment.label()} class="-mt-6 mb-6 flex justify-center">
        <Layouts.environment_banner />
      </div>
      <%!-- The same brand row as the sign-in pages this wizard hands off to
            (#1681). Before an admin exists no site has branding, so this is the
            stock mark — which is the point: a new install's first screen should
            look like the product it is setting up. --%>
      <Layouts.auth_brand brand={@brand} />
    </header>

    <main id="main" class="mx-auto w-full max-w-xl px-4 pt-8 pb-12 sm:px-6">
      <div class="mb-8 text-center">
        <h1 class="auth-title">{gettext("Set up your site")}</h1>
        <p class="mt-2 text-sm text-base-content/70">
          {gettext("Three quick steps: your admin account, your site's look, and you're in.")}
        </p>
      </div>

      <ol class="mb-8 flex items-center justify-center gap-2 text-xs" aria-label={gettext("Steps")}>
        <li
          :for={
            {label, number} <- [{gettext("Account"), 1}, {gettext("Site"), 2}, {gettext("Finish"), 3}]
          }
          aria-current={@step == number && "step"}
          class={[
            "rounded-full px-3 py-1",
            if(@step == number,
              do: "bg-primary text-primary-content font-semibold",
              else: "bg-base-200 text-base-content/70"
            )
          ]}
        >
          {label}
        </li>
      </ol>

      <div :if={@step == 1} class="card card-pad space-y-4">
        <h2 class="text-sm font-medium">{gettext("Create your admin account")}</h2>

        <form id="setup-admin-form" phx-change="validate_admin" phx-submit="continue_admin">
          <div class="space-y-4">
            <.input
              name="admin[email]"
              type="email"
              value={@admin["email"]}
              label={gettext("Email")}
              autocomplete="username"
            />
            <.input
              id="setup-admin-name"
              name="admin[name]"
              type="text"
              value={@admin["name"]}
              label={gettext("Display name (optional)")}
              hint={gettext("Shown as the author byline on what you publish.")}
            />
            <.input
              id="setup-admin-password"
              name="admin[password]"
              type="password"
              reveal
              value={@admin["password"]}
              label={gettext("Password")}
              autocomplete="new-password"
              hint={gettext("At least 8 characters.")}
              aria-describedby={@breach_hint && "setup-breach-hint"}
            />
            <AuthPasswordInput.breach_hint
              id="setup-breach-hint"
              show={@breach_hint}
              refusable={true}
            />
            <.input
              id="setup-admin-password-confirmation"
              name="admin[password_confirmation]"
              type="password"
              reveal
              value={@admin["password_confirmation"]}
              label={gettext("Password (again)")}
              autocomplete="new-password"
            />

            <p :if={@admin_error} class="text-sm text-error" role="alert">{@admin_error}</p>

            <.button type="submit" variant="primary">{gettext("Continue")}</.button>
          </div>
        </form>
      </div>

      <div :if={@step == 2} class="card card-pad space-y-4">
        <h2 class="text-sm font-medium">{gettext("Name your site")}</h2>
        <p class="text-sm text-base-content/70">
          {gettext("All of this is optional and can be changed later under Branding.")}
        </p>

        <form id="setup-site-form" phx-change="validate_site" phx-submit="continue_site">
          <div class="space-y-4">
            <.input
              id="setup-site-name"
              name="site[site_name]"
              type="text"
              value={@site["site_name"]}
              label={gettext("Site name")}
              errors={List.wrap(@site_error)}
            />
            <.input
              id="setup-site-brand-color"
              name="site[brand_color]"
              type="text"
              value={@site["brand_color"]}
              label={gettext("Primary colour")}
              placeholder="#FF6200"
              hint={
                gettext(
                  "The light and dark variants, and the text colour on buttons, are derived from this so they always meet WCAG AA."
                )
              }
            />

            <div :if={@preview} class="flex items-center gap-2">
              <span
                class="inline-flex items-center rounded-md px-3 py-1.5 text-xs font-semibold"
                style={"background-color:#{@preview.light_primary};color:#{@preview.light_content}"}
              >
                {gettext("Light")}
              </span>
              <span
                class="inline-flex items-center rounded-md px-3 py-1.5 text-xs font-semibold"
                style={"background-color:#{@preview.dark_primary};color:#{@preview.dark_content}"}
              >
                {gettext("Dark")}
              </span>
            </div>

            <.input
              id="setup-site-theme"
              name="site[theme]"
              type="select"
              value={@site["theme"]}
              label={gettext("Theme")}
              options={theme_options()}
              hint={gettext("Typography and page width for the public pages.")}
            />

            <fieldset id="setup-publishing" class="space-y-2">
              <legend class="text-sm font-medium">{gettext("Who can publish?")}</legend>
              <label class="flex items-start gap-2 text-sm">
                <input
                  type="radio"
                  name="site[editors_publish]"
                  value="true"
                  checked={@site["editors_publish"] != "false"}
                  class="mt-1"
                />
                <span>
                  <span class="font-medium">{gettext("Editors publish their own work")}</span>
                  <span class="block text-xs text-base-content/70">
                    {gettext(
                      "Anyone with editor access can publish. Submitting for review stays available."
                    )}
                  </span>
                </span>
              </label>
              <label class="flex items-start gap-2 text-sm">
                <input
                  type="radio"
                  name="site[editors_publish]"
                  value="false"
                  checked={@site["editors_publish"] == "false"}
                  class="mt-1"
                />
                <span>
                  <span class="font-medium">{gettext("An admin approves everything")}</span>
                  <span class="block text-xs text-base-content/70">
                    {gettext("Editors submit for review, and an admin publishes.")}
                  </span>
                </span>
              </label>
              <p class="text-xs text-base-content/70">
                {gettext("Admins can always publish. You can change this later under Team.")}
              </p>
            </fieldset>

            <div class="flex items-center gap-3">
              <.button type="button" phx-click="back" phx-value-to="1">{gettext("Back")}</.button>
              <.button type="submit" variant="primary">{gettext("Continue")}</.button>
            </div>
          </div>
        </form>
      </div>

      <div :if={@step == 3} class="card card-pad space-y-4">
        <h2 class="text-sm font-medium">{gettext("Ready to finish")}</h2>

        <dl class="space-y-2 text-sm">
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/70">{gettext("Admin")}</dt>
            <dd class="font-medium">{@admin["email"]}</dd>
          </div>
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/70">{gettext("Site name")}</dt>
            <dd class="font-medium">{presence(@site["site_name"]) || gettext("(default)")}</dd>
          </div>
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/70">{gettext("Theme")}</dt>
            <dd class="font-medium">{@site["theme"]}</dd>
          </div>
          <div class="flex justify-between gap-4">
            <dt class="text-base-content/70">{gettext("Publishing")}</dt>
            <dd class="font-medium">
              {if @site["editors_publish"] == "false",
                do: gettext("An admin approves everything"),
                else: gettext("Editors publish their own work")}
            </dd>
          </div>
        </dl>

        <p class="text-sm text-base-content/70">
          {gettext(
            "You'll also get a draft home page to write. Once you publish it, it's what visitors see at your site's address."
          )}
        </p>

        <div class="rounded-lg border border-base-300 p-4 text-sm text-base-content/70">
          <p class="font-medium text-base-content">
            {gettext("A few things stay with the operator")}
          </p>
          <p class="mt-1">
            {gettext(
              "Object storage, outgoing email, and search are configured with environment variables, not in the console — see the environment variables guide in the docs when you need them."
            )}
          </p>
        </div>

        <div class="flex items-center gap-3">
          <.button type="button" phx-click="back" phx-value-to="2">{gettext("Back")}</.button>
          <.button type="button" variant="primary" phx-click="finish">
            {gettext("Create account and finish")}
          </.button>
        </div>
      </div>
    </main>
    """
  end
end
