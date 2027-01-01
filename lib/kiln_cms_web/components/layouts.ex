defmodule KilnCMSWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use KilnCMSWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  alias KilnCMS.Branding

  @doc """
  The masked CSRF token for the `<meta>` tag in `root.html.heex`, or `nil` if
  one can't be produced (#681).

  The root layout now also wraps error pages (`render_errors: [root_layout:
  …]`), which can render from a conn that never reached the normal pipeline — a
  raise from an endpoint-level plug ahead of `Plug.Session` hands the error
  renderer the endpoint's *entry* conn. `get_csrf_token/0` happens not to raise
  there today (it mints a token from the process dictionary), but the error
  handler is the one place a second failure is least acceptable, so token
  resolution fails safe rather than trusting that. An error page carries no
  form to protect, so `nil` is a fine answer; on every normal path a session is
  present and this returns the real token, unchanged.

  `nil` too for a response marked for a shared cache (#2630,
  `KilnCMSWeb.SharedCache`): the token belongs to one session, and a CDN would
  hand it to every later visitor. Asking for one would also mint it into a
  visitor's session, so the shared response would carry a `set-cookie`.
  """
  @spec csrf_token(map()) :: String.t() | nil
  def csrf_token(assigns \\ %{}) do
    if KilnCMSWeb.SharedCache.shared?(assigns[:conn]), do: nil, else: get_csrf_token()
  rescue
    _ -> nil
  end

  @public_bundle_key {__MODULE__, :public_bundle_built?}

  @doc """
  The script `root.html.heex` loads: `public.js` for a signed-out content page,
  `app.js` for everything else (#2402).

  `public.js` (`assets/js/public.js`) carries what a dead, delivered page uses —
  the human-verification mount and the ⌘K shortcut — and none of LiveView or
  the console. It is chosen only when all of these hold:

    * the controller opted in with `assign(conn, :js_bundle, :public)`
      (`KilnCMSWeb.Plugs.PublicJsBundle`). Per controller, never in a pipeline:
      `Phoenix.LiveView.Controller.live_render/3` merges the conn's assigns
      into the root layout's, so a pipeline assign would reach `MembershipLive`
      and the plugin LiveViews in the same scope;
    * no LiveView is rendering (`:live_module` is unset) — a second guard on
      the same leak;
    * the flash is empty. `Layouts.flash_group/1` closes through a LiveView JS
      command and a hook, which LiveView runs on a dead page too; app.js is
      the one that has them;
    * `public.js` was built. A custom asset build that skipped the
      `kiln_public` profile keeps app.js, which mounts the same widgets, rather
      than a script that 404s.
  """
  @spec js_bundle_path(map()) :: String.t()
  def js_bundle_path(assigns) do
    if app_js?(assigns),
      do: ~p"/assets/js/app.js",
      else: ~p"/assets/js/public.js"
  end

  @doc "Whether this page loads `app.js`; see `js_bundle_path/1`."
  @spec app_js?(map()) :: boolean()
  def app_js?(assigns), do: not (public_bundle?(assigns) and public_bundle_built?())

  @doc """
  The dialog every `data-confirm` asks in, once per page, filled in and opened by
  `assets/js/confirm_dialog.js`.

  In the root layout rather than in `console/1`: the script opens it, and a
  LiveView patch would close whatever the client opened inside the view. That
  layout draws it only where app.js loads (`app_js?/1`), the script that drives it.

  The words are here because the script has no translations. A control brings its
  own through `data-confirm`, `data-confirm-action` and `data-confirm-dismiss`;
  see `docs/design-language.md`.
  """
  def confirm_dialog(assigns) do
    ~H"""
    <dialog
      id="confirm-dialog"
      class="confirm-dialog"
      role="alertdialog"
      aria-labelledby="confirm-dialog-title"
      data-action={gettext("Continue")}
      data-dismiss={gettext("Cancel")}
      data-close={gettext("Close")}
      data-stale={
        gettext("This changed while you were deciding, so nothing was done. Check it and try again.")
      }
    >
      <h2 id="confirm-dialog-title" class="confirm-dialog-title" data-confirm-title></h2>
      <p id="confirm-dialog-body" class="confirm-dialog-body" aria-live="polite" data-confirm-body>
      </p>
      <div class="confirm-dialog-actions">
        <button type="button" class="btn btn-default" data-confirm-cancel>
          {gettext("Cancel")}
        </button>
        <button type="button" class="btn btn-primary" data-confirm-accept>
          {gettext("Continue")}
        </button>
      </div>
    </dialog>
    """
  end

  defp public_bundle?(assigns) do
    assigns[:js_bundle] == :public and is_nil(assigns[:live_module]) and
      assigns[:flash] in [nil, %{}]
  end

  @doc """
  Whether `priv/static/assets/js/public.js` exists. Outside dev the answer,
  hit or miss, is looked up once per VM and kept in `:persistent_term`: a
  running release's build does not change, and every delivered page asks.
  Under the code reloader it is looked up on every call, so a dev server that
  boots before its esbuild watcher wrote the file, or whose assets were
  cleaned, follows the disk instead of a stale answer.
  """
  @spec public_bundle_built?() :: boolean()
  def public_bundle_built? do
    case :persistent_term.get(@public_bundle_key, nil) do
      nil ->
        built? =
          :kiln_cms
          |> Application.app_dir("priv/static/assets/js/public.js")
          |> File.exists?()

        unless code_reloading?(), do: :persistent_term.put(@public_bundle_key, built?)
        built?

      built? ->
        built?
    end
  end

  defp code_reloading? do
    :kiln_cms
    |> Application.get_env(KilnCMSWeb.Endpoint, [])
    |> Keyword.get(:code_reloader, false)
  end

  @doc false
  # Tests: force the answer (`true`/`false`) or forget it (`nil`) so the next
  # call looks at the disk again. `mix test` builds no assets, so a test that
  # expects `public.js` has to say it was built.
  @spec put_public_bundle_built(boolean() | nil) :: :ok
  def put_public_bundle_built(nil) do
    :persistent_term.erase(@public_bundle_key)
    :ok
  end

  def put_public_bundle_built(built?) when is_boolean(built?),
    do: :persistent_term.put(@public_bundle_key, built?)

  @doc """
  Emits the request org's brand colour tokens as an **unlayered** `<style>`
  block, or nothing at all when the site is unbranded (#48).

  Deliberately not an inline `style=` on `<html>`: an inline style outranks the
  `[data-theme="dark"]` selector, so the dark-mode primary would never apply.
  Only a `<style>` block can carry both rules — see
  `KilnCMS.Branding.css_variables/1` for the full cascade reasoning.

  Permitted with no nonce: `style-src` is `'self' 'unsafe-inline'` and carries
  no nonce source (`KilnCMSWeb.Router`).
  """
  attr :brand, KilnCMS.Branding,
    required: true,
    doc: "the resolved brand — see `brand_or_unbranded/1`, which fails closed (#701)"

  # Every byte of the brand CSS is re-derived from parsed color channels (see the comment above).
  # sobelow_skip ["XSS.Raw"]
  def brand_tokens(assigns) do
    assigns = assign(assigns, :css, assigns.brand.css)

    # `{...}` does NOT interpolate inside <style> (a HEEx raw-text element), so
    # this must use <%= %>. `raw/1` is likewise required: escaping would turn the
    # selector into `[data-theme=&quot;dark&quot;]`, and <style> does not decode
    # character references — dark mode would silently break. Safe because every
    # emitted byte is re-derived from parsed colour channels, never passed through.
    ~H"""
    <style :if={@css}>
      <%= Phoenix.HTML.raw(@css) %>
    </style>
    """
  end

  @doc """
  The site's code-injection custom stylesheet (#1318), in a `<style>` element
  this component owns — the CSS-only half of #490's snippet fields.

  `raw/1`, like `brand_tokens/1` above and for the same raw-text-element
  reason; what makes it safe against element breakout is a two-sided contract:
  `KilnCMS.CMS.Validations.CustomCssStaysCss` refuses `</style` at write time
  and the read-time guard in `KilnCMS.CodeInjection` drops it when resolving the row. The
  value is otherwise verbatim on purpose — this field carries code injection's
  trust model (org-admin write, paper trail, delivery-only render), not
  branding's.
  """
  attr :injection, :any,
    default: nil,
    doc: "the resolved `%KilnCMS.CodeInjection{}`, set only by the :delivery pipeline"

  # Code injection's org-admin custom CSS, delivery pages only; KilnCMS.CodeInjection drops a
  # value that could close the <style>.
  # sobelow_skip ["XSS.Raw"]
  def custom_css(assigns) do
    assigns = assign(assigns, :css, assigns.injection && assigns.injection.custom_css)

    ~H"""
    <style :if={@css} data-custom-css>
      <%= Phoenix.HTML.raw(@css) %>
    </style>
    """
  end

  @doc """
  An org admin's code injection snippet (`:head_html` or `:footer_html`), raw.
  `injection` is set only by `KilnCMSWeb.Plugs.CodeInjection` in the `:delivery`
  pipeline, so this renders nothing on the editor console (see the root layout).
  """
  @spec code_injection_html(map() | nil, :head_html | :footer_html) :: Phoenix.HTML.safe()
  # Running the org admin's own <script> is the feature: org-admin writes only,
  # versioned, delivery pages only, under a CSP that allows its recorded origins.
  # sobelow_skip ["XSS.Raw"]
  def code_injection_html(injection, part),
    do: Phoenix.HTML.raw((injection && Map.get(injection, part)) || "")

  @doc """
  Inner layout for the AshAuthentication pages, rendering the white-label banner
  the compile-time `Components.Banner` overrides can't express (#48).

  `AshAuthentication.Phoenix.Overrides` values are Spark DSL literals resolved at
  render from a compile-time map, so there is no per-request hook for the logo or
  the site name. The Banner is blanked in `KilnCMSWeb.AuthOverrides` and this
  layout draws it instead — wired in via `layout:` on the auth route macros, with
  `:assign_current_org` added to their `on_mount` (it resolves from the socket
  host and needs no signed-in user).
  """
  # Deliberately NO `attr :current_org` with a default. `attr` compiles a
  # `Map.put_new/3` into the function, so a declared default puts the key on the
  # assigns *before* the body sees them — which would make the absent case below
  # unreachable, and this layout would go on rendering the default org's
  # identity for a join that resolved no org at all (#701).
  # Always present when this runs as a live layout; the default only guards a
  # direct render in a test. Safe to default (unlike `:current_org` above),
  # since there is no absent-vs-nil distinction to preserve here.
  attr :flash, :map, default: %{}
  slot :inner_content

  def auth(assigns) do
    # `put_new(:__changed__, nil)`: this is also a *controller* layout now
    # (`/sign-in/verify`, #1676), and a controller hands a layout a plain map
    # with no change-tracking key, which `assign/3` refuses. `nil` means "render
    # everything" — what a dead render does anyway — and `put_new` leaves a
    # LiveView's own tracking alone.
    assigns =
      assigns
      |> Map.put_new(:__changed__, nil)
      |> assign(:brand, brand_or_unbranded(assigns))

    ~H"""
    <%!-- Sign-in is where an operator forms their belief about which deployment
          they are on, and a scrubbed clone shows production's logo and site name
          here (#469). Telling them after they authenticate is one page too late. --%>
    <%!-- The banner and brand row are the page's `<header>` landmark, so nothing
          sits outside a landmark (axe `region`, #2162). --%>
    <header>
      <div :if={KilnCMS.Environment.label()} class="-mt-4 mb-4 flex justify-center">
        <.environment_banner />
      </div>
      <.auth_brand brand={@brand} class="mb-6" />
    </header>
    <%!-- `#main` matches the global skip link in `root.html.heex` — auth was the
          only shell that omitted the landmark, so keyboard users had nowhere to
          land after "Skip to content". `data-credentials`: what is typed here is
          no text to hold a page for (`assets/js/app.js`, #4093). --%>
    <main id="main" data-credentials>
      <%!-- The page's one `h1` (#2162). Visually hidden because every view here
            already draws a visible heading of its own, and the library's
            `h2` labels cannot be turned into an `h1` from outside. It is the
            title the tab shows, which `KilnCMSWeb.AuthPageTitle` sets from the
            `live_action` and re-sets on `live_patch`, so it follows
            sign-in / register / reset without a second mapping. `/sign-in/verify`
            hands the layout the same assign from its controller. --%>
      <h1 :if={assigns[:page_title]} class="sr-only">{@page_title}</h1>
      <%!-- The library's own live layout renders `Components.Flash`; replacing it
            with this layout (for the white-label banner above) dropped it, so a
            flash set on an auth page was held in the socket and never drawn (#884).
            `Password.ResetForm` / `MagicLink` report success *only* by flashing —
            without this the /reset and magic-link forms gave no feedback at all.
            Kiln's own `flash_group` (as `Layouts.app/1` uses) rather than the
            library's `Components.Flash`, so auth toasts match the rest of the
            console; that is why the `Components.Flash` override is now gone.
            Inside `<main>` so the toast is in a landmark too. --%>
      <.flash_group flash={@flash} />
      {@inner_content}
    </main>
    """
  end

  @doc """
  The brand row over the sign-in family and the first-run wizard: the site's
  logo and name, linking home.

  One component rather than two copies (#1681): the wizard used to open on a
  bare heading while every auth page it leads to carried the brand, so the very
  first screen of a new install was the one that did not look like the product.
  The caller resolves `brand` — `brand_or_unbranded/1` for both today — so this
  never decides whose identity to show.
  """
  attr :brand, :map, required: true
  attr :class, :string, default: nil

  def auth_brand(assigns) do
    ~H"""
    <div class={["flex w-full justify-center", @class]}>
      <a href="/" class="auth-brand">
        <.brand_mark brand={@brand} class="h-10 w-auto" />
        <span>{@brand.site_name}</span>
      </a>
    </div>
    """
  end

  @doc """
  The brand to render when the caller may not have resolved an organization at
  all (#701).

  `Branding.for_org(nil)` resolves the **default** organization, which is right
  when a caller deliberately asks for the instance-wide identity and wrong when
  it simply never found out. On a tenant host the second case renders another
  site's name and logo — the leak #48 exists to prevent, and the one #680 and
  #558 closed for the token preview and the error pages.

  The two are distinguishable, and the distinction is exactly the bug: a hook
  that ran always *assigns* `:current_org` (`LiveUserAuth.request_org!/1` returns
  an org or raises), so a **missing key** means no hook ran. So an absent key
  renders unbranded, and a present one keeps resolving as before, including the
  legitimate `nil`.

  ## What this does and does not close

  Defence in depth, and never the whole answer for #701. A url-less join matches
  no route, and the LiveView channel takes the layout from the matched route's
  `live_session` too — so such a join falls back to `view.__live__()[:layout]`.
  For the AshAuthentication views that was *their* layout, not this one, so this
  function never ran on that path and could not have saved it.

  What closed #701 was putting those views behind `KilnCMSWeb.LiveRouteGuard`
  instead (`KilnCMSWeb.AuthLive`), so the join is refused before any layout is
  chosen.

  What this holds for is every path that *does* reach these layouts with no
  resolved org — which is none today (`Plugs.SetTenant` always assigns, and every
  `live_session` carries `:assign_current_org`), and that is the point: the next
  one should render stock rather than another tenant.

  Failing closed here rather than in `Branding.for_org/1` is deliberate. That
  function has callers for which `nil` genuinely means "the instance", the mail
  senders and `SignInAlert` among them; making *it* fail closed would turn a
  branded single-org deployment's reset emails and page titles into stock
  "KilnCMS" to fix a leak that only exists where a hook was skipped.
  """
  @spec brand_or_unbranded(map()) :: Branding.t()
  def brand_or_unbranded(assigns) do
    if Map.has_key?(assigns, :current_org) do
      Branding.for_org(assigns[:current_org])
    else
      Branding.defaults()
    end
  end

  @doc """
  The home-screen icon for iOS (`apple-touch-icon`): the site's verified app
  icon, else the stock mark (#629).

  Through `Branding.verified_app_icon/1`, which is also what the manifest's
  icons and shortcuts gate on — so this link and the manifest can never
  disagree about whether the site has a usable icon.

  Two caveats worth knowing, because this surface is less forgiving than the
  manifest. iOS accepts only PNG and JPEG here, which is why
  `KilnCMS.Branding.AppIcon` refuses a WebP or GIF that the media library would
  otherwise allow. And unlike the manifest — which keeps the stock entries
  alongside a brand icon precisely so an icon that 404s after verification
  cannot make the app uninstallable — `apple-touch-icon` is a single href with
  no second candidate. Verification runs at save and again on a nightly
  AshOban sweep (`SiteBranding` `:reverify_app_icon`, #1147): after a couple of
  consecutive failures the measured size is cleared (URL kept), so this link
  falls back to the stock mark instead of a dead brand URL.
  """
  @spec app_icon_href(map()) :: String.t()
  def app_icon_href(assigns) do
    case assigns |> brand_or_unbranded() |> Branding.verified_app_icon() do
      {url, _size} -> url
      nil -> ~p"/images/apple-touch-icon.png"
    end
  end

  @doc """
  The link-preview values for this page, resolved once for both the Open Graph
  and the X (Twitter) Card tags in `root.html.heex` (#2258), so the two sets
  can never disagree.

  Each value is a non-blank string or `nil`; the layout emits a tag only for a
  non-`nil` value, so no tag ever carries `content=""`.

    * `title` — the page's `page_title`, else the site name (what `<title>`
      shows on a page with no title of its own, e.g. the stock home page).
    * `description` — the page's `meta_description`, else `nil`.
    * `image` — `social_image/1`: absolute, on this request's own host.
    * `card` — `"summary_large_image"` when there is an image, else
      `"summary"`.
    * `site` — the branding `twitter_site` (`@handle`), else `nil`. Like the
      brand image it is resolved only for a present, non-nil `:current_org`:
      a nil org would resolve the DEFAULT org's branding, which on a
      pre-router error page is not necessarily this host's site.
  """
  @spec social_meta(map()) :: %{
          title: String.t(),
          description: String.t() | nil,
          image: String.t() | nil,
          card: String.t(),
          site: String.t() | nil
        }
  def social_meta(assigns) do
    image = social_image(assigns)

    %{
      title: present(assigns[:page_title]) || brand_or_unbranded(assigns).site_name,
      description: present(assigns[:meta_description]),
      image: image,
      card: if(image, do: "summary_large_image", else: "summary"),
      site: with_org_brand(assigns, & &1.twitter_site)
    }
  end

  @doc """
  The `og:image` for this page: the page's own, else the site's branding image
  (#560).

  Three properties, each of which the issue asks for explicitly:

  **The page-level chain does not move.** Delivery reads `seo_image` alone and
  assigns it as `:og_image`; this only supplies a fallback *beneath* that, so a
  page that sets one still wins. A blank page value is no value: it falls
  through to the brand image rather than emitting `content=""` (#2258).

  **The URL is made absolute against the REQUEST'S OWN host**
  (`KilnCMSWeb.Tenant.absolute_url/2`, #557, #2258). That is why this was
  blocked: the only base URL used to be the deployment-global
  `:public_base_url`, so on a tenant subdomain or custom domain the tag would
  have advertised an image on the wrong host — and a wrong absolute URL in a
  link preview is worse than no tag. The page's own image goes through the
  same rule as the brand one: a media-library `seo_image` is a site-relative
  path, and a crawler cannot resolve that.

  **It fails closed**, like `brand_or_unbranded/1` and for the same reason: a
  missing `:current_org` key means no hook ran, and answering that with the
  default org's branding would put another tenant's image on this page. A
  relative page image with no org is dropped for the same reason.
  """
  @spec social_image(map()) :: String.t() | nil
  def social_image(assigns) do
    page_social_image(assigns) ||
      with_org_brand(
        assigns,
        &KilnCMSWeb.Tenant.absolute_url(assigns.current_org, &1.social_image_url)
      )
  end

  defp page_social_image(assigns) do
    case present(assigns[:og_image]) do
      nil -> nil
      image -> KilnCMSWeb.Tenant.absolute_url(assigns[:current_org], image)
    end
  end

  # Applies `fun` to this site's resolved branding only when a hook resolved a
  # real org — a missing key or a nil org yields `nil`, never the default org's
  # values. `present/1` keeps a blank result from becoming `content=""`.
  defp with_org_brand(assigns, fun) do
    case assigns do
      %{current_org: org} when not is_nil(org) -> org |> Branding.for_org() |> fun.() |> present()
      _ -> nil
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil

  @doc "The site name for an org, resolved through the branding fallback chain."
  def brand_name(org), do: Branding.for_org(org).site_name

  @doc """
  The brand's logo `<img>`, decorative (the site name sits beside it).

  The built-in mark is a 278x379 PNG that is shown at 20-40 css px, so it gets
  a right-sized WebP/PNG pair in a `<picture>` (#2165) — on public pages, the
  thin shell and the console sidebar alike (#2400). Anything else — an
  operator's own `logo_url` — renders as a plain `<img>` of that URL, untouched.
  The built-in mark carries explicit dimensions so the row does not shift while
  it loads; a custom URL's size is unknown, so it carries none rather than a wrong one.
  """
  attr :brand, :map, required: true
  attr :class, :string, default: nil

  def brand_mark(assigns) do
    assigns = assign(assigns, :default?, assigns.brand.logo_url == Branding.default_logo_url())

    ~H"""
    <picture :if={@default?}>
      <source type="image/webp" srcset={~p"/images/logo-mark-sm.webp"} />
      <img
        src={~p"/images/logo-mark-sm.png"}
        width="88"
        height="120"
        class={@class}
        alt=""
        referrerpolicy="no-referrer"
      />
    </picture>
    <img
      :if={!@default?}
      src={@brand.logo_url}
      class={@class}
      alt=""
      referrerpolicy="no-referrer"
    />
    """
  end

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash} current_scope={@current_scope} current_user={@current_user}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :current_user, :map, default: nil, doc: "the signed-in user, if any"

  attr :current_org, :any,
    default: nil,
    doc: "the request's organization (#336), supplying the white-label branding (#48)"

  attr :container_class, :string,
    default: "mx-auto max-w-5xl space-y-4",
    doc: "classes for the main content container"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <%!-- Hidden target for the ⌘K/Ctrl-K shortcut: clicking a `navigate` link does
          a client-side LiveView navigation (no full reload) when connected, and
          falls back to a normal load otherwise (#139). --%>
    <.link
      navigate={~p"/editor/search"}
      id="cmdk-search-link"
      class="sr-only"
      tabindex="-1"
      aria-hidden="true"
    >
      {gettext("Search")}
    </.link>
    <%!-- The thin shell's own banner (home, developers, auth-adjacent pages):
          an operator forms their belief about which deployment they are on
          wherever they are, not only inside `console`, which renders its own.
          `/editor/api-keys` — minting a key against the wrong deployment is one
          of the more expensive mistakes on the surface (#469) — now renders in
          `console`, so it carries that one. --%>
    <.environment_banner />
    <header class="border-b border-base-content/10 px-4 py-4 sm:px-6 lg:px-8">
      <div class="mx-auto flex max-w-6xl items-center justify-between gap-4">
        <a href="/" class="flex items-center gap-3">
          <.brand_mark brand={Branding.for_org(@current_org)} class="h-8 w-auto" />
          <span class="text-sm font-semibold tracking-tight">{brand_name(@current_org)}</span>
        </a>
        <nav class="flex items-center gap-2 sm:gap-3">
          <%!-- Desktop: inline links --%>
          <div class="hidden items-center gap-2 sm:flex sm:gap-3">
            <.nav_links current_user={@current_user} />
            <.locale_switcher />
          </div>

          <.theme_toggle />

          <%!-- Mobile: hamburger disclosure --%>
          <details class="relative sm:hidden">
            <summary class="flex cursor-pointer list-none items-center rounded-lg p-2 text-base-content/80 hover:bg-base-200 [&::-webkit-details-marker]:hidden">
              <.icon name="hero-bars-3" class="size-5" />
              <span class="sr-only">{gettext("Menu")}</span>
            </summary>
            <div class="absolute right-0 z-50 mt-2 flex w-52 flex-col gap-0.5 rounded-lg border border-base-content/10 bg-base-100 p-2 shadow-lg">
              <.nav_links current_user={@current_user} />
              <div class="mt-1 border-t border-base-content/10 px-1 pt-2">
                <.locale_switcher />
              </div>
            </div>
          </details>
        </nav>
      </div>
    </header>

    <main id="main" class="px-4 py-12 sm:px-6 sm:py-16 lg:px-8">
      <div class={@container_class}>
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  The **console** shell — the authoring/admin app frame in the Kiln design
  language: a persistent left sidebar (brand + grouped navigation + account) and
  a sticky top bar (page title + search + actions + theme). This is what makes
  the editor read as an *application* rather than a Phoenix-generated site. Use
  it for every `/editor/*` LiveView; pass `active` to light the current nav item.

  ## Examples

      <Layouts.console flash={@flash} current_user={@current_user}
        page_title={gettext("Content")} active={:content}>
        <:actions><.button variant="primary">New page</.button></:actions>
        ...
      </Layouts.console>
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :current_user, :map, default: nil, doc: "the signed-in user, if any"

  attr :current_org, :map,
    default: nil,
    doc: "the request's org (#419) — the nav's effective-tier is resolved against it"

  attr :page_title, :string, default: nil, doc: "shown in the top bar"

  attr :active, :atom,
    default: nil,
    doc: "which sidebar nav item to mark current (e.g. :content, :media)"

  attr :container_class, :string,
    default: "mx-auto max-w-6xl",
    doc: "classes for the workspace content container"

  slot :actions, doc: "controls rendered at the right of the top bar"
  slot :inner_block, required: true

  def console(assigns) do
    ~H"""
    <%!-- Hidden ⌘K target: a client-side navigation when connected (see app/1). --%>
    <.link
      navigate={~p"/editor/search"}
      id="cmdk-search-link"
      class="sr-only"
      tabindex="-1"
      aria-hidden="true"
    >
      {gettext("Search")}
    </.link>

    <.dev_assets_banner />

    <%!-- `minmax(0, 1fr)`, not a bare `1fr`: a `1fr` track never shrinks below
          its content's min-content width, so one wide descendant (a long <pre>,
          a wide table) widened the column past the viewport and scrolled the
          whole shell sideways — even when that descendant scrolls itself.

          `var(--side-w,16rem)`, not a bare `var(--side-w)`: the token lives in
          app.css, and a stylesheet built before it existed made the whole
          track list invalid — one full-width column, the workspace pushed
          below the fold (#1755). The fallback is the expanded width. --%>
    <div class="min-h-screen bg-base-100 lg:grid lg:grid-cols-[var(--side-w,16rem)_minmax(0,1fr)]">
      <%!-- CSS-only mobile drawer: the peer checkbox drives the sidebar + backdrop
            with no socket round-trip, so the menu works before LiveView connects.

            `tabindex="-1"` because `sr-only` is visually hidden, not hidden: an
            `aria-hidden` control left in the tab order is a stop that announces
            nothing. The hamburger below carries the semantics instead.

            `phx-update="ignore"` keeps a patch from resetting `checked` — the
            server always renders it unchecked, so any re-render arriving while
            the drawer was open (an autosave flash, a bell count) would snap it
            shut under the reader's hand. --%>
      <input
        id="kiln-nav-toggle"
        type="checkbox"
        class="peer sr-only"
        tabindex="-1"
        aria-hidden="true"
        phx-update="ignore"
      />
      <label
        for="kiln-nav-toggle"
        class="fixed inset-0 z-30 hidden bg-black/40 peer-checked:block lg:hidden"
        aria-hidden="true"
      ></label>

      <%!-- After Untitled UI's sidebar (docs/design-language.md): a panel a step
            darker than the workspace in dark mode, and on lg+ a collapse to an
            icon rail. The rail state lives on <html data-sidebar> — restored
            before first paint by root.html.heex, flipped by app.js — because
            LiveView never patches <html>, so it outlives every live navigation
            with no server round-trip.

            The slide is the drawer's alone (`lg:transition-none`): at lg the
            translate is simply cancelled, so a window crossing 64rem — a
            resize, a snap, a zoom — shows the rail at once instead of sliding
            it in with every label cropped from the left. --%>
      <aside
        id="console-sidebar"
        class={[
          "side-shell fixed inset-y-0 left-0 z-40 flex w-64 -translate-x-full flex-col border-r shadow-xl",
          "border-sidebar-line bg-sidebar transition-transform peer-checked:translate-x-0",
          "lg:sticky lg:bottom-auto lg:z-auto lg:h-screen lg:w-auto lg:translate-x-0 lg:shadow-none",
          "lg:transition-none"
        ]}
      >
        <div class="side-head flex h-16 shrink-0 items-center gap-2.5 px-4">
          <.brand_mark brand={Branding.for_org(@current_org)} class="side-brand h-7 w-auto" />
          <span class="side-text min-w-0 flex-1 truncate font-semibold tracking-tight">
            {brand_name(@current_org)}
          </span>
          <%!-- Two buttons rather than one that flips: CSS shows each only in the
                state it names, so each one's static `aria-expanded` is always
                true while it is on screen — no script has to keep it honest.
                Both name the panel they fold, like the drawer's hamburger and
                the nav section heads. --%>
          <button
            type="button"
            class="side-icon-btn side-collapse"
            data-sidebar-toggle
            aria-controls="console-sidebar"
            aria-expanded="true"
            aria-label={gettext("Collapse sidebar")}
            title={gettext("Collapse sidebar")}
          >
            <.icon name="hero-chevron-double-left" class="size-4" />
          </button>
          <button
            type="button"
            class="side-icon-btn side-expand"
            data-sidebar-toggle
            aria-controls="console-sidebar"
            aria-expanded="false"
            data-side-tip={gettext("Expand sidebar")}
            aria-label={gettext("Expand sidebar")}
          >
            <.icon name="hero-chevron-double-right" class="size-4" />
          </button>
        </div>
        <nav class="side-nav flex-1 overflow-y-auto px-3 pb-3" aria-label={gettext("Primary")}>
          <.console_nav current_user={@current_user} current_org={@current_org} active={@active} />
        </nav>
        <div class="shrink-0 space-y-3 border-t border-sidebar-line px-3 pt-3 pb-4">
          <.nav_preset_switch :if={@current_user} current_user={@current_user} />
          <.sidebar_theme_toggle />
          <.sidebar_account :if={@current_user} current_user={@current_user} />
        </div>
      </aside>

      <div class="flex min-h-screen flex-col">
        <%!-- The strip rides inside the sticky container rather than above it:
              an environment indicator that scrolls away is visible only when
              nothing is at stake. One border, at the bottom of the header, so
              the shell keeps its single hairline. --%>
        <div class="sticky top-0 z-20">
          <.environment_banner />
          <.second_factor_banner current_user={@current_user} current_org={@current_org} />
          <header class="flex min-h-14 flex-wrap items-center gap-x-3 gap-y-2 border-b border-base-content/10 bg-base-100/90 px-4 py-2 backdrop-blur sm:px-6">
            <%!-- Still a <label>, so the drawer opens with no JS — but one that
                  says what it is and what it controls. app.js keeps
                  `aria-expanded` honest and adds Enter/Space, which a label
                  does not answer to on its own. --%>
            <label
              id="kiln-nav-button"
              for="kiln-nav-toggle"
              role="button"
              tabindex="0"
              aria-controls="console-sidebar"
              aria-expanded="false"
              aria-label={gettext("Menu")}
              class="-ml-1 cursor-pointer rounded-md p-2 text-base-content/70 hover:bg-base-200 lg:hidden"
            >
              <.icon name="hero-bars-3" class="size-5" />
            </label>
            <%!-- Chrome label, not a heading: each page body owns the single <h1>
                (its main heading), so this stays a plain element to preserve
                one-h1-per-page (regression #174). --%>
            <div :if={@page_title} class="truncate text-sm font-semibold tracking-tight">
              {@page_title}
            </div>
            <div class="ml-auto flex min-w-0 flex-wrap items-center justify-end gap-2">
              <%!-- The public site, one click from every console page: where an
                    editor checks that what they published is what visitors get.
                    `ConsoleHost.site_url/1` is this host's `/` when the console
                    shares the site's host, and the org's site host when it
                    has a console host of its own — where `/` would only lead
                    back to /editor (#1827). It always opens a new tab, and
                    says so: to a sighted reader with the trailing arrow, to a
                    screen reader in its name. --%>
              <a
                id="console-view-site"
                href={KilnCMSWeb.Plugs.ConsoleHost.site_url(@current_org)}
                target="_blank"
                rel="noopener"
                aria-label={gettext("View site (opens in a new tab)")}
                title={gettext("View site (opens in a new tab)")}
                class="flex items-center gap-1.5 rounded-md border border-base-content/15 px-2.5 py-1.5 text-sm text-base-content/80 hover:bg-base-200 hover:text-base-content"
              >
                <.icon name="hero-globe-alt" class="size-4 sm:hidden" />
                <span class="hidden sm:inline">{gettext("View site")}</span>
                <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
              </a>
              <.link
                navigate={~p"/editor/search"}
                class="hidden items-center gap-2 rounded-md border border-base-content/15 px-2.5 py-1.5 text-sm text-base-content/70 hover:bg-base-200 sm:flex"
              >
                <.icon name="hero-magnifying-glass" class="size-4" />
                <span>{gettext("Search")}</span>
                <%!-- Apple platforms use ⌘; everyone else Ctrl. The
                      `SearchKbd` hook in app.js rewrites it so the cue matches
                      the real shortcut (`metaKey || ctrlKey`); `ignore` keeps a
                      layout patch from reverting it to the server's text. --%>
                <span
                  id="console-search-kbd"
                  class="kbd ml-1"
                  data-kiln-search-kbd
                  phx-hook="SearchKbd"
                  phx-update="ignore"
                >Ctrl+K</span>
              </.link>
              <%!-- The notification bell (#1320). A LiveComponent, so it loads
                    and owns its own rows from the `current_user` this layout
                    already has — see `KilnCMSWeb.NotificationBell` for why it
                    is not two more attributes on all 43 call sites. Rendered
                    only for a signed-in user: there is nothing to count
                    otherwise, and the component's reads need an actor. --%>
              <.live_component
                :if={@current_user}
                module={KilnCMSWeb.NotificationBell}
                id={KilnCMSWeb.NotificationBell.id()}
                current_user={@current_user}
                current_org={@current_org}
              />
              {render_slot(@actions)}
              <.locale_switcher />
            </div>
          </header>
        </div>

        <main id="main" class="flex-1 px-4 py-6 sm:px-6 lg:px-8">
          <div class={@container_class}>
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>

      <.flash_group flash={@flash} />
      <.shortcuts_dialog :if={@current_user} />
    </div>
    """
  end

  # The console's keyboard shortcut reference (#1839): opened from the account
  # menu's "Keyboard shortcuts" item, or by "?" outside a text field (app.js).
  # Lists only shortcuts the console really answers to — each is wired in
  # app.js or the rich-text editor — and links the full rich-text table in
  # docs/editor-shortcuts.md rather than copying all of it.
  defp shortcuts_dialog(assigns) do
    assigns =
      assign(assigns, :groups, [
        {gettext("Anywhere in the console"),
         [
           {[gettext("Ctrl+K"), gettext("⌘K")], gettext("Open search")},
           {["?"], gettext("Show this list of shortcuts")},
           {[gettext("Esc")], gettext("Close an open menu, panel or the mobile menu")}
         ]},
        {gettext("In the content editor"),
         [
           {["/"], gettext("Add a block (when you are not typing in a field)")}
         ]},
        {gettext("While writing text"),
         [
           {[gettext("Ctrl+B"), gettext("⌘B")], gettext("Bold")},
           {[gettext("Ctrl+I"), gettext("⌘I")], gettext("Italic")},
           {[gettext("Ctrl+K"), gettext("⌘K")], gettext("Add a link")},
           {[gettext("Ctrl+Z"), gettext("⌘Z")], gettext("Undo")},
           {["/"],
            gettext("At the start of an empty line: insert a heading, list, quote and more")}
         ]}
      ])

    ~H"""
    <div
      id="keyboard-shortcuts"
      popover="auto"
      role="dialog"
      aria-labelledby="keyboard-shortcuts-title"
      class="shortcuts-panel"
    >
      <div class="flex items-start justify-between gap-3">
        <h2 id="keyboard-shortcuts-title" class="text-base font-semibold">
          {gettext("Keyboard shortcuts")}
        </h2>
        <button
          type="button"
          id="keyboard-shortcuts-close"
          popovertarget="keyboard-shortcuts"
          popovertargetaction="hide"
          aria-label={gettext("Close")}
          class="help-tip-button -mr-1"
        >
          <.icon name="hero-x-mark" class="size-5" />
        </button>
      </div>
      <p class="mt-1 text-base-content/70">
        {gettext("On a Mac, use ⌘ (Command) where Windows and Linux use Ctrl.")}
      </p>
      <div :for={{heading, rows} <- @groups} class="mt-4">
        <h3 class="text-xs font-semibold uppercase tracking-wide text-base-content/70">
          {heading}
        </h3>
        <dl class="mt-1 divide-y divide-base-content/10">
          <div :for={{keys, action} <- rows} class="flex items-center justify-between gap-4 py-1.5">
            <dt class="text-base-content/85">{action}</dt>
            <dd class="flex shrink-0 items-center gap-1 text-xs text-base-content/70">
              <%= for {key, i} <- Enum.with_index(keys) do %>
                <span :if={i > 0}>{gettext("or")}</span>
                <kbd class="kbd">{key}</kbd>
              <% end %>
            </dd>
          </div>
        </dl>
      </div>
      <a
        href={KilnCMSWeb.CoreComponents.docs_url("editor-shortcuts.md")}
        target="_blank"
        rel="noopener"
        class="link mt-4 inline-flex items-center gap-1 text-sm font-medium text-primary-ink"
      >
        {gettext("All shortcuts for writing text")}
        <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
        <span class="sr-only">{gettext("(opens in a new tab)")}</span>
      </a>
    </div>
    """
  end

  @doc """
  A development-only strip across the top of the console when the local asset
  build is stale or missing (#1761) — see `KilnCMSWeb.DevAssets`. Renders
  nothing in any other build, and nothing in dev while the build is sound.

  Styled inline on purpose: the stylesheet is the thing that may be out of
  date, so a utility class here could be missing from it too.
  """
  def dev_assets_banner(assigns) do
    assigns =
      assign(assigns, :message, KilnCMSWeb.DevAssets.message(KilnCMSWeb.DevAssets.problems()))

    ~H"""
    <div
      :if={@message}
      id="dev-assets-banner"
      role="alert"
      style="position:relative;z-index:60;padding:0.75rem 1rem;background:#7c2d12;color:#fff7ed;font:13px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;white-space:pre-wrap"
    >
      {@message}
    </div>
    """
  end

  @doc """
  The "← Parent" crumb above a console screen's heading (#1680).

  The parent comes from `KilnCMSWeb.ConsoleNav.parent/3` — the Configure hub
  section for a configuration screen, Home for everything else — so the crumb
  and the sidebar are the same map. Before this, sixteen screens hard-coded
  "← All content", which sent Team, Billing or Mail back to a content list they
  have nothing to do with.
  """
  attr :current_user, :map, required: true
  attr :current_org, :any, default: nil
  attr :active, :atom, required: true, doc: "the screen's `ConsoleNav` key"

  def console_crumb(assigns) do
    assigns =
      assign(
        assigns,
        :parent,
        KilnCMSWeb.ConsoleNav.parent(assigns.current_user, assigns.current_org, assigns.active)
      )

    ~H"""
    <.link
      id="console-crumb"
      navigate={@parent.path}
      class="text-sm text-base-content/70 hover:underline"
    >
      &larr; {@parent.label}
    </.link>
    """
  end

  @doc """
  Reminds an account in its grace period that its site requires two-step
  sign-in, and how many days it has left to set it up (#2247). Renders nothing
  for anyone else: an account that holds a factor, one the site does not
  cover, the shared demo account, an anonymous visitor, and an account already
  held (the gate sends that one to the setup page before any page renders).

  `status` is `KilnCMS.Accounts.TwoFactorRequirement.status/3`'s answer, as
  `KilnCMSWeb.SecondFactorGate` assigns it (`:second_factor_status`). Without
  it, the status of `current_user` on `current_org` is asked here: the console
  layout is drawn by every console page, which pass it the user and the site
  but not the gate's assign. Asked once per mount, not per event: LiveView
  re-renders this only when the user or the site changes.

  `role="status"` because it is a reminder with a date, not standing chrome:
  a screen reader hears it once per page.

  The setup page is not served on a tenant site host (#2247), so a page that
  knows its host passes `setup_url` (`KilnCMSWeb.SecondFactorGate.setup_href/1`)
  and the link names the main host's page outright. The console layout does
  not know its host and links the local path, which a site host redirects.
  """
  attr :status, :any, default: nil, doc: "the gate's `:second_factor_status`, if known"

  attr :setup_url, :string,
    default: nil,
    doc:
      "where the link goes: `KilnCMSWeb.SecondFactorGate.setup_href/1` for this host; " <>
        "the local path when absent, which a site host redirects to the main host's"

  attr :current_user, :map, default: nil
  attr :current_org, :any, default: nil
  attr :now, :any, default: nil, doc: "the clock, for tests"

  def second_factor_banner(assigns) do
    status = assigns.status || second_factor_status(assigns.current_user, assigns.current_org)

    assigns =
      case status do
        {:grace, %DateTime{} = deadline} ->
          now = assigns.now || DateTime.utc_now()
          assign(assigns, deadline: deadline, days: days_left(deadline, now))

        _not_in_grace ->
          assign(assigns, deadline: nil, days: nil)
      end

    ~H"""
    <div
      :if={@deadline}
      id="second-factor-banner"
      role="status"
      class="flex flex-wrap items-center justify-center gap-x-3 gap-y-1 bg-warning/20 px-4 py-1.5 text-sm text-warning-ink"
    >
      <.icon name="hero-shield-exclamation" class="size-4 shrink-0" />
      <span>
        {gettext("This site requires two-step sign-in.")}
        <time datetime={DateTime.to_iso8601(@deadline)} class="font-semibold">
          {ngettext(
            "%{count} day left to set it up.",
            "%{count} days left to set it up.",
            @days
          )}
        </time>
      </span>
      <.link
        href={@setup_url || ~p"/account/two-factor"}
        id="second-factor-banner-link"
        class="font-semibold underline underline-offset-2"
      >
        {gettext("Set it up now")}
      </.link>
    </div>
    """
  end

  defp second_factor_status(%KilnCMS.Accounts.User{} = user, %{id: org_id})
       when is_binary(org_id),
       do: KilnCMS.Accounts.TwoFactorRequirement.status(user, org_id)

  defp second_factor_status(_user, _org), do: :not_required

  @doc false
  # Public for the test that pins the count at each boundary. Whole days,
  # rounded up, and never "0 days": a deadline later today is "1 day left".
  @spec days_left(DateTime.t(), DateTime.t()) :: pos_integer()
  def days_left(deadline, now) do
    seconds = DateTime.diff(deadline, now, :second)
    max(1, ceil(seconds / 86_400))
  end

  @doc """
  Names the deployment when `KILN_ENV_LABEL` is set, and renders nothing at all
  otherwise (#469).

  A full-width strip rather than a badge in the header row, deliberately: the
  incident it prevents is an editor working in the wrong environment on a
  scrubbed staging clone whose console is byte-for-byte identical to
  production's, and a pill among six other header controls is exactly the kind
  of thing you stop seeing after a day. In the console it sits *inside* the
  sticky header container for the same reason — a strip that scrolls away is
  visible only at the top of an unscrolled page, which is the moment nothing is
  at stake.

  The label is real text, not colour alone — the colour is the glance, the word
  is what survives a screen reader, a monochrome display and the ~8% of readers
  with a colour-vision deficiency. It carries an `aria-label`, because a bare
  `<div>` in the chrome belongs to no landmark and would otherwise be reachable
  only by reading the page linearly. `role="status"` is deliberately absent:
  this is standing chrome, not an update, and announcing it on every navigation
  would make it noise.

  `KilnCMS.Environment.tone/0` is asked only when there is a label to draw. It
  logs on an unrecognized value and this renders once per page, so asking on a
  deployment that shows no strip would warn forever about a value nothing uses.
  """
  def environment_banner(assigns) do
    assigns =
      assigns
      |> assign(:label, KilnCMS.Environment.label())
      |> assign(:next_reset_at, KilnCMS.Demo.next_reset_at())

    ~H"""
    <div
      :if={@label}
      aria-label={gettext("Deployment environment")}
      class={
        [
          "flex items-center justify-center gap-2 px-4 py-1 text-xs font-semibold uppercase",
          # The console's own uppercase micro-label tracking (`.side-section` in
          # app.css): loose tracking is load-bearing for legibility in caps, and
          # the shell already picked the value.
          "tracking-[0.06em]",
          environment_tone_class(KilnCMS.Environment.tone())
        ]
      }
    >
      <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
      <span class="min-w-0 truncate">{gettext("Environment: %{label}", label: @label)}</span>
      <%!-- A demo tells visitors their changes are temporary, and when they go.
            Relative, because "14:00 UTC" makes every visitor do timezone
            arithmetic; the absolute time rides along in `datetime` for anyone
            who needs it. --%>
      <time
        :if={@next_reset_at}
        datetime={DateTime.to_iso8601(@next_reset_at)}
        class="shrink-0"
      >
        · {demo_reset_countdown(@next_reset_at, DateTime.utc_now())}
      </time>
    </div>
    """
  end

  @doc false
  # Public for the test that pins the wording at each boundary. Minutes under
  # two hours, then hours — "in 840 minutes" is not a number anyone reads. Never
  # "0 minutes": a reset due within the minute is "1 minute".
  @spec demo_reset_countdown(DateTime.t(), DateTime.t()) :: String.t()
  def demo_reset_countdown(at, now) do
    minutes = max(1, ceil(DateTime.diff(at, now, :second) / 60))

    if minutes < 120 do
      ngettext("resets in %{count} minute", "resets in %{count} minutes", minutes)
    else
      hours = div(minutes, 60)
      ngettext("resets in %{count} hour", "resets in %{count} hours", hours)
    end
  end

  # `bg-<tone>/N` with `text-<tone>-ink` — an accent used as text on its own pale
  # tint only reaches ~2-4:1 (the ink-token note in assets/css/app.css). Spelled
  # out per tone rather than interpolated: Tailwind scans source for literal
  # class names, so a built string compiles to no CSS at all.
  #
  # No neutral clause: `bg-base-200` is ~1.06:1 against the page it would be
  # drawn on, and a strip nobody can see is worse than no strip.
  defp environment_tone_class("error"), do: "bg-error/20 text-error-ink"
  defp environment_tone_class("info"), do: "bg-info/20 text-info-ink"
  defp environment_tone_class("success"), do: "bg-success/20 text-success-ink"
  defp environment_tone_class(_warning), do: "bg-warning/20 text-warning-ink"

  # First letter of the signed-in user's email, for the account avatar.
  defp user_initial(%{email: email}) when is_binary(email),
    do: String.upcase(String.first(email) || "?")

  defp user_initial(%{email: email}), do: user_initial(%{email: to_string(email)})
  defp user_initial(_), do: "?"

  # The console sidebar navigation. The item list itself lives in
  # `KilnCMSWeb.ConsoleNav` — the ⌘K palette searches the same list (#1319), so
  # this component is the drawing half only. `active` (an atom like :content)
  # lights the matching link via aria-current, which the `.side-link` style
  # keys off.
  #
  # Each configure section is collapsible, and its state is stored exactly the
  # way the rail's is (#1441): in `localStorage`, applied to
  # `<html data-nav-collapsed="delivery operations">` by root.html.heex before
  # first paint, and flipped there by app.js. NOT in an assign — a section that
  # re-opened on every live navigation, or that flashed open on every page load
  # before a hook could close it, is worse than one that never collapsed. The
  # server therefore always renders the expanded markup and CSS does the
  # hiding; app.js corrects `aria-expanded` once the document exists.
  attr :current_user, :map, default: nil
  attr :current_org, :map, default: nil
  attr :active, :atom, default: nil

  #
  # Which items are drawn at all follows the user's sidebar preset
  # (`ConsoleNav.sidebar/3`): Essentials drops the periodic author screens and
  # the configure sections, keeping the hub and Your settings as `pinned` links
  # — plus the current page if the preset would have hidden it. The hub and ⌘K
  # read the unfiltered map, so nothing becomes unreachable.
  defp console_nav(assigns) do
    nav =
      KilnCMSWeb.ConsoleNav.sidebar(
        assigns[:current_user],
        assigns[:current_org],
        assigns[:active]
      )

    assigns =
      assigns
      |> assign(:author, nav.author)
      |> assign(:hub, nav.hub)
      |> assign(:hidden_screens, nav.hidden_screens)
      |> assign(:pinned, nav.pinned)
      |> assign(:configure_groups, nav.configure_groups)
      |> assign(:plugin, nav.plugin)
      |> assign_essentials_hint()

    ~H"""
    <.side_link :for={i <- @author} item={i} active={@active} user={@current_user} org={@current_org} />
    <%!-- The Configure hub (#1319) sits above the sections rather than inside
          one: it is the way in when you do not yet know which section owns the
          thing you came to change. In Essentials, `@pinned` (Your settings, and
          a hidden current page) rides in the same block. --%>
    <div :if={@hub || @pinned != []} class="mt-5" data-nav-pinned>
      <%!-- The hint below is `.side-text`, so the collapsed rail hides it: the
          hub's rail tooltip carries it instead, and screen readers get it as
          the link's description either way (#2378). --%>
      <.side_link
        :if={@hub}
        item={@hub}
        active={@active}
        user={@current_user}
        org={@current_org}
        tip={@essentials_hint && "#{@hub.label}: #{@essentials_hint}"}
        described_by={@essentials_hint && "nav-essentials-hint"}
      />
      <%!-- Essentials hides the screens an admin reaches only through Configure
          (Forms, Webhooks, API keys, Trash…). Say so, and say how to get them
          all in the sidebar (#2144). Drawn as `.side-text` so the collapsed
          rail hides it like every other label. --%>
      <p
        :if={@essentials_hint}
        id="nav-essentials-hint"
        class="side-text mt-1 px-3 text-xs leading-5 text-base-content/70"
      >
        {@essentials_hint}
      </p>
      <.side_link
        :for={i <- @pinned}
        item={i}
        active={@active}
        user={@current_user}
        org={@current_org}
      />
    </div>
    <div
      :for={group <- @configure_groups}
      class={["side-group", group[:operator?] && "side-group-op"]}
      data-nav-group={group.key}
    >
      <button
        type="button"
        class="side-section"
        data-nav-group-toggle={group.key}
        aria-expanded="true"
        aria-controls={"side-group-#{group.key}"}
      >
        <span class="side-text">{group.label}</span>
        <%!-- Operator-only band (#1319). Three signals, not one: a rule above
              the band, its own name, and this mark — because colour or an icon
              alone is exactly what stops being seen after a day. In the rail
              only the dimmer icon tint survives, which is the most a 4.5rem
              column can say. --%>
        <.icon
          :if={group[:operator?]}
          name="hero-wrench-screwdriver"
          class="side-section-mark size-3.5"
        />
        <.icon name="hero-chevron-down" class="side-section-chevron size-3.5" />
      </button>
      <div class="side-group-items" id={"side-group-#{group.key}"}>
        <.side_link
          :for={i <- group.items}
          item={i}
          active={@active}
          user={@current_user}
          org={@current_org}
        />
      </div>
    </div>
    <.side_link :for={i <- @plugin} item={i} active={@active} user={@current_user} org={@current_org} />
    """
  end

  # Essentials hides the screens an admin reaches only through Configure
  # (#2144); this says which, or nil when nothing is hidden or there is no hub.
  defp assign_essentials_hint(%{hub: hub, hidden_screens: [_ | _] = screens} = assigns)
       when not is_nil(hub) do
    hint =
      ngettext(
        "%{screens} is under Configure. Use Show all tools to list every screen here.",
        "%{screens} are under Configure. Use Show all tools to list every screen here.",
        length(screens),
        screens: KilnCMSWeb.ListFormat.to_sentence(screens)
      )

    assign(assigns, :essentials_hint, hint)
  end

  defp assign_essentials_hint(assigns), do: assign(assigns, :essentials_hint, nil)

  attr :item, :map, required: true
  attr :active, :atom, default: nil
  attr :class, :string, default: nil
  attr :user, :map, default: nil, doc: "the viewer — only a badged item needs it"
  attr :org, :any, default: nil

  attr :tip, :string,
    default: nil,
    doc: "the rail tooltip, when it should say more than the label"

  attr :described_by, :string, default: nil, doc: "id of text that describes the link"

  # An item carrying `badge:` (see `KilnCMSWeb.ConsoleNav`) draws a count
  # beside its label. It is a LiveComponent that counts once per page, not on
  # every render — see `KilnCMSWeb.NavBadge`.
  defp side_link(assigns) do
    ~H"""
    <.link
      navigate={@item.path}
      class={["side-link", @class]}
      aria-current={@item.key && @item.key == @active && "page"}
      aria-describedby={@described_by}
      data-side-tip={@tip || @item.label}
    >
      <.icon name={@item.icon} class="side-icon size-5 shrink-0" />
      <span class="side-text truncate">{@item.label}</span>
      <.live_component
        :if={@item[:badge] && @user}
        module={KilnCMSWeb.NavBadge}
        id={KilnCMSWeb.NavBadge.id(@item.badge)}
        kind={@item.badge}
        user={@user}
        org={@org}
      />
    </.link>
    """
  end

  attr :current_user, :map, required: true

  # The sidebar preset switch (`KilnCMSWeb.NavPreset` handles the event on
  # every signed-in LiveView). One button naming what it will DO, not a
  # two-state control naming where you are: "Show all tools" is the sentence a
  # writer who cannot find Menus needs to read. A server round-trip, unlike the
  # rail and section collapse, because the choice is stored on the user — which
  # is also what lets the first paint already be right, with nothing to replay.
  defp nav_preset_switch(assigns) do
    essentials? = KilnCMSWeb.ConsoleNav.preset(assigns.current_user) == :essentials

    assigns =
      assigns
      |> assign(:next, if(essentials?, do: "everything", else: "essentials"))
      |> assign(:icon, if(essentials?, do: "hero-squares-plus", else: "hero-squares-2x2"))
      |> assign(
        :label,
        if(essentials?, do: gettext("Show all tools"), else: gettext("Show essentials"))
      )

    ~H"""
    <button
      type="button"
      id="nav-preset-switch"
      class="side-link w-full"
      phx-click="set_nav_preset"
      phx-value-preset={@next}
      data-side-tip={@label}
    >
      <.icon name={@icon} class="side-icon size-5 shrink-0" />
      <span class="side-text truncate">{@label}</span>
    </button>
    """
  end

  # The sidebar's theme switch: the same `phx:set-theme` dispatch and labels as
  # `theme_toggle/1` (the root layout's inline script does the work), drawn as
  # a segmented System / Light / Dark control. Which segment is lit is decided
  # in app.css from <html data-theme/-source>, not from an assign — the choice
  # lives in localStorage, which the server never sees.
  defp sidebar_theme_toggle(assigns) do
    ~H"""
    <div class="side-theme" role="group" aria-label={gettext("Theme")}>
      <button
        type="button"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        data-side-tip={gettext("System")}
        aria-label={gettext("Use system theme")}
      >
        <.icon name="hero-computer-desktop" class="size-4 shrink-0" />
      </button>
      <button
        type="button"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        data-side-tip={gettext("Light")}
        aria-label={gettext("Use light theme")}
      >
        <.icon name="hero-sun" class="size-4 shrink-0" />
        <span class="side-text">{gettext("Light")}</span>
      </button>
      <button
        type="button"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        data-side-tip={gettext("Dark")}
        aria-label={gettext("Use dark theme")}
      >
        <.icon name="hero-moon" class="size-4 shrink-0" />
        <span class="side-text">{gettext("Dark")}</span>
      </button>
    </div>
    """
  end

  attr :current_user, :map, required: true

  # The account row — avatar, name over email — opening a menu of what used to
  # sit loose in the footer. A <details> so it opens before the socket
  # connects; `ignore_attributes` keeps LiveView's next patch from stripping the
  # client-set `open`, and `data-autoclose` is what app.js keys the
  # outside-click/Escape close on (#1320 generalized it off `.side-account`, so
  # the bell could share one handler rather than adding a second).
  defp sidebar_account(assigns) do
    assigns = assign(assigns, :name, display_name(assigns.current_user))

    ~H"""
    <details
      id="side-account"
      class="side-account"
      data-autoclose
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary class="side-account-row" data-side-tip={@name || @current_user.email}>
        <span class="grid size-9 shrink-0 place-items-center rounded-full bg-primary/15 text-sm font-semibold text-primary-ink uppercase">
          {user_initial(@current_user)}
        </span>
        <span class="side-text min-w-0 flex-1 leading-tight">
          <span :if={@name} class="block truncate text-sm font-semibold">{@name}</span>
          <span class="block truncate text-xs text-base-content/70">{@current_user.email}</span>
        </span>
        <.icon
          name="hero-ellipsis-vertical"
          class="side-text size-5 shrink-0 text-base-content/60"
        />
        <span class="sr-only">{gettext("Account menu")}</span>
      </summary>
      <div class="side-menu">
        <.link navigate={~p"/account"}>
          <.icon name="hero-user-circle" class="size-4 shrink-0" />{gettext("Account")}
        </.link>
        <%!-- One way into the API docs, plus the keys that unlock the APIs for
              the people who can mint them (#1842). The APIs take an API key
              or a bearer token, never this browser session, so the keys page
              is where access actually comes from; it is platform-admin only,
              so it is offered on the same predicate `ApiKeyLive` checks. --%>
        <a id="account-menu-developers" href="/developers">
          <.icon name="hero-code-bracket" class="size-4 shrink-0" />{gettext("Developers / API docs")}
        </a>
        <.link
          :if={KilnCMSWeb.LiveUserAuth.platform_admin_user?(@current_user)}
          id="account-menu-api-keys"
          navigate={~p"/editor/api-keys"}
        >
          <.icon name="hero-key" class="size-4 shrink-0" />{gettext("API keys")}
        </.link>
        <%!-- Opens the shortcut reference rendered once by `console/1` (#1839).
              `popovertarget` needs no hook; "?" opens the same panel. --%>
        <button
          type="button"
          id="account-menu-shortcuts"
          popovertarget="keyboard-shortcuts"
          aria-haspopup="dialog"
        >
          <.icon name="hero-command-line" class="size-4 shrink-0" />{gettext("Keyboard shortcuts")}
        </button>
        <hr />
        <a href={~p"/sign-out"}>
          <.icon name="hero-arrow-right-start-on-rectangle" class="size-4 shrink-0" />{gettext(
            "Sign out"
          )}
        </a>
      </div>
    </details>
    """
  end

  # The account row's headline: the user's display name, when they set one.
  defp display_name(%{name: name}) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp display_name(_), do: nil

  @doc """
  The site home for a reader in `locale`: `/` for the default locale (and a
  `nil` or unsupported one), `/<locale>/home` otherwise (#2636).

  Not `/<locale>`: a single segment is a slug to `KilnCMSWeb.Plugs.SetLocale`.
  `/<locale>/home` serves the published Home page when the site has one, and
  the stock home template in that locale when it does not
  (`KilnCMSWeb.ContentController.show_page/2`).

      iex> KilnCMSWeb.Layouts.public_home_path(nil)
      "/"
  """
  @spec public_home_path(String.t() | nil) :: String.t()
  def public_home_path(locale) do
    case KilnCMS.I18n.localized_path(locale, "/home") do
      "/home" -> "/"
      prefixed -> prefixed
    end
  end

  @doc """
  Minimal chrome for the public delivery frontend (published Pages/Posts and the
  blog index). Deliberately free of the authoring nav.
  """
  # Links to the current page in each available locale (`%{locale, href,
  # current}`); rendered as a language switcher when there's more than one.
  attr :locale_links, :list, default: []
  # The reader's locale, the URL's (#2595): the menus, the stock links and the
  # switcher's current entry follow it. On a fallback page it differs from the
  # article's own language, which the article marks with its own `lang`. The
  # Gettext locale is the caller's to set (`KilnCMSWeb.Plugs.UrlLocale`); this
  # layout does not read it.
  attr :locale, :string,
    default: nil,
    doc: "the reader's locale, for the menus and to keep nav links locale-prefixed"

  # Defaults to nil, which resolves the DEFAULT org's branding — so omitting it
  # on a tenant's page shows another site's name and logo. That is #656, and it
  # is why every caller here passes it. The default exists for renders with no
  # request behind them at all (a template rendered directly, a preview of an
  # unresolved tenant), not as a convenience.
  attr :current_org, :any,
    default: nil,
    doc: "the request's organization (#336), supplying the white-label branding (#48)"

  # The stock front page is a marketing page, not an article: a screenshot row
  # and a feature grid that the reading measure would crush. It opts out with
  # `wide`, which widens `--public-measure` for that page alone (app.css) rather
  # than letting each caller invent its own container width — the mistake that
  # had `/` rendering in the *authoring* shell just to get `max-w-6xl`.
  attr :wide, :boolean,
    default: false,
    doc: "widen the reading measure for a full-width page (the stock front page)"

  # Optional, and nil for the content delivery templates on purpose: a published
  # Page or Post is the same document for every reader, and this layout has no
  # authoring nav to hang an account menu off. Passed only where a signed-in
  # reader is the point — the stock front page, which had these two links from
  # `Layouts.app` before it moved here and must not lose them. A response
  # marked for a shared cache has no user to pass: `KilnCMSWeb.SharedCache.put_public/2`
  # clears `:current_user` from its assigns (#2630).
  attr :current_user, :any, default: nil, doc: "signed-in reader, for the account/sign-out pair"

  slot :inner_block, required: true

  def public(assigns) do
    brand = Branding.for_org(assigns.current_org)

    assigns =
      assigns
      |> assign(:brand, brand)
      |> assign(
        :header_items,
        brand.header_menu_key |> public_menu_items(assigns) |> Enum.filter(& &1.url)
      )
      |> assign(:footer_items, public_menu_items(brand.footer_menu_key, assigns))

    ~H"""
    <div class="public-shell" data-public-theme={@brand.theme} data-public-wide={@wide && "true"}>
      <%!-- The `public-*` classes are style hooks for the theme presets in
            app.css. They carry no styles of their own. --%>
      <header class="public-header border-b border-base-content/10 px-4 py-4 sm:px-6 lg:px-8">
        <%!-- Wraps rather than squeezes (#1682): on a phone the nav drops to its
              own row under the site name instead of folding its links into a
              narrow column beside it. --%>
        <div class="public-measure flex flex-wrap items-center justify-between gap-x-6 gap-y-2">
          <%!-- The reader's home (#2636): `/` is the default locale's, so a
                prefixed page links `/<locale>/home`, which always answers. --%>
          <a href={public_home_path(@locale)} class="flex min-w-0 items-center gap-3">
            <.brand_mark brand={@brand} class="h-7 w-auto" />
            <span class="public-site-name text-sm font-semibold tracking-tight">
              {@brand.site_name}
            </span>
          </a>
          <%!-- Named so it is not a second anonymous "navigation" landmark beside
                the footer's. Each link carries its own padding (and the nav a matching
                negative margin), so a wrapped row keeps a finger-sized target. --%>
          <nav
            aria-label={gettext("Site")}
            class="-mx-2 flex flex-wrap items-center gap-y-1 text-sm text-base-content/70"
          >
            <%!-- A configured header menu replaces the stock links (#1318); top
                  level only — the header has no room for a tree, and the footer
                  menu is the place a deep structure belongs. An empty tree
                  (menu deleted, or missing this locale) falls back to the stock
                  links rather than stripping the site of navigation. --%>
            <%= if @header_items == [] do %>
              <a
                href={KilnCMS.I18n.localized_path(@locale, "/blog")}
                class="inline-flex items-center rounded px-2 py-1.5 hover:text-base-content"
              >
                {gettext("Blog")}
              </a>
              <a
                href={KilnCMS.I18n.localized_path(@locale, "/search")}
                class="inline-flex items-center rounded px-2 py-1.5 hover:text-base-content"
              >
                {gettext("Search")}
              </a>
            <% else %>
              <a
                :for={item <- @header_items}
                href={item.url}
                target={item.open_in_new_tab && "_blank"}
                rel={item.open_in_new_tab && "noopener"}
                class="inline-flex items-center rounded px-2 py-1.5 hover:text-base-content"
              >
                {item.label}
              </a>
            <% end %>
            <a
              :if={@current_user}
              href={~p"/account"}
              class="inline-flex items-center rounded px-2 py-1.5 hover:text-base-content"
            >
              {gettext("Account")}
            </a>
            <a
              :if={@current_user}
              href={~p"/sign-out"}
              class="inline-flex items-center rounded px-2 py-1.5 hover:text-base-content"
            >
              {gettext("Sign out")}
            </a>
            <span
              :if={length(@locale_links) > 1}
              class="flex items-center gap-1"
              role="group"
              aria-label={gettext("Language")}
            >
              <a
                :for={link <- @locale_links}
                href={link.href}
                hreflang={link.locale}
                aria-current={link.current && "true"}
                class={[
                  "inline-flex items-center rounded px-2 py-1.5 uppercase",
                  if(link.current,
                    do: "font-semibold text-base-content",
                    else: "text-base-content/70 hover:bg-base-200 hover:text-base-content"
                  )
                ]}
              >
                {link.locale}
              </a>
            </span>
          </nav>
        </div>
      </header>

      <main id="main" class="public-main public-measure px-4 py-10 sm:px-6 lg:px-8">
        {render_slot(@inner_block)}
      </main>

      <%!-- Footer nav (#1318): the full tree, two levels — top-level items are
            section headings (linked when they have a URL), children are the
            link list beneath. Deeper nesting flattens into its section rather
            than disappearing. --%>
      <nav
        :if={@footer_items != []}
        aria-label={gettext("Footer")}
        class="public-footer-nav border-t border-base-content/10 px-4 py-10 sm:px-6 lg:px-8"
      >
        <div class="public-measure grid grid-cols-2 gap-8 sm:grid-cols-3">
          <div :for={section <- @footer_items} class="space-y-2 text-sm">
            <%= if section.url do %>
              <a href={section.url} class="font-semibold hover:text-base-content">
                {section.label}
              </a>
            <% else %>
              <p class="font-semibold">{section.label}</p>
            <% end %>
            <ul class="space-y-1.5">
              <li :for={item <- flatten_menu_children(section)}>
                <a
                  :if={item.url}
                  href={item.url}
                  target={item.open_in_new_tab && "_blank"}
                  rel={item.open_in_new_tab && "noopener"}
                  class="text-base-content/70 hover:text-base-content"
                >
                  {item.label}
                </a>
              </li>
            </ul>
          </div>
        </div>
      </nav>

      <%!-- Attribution (#48). The stock msgid is kept verbatim for an unbranded
          site — it's asserted by several tests and lives in four catalogs — and a
          white-labelled site gets its own interpolated msgid instead. An org can
          also hide the line entirely. --%>
      <footer
        :if={@brand.show_attribution}
        class="public-attribution public-measure px-4 py-10 text-xs text-base-content/70 sm:px-6 lg:px-8"
      >
        <%= if Branding.branded?(@brand) do %>
          {gettext("Powered by %{name}.", name: @brand.site_name)}
        <% else %>
          {gettext("Powered by KilnCMS.")}
        <% end %>
      </footer>
    </div>
    """
  end

  # The resolved anonymous nav tree for a configured menu key, or `[]` for an
  # unconfigured slot. In the header case only items with a URL survive — a
  # `:none` heading has nothing to click and no children row to explain it
  # there. Locale falls back to the default so the pages rendered without one
  # (the lock screen, in-context editing) still get the site's own nav.
  defp public_menu_items(nil, _assigns), do: []

  defp public_menu_items(key, assigns) do
    locale = assigns[:locale] || KilnCMS.I18n.default_locale()

    KilnCMS.CMS.Menus.public_tree(key, locale, public_org_id(assigns[:current_org]))
  end

  defp public_org_id(%KilnCMS.Accounts.Organization{id: id}), do: id
  defp public_org_id(id) when is_binary(id), do: id
  defp public_org_id(_none), do: KilnCMS.Accounts.default_org_id()

  # Depth beyond the footer's two rendered levels folds into its section in
  # document order — a grandchild link is still reachable, just not indented.
  defp flatten_menu_children(%{children: children}) do
    Enum.flat_map(children, fn child -> [child | flatten_menu_children(child)] end)
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.connection_notice id="client-error" title={gettext("We can't find the internet")} />
      <.connection_notice id="server-error" title={gettext("Something went wrong!")} />
      <.undecided_notice />
      <.refused_notice />
    </div>
    """
  end

  # Shown by `assets/js/connection_notice.js` while a page can't be judged again
  # after a temporary role ended (`KilnCMSWeb.RoleExpiry`), or its session
  # (`KilnCMSWeb.IdleSession`) or access (`KilnCMSWeb.AccessHold`) can't be judged.
  defp undecided_notice(assigns) do
    ~H"""
    <div id="undecided-notice" role="status" class="fixed top-3 right-3 z-50" hidden>
      <div class="flex items-start gap-3 rounded-lg border border-warning/30 bg-base-100 px-4 py-3 text-base-content shadow-lg w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-warning" />
        <p class="flex-1">
          {gettext(
            "We can't check your access right now. Nothing is being saved until we can, so keep this page open."
          )}
        </p>
      </div>
    </div>
    """
  end

  # Shown by `assets/js/connection_notice.js` while the site's admin allowlist
  # refuses the live connection of a page that holds something unsaved
  # (`assets/js/live_refusal.js`, #4093). The parts carry the causes they are for.
  defp refused_notice(assigns) do
    ~H"""
    <div id="refused-notice" role="alert" class="fixed top-3 right-3 z-50" hidden>
      <div class="flex items-start gap-3 rounded-lg border border-warning/30 bg-base-100 px-4 py-3 text-base-content shadow-lg w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-warning" />
        <div class="flex-1 space-y-2">
          <p class="font-semibold" data-cause="unlisted">
            {gettext("The console can't connect from this network")}
          </p>
          <p class="font-semibold" data-cause="unavailable">
            {gettext("Kiln can't check this connection right now")}
          </p>
          <p class="font-semibold" data-cause="stale ended">
            {gettext("This page can't reconnect")}
          </p>
          <p data-cause="unlisted">
            {gettext(
              "What you typed is still on this page, but can't be saved: its live connection comes from an address this site's administrators haven't approved. Keep the page open. It tries again by itself and saves once it is let in."
            )}
          </p>
          <p data-cause="unavailable">
            {gettext(
              "What you typed is still on this page, but can't be saved yet. Keep the page open. It tries again by itself and saves once it is let in."
            )}
          </p>
          <p data-cause="stale ended">
            {gettext(
              "It has to be loaded again before it can connect. What you typed is still here, but can't be saved. Copy it, then reload the page."
            )}
          </p>
          <.button type="button" size="sm" data-refused-leave>
            <span data-cause="unlisted unavailable">{gettext("Leave this page")}</span>
            <span data-cause="stale ended">{gettext("Reload the page")}</span>
          </.button>
        </div>
      </div>
    </div>
    """
  end

  # The two connection notices (#1784, #1821). They are rendered hidden and
  # stay that way until `assets/js/connection_notice.js` has watched the view
  # sit in the matching error state (`phx-client-error` / `phx-server-error`)
  # for a few seconds without a break, so a first connection that takes a
  # moment, or a line that drops and comes straight back, never flashes one.
  # The module also takes them down the moment the view is connected again,
  # and runs the "Try again" button: a fresh connection now for a line that is
  # down, a reload for a page the server could not open.
  #
  # Not a `<.flash>`: a flash is dismissed by clicking anywhere on it, and that
  # click would swallow the button's.
  attr :id, :string, required: true
  attr :title, :string, required: true

  defp connection_notice(assigns) do
    ~H"""
    <div id={@id} role="alert" class="connection-notice fixed top-3 right-3 z-50" hidden>
      <div class="flex items-start gap-3 rounded-lg border border-error/30 bg-base-100 px-4 py-3 text-base-content shadow-lg w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap">
        <.icon name="hero-exclamation-circle" class="size-5 shrink-0 text-error" />
        <div class="flex-1">
          <p class="font-semibold">{@title}</p>
          <p>
            {gettext("Attempting to reconnect")}
            <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
          </p>
        </div>
        <.button type="button" size="sm" class="self-center" data-connection-retry>
          {gettext("Try again")}
        </.button>
      </div>
    </div>
    """
  end

  @doc """
  Admin UI language switcher. Each link persists the chosen locale in the
  session (`LocaleController`); LiveViews then restore it via the
  `:restore_locale` on_mount hook. Hidden when only one locale is configured.
  """
  def locale_switcher(assigns) do
    assigns =
      assigns
      |> assign(:locales, KilnCMS.I18n.locales())
      |> assign(:current, Gettext.get_locale(KilnCMSWeb.Gettext))

    ~H"""
    <span
      :if={length(@locales) > 1}
      class="flex items-center gap-1 text-xs"
      aria-label={gettext("Language")}
    >
      <.link
        :for={loc <- @locales}
        href={~p"/locale/#{loc}"}
        aria-current={loc == @current && "true"}
        class={[
          "rounded px-1.5 py-1 uppercase",
          if(loc == @current,
            do: "font-semibold text-base-content",
            else: "text-base-content/70 hover:text-base-content"
          )
        ]}
      >
        {loc}
      </.link>
    </span>
    """
  end

  # Shared authoring-nav links — rendered inline on desktop and stacked in the
  # mobile menu, so they're defined once. Used only by `Layouts.app` (the `/`
  # landing header), which has no site context — so these gate on the global
  # effective platform role (`RoleGrant.effective_role/1`, ≈ the effective tier
  # on the default org), resolved once per render. The
  # per-org-tier nav is `console_nav` on the authoring surface (#419).
  attr :current_user, :map, default: nil

  defp nav_links(assigns) do
    assigns =
      assign(
        assigns,
        :item,
        "rounded-lg px-3 py-1.5 text-sm font-medium text-base-content/80 transition " <>
          "hover:bg-base-200 hover:text-base-content"
      )
      |> assign(:tier, KilnCMS.Accounts.RoleGrant.effective_role(assigns.current_user))

    ~H"""
    <a href="/developers#graphql" class={@item}>{gettext("GraphQL")}</a>
    <a href="/developers#json-api" class={@item}>{gettext("JSON:API")}</a>
    <a
      :if={@tier in [:editor, :admin]}
      href={~p"/editor/overview"}
      class={@item}
    >
      {gettext("Editor")}
    </a>
    <a
      :if={@tier in [:editor, :admin]}
      href={~p"/editor/calendar"}
      class={@item}
    >
      {gettext("Calendar")}
    </a>
    <%!-- Only meaningful with more than one configured locale. --%>
    <a
      :if={
        @tier in [:editor, :admin] &&
          length(KilnCMS.I18n.locales()) > 1
      }
      href={~p"/editor/translations"}
      class={@item}
    >
      {gettext("Translations")}
    </a>
    <a
      :if={@tier in [:editor, :admin]}
      href={~p"/editor/settings"}
      class={@item}
    >
      {gettext("Settings")}
    </a>
    <a
      :if={@tier == :admin}
      href={~p"/editor/fields"}
      class={@item}
    >
      {gettext("Fields")}
    </a>
    <a
      :if={@tier == :admin}
      href={~p"/editor/forms"}
      class={@item}
    >
      {gettext("Forms")}
    </a>
    <a
      :if={@tier == :admin}
      href={~p"/editor/types"}
      class={@item}
    >
      {gettext("Types")}
    </a>
    <a
      :if={@tier == :admin}
      href={~p"/editor/api-keys"}
      class={@item}
    >
      {gettext("API keys")}
    </a>
    <%!-- Plugin-contributed nav (D18), each gated by its declared role. --%>
    <a
      :for={item <- Kiln.Plugins.nav_items()}
      :if={@current_user && KilnCMSWeb.ConsoleNav.plugin_visible?(item, @tier)}
      href={item.path}
      class={@item}
    >
      {item.label}
    </a>
    <a :if={is_nil(@current_user)} href={~p"/sign-in"} class={@item}>{gettext("Sign in")}</a>
    <a :if={@current_user} href={~p"/sign-out"} class={@item}>{gettext("Sign out")}</a>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div
      class="relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full"
      role="group"
      aria-label={gettext("Theme")}
    >
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        aria-label={gettext("Use system theme")}
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        aria-label={gettext("Use light theme")}
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        aria-label={gettext("Use dark theme")}
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
