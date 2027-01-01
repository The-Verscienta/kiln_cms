defmodule KilnCMSWeb.ContentController do
  @moduledoc """
  Public content delivery — renders **published** content as HTML for anonymous
  site visitors (the human-facing counterpart to the headless GraphQL/JSON:API
  endpoints).

  URL structure matches the sitemap: pages at `/<slug>`, posts at
  `/blog/<slug>` (plus a `/blog` index), and every other content type at
  `/<plural>/<slug>` (resolved generically through `KilnCMS.CMS.ContentTypes`).
  Only published content is reachable; the read actions filter on
  `state == :published`, so an unpublished slug 404s rather than leaking a draft.

  ## Why every read here runs `authorize?: false`

  A site visitor has no actor. `KilnCMS.CMS.Content`'s read policies do admit
  an anonymous reader — `published` + `audience == :public` (+ no passphrase)
  passes with no actor at all — but the rest of a visitor's read scope lives
  on the *request*: the audience memberships and passphrase unlocks that
  `reader_audiences/1` and `ContentLock` pull off the session cannot be
  expressed through an actor the policies could evaluate. So delivery goes
  through dedicated read actions (`:public_by_slug`, `:teaser_by_slug`,
  `:locked_by_slug`, `:published_translations`, `:published`) whose *own
  filters* carry the published-state, audience and unlock grants, and it is
  always tenant-scoped (`tenant: current_org_id/1`) so one site can never
  serve another's records. That is why the bypass — not "the policies need an
  actor": a new anonymous read of plain public content should prefer the
  policies. Each bypass below points back here; the per-site comment says
  which action's filter is the guard.
  """
  use KilnCMSWeb, :controller

  require Ash.Query

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentPassword
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.StarterContent
  alias KilnCMS.Experiments
  alias KilnCMS.Feeds
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.I18n
  alias KilnCMS.I18n.Fallback
  alias KilnCMS.Seo.Patterns
  alias KilnCMSWeb.BlockComponents
  alias KilnCMSWeb.ContentLock
  alias KilnCMSWeb.EventIndex
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.Plugs.ChallengeCsp
  alias KilnCMSWeb.Plugs.PublicCache
  alias KilnCMSWeb.Plugs.PublicJsBundle
  alias KilnCMSWeb.Plugs.UrlLocale
  alias KilnCMSWeb.SharedCache
  alias KilnCMSWeb.StructuredData
  alias KilnCMSWeb.ViewTracking

  # Every response here takes its language from the URL, never the session
  # (#2595): most are `public` and shared-cacheable under that URL. See
  # `KilnCMSWeb.Plugs.UrlLocale`.
  plug UrlLocale

  # Every page here is a dead render in `Layouts.public` — the stock home it
  # falls through to included — so it loads `public.js`, not app.js (#2402).
  # Here and not in the `:delivery` pipeline, which also serves LiveViews:
  # see `KilnCMSWeb.Plugs.PublicJsBundle`.
  plug PublicJsBundle

  # The site root. A site whose Home page (slug `home`, see
  # `KilnCMS.CMS.StarterContent`) is published serves it here, through the
  # same funnel as `/home` — audience, passphrase and locale included. A site
  # without one keeps the stock template. The existence probe is a one-row,
  # id-only read; delivery proper stays cached in `show_page/2`.
  def home(conn, params) do
    if StarterContent.published_home?(current_org_id(conn)) do
      show_page(conn, Map.put(params, "slug", StarterContent.home_slug()))
    else
      conn
      |> put_view(KilnCMSWeb.PageHTML)
      |> KilnCMSWeb.PageController.home(params)
    end
  end

  # `/home` with no published Home page — in practice `/<locale>/home`, where
  # `Layouts.public`'s brand link points on a prefixed page (#2636) — answers
  # with the stock template in the URL's locale, as `/` does. The prefix is the
  # only way a reader reaches a non-default home (`/` is the default locale's,
  # and `/fr` alone is a slug), and the layout cannot ask whether a Home page
  # is published without a query on every cached render. So the address always
  # answers, and a published Home page, an alias or a redirect still wins: the
  # stock home is a generated page in the funnel's last slot
  # (`docs/decisions/0059-*`).
  defp stock_home(conn, slug, params) do
    if slug == StarterContent.home_slug() do
      conn
      |> put_view(KilnCMSWeb.PageHTML)
      |> KilnCMSWeb.PageController.home(params)
    end
  end

  def show_page(conn, %{"slug" => slug} = params) do
    locale = locale(conn)
    ct = ContentTypes.get(:page)
    org_id = current_org_id(conn)
    audiences = reader_audiences(conn)
    unlocks = ContentLock.grants(conn)

    # authorize?: false — delivery (moduledoc): `:public_by_slug` filters published + audience
    # + unlock itself; `tenant:` scopes it to this site.
    fetch =
      &CMS.get_published_page_by_slug!(slug, &1, %{audiences: audiences, unlocks: unlocks},
        not_found_error?: false,
        authorize?: false,
        tenant: org_id,
        load: [:author, :category]
      )

    case fetch_payload(org_id, "page", slug, locale, audiences, unlocks, fn ->
           payload(fetch, locale, ct, org_id, audiences)
         end) do
      nil ->
        # A single segment that names no page may still name a generated page:
        # an event-shaped type's index (#766) — `/gigs` for a type served at
        # `/gigs/<slug>` — or the stock home at `/home` (#2636).
        #
        # LAST in the funnel, after the page, the alias, the redirect table, the
        # lock page and the teaser, and only ahead of the 404 itself. That order
        # is the whole safety argument: this can only turn a 404 into a page,
        # never take a URL away from something that already answers there — a
        # `path_alias` of `/gigs` on some record, say, which nothing forbids.
        # It also leaves an operator a way to replace a generated page: an alias
        # or a redirect at the same address (`docs/decisions/0059-*`).
        follow_redirect_or_404(conn, "/" <> slug, ct, fn ->
          event_index(conn, slug, params) || stock_home(conn, slug, params)
        end)

      payload ->
        serve(conn, :show_page, "page", payload, ct, audiences)
    end
  end

  def show_post(conn, %{"slug" => slug}) do
    locale = locale(conn)
    ct = ContentTypes.get(:post)
    org_id = current_org_id(conn)
    audiences = reader_audiences(conn)
    unlocks = ContentLock.grants(conn)

    # authorize?: false — delivery (moduledoc): `:public_by_slug` filters published + audience
    # + unlock itself; `tenant:` scopes it to this site.
    fetch =
      &CMS.get_published_post_by_slug!(slug, &1, %{audiences: audiences, unlocks: unlocks},
        not_found_error?: false,
        authorize?: false,
        tenant: org_id,
        load: [:author, :category]
      )

    case fetch_payload(org_id, "post", slug, locale, audiences, unlocks, fn ->
           payload(fetch, locale, ct, org_id, audiences)
         end) do
      nil ->
        follow_redirect_or_404(conn, "/blog/" <> slug, ct)

      payload ->
        serve(conn, :show_post, "post", payload, ct, audiences)
    end
  end

  # Generic delivery for any other content type at `/<plural>/<slug>` (e.g. a
  # type generated by `mix kiln.gen.content`). `type` is the URL segment.
  def show_content(conn, %{"type" => type, "slug" => slug}) do
    locale = locale(conn)
    org_id = current_org_id(conn)
    audiences = reader_audiences(conn)
    unlocks = ContentLock.grants(conn)
    ct = ContentTypes.get_by_path(type, org_id)

    # authorize?: false — delivery (moduledoc): the type's `:public_by_slug` filters
    # published + audience + unlock itself; `tenant:` scopes it to this site.
    with ct when not is_nil(ct) <- ct,
         fetch =
           &ContentTypes.get_published_by_slug(ct.type, slug, &1,
             audiences: audiences,
             unlocks: unlocks,
             not_found_error?: false,
             authorize?: false,
             tenant: org_id,
             load: [:author, :category]
           ),
         payload when not is_nil(payload) <-
           fetch_payload(org_id, to_string(ct.type), slug, locale, audiences, unlocks, fn ->
             payload(fetch, locale, ct, org_id, audiences)
           end) do
      serve(conn, :show, to_string(ct.type), payload, ct, audiences)
    else
      _ ->
        follow_redirect_or_404(conn, "/" <> type <> "/" <> slug, ct, form_page(conn, type, slug))
    end
  end

  # The standalone page of an active form at `/forms/<slug>` (#2138), as the
  # funnel's last resort before the 404 — the same slot the event index (#766)
  # takes for single segments, for the same reason: it can only turn a 404 into
  # a page, never take a URL from something that already answers there. A site
  # with a content type of its own at `/forms` keeps its entries, and a path
  # alias, redirect, lock page or teaser at the address still wins.
  #
  # Not a route of its own, and `forms` is not a reserved path segment: either
  # would have taken `/forms/<slug>` away from such a type outright
  # (`docs/decisions/0059-*`). Before this the only browser GET under `/forms/`
  # was the iframe document (`/forms/:slug/embed`), and the address the editor
  # shows 404ed.
  #
  # The form read goes through `KilnCMS.Forms.get_active/2` — the form's own
  # policies, scoped to this site's org — so an inactive form, or another
  # site's slug, falls through to the normal 404 and its missed-path tracking.
  # An inactive form with a closed message (#2264, `Forms.get_closed/2`) is
  # the exception: its page shows that message.
  defp form_page(conn, "forms", slug) do
    fn ->
      org_id = current_org_id(conn)

      case KilnCMS.Forms.get_active(slug, org_id) || KilnCMS.Forms.get_closed(slug, org_id) do
        nil -> nil
        form -> render_form_page(conn, form)
      end
    end
  end

  defp form_page(_conn, _type, _slug), do: fn -> nil end

  defp render_form_page(conn, form) do
    form = SiteSettings.pin(form)
    challenge = SiteSettings.for_form(form)

    conn
    # The page draws the form's human-verification widget when it asks for one
    # (#2249); only then does the policy allow the provider.
    |> widen_for_forms([form], challenge)
    # Same window as the event index's: the page changes only when an admin
    # edits the form, and a form deactivated inside it refuses the POST anyway.
    # A form that opens or closes on a schedule (#2264) can show the wrong
    # state for as long, and its POST decides by the clock.
    |> put_form_page_cache(challenge)
    |> put_resp_header("vary", "Accept-Language")
    # Matches the embed document's `<meta name="robots" content="noindex">`: a
    # form is a destination for a link, not a page with content of its own, and
    # it stays out of the sitemap for the same reason.
    |> put_resp_header("x-robots-tag", "noindex")
    |> put_view(KilnCMSWeb.FormHTML)
    |> render(:show,
      form: form,
      # Under `/fr/forms/<slug>` the form posts to `/fr/forms/<slug>`, so the
      # thank-you page and a refused re-render stay in the page's language.
      # Pinned, not localized (#2465): the default locale too, unprefixed URL
      # included (#2595), since an unprefixed POST would take the session's.
      action: I18n.pinned_path(locale(conn), "/forms/" <> form.slug),
      current_org: conn.assigns[:current_org],
      locale: locale(conn),
      page_title: form.name
    )
  end

  # Never shared while the site's own verification settings could not be read
  # (#2505): the page has no widget, and the next one will.
  defp put_form_page_cache(conn, challenge) do
    if SiteSettings.transient?(challenge),
      do: put_resp_header(conn, "cache-control", "private, no-store"),
      else: SharedCache.put_public(conn)
  end

  # Serve a payload at its canonical URL: a record with a `path_alias` (#485)
  # 301s its flat `/<prefix>/<slug>` URL to the alias; everything else renders.
  defp serve(conn, view, type_string, payload, ct, audiences) do
    alias_path = Map.get(payload.record, :path_alias)

    if is_binary(alias_path) and conn.request_path != alias_path do
      moved_permanently(conn, alias_path)
    else
      ViewTracking.track(conn, :html, type_string, payload.record.id, payload.record.org_id)

      # A/B experiments (#499). Stateless by default on this surface: a variant
      # is drawn per request and nothing is stored about the visitor. `nil` — no
      # experiment, or the feature is off — is the overwhelmingly common case
      # and costs one cached lookup.
      #
      # With `sticky: true` (#984, opt-in) the visitor keeps their arm across
      # reloads via a bucket cookie, and the conn comes back carrying it. The
      # page is `private, no-store` either way — stickiness changes which arm a
      # visitor sees, not that the body differs between visitors.
      {variant, conn} = Experiments.Delivery.assign_sticky(type_string, payload.record, conn)

      # And this page may itself be some *other* experiment's `:content_view`
      # goal — the conversion happens on a later page than the assignment, which
      # is the whole reason that goal needs the sticky cookie (#984). A no-op
      # unless the visitor carries an exposure this page converts.
      conn = Experiments.Delivery.record_content_view(type_string, payload.record, conn)

      render_content(conn, view, payload, ct, audiences, variant)
    end
  end

  # Deep paths (3+ segments) carry no content routes — they exist only as
  # redirect sources, e.g. a legacy `/2019/05/old-post` imported from a
  # previous site (#457).
  def fallback(conn, %{"path" => segments}) do
    follow_redirect_or_404(conn, "/" <> Enum.join(segments, "/"))
  end

  # Every URL miss funnels here: first a path alias (#485) — the canonical home
  # of aliased content, with its own lock page and teaser — then the redirect
  # table (a published rename leaves a `CMS.Redirect` behind; resolution is
  # live, no chains); anything unresolvable 404s as before.
  # `ct` (when known) lets the flat-slug miss try a lock page and a paywall
  # teaser for that type.
  #
  # Order matters: alias, then the redirect table, then the lock page, then the
  # teaser, then `fallback`, then 404. Both interstitials come after the
  # redirect table, so a document that also has a legacy redirect still
  # redirects — neither may shadow an editor's explicit routing decision.
  #
  # Lock before teaser (#496), because the lock read already requires the reader
  # to satisfy the audience axis. A locked members-only post therefore shows the
  # paywall to a visitor who isn't a member and the passphrase form to one who
  # is, which is the AND the two axes are supposed to compose to. The other order
  # would have shown every member a paywall they had already paid past.
  #
  # `fallback` is one last thing to try before the 404: a generated page.
  # `show_page/2` passes the event index (#766) and the stock `/home` (#2636),
  # and `show_content/2` passes the standalone form page (#2138). It sits at the
  # very end deliberately: a generated page must never outrank a record that
  # actually resolves at the same URL, and putting it here means the ordering
  # is stated once, in the funnel, rather than inferred from which branch called
  # what. The rule, and when a page may have a route of its own instead, is
  # `docs/decisions/0059-*`.
  defp follow_redirect_or_404(conn, path, ct \\ nil, fallback \\ fn -> nil end) do
    serve_alias(conn, path) ||
      case KilnCMS.CMS.Redirects.resolve(path, locale(conn), current_org_id(conn)) do
        nil ->
          serve_lock(conn, path, ct) || serve_teaser(conn, path, ct) || fallback.() ||
            not_found(conn, path)

        %{to: to} ->
          moved_permanently(conn, to)
      end
  end

  @doc """
  Verify a passphrase submitted from a lock page (#496) and, on success, record
  the grant and send the visitor back to the document.

  A wrong passphrase re-renders the same lock page with an error and a `401`. A
  path that names nothing locked 404s through the normal funnel.

  Those two answers differ, and that is fine *here*: a plain GET of the same URL
  already distinguishes the cases (a lock page for a locked document, the
  document itself for an open one), so this endpoint reveals nothing a visitor
  could not already see. The headless unlock endpoint is the one that has to
  answer identically, because there the GET is the thing being protected.
  """
  def unlock(conn, params) do
    path = local_path(Params.string(params, "path", ""))
    type = Params.string(params, "type", "")
    locale = Params.string(params, "locale", I18n.default_locale())
    # With the request's org: a dynamic type resolves per site, and a bare
    # `get/1` reads the default org's registry.
    ct = path && ContentTypes.get(type, KilnCMSWeb.Tenant.current_org_id(conn))

    with ct when not is_nil(ct) <- ct,
         {ct, record} when not is_nil(record) <- locked_at(conn, path, ct, locale) do
      verify_passphrase(conn, record, ct, path, params["passphrase"])
    else
      # No such type, an off-site path, or nothing locked there. Deliberately a
      # 404 through the normal funnel rather than a distinct error: an unlock
      # endpoint that answered differently for "not locked" than for "wrong
      # passphrase" would enumerate which documents are locked.
      _ -> not_found(conn, path || "/")
    end
  end

  defp verify_passphrase(conn, record, ct, path, passphrase) do
    if ContentPassword.verify(record.access_password_hash, passphrase) do
      conn
      |> ContentLock.grant(record.password_fingerprint)
      # 303, not 302: this is a POST whose result is a page to GET. It also means
      # the browser drops the form body, so a refresh on the document doesn't
      # re-submit the passphrase.
      |> put_status(:see_other)
      |> redirect(to: I18n.localized_path(conn.assigns[:path_locale], path))
    else
      render_lock(conn, record, ct, path, :invalid)
    end
  end

  # A submitted return path is only ever used as a local path. `//host` and
  # `/\\host` are protocol-relative URLs that a browser resolves off-site, so
  # "starts with a slash" is not enough of a check on its own.
  defp local_path("/" <> rest = path) do
    if String.starts_with?(rest, "/") or String.starts_with?(rest, "\\"), do: nil, else: path
  end

  defp local_path(_), do: nil

  # Render the passphrase form for a LOCKED published document (#496).
  #
  # Same shape as the paywall below, and the same guarantee: the read never
  # selects the block tree, and the record is projected onto `KilnCMSWeb.Teaser`
  # — a struct with no `blocks` field — before anything reaches a template. A
  # lock page describes a document precisely in order not to serve it.
  defp serve_lock(_conn, _path, nil), do: nil

  defp serve_lock(conn, path, ct) do
    case locked_record(conn, path, ct, locale(conn)) do
      nil -> nil
      record -> render_lock(conn, record, ct, path)
    end
  end

  # The locked document a submitted `path` names — by `path_alias` first, then by
  # slug, which is the order delivery itself resolves in.
  #
  # The alias branch is not optional: an aliased document's canonical URL has no
  # relationship to its slug, so deriving one from the last path segment (which
  # is all the slug branch can do) resolves the wrong document or none at all.
  # Without it the lock page for an aliased document would render and then refuse
  # every passphrase, which reads as "the passphrase is wrong".
  defp locked_at(conn, path, ct, locale) do
    audiences = reader_audiences(conn)
    org_id = current_org_id(conn)

    lookup = fn loc -> KilnCMS.CMS.Slugs.find_locked_by_alias(path, loc, org_id, audiences) end

    case localized(lookup, locale, org_id) do
      {_ct, _record} = found -> found
      nil -> {ct, locked_record(conn, path, ct, locale)}
    end
  end

  # The locked document at `path`, or `nil`. Shared by the interstitial and by
  # `unlock/2`, so the form and the check can never disagree about which document
  # a request is talking about.
  defp locked_record(conn, path, ct, locale) do
    slug = path |> String.split("/") |> List.last()

    # authorize?: false — delivery (moduledoc): `:locked_by_slug` returns only a published,
    # in-audience, passphrase-locked record — the interstitial's inputs, never
    # the body — and `tenant:` scopes it to this site.
    fetch = fn loc ->
      ContentTypes.get_locked_by_slug(ct.type, slug, loc,
        audiences: reader_audiences(conn),
        not_found_error?: false,
        authorize?: false,
        tenant: current_org_id(conn)
      )
    end

    localized(fetch, locale, current_org_id(conn))
  rescue
    # A content type compiled against an older macro has no locked read — no
    # lock page rather than a 500, exactly as the teaser path degrades.
    _ -> nil
  end

  defp render_lock(conn, record, ct, path, error \\ nil) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    base_url = KilnCMSWeb.Tenant.base_url(org)
    url = record.canonical_url || locale_url(ct, record.slug, record.locale, base_url)
    # `KilnCMSWeb.Teaser.from_record/3` owns the split now (#1102): the `summary`
    # a locked-out reader READS stays the author's own words, while the meta tags
    # carry the type's #805 default. `ct` and `org` are passed rather than
    # re-derived — the alias funnel reaches the same renderer with a record whose
    # pinned select omits nothing needed to look them up, but paying a registry
    # scan per paywall render on a route that exists to keep queries off it would
    # be the wrong trade.
    teaser = KilnCMSWeb.Teaser.from_record(record, url, type: ct, org: org)

    conn
    # Never shared-cached, and no ETag: the same URL returns the lock page to one
    # visitor and the document to another, so a cache keyed on URL alone would
    # eventually serve the document to someone who never typed the passphrase.
    |> put_private_delivery_headers()
    # A lock page is an interstitial, not the document. `noindex` keeps it from
    # being indexed in the document's place — the canonical below still points at
    # the document's own URL, so nothing about it moves in an index.
    |> put_resp_header("x-robots-tag", "noindex, nofollow")
    |> assign(:robots, "noindex, nofollow")
    |> put_served_locales(teaser.locale)
    |> put_status(:unauthorized)
    |> assign(:content_locale, content_locale(teaser.locale))
    |> assign(:page_title, teaser.seo_title || teaser.title)
    |> assign(:meta_description, teaser.seo_description)
    |> assign(:og_image, teaser.seo_image)
    |> assign(:og_type, "article")
    |> assign(:canonical_url, teaser.url)
    |> assign(:json_ld, json_ld_script(StructuredData.teaser(teaser, org)))
    |> put_view(KilnCMSWeb.ContentHTML)
    |> render(:lock,
      teaser: teaser,
      unlock_path: path,
      unlock_type: to_string(ct.type),
      unlock_locale: record.locale,
      # Pinned like a form's action: the re-render after a wrong passphrase
      # and the redirect after a right one stay in this page's language.
      unlock_action: I18n.pinned_path(locale(conn), "/_unlock"),
      error: error
    )
  end

  # Render a paywall for a GATED published document the reader can't read.
  #
  # Only reached once the entitled lookup, the alias lookup and the redirect table
  # have all missed — so a reader who IS entitled never sees a paywall, and a
  # genuinely unknown slug still 404s. The read requires a non-public audience and
  # never selects the block tree; the record is then projected onto
  # `KilnCMSWeb.Teaser`, which has no `blocks` field at all.
  defp serve_teaser(_conn, _path, nil), do: nil

  defp serve_teaser(conn, path, ct) do
    slug = path |> String.split("/") |> List.last()
    locale = locale(conn)
    org_id = current_org_id(conn)

    # authorize?: false — delivery (moduledoc): `:teaser_by_slug` selects only the teaser
    # fields of a published, audience-gated record (the marketing surface for a
    # reader outside the audience); `tenant:` scopes it to this site.
    fetch = fn loc ->
      ContentTypes.get_teaser_by_slug(ct.type, slug, loc,
        not_found_error?: false,
        authorize?: false,
        tenant: org_id
      )
    end

    case localized(fetch, locale, org_id) do
      nil -> nil
      record -> render_teaser(conn, record, ct)
    end
  rescue
    # A content type without a teaser interface (an overlay compiled against an
    # older macro) simply has no paywall — 404 as before rather than 500.
    _ -> nil
  end

  defp render_teaser(conn, record, ct) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    base_url = KilnCMSWeb.Tenant.base_url(org)
    url = record.canonical_url || locale_url(ct, record.slug, record.locale, base_url)
    # `KilnCMSWeb.Teaser.from_record/3` owns the split now (#1102): the `summary`
    # a locked-out reader READS stays the author's own words, while the meta tags
    # carry the type's #805 default. `ct` and `org` are passed rather than
    # re-derived — the alias funnel reaches the same renderer with a record whose
    # pinned select omits nothing needed to look them up, but paying a registry
    # scan per paywall render on a route that exists to keep queries off it would
    # be the wrong trade.
    teaser = KilnCMSWeb.Teaser.from_record(record, url, type: ct, org: org)

    conn
    # Same rule as a member render: this body depends on who asked, and the same
    # URL returns the full document for an entitled reader — a shared cache keyed
    # on URL alone would eventually cross the two.
    |> put_private_delivery_headers()
    |> KilnCMSWeb.Robots.put(teaser)
    |> put_served_locales(teaser.locale)
    |> assign(:content_locale, content_locale(teaser.locale))
    |> assign(:page_title, teaser.seo_title || teaser.title)
    |> assign(:meta_description, teaser.seo_description)
    |> assign(:og_image, teaser.seo_image)
    |> assign(:og_type, "article")
    # Canonical is the DOCUMENT's own URL, never the join page: a paywall that
    # canonicalised elsewhere would have search engines index the wrong URL.
    |> assign(:canonical_url, teaser.url)
    |> assign(:json_ld, json_ld_script(StructuredData.teaser(teaser, org)))
    |> put_view(KilnCMSWeb.ContentHTML)
    |> render(:teaser, teaser: teaser)
  end

  # 301 to a canonical (unprefixed) delivery path, restoring the locale prefix
  # the visitor arrived through — `/fr/old-slug` lands on `/fr/new-slug` rather
  # than dumping a French reader on the default locale's URL. Only a *path*
  # prefix is re-applied (`Plugs.SetLocale` strips it into `:path_locale`),
  # never a session preference: the destination has to stay a pure function of
  # the requested URL, since a 301 without `Vary` is cacheable by shared caches.
  defp moved_permanently(conn, path) do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: I18n.localized_path(conn.assigns[:path_locale], path))
  end

  # Render the published record whose `path_alias` is this path, through the
  # same payload pipeline as the flat routes (uncached: alias hits are already
  # the miss path, and slug-keyed cache busting can't see alias keys).
  defp serve_alias(conn, path) do
    locale = locale(conn)
    org_id = current_org_id(conn)

    audiences = reader_audiences(conn)
    unlocks = ContentLock.grants(conn)

    lookup = fn loc ->
      KilnCMS.CMS.Slugs.find_published_by_alias(path, loc, org_id, audiences, unlocks)
    end

    case localized(lookup, locale, org_id) do
      nil ->
        lock_alias(conn, path, locale, org_id, audiences) ||
          teaser_alias(conn, path, locale, org_id)

      {ct, record} ->
        # The same build as the slug route (#3193), so the alias renders the
        # page's bylines and inherited `:fallback` fields too.
        payload = build_payload(record, ct, org_id, audiences)

        serve(conn, alias_view(ct), to_string(ct.type), payload, ct, audiences)
    end
  end

  # An aliased document behind a passphrase: the lock form at the alias, so its
  # canonical URL doesn't silently 404 (#496).
  #
  # This mirrors the slug funnel deliberately. An aliased document is served
  # through `serve_alias/2` INSTEAD of `:public_by_slug`, so without this pair —
  # the lock clause on the lookup above and this interstitial — a locked page
  # that happened to carry a `path_alias` would have been served in full at its
  # canonical URL with no passphrase at all.
  defp lock_alias(conn, path, locale, org_id, audiences) do
    lookup = fn loc ->
      KilnCMS.CMS.Slugs.find_locked_by_alias(path, loc, org_id, audiences)
    end

    case localized(lookup, locale, org_id) do
      nil -> nil
      {ct, record} -> render_lock(conn, record, ct, path)
    end
  end

  # An aliased document that is gated for this reader: paywall at the alias, so a
  # canonical URL doesn't silently 404.
  defp teaser_alias(conn, path, locale, org_id) do
    lookup = fn loc -> KilnCMS.CMS.Slugs.find_teaser_by_alias(path, loc, org_id) end

    case localized(lookup, locale, org_id) do
      nil -> nil
      {ct, record} -> render_teaser(conn, record, ct)
    end
  end

  defp alias_view(%{type: :page}), do: :show_page
  defp alias_view(%{type: :post}), do: :show_post
  defp alias_view(_ct), do: :show

  # Posts shown per page on the public blog index. Bounds per-request memory/DB
  # load — the `:published` read is paginated and capped at its `max_page_size`.
  @blog_page_size 20

  def blog_index(conn, params) do
    locale = locale(conn)
    page = page_param(params)
    org = KilnCMSWeb.Tenant.current_org(conn)

    # No `count: true` — only `more?` is used, and a count adds a full
    # COUNT(*) over published posts to every request.
    #
    # authorize?: false — delivery (moduledoc): `:published` filters published + unlocked
    # itself (audience-gated posts are listed on purpose, badged as such);
    # `tenant:` scopes it to this site.
    %Ash.Page.Offset{results: posts, more?: more?} =
      CMS.list_published_posts!(
        authorize?: false,
        tenant: org.id,
        query: localized_index(org.id, locale),
        page: [limit: @blog_page_size, offset: page * @blog_page_size]
      )

    conn
    |> SharedCache.put_public()
    |> put_resp_header("vary", "Accept-Language")
    |> assign(:locale, locale)
    |> assign(:page_title, gettext("Blog"))
    |> assign(:meta_description, gettext("Latest posts."))
    |> assign(:locale_links, blog_locale_links(locale, KilnCMSWeb.Tenant.base_url(org)))
    |> assign(:json_ld, json_ld_script(StructuredData.blog(posts, org)))
    |> render(:blog_index, posts: posts, page: page, has_prev?: page > 0, has_next?: more?)
  end

  # The occurrence-sorted index for an event-shaped type (#766) — "what's on,
  # soonest first" at `/<plural>`, the HTML twin of
  # `KilnCMSWeb.EventIndexController`. `nil` when the segment names no such type,
  # which is what lets `show_page/2` try this and fall through.
  #
  # Not a route of its own: `/:slug` already owns single-segment delivery, and a
  # second route competing for it would have decided the page-vs-index
  # precedence in the router, where it is invisible. Here it is one branch, in
  # order, with the reason next to it (`docs/decisions/0059-*`).
  #
  # No `Cache.fetch`: `from`/`until`/`page` are caller-chosen, so a cache key
  # built from them is unbounded — see `EventIndexController`'s moduledoc. The
  # response's own `max-age` is what absorbs repeats.
  defp event_index(conn, segment, params) do
    org = KilnCMSWeb.Tenant.current_org(conn)

    case EventIndex.type_for(org.id, segment) do
      nil -> nil
      descriptor -> render_event_index(conn, org, descriptor, params)
    end
  end

  defp render_event_index(conn, org, descriptor, params) do
    locale = locale(conn)
    {from, until} = EventIndex.window(params)
    page = EventIndex.page(params)

    %{entries: entries, more?: more?} =
      EventIndex.fetch(descriptor, org, from: from, until: until, locale: locale, page: page)

    base = EventIndex.index_path(descriptor)

    conn
    |> SharedCache.put_public()
    |> put_resp_header("vary", "Accept-Language")
    |> assign(:locale, locale)
    |> assign(:page_title, descriptor.label)
    |> assign(:meta_description, gettext("What's on, soonest first."))
    |> assign(:locale_links, index_locale_links(locale, base, KilnCMSWeb.Tenant.base_url(org)))
    |> render(:event_index,
      entries: entries,
      label: descriptor.label,
      base_path: base,
      # The window rides into the pagination links, or page 2 of a filtered
      # listing quietly drops the filter and shows something else entirely.
      window: window_params(params),
      page: page,
      has_prev?: page > 0,
      has_next?: more?
    )
  end

  # Only the bounds the caller actually sent, so an unfiltered index's "next"
  # link stays the bare `?page=2` it was before.
  defp window_params(params) do
    for key <- ["from", "until"],
        value = Params.string(params, key, ""),
        String.trim(value) != "",
        do: {key, value}
  end

  # Language-switcher links to a type's index in each supported locale.
  defp index_locale_links(current, base, base_url) do
    for locale <- I18n.locales() do
      prefix = if locale == I18n.default_locale(), do: "", else: "/#{locale}"
      %{locale: locale, href: "#{base_url}#{prefix}#{base}", current: locale == current}
    end
  end

  # Public on-site search (#149). Anonymous, so the read policy returns published
  # content only; locale-scoped to the active locale. Posts, pages and dynamic
  # entries (media isn't part of the public site).
  def search(conn, params) do
    locale = locale(conn)
    query = params |> Params.string("q", "") |> String.trim()
    # Scope search to the request's org (#336); content sections are per-site.
    org = KilnCMSWeb.Tenant.current_org(conn)
    org_id = org.id

    # Optional category facet (`?category=<slug>`): filters both hybrid legs.
    # An unknown slug matches nothing rather than silently unfiltering. Resolved
    # within the request org so a foreign site's category can't be referenced.
    category = category_filter(params["category"], org_id)

    filters =
      case category do
        %{id: id} -> %{category_id: id}
        :unknown -> %{category_id: Ecto.UUID.generate()}
        nil -> %{}
      end

    results =
      if query == "" do
        %{posts: [], pages: [], entries: []}
      else
        r =
          KilnCMS.Search.global(query,
            authorize?: true,
            tenant: org_id,
            locale: locale,
            limit: 20,
            filters: filters,
            # A page hit has no excerpt; the highlight is its snippet (#1766).
            highlight: true,
            # Exactly the three read below — not `content_sections/0`, which
            # would also sweep any other registered type this page never shows
            # (#960).
            sections: [:posts, :pages, :entries]
          )

        %{posts: r.posts, pages: r.pages, entries: entry_results(r.entries)}
      end

    # Category counts over the unfiltered match set — the sidebar shows the
    # full distribution to switch between (tag facets are API-only for now).
    facets =
      if query == "",
        do: [],
        else:
          KilnCMS.Search.facets(query, authorize?: true, tenant: org_id, locale: locale).categories

    suggestion = search_suggestion(query, results, filters, org_id, locale)

    conn
    # Don't cache personalized/empty query result pages on shared caches.
    |> put_resp_header("cache-control", "private, no-cache")
    |> assign(:locale, locale)
    |> assign(:page_title, gettext("Search"))
    |> assign(
      :locale_links,
      search_locale_links(locale, query, category_slug(category), KilnCMSWeb.Tenant.base_url(org))
    )
    |> render(:search,
      query: query,
      results: results,
      suggestion: suggestion,
      facets: facets,
      active_category: if(is_struct(category), do: category),
      unknown_category?: category == :unknown
    )
  end

  # A sparse result set gets a trigram "did you mean" (published titles
  # only) — the fuzzy hybrid leg may have rescued a typo's hits, and the
  # suggestion then names the corrected term. Exact-match queries never
  # suggest (`Search.suggest/2` skips exact word matches). Scoped like the
  # search, so the suggestion's link (which keeps the category) leads
  # somewhere (#2457).
  defp search_suggestion("", _results, _filters, _org_id, _locale), do: nil

  defp search_suggestion(query, results, filters, org_id, locale) do
    total = length(results.posts) + length(results.pages) + length(results.entries)

    if total < 3 do
      KilnCMS.Search.suggest(query,
        authorize?: true,
        tenant: org_id,
        locale: locale,
        category_id: filters[:category_id]
      )
    end
  end

  # Resolve a `?category=` slug world-readably: nil when absent, the category
  # when known, `:unknown` otherwise.
  defp category_filter(slug, org_id) when is_binary(slug) and slug != "" do
    case KilnCMS.CMS.get_category_by_slug(slug, authorize?: true, tenant: org_id) do
      {:ok, category} -> category
      _not_found -> :unknown
    end
  end

  defp category_filter(_absent, _org_id), do: nil

  # The slug links on the page carry forward (#2457): only a category that
  # resolved. An unknown one is dropped, so a resubmit searches everything.
  defp category_slug(%{slug: slug}), do: slug
  defp category_slug(_none_or_unknown), do: nil

  # Dynamic-entry hits as plain view maps: resolve each result's type through
  # the registry for its URL segment and label, dropping hits whose type no
  # longer resolves (archived between indexing and render). The registry is
  # per-org (#336), so each hit resolves against its OWN org rather than
  # `get_dynamic/1`'s default-org fallback.
  defp entry_results(entries) do
    Enum.flat_map(entries, fn entry ->
      case ContentTypes.get_dynamic(entry.type_name, entry.org_id) do
        %{path_segment: segment, label: label} ->
          [
            %{
              title: entry.title,
              excerpt: Map.get(entry, :excerpt),
              path: "/#{segment}/#{entry.slug}",
              type_label: label
            }
          ]

        _archived ->
          []
      end
    end)
  end

  # Language-switcher links to the search page (preserving the query) per locale.
  defp search_locale_links(current, query, category_slug, base_url) do
    suffix = KilnCMSWeb.ContentHTML.search_params(query, category_slug)

    for locale <- I18n.locales() do
      prefix = if locale == I18n.default_locale(), do: "", else: "/#{locale}"

      %{
        locale: locale,
        href: "#{base_url}#{prefix}/search#{suffix}",
        current: locale == current
      }
    end
  end

  # Highest zero-based page index we'll serve. Clamps `?page=N` so a huge value
  # can't force Postgres into a massive OFFSET + full COUNT scan (cheap DoS).
  @max_page 500

  # Zero-based page index from `?page=N` (1-based in the URL for humans).
  # Anything missing or invalid is page 0; anything beyond @max_page is clamped.
  defp page_param(%{"page" => raw}) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, _} when n > 1 -> min(n - 1, @max_page)
      _ -> 0
    end
  end

  defp page_param(_params), do: 0

  # The blog index in `requested`, along the same fallback chain the article
  # view walks (#1765): each post once, in the first locale on the chain it
  # is published in. It used to list `requested` only, so `/fr/blog` said
  # "no posts yet" on a site whose English post `/fr/blog/<slug>` still served.
  #
  # One query, so offset pagination stays exact: a variant is listed unless
  # the same slug has a listable variant EARLIER on the chain. "Listable" is
  # the `:published` action's own filter (published, not passphrase-locked,
  # not in the trash), so a locked French variant does not hide the English
  # one — the article view skips it the same way. The table is `posts`: this
  # index is the blog's alone.
  defp localized_index(org_id, requested) do
    case Fallback.chain(org_id, requested) do
      [only] ->
        Ash.Query.filter(CMS.Post, locale == ^only)

      chain ->
        CMS.Post
        |> Ash.Query.filter(locale in ^chain)
        |> Ash.Query.filter(
          fragment(
            "NOT EXISTS (SELECT 1 FROM posts AS earlier WHERE earlier.org_id = ? AND earlier.slug = ? AND earlier.state = 'published' AND earlier.access_password_hash IS NULL AND earlier.archived_at IS NULL AND array_position(?::text[], earlier.locale) < array_position(?::text[], ?))",
            org_id,
            slug,
            ^chain,
            ^chain,
            locale
          )
        )
    end
  end

  # Language-switcher links to the blog index in each supported locale.
  defp blog_locale_links(current, base_url) do
    for locale <- I18n.locales() do
      prefix = if locale == I18n.default_locale(), do: "", else: "/#{locale}"
      %{locale: locale, href: "#{base_url}#{prefix}/blog", current: locale == current}
    end
  end

  # The requested locale: the URL's prefix or the default, never the session
  # (#2595, `KilnCMSWeb.Plugs.UrlLocale`). Derived from the URL here too, not
  # read from `assigns.locale`, so no path through this controller can depend
  # on whether the plug ran.
  defp locale(conn), do: UrlLocale.locale(conn)

  defp current_org_id(conn), do: KilnCMSWeb.Tenant.current_org_id(conn)

  # The gated audiences this reader holds (#337 Phase 2). The `:browser`
  # pipeline already runs `:load_from_session` on the delivery scope, so the
  # signed-in user is here for free.
  #
  # The audiences come from the reader's active membership on this site, as the
  # read policies resolve them (`Scoping.audiences/2`, used by
  # `Checks.InAudience` and `Checks.MediaInAudience`): `[]` for a signed-out
  # visitor, an erased account, a pending or rejected membership, or an account
  # with no membership here.
  #
  # Filtered through `Audiences.valid?/1`: an audience dropped from
  # `config :kiln_cms, :audiences` could still sit on a membership row, and
  # passing a stale atom into the action's `one_of` constraint would raise — a
  # 500 on a public page. Sorted so the value is stable.
  defp reader_audiences(conn) do
    conn.assigns[:current_user]
    |> Scoping.audiences(current_org_id(conn))
    |> Enum.filter(&KilnCMS.CMS.Audiences.valid?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The `payload` cache namespace is the ANONYMOUS, `:public`-only shape, and it
  # stays that way: a reader with audiences bypasses it entirely.
  #
  # Bypassing rather than adding an audience axis to the key is deliberate. The
  # key is a string, so correctness would depend on canonically serialising a
  # SET — `[:member, :pro]` and `[:pro, :member]` are the same entitlement but
  # different strings — and any normalisation slip, or one caller forgetting the
  # component, would serve gated blocks to anonymous readers. Bypassing makes
  # that class of bug unreachable: gated payloads are never in the cache at all.
  # The cost is one query per gated page view, for the smallest and least
  # latency-sensitive slice of traffic.
  # Unlock grants (#496) bypass it for the same reason and by the same rule: the
  # cached shape is what an anonymous visitor may read, and a request carrying a
  # grant may read more. Bypassing on "carries ANY grant" rather than "this
  # document is locked" is deliberate — the cache is consulted before the record
  # is known, so the narrower test isn't available at the decision point, and the
  # wrong guess would file a locked body under the anonymous key. The cost lands
  # on the handful of visitors who unlocked something, for the life of the grant.
  #
  # The digest the ETag hashes (`payload_digest/1`) is computed here, once per
  # cache miss and stored with the payload, so a hit pays nothing for it. Only
  # this anonymous shape gets one at build time: a gated or unlocked render is
  # private and carries no ETag (`render_content/6`).
  defp fetch_payload(org_id, type, slug, locale, [], [], fun),
    do: Cache.fetch_published_payload(org_id, type, slug, locale, fn -> with_digest(fun.()) end)

  defp fetch_payload(_org_id, _type, _slug, _locale, _audiences, _unlocks, fun), do: fun.()

  # The cached delivery payload: the published record, its media-enriched blocks,
  # and its published locale variants. All enrichment (the per-image media lookup
  # + `srcset`, and the `translations` lookup for hreflang/locale links) happens
  # here at cache-miss time, so a cache *hit* carries resolved media URLs and
  # translations and issues no further DB queries. Returns `nil` (not cached)
  # when nothing is found.
  defp payload(fetch, locale, ct, org_id, audiences) do
    # One call, not a walk: `:public_by_slug` resolves the site's fallback
    # chain itself (`Preparations.LocaleFallback`), in a single query.
    case fetch.(locale) do
      nil ->
        nil

      record ->
        build_payload(record, ct, org_id, audiences)
    end
  end

  # The delivery payload of one published record, shared by the slug route
  # (`payload/5`, cached) and the alias route (`serve_alias/2`, uncached), so a
  # page renders the same at either URL (#3193).
  defp build_payload(record, ct, org_id, audiences) do
    # Field-level localization (#1327): the page renders the record live,
    # so an empty `:fallback` field is filled here the way firing fills
    # it for the artifacts. Cached with the rest of the payload; a
    # sibling's publish busts every locale key of the slug.
    {record, _inherited} = KilnCMS.I18n.FieldFallback.fill(record)

    %{
      record: record,
      blocks: blocks(record, org_id, audiences),
      translations: translations(ct, record.slug, org_id, audiences),
      # The public byline (#2044): the people its flagged `:reference`
      # fields name, resolved as firing resolves them. Cached with the
      # rest; a target's re-fire wave busts this record's keys.
      bylines: KilnCMS.Firing.Bylines.for_document(record),
      # Its places with opening hours, for the JSON-LD. A cached one may still
      # name a special date that ended since; the TTL drops it.
      places: KilnCMS.Firing.Places.for_document(record)
    }
  end

  defp with_digest(nil), do: nil
  defp with_digest(payload), do: Map.put(payload, :digest, payload_digest(payload))

  # What the ETag knows of the payload (#2765): a hash of all of it, so every
  # input the render reads from it moves the validator — a fragment's blocks,
  # resolved media, a sibling translation, an inherited field, a byline, the
  # author's name, the category an SEO pattern names. None of those moves the
  # record's `updated_at`, and each has its own payload bust, so the next build
  # after one of them hashes differently.
  #
  # The whole map rather than the fields a template reads, so an input added to
  # the payload later is covered without anyone remembering this function. It
  # covers more than is rendered (whole sibling records, the author and media
  # structs), which can only cost a 200 where a 304 would have done, never a
  # stale 304. `:deterministic` and the sorted translations
  # (`translations/4`) keep two builds of the same data on the same digest.
  defp payload_digest(payload), do: term_digest(Map.delete(payload, :digest))

  defp term_digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # The first hit of `fetch` along the site's fallback chain for `locale`
  # (`KilnCMS.I18n.Fallback`) — `fr-CA → fr → en`, or whatever this site
  # configured. For the lookups whose read action has no chain of its own (the
  # teaser, the lock page, path aliases); `:public_by_slug` walks it in SQL.
  defp localized(fetch, locale, org_id) do
    org_id |> Fallback.chain(locale) |> Enum.find_value(fetch)
  end

  # Assign SEO metadata (read by the root layout) and the pre-enriched blocks,
  # then render. `payload` is a `%{record, blocks}` map (see `payload/2`) and
  # `ct` its `ContentTypes` entry.
  defp render_content(
         conn,
         template,
         %{record: record, blocks: blocks, translations: translations} = payload,
         ct,
         audiences,
         variant
       ) do
    # What the page names of its fields: its byline and its places. A payload
    # cached by an older build may have neither.
    named = %{bylines: Map.get(payload, :bylines, %{}), places: Map.get(payload, :places, [])}

    # Resolve the type's SEO patterns (#805) here, ahead of the cache headers,
    # so `etag/1` below hashes the values a visitor will actually be served.
    # Applied later, a pattern change was invisible to every client holding a
    # validator: `updated_at` and `published_version_id` do not move when only
    # the TYPE is edited, so a revalidating browser or CDN got a 304 and kept
    # the old `<title>` indefinitely.
    record = Patterns.apply_to(record, ct, KilnCMSWeb.Tenant.current_org(conn))

    # A render that depended on WHO asked must never be shared-cached. The public
    # headers carry `public, max-age=60, stale-while-revalidate=300`, so a CDN in
    # front would happily serve one member's gated render to every anonymous
    # visitor. ETag/304 is skipped for the same reason — a conditional hit would
    # revalidate against a body that isn't the same for everyone.
    # A variant render is private for the same reason a gated one is, and it is
    # worth spelling out because the failure is silent: with `public, max-age=60`
    # a CDN caches ONE variant and serves it to every visitor for the next
    # minute. The experiment then reports a 50/50 split that never happened.
    # `etag/1` has no variant dimension either, so a conditional request would
    # 304 a visitor into whichever arm the cache is holding.
    # A document behind a passphrase (#496) is private for the plainest reason of
    # the four: with `public, max-age=60` the first unlocked visitor populates a
    # shared cache, and the next sixty seconds of anonymous visitors read it
    # without ever seeing the lock page. A shared secret is weak access control;
    # a shared secret plus a shared cache is none.
    # And a `:content_view` goal document (#984) is private because the
    # conversion is counted at the ORIGIN: a CDN holding this page would swallow
    # every conversion after the first and report a fraction of the truth. See
    # `KilnCMS.Experiments.Delivery.goal_page?/1`.
    #
    # And a page whose site's own verification settings could not be read (#2505)
    # is drawn without the widget its forms need: true for this request, wrong
    # for the visitors a shared cache would hand it to.
    {blocks, challenge} = pin_challenge(conn, blocks)

    private? =
      audiences != [] or variant != nil or SiteSettings.transient?(challenge) or
        not is_nil(Map.get(record, :access_password_hash)) or
        Experiments.Delivery.goal_page?(conn)

    # Human verification on a form this page renders (#2249): the policy is
    # widened only when one draws the widget, and the ETag carries what the
    # forms render — fields, settings and the provider's site key — so a
    # client holding a validator sees a form edit. Both before the 304 branch,
    # so a conditional hit carries the same headers as the full response.
    conn = widen_for_forms(conn, BlockComponents.block_forms(blocks), challenge)
    forms_digest = forms_digest(blocks, challenge)

    # Only a shared render gets an ETag, so only it pays for the digests. A
    # payload built outside the cache (an aliased page, `serve_alias/2`) has
    # none stored and is hashed here.
    validators =
      if not private?,
        do: %{
          forms: forms_digest,
          payload: Map.get_lazy(payload, :digest, fn -> payload_digest(payload) end),
          menus: menus_digest(conn)
        }

    conn =
      if private?,
        do: put_private_delivery_headers(conn),
        else: put_delivery_cache_headers(conn, record, validators)

    # Both before the 304 branch below, so a conditional hit carries them too.
    conn = put_served_locales(conn, record.locale)

    # Before the 304 branch below, so a conditional hit carries the same header.
    conn = KilnCMSWeb.Robots.put(conn, record)

    start = System.monotonic_time()

    result =
      if not private? and delivery_fresh?(conn, record, validators) do
        send_resp(conn, :not_modified, "")
      else
        render_content_body(conn, template, record, blocks, translations, named, ct, variant)
      end

    # Delivery-render duration telemetry (#206), tagged by content type and
    # whether the response was a 304.
    :telemetry.execute(
      [:kiln_cms, :delivery, :render],
      %{duration: System.monotonic_time() - start, count: 1},
      %{type: to_string(ct.type), status: result.status}
    )

    result
  end

  # `record` and `blocks` stay CANONICAL through every assign below — the page
  # title, the meta description, the canonical URL and the schema.org graph are
  # all built from them. Only the final `render/3` sees the variant. That is
  # invariant 3 (`KilnCMS.Experiments`): a variant changes what a human reads,
  # never what a machine indexes.
  defp render_content_body(conn, template, record, blocks, translations, named, ct, variant) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    base_url = KilnCMSWeb.Tenant.base_url(org)

    conn
    # The chrome (`<html lang>`, the header, the menus, the switcher) is in the
    # reader's language, the URL's (#2595); the article is in the record's,
    # which a fallback chain can make differ (`/fr/x` answered by an English
    # record). The templates mark that with `<article lang>`.
    |> assign(:locale, locale(conn))
    |> assign(:content_locale, content_locale(record.locale))
    |> assign(:page_title, record.seo_title || record.title)
    |> assign(:meta_description, record.seo_description)
    |> assign(:meta_keywords, record.seo_keywords)
    |> assign(
      :canonical_url,
      record.canonical_url || locale_url(ct, record.slug, record.locale, base_url)
    )
    |> assign(:og_image, record.seo_image)
    |> assign(:og_type, "article")
    |> assign(:hreflang, hreflang_alternates(ct, translations, base_url))
    |> assign(
      :locale_links,
      locale_links(ct, record, translations, locale(conn), org.id, base_url)
    )
    |> assign(
      :feeds,
      feed_alternates(ct, org, base_url, locale(conn)) ++
        calendar_alternates(ct, org, base_url)
    )
    |> assign(
      :json_ld,
      json_ld_script(StructuredData.document(record, ct, org, named.bylines, named.places))
    )
    |> assign(:bylines, named.bylines)
    |> assign(:experiment_variant, variant && variant.id)
    |> render_variant(template, record, blocks, variant, org.id)
  end

  # A variant that patches blocks can render a form the canonical page does
  # not (#2249), so its policy is widened from what it actually renders. A
  # variant render is private — no ETag to keep in step.
  defp render_variant(conn, template, record, blocks, variant, org_id) do
    {rendered, challenge} =
      pin_challenge(conn, variant_blocks(record, blocks, variant, org_id, conn))

    conn
    |> widen_for_forms(BlockComponents.block_forms(rendered), challenge)
    |> render(template,
      record: Experiments.Assignment.apply_to_record(record, variant),
      blocks: rendered
    )
  end

  # The provider and keys the page's forms are checked with, its site's (#2505),
  # and the blocks with every such form carrying them, so the widget is drawn
  # from the read the policy and the ETag were. Blocks already carrying them keep
  # them. A page with no form asking for a check costs no lookup.
  defp pin_challenge(conn, blocks) do
    case Enum.find(BlockComponents.block_forms(blocks), &match?(%{challenge: :always}, &1)) do
      nil ->
        {blocks, Challenge.config()}

      form ->
        config = SiteSettings.for_form(%{form | org_id: KilnCMSWeb.Tenant.current_org(conn).id})
        {BlockComponents.map_block_forms(blocks, &SiteSettings.pin(&1, config)), config}
    end
  end

  defp widen_for_forms(conn, forms, config) do
    if Enum.any?(forms, &Challenge.form_required?(config, &1)),
      do: ChallengeCsp.widen_for_forms(conn, config),
      else: conn
  end

  # What the forms on a page render, for its ETag (#2249): each form's id,
  # `updated_at` and effective challenge, its fields' ids and `updated_at`, and
  # — when any of them draws the widget — the provider and site key. `""` for a
  # page with no form, so its ETag is exactly what it was. A form or field
  # write busts the payload cache (`Changes.BustFormCache`), so these are the
  # rows the next render reads.
  defp forms_digest(blocks, config) do
    forms = blocks |> BlockComponents.block_forms() |> Enum.uniq_by(& &1.id)

    parts =
      Enum.map(forms, fn form ->
        fields =
          case Map.get(form, :fields) do
            fields when is_list(fields) ->
              Enum.map_join(fields, ",", &"#{&1.id}@#{&1.updated_at}")

            _not_loaded ->
              ""
          end

        challenge = if Challenge.form_required?(config, form), do: "always", else: "off"

        "#{form.id}@#{form.updated_at}@#{challenge}[#{fields}]#{form_day(form)}#{form_window(form)}"
      end)

    parts =
      if Enum.any?(forms, &Challenge.form_required?(config, &1)),
        do: parts ++ [Challenge.forms_fingerprint(config)],
        else: parts

    Enum.join(parts, ";")
  end

  # A field that refuses past dates renders today as its `min`, so a page with
  # one changes each day, in the form's time zone. `""` for any other form.
  defp form_day(%{fields: fields} = form) when is_list(fields) do
    if fields |> KilnCMS.Forms.input_fields() |> Enum.any?(&DateLimits.no_past?/1),
      do: "@" <> Date.to_iso8601(NaiveDateTime.to_date(DateLimits.local_now(form))),
      else: ""
  end

  defp form_day(_form), do: ""

  # A form with an open/close schedule (#2264) renders its fields or its
  # closed message by the clock, so its state is part of the ETag. `""` for
  # a form with no schedule.
  defp form_window(form) do
    if Availability.scheduled?(form) do
      case Availability.schedule_status(form) do
        :open -> "@open"
        {:closed, reason} -> "@" <> Atom.to_string(reason)
      end
    else
      ""
    end
  end

  # Applying the patch to the STORED blocks and re-running the pipeline, rather
  # than patching the enriched output: the patch addresses blocks by their `_id`
  # in typed-union terms, and everything downstream — fragment expansion, the
  # legacy conversion, the batched media and form preloads — then sees an
  # ordinary tree with no idea experiments exist.
  #
  # That re-run is not cheap (fragment expansion plus the batched media and form
  # loads), and an experimented page is `no-store`, so nothing absorbs it. So it
  # is skipped entirely unless the variant actually patches a block — a headline
  # or excerpt test, which is the common case, reuses the blocks already built
  # for the canonical payload and costs nothing extra.
  defp variant_blocks(_record, blocks, nil, _org_id, _conn), do: blocks

  defp variant_blocks(record, blocks, variant, org_id, conn) do
    if Experiments.Assignment.patches_blocks?(variant) do
      patched = Experiments.Assignment.apply_to_blocks(record.blocks, variant)

      %{record | blocks: patched}
      |> blocks(org_id, reader_audiences(conn))
    else
      blocks
    end
  end

  # Feed autodiscovery (#486): the site-wide feed plus this type's own, so a
  # reader landing on a post can subscribe to just that type. Built from
  # `FeedController.feed_path/2` rather than spelled out here, so the advertised
  # URL and the routed one cannot drift. A type that doesn't syndicate
  # advertises only the site-wide feed; if nothing syndicates, nothing is
  # advertised at all.
  # Advertised in the reader's locale, the URL's (#720, #2595). A French reader
  # on a French article was being pointed at the default-locale feed, which
  # carries no article they can read — and the locale feeds exist precisely so
  # that reader has one. Part of the chrome: under `/fr/` a fallback article in
  # English still advertises the French feed, as the header links to `/fr/blog`.
  # Same reason the paths come from `FeedController`: the advertised URL and
  # the routed one cannot drift.
  # Whether this type syndicates and whether *anything* does are the same
  # question about the same site's policy (#719), so both are answered from one
  # resolved policy rather than two lookups that could disagree. `syndicated?/2`
  # rather than a membership test against the list: it is the predicate that owns
  # the answer, and it compares names as strings — a descriptor's `type` is an
  # atom for a compiled type and a string for a dynamic one.
  defp feed_alternates(ct, org, base_url, locale) do
    policy = Feeds.policy(org.id)

    case Feeds.syndicated_types(org.id, policy) do
      [] ->
        []

      _any ->
        site = KilnCMS.Branding.for_org(org.id).site_name
        scope = %{locale: locale, taxonomy: nil}

        types =
          if Feeds.syndicated?(ct, policy),
            do: [{nil, site}, {ct, "#{site} — #{ct.label}"}],
            else: [{nil, site}]

        for {descriptor, title} <- types,
            {format, mime} <-
              [{:atom, "application/atom+xml"}, {:json, "application/feed+json"}] do
          %{
            type: mime,
            title: title,
            href: base_url <> KilnCMSWeb.FeedController.scoped_path(descriptor, scope, format)
          }
        end
    end
  end

  # Calendar autodiscovery (#480), riding the same `rel="alternate"` block. Built
  # from `CalendarController.calendar_path/1` for the reason the feeds are: the
  # advertised URL and the routed one cannot drift.
  #
  # Without this the `.ics` routes exist and nothing links to them, so a visitor
  # can only reach an event calendar by guessing the URL — the inert-surface
  # shape a round-one review caught on #489.
  defp calendar_alternates(ct, org, base_url) do
    case KilnCMS.Events.calendar_types(org.id) do
      [] ->
        []

      types ->
        site = KilnCMS.Branding.for_org(org.id).site_name
        scope = Enum.find(types, &(to_string(&1.type) == to_string(ct.type)))

        [{nil, site} | if(scope, do: [{scope, "#{site} — #{scope.label}"}], else: [])]
        |> Enum.map(fn {descriptor, title} ->
          %{
            type: "text/calendar",
            title: title,
            href: base_url <> KilnCMSWeb.CalendarController.calendar_path(descriptor)
          }
        end)
    end
  end

  # Published locale variants of `slug`, scoped to the request's site (#336) so
  # hreflang/locale links never point at another org's content. Best-effort: a
  # content type without a translations interface simply yields none.
  #
  defp translations(ct, slug, org_id, audiences) do
    # authorize?: false — delivery (moduledoc): `:published_translations`
    # filters published + audience + unlock itself (no unlocks are passed, so
    # a locked variant is simply not listed), and `tenant:` scopes it to this
    # site.
    # Sorted by locale (#2765): the read has no order of its own, and the
    # hreflang links, the payload digest and so the ETag must not depend on
    # the order Postgres happened to return the rows in.
    ct.type
    |> ContentTypes.list_translations(slug,
      audiences: audiences,
      authorize?: false,
      tenant: org_id
    )
    |> Enum.sort_by(& &1.locale)
  rescue
    _ -> []
  end

  # `rel="alternate" hreflang` entries for every published locale variant, plus
  # an `x-default` pointing at the default locale.
  defp hreflang_alternates(ct, translations, base_url) do
    default = I18n.default_locale()

    alternates =
      for t <- translations,
          do: %{hreflang: t.locale, href: locale_url(ct, t.slug, t.locale, base_url)}

    case Enum.find(translations, &(&1.locale == default)) do
      nil ->
        alternates

      t ->
        alternates ++
          [%{hreflang: "x-default", href: locale_url(ct, t.slug, default, base_url)}]
    end
  end

  # Language-switcher links for a document (#1765): every locale this site
  # runs whose fallback chain reaches a published variant of it — the same
  # locales whose URL for this slug serves something. It used to list the
  # published translations only, so an English post read at `/fr/…` (served
  # through the fallback chain) had a one-entry switcher, which the header
  # hides, and no way back to English.
  #
  # `current` is the locale the reader asked for, the one in the URL, not the
  # variant served: that is the link that leads back here.
  defp locale_links(ct, record, translations, requested, org_id, base_url) do
    published = MapSet.new([record | translations], & &1.locale)
    chains = Fallback.chains(org_id)

    for locale <- I18n.locales(),
        chains |> Fallback.chain(locale) |> Enum.any?(&MapSet.member?(published, &1)) do
      %{
        locale: locale,
        href: locale_url(ct, record.slug, locale, base_url),
        current: locale == requested
      }
    end
  end

  # Absolute public URL for `slug` in `locale` (non-default locales are prefixed).
  defp locale_url(ct, slug, locale, base_url) do
    prefix = if locale == I18n.default_locale(), do: "", else: "/#{locale}"
    "#{base_url}#{prefix}#{ContentTypes.public_prefix(ct)}/#{slug}"
  end

  # Pre-render the JSON-LD as a safe <script> tag. HEEx doesn't interpolate
  # inside a literal <script> element, so the layout injects this with `{...}`.
  # `escape: :html_safe` escapes `<`/`>`/`&`, so the JSON can't break out of the
  # tag.
  # Jason's escape: :html_safe escapes < > & so the JSON cannot leave the <script>.
  # sobelow_skip ["XSS.Raw"]
  defp json_ld_script(data) do
    json = Jason.encode!(data, escape: :html_safe)
    Phoenix.HTML.raw(~s(<script type="application/ld+json">#{json}</script>))
  end

  defp blocks(record, org_id, audiences) do
    # Blocks are stored as the typed union (Kiln v2) and rendered from the view
    # maps `BlockComponents.view_blocks/1` builds from them — the same maps every
    # preview renders — plus the media and form enrichment only delivery adds.
    # A `columns` block (#335) nests child blocks, so the tree is built
    # recursively and flattened once for the media/form preloads — a nested image
    # or form is loaded in the same batched query as a top-level one.
    #
    # Reusable fragments (#479) are inlined first, so everything after this line
    # — the media/form preloads included — sees the real tree. HTML delivery
    # renders live from the block tree rather than from the fired artifact, so
    # the expansion has to happen on this path too. `audiences` is the reader's,
    # and the payload cache is already keyed on it.
    #
    # Rendered in the record's locale, not the request's (#2164): the payload
    # cache builds this in another process, which has no request locale, and
    # the renderers write reader-facing labels (a code block's) into the HTML.
    # `BlockViews.document_view_blocks/3` does both, as it does for every
    # preview.
    tree =
      KilnCMSWeb.BlockViews.document_view_blocks(record.blocks, record,
        audiences: audiences,
        org_id: org_id
      )

    flat = flatten_block_tree(tree)

    media = load_block_media(flat, org_id)
    forms = load_block_forms(flat, org_id)

    # Heading ids go on here, over the finished page, so `#section` links land
    # and repeats are numbered page-wide. An experiment variant that patches
    # blocks re-runs this function, so it is anchored the same way.
    tree
    |> Enum.map(&enrich_block(&1, media, forms))
    |> KilnCMS.HeadingAnchors.anchor_tree()
  end

  # Depth-first block list, so the media/form preloads see nested blocks too.
  defp flatten_block_tree(blocks) do
    Enum.flat_map(blocks, fn
      %{type: "columns", columns: cols} = block ->
        [block | Enum.flat_map(cols, &flatten_block_tree(&1.blocks))]

      block ->
        [block]
    end)
  end

  # Batch-load the active forms referenced by form blocks (fields included),
  # keyed by slug — inactive/unknown slugs simply don't enrich, except an
  # inactive form with a closed message (#2264), which renders that message.
  # Which forms those are changes only on a form write, which busts this
  # payload's cache (`Changes.BustFormCache`).
  defp load_block_forms(blocks, org_id) do
    slugs =
      for b <- blocks,
          b.type == "form",
          slug = b[:form_slug] || b.content,
          is_binary(slug) and slug != "",
          uniq: true,
          do: slug

    # Tenant-scoped so a page only embeds forms from its own site (#336).
    Map.new(slugs, fn slug ->
      {slug, KilnCMS.Forms.get_active(slug, org_id) || KilnCMS.Forms.get_closed(slug, org_id)}
    end)
  end

  # Batch-load the media items referenced by image and gallery blocks (so we
  # render one query, not one per image).
  #
  # A gallery's ids live one level down, inside its `images` list, so collecting
  # only top-level `media_id` would leave every gallery image with no srcset, no
  # focal point and no intrinsic dimensions on the public site — a silent
  # degradation, since the stored url still renders (#482).
  defp load_block_media(blocks, org_id) do
    ids = blocks |> Enum.flat_map(&block_media_ids/1) |> Enum.uniq()

    case ids do
      [] ->
        %{}

      ids ->
        # authorize?: false — delivery (moduledoc), so the tenant is the guard:
        # a page can only enrich media from its own site (#336), and the ids
        # come from blocks of a record delivery already resolved as readable.
        CMS.list_media_items!(
          authorize?: false,
          tenant: org_id,
          query: [filter: [id: [in: ids]]]
        )
        |> Map.new(&{&1.id, &1})
    end
  end

  # Filtered to real uuids once, here, rather than in each clause.
  #
  # A blank `media_id` is the normal state of an image pasted in by URL — but
  # `media_id` is a free-text block field, so an importer or an API caller can
  # put anything in it, and `id` is a uuid column: Ash rejects a non-uuid at
  # query build, which means `list_media_items!` *raises* and the published page
  # 500s for every visitor. `KilnCMS.Firing.References` has guarded this since
  # it was written; delivery never did, and a gallery multiplies the exposure
  # from one id per block to N.
  defp block_media_ids(%{type: "image"} = block),
    do: Enum.filter([block[:media_id]], &valid_media_id?/1)

  defp block_media_ids(%{type: "gallery", images: images}),
    do: images |> Enum.map(& &1[:media_id]) |> Enum.filter(&valid_media_id?/1)

  defp block_media_ids(_block), do: []

  defp valid_media_id?(id) when is_binary(id), do: match?({:ok, _}, Ecto.UUID.cast(id))
  defp valid_media_id?(_id), do: false

  # The view map already carries everything the renderer reads from the block
  # itself (`BlockComponents.view_blocks/1`); what only delivery adds is what
  # the batched media and form loads found.
  defp enrich_block(%{type: "columns", columns: cols} = block, media, forms) do
    # Each column's blocks go through the same enrichment a top-level block does.
    cols =
      for col <- cols, do: %{col | blocks: Enum.map(col.blocks, &enrich_block(&1, media, forms))}

    %{block | columns: cols}
  end

  defp enrich_block(%{type: "image"} = block, media, _forms) do
    case media[block[:media_id]] do
      %{} = item ->
        Map.merge(block, %{
          srcset: srcset(item),
          # Alternate encodings for `<picture>` (#473). Separate from `srcset`
          # on purpose — see `Media.Presentation`.
          sources: KilnCMS.Media.Presentation.sources(item),
          # The block's own alt wins, with the library row as the fallback
          # behind it. This used to take `item.alt` unconditionally, which put
          # this surface at odds with every other one: the fired `:web`
          # artifact, the pop-out preview and the in-context editor all render
          # the block's alt, and `Validations.MediaAltText` gates publishing on
          # the block's alt and says in as many words that it "is what ships".
          # It wasn't. An image block described for its placement, pointing at a
          # library row nobody had filled in, passed the gate and then shipped
          # `alt=""` on the live site — the one surface the gate exists to
          # protect (#403, #482).
          alt: presence(block[:alt]) || item.alt,
          width: item.width,
          height: item.height,
          focal: focal_style(item)
        })

      _none ->
        block
    end
  end

  # Per-item media enrichment (#482), mirroring what the `image` clause does for
  # a single image. An item whose `media_id` resolved to nothing still renders
  # from its stored url — just without srcset/focal/dimensions — which is what
  # happens when media is deleted out from under a published document.
  defp enrich_block(%{type: "gallery", images: images} = block, media, _forms),
    do: %{block | images: Enum.map(images, &gallery_image(&1, media[&1[:media_id]]))}

  # nil form (inactive/unknown slug) → the component renders nothing.
  defp enrich_block(%{type: "form"} = block, _media, forms),
    do: Map.put(block, :form, forms[block[:form_slug] || block.content])

  defp enrich_block(block, _media, _forms), do: block

  defp gallery_image(image, item) do
    Map.merge(image, %{
      # The item's own alt wins: it is the one written *for this placement*,
      # and `MediaItem.alt` is the library-wide default behind it. Same
      # precedence #403 established for the single-image block.
      alt: presence(image[:alt]) || (item && item.alt),
      srcset: item && KilnCMS.Media.Presentation.srcset(item),
      sources: (item && KilnCMS.Media.Presentation.sources(item)) || [],
      width: item && item.width,
      height: item && item.height,
      focal: item && KilnCMS.Media.Presentation.focal_style(item)
    })
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_value), do: nil

  # `srcset/1` and `focal_style/1` live in `KilnCMS.Media.Presentation` — the
  # gallery block (#482) is the second consumer, and `srcset`'s exclusion of
  # cropped variants is the kind of rule that gets reintroduced by someone
  # writing a second builder rather than finding the first.
  defp srcset(item), do: KilnCMS.Media.Presentation.srcset(item)
  defp focal_style(item), do: KilnCMS.Media.Presentation.focal_style(item)

  defp not_found(conn, path) do
    # Every HTML URL miss funnels through here, so this is where the aggregated
    # 404 counter is written (#472) — after the alias table, the redirect table
    # and the teaser have all missed, i.e. only for paths nothing can serve.
    # Off the request path and best-effort; see `KilnCMSWeb.MissedPathTracking`.
    #
    # `path` is the caller's, NOT `conn.request_path`: the two diverge (empty
    # segments collapse, `%xx` stays encoded in `request_path`), and this is the
    # exact string `Redirects.resolve/3` was just asked for. Recording anything
    # else would list a path whose one-click redirect could never fire.
    KilnCMSWeb.MissedPathTracking.track(path, locale(conn), current_org_id(conn))

    # Probe-shaped 404s feed the scanner guard (#2253). Off unless configured;
    # delivery 404s only, and it never raises into this render.
    KilnCMS.Security.ScannerGuard.record_miss(conn, path)

    conn
    # A 404 may be an unpublished/draft slug — never let a CDN or browser cache
    # it (it would mask the page once published).
    |> put_resp_header("cache-control", "no-store")
    |> put_status(:not_found)
    |> put_view(KilnCMSWeb.ErrorHTML)
    # A title, so the tab reads "Page not found · Acme Docs" rather than the
    # bare brand name. The endpoint-level `render_errors` twin cannot be given
    # one — Phoenix builds those assigns itself — and renders the brand alone,
    # which is correct if less specific (#559).
    |> render(:"404", page_title: gettext("Page not found"))
  end

  # CDN/browser cache headers for published HTML: a short shared max-age with a
  # longer stale-while-revalidate window (the in-BEAM cache is single-node, so
  # these let a CDN absorb origin load), plus a content ETag for conditional GETs.
  #
  # The language is the URL's (#2595): the path prefix or the default, never
  # the session, so the URL is the whole cache key. `Vary: Accept-Language`
  # stays as a published contract (docs/performance.md); delivery does not
  # read that header today.
  # Personalised or paywalled HTML: never shared-cacheable. `Vary: Cookie` is a
  # belt (CDNs honour it unevenly); `no-store` is the actual control.
  defp put_private_delivery_headers(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("vary", "Cookie, Accept-Language")
  end

  defp put_delivery_cache_headers(conn, record, validators) do
    conn
    |> SharedCache.put_public()
    |> put_resp_header("vary", "Accept-Language")
    |> put_resp_header("etag", etag(record, conn, validators))
  end

  # `Content-Language` names the reader's language, the URL's: the chrome and
  # every word Kiln writes around the article are in it (#2595). The article
  # itself is the record's, which a fallback chain can make differ (`/fr/x`
  # answered by an English record); `x-kiln-locale` names that, as it does on
  # the headless APIs. Not `KilnCMSWeb.DeliveryLocale.put_served/2`, which
  # sets both headers to the record's locale.
  defp put_served_locales(conn, content_locale) do
    conn
    |> put_resp_header("content-language", locale(conn))
    |> put_resp_header("x-kiln-locale", content_locale)
  end

  # The language the article is marked and rendered in: the record's, or the
  # site's default once that locale is no longer supported (#2597). Gettext
  # already falls back that way inside `BlockComponents.in_locale/1`, so a raw
  # `lang` would name a language none of Kiln's words on the page are in.
  # `x-kiln-locale` keeps the record's own value: it names the stored record,
  # as the headless APIs do.
  defp content_locale(record_locale), do: I18n.normalize(record_locale)

  # The resolved SEO fields are part of the raw string, not just the record's
  # own timestamps: with a type-level pattern (#805) two responses can differ
  # while every column on the record is identical. `render_content/6` resolves
  # before this is called, so what is hashed is what is sent.
  #
  # Head generation (#1079) is the same idea for layout-facing settings: feed
  # autodiscovery, branding, code injection and calendar links live in `<head>`
  # but are not columns on the content row, so a settings save must move the
  # ETag or a revalidating client keeps a 304 body whose links are already wrong.
  # The site's base URL is named outright (#3194), not left to a head-generation
  # bump: a host-cache refill can race a bump, and a node that misses the
  # broadcast keeps its old token, either of which would pin old URLs behind a
  # 304. `BustSiteUrls` still drops the aggregates built from it.
  #
  # `validators.forms` (#2249, `forms_digest/2`) is appended only when the page
  # renders a form. It stays apart from the payload digest because it also
  # names the human-verification config, which is runtime, not payload.
  #
  # `validators.payload` (#2765, `payload_digest/1`) is everything the render
  # reads from the cached payload that is not a column on the row: fragments,
  # resolved media, sibling translations, inherited fields, bylines, the
  # author and category. `validators.menus` (`menus_digest/1`) is the header
  # and footer navigation, whose links follow their targets' published paths.
  #
  # The build is named last (#2463, `KilnCMSWeb.BuildFingerprint`): the page is
  # rendered by this request's code, so a deploy that changes a template or a
  # block renderer must move the ETag too, or a revalidating client keeps the
  # old markup for as long as the content goes unedited.
  #
  # The chrome's locale is named too (#2595): `/fr/x` and `/x` can be answered
  # by the same record, around it French chrome at one and English at the
  # other, and a validator from one must never 304 a request for the other.
  #
  # The tag is weak (#2766): it names the inputs, not the bytes, and the page is
  # the same whatever its encoding. Bandit will not compress a response that
  # carries a strong ETag, so a strong one sent every page out uncompressed.
  defp etag(record, conn, validators) do
    org_id = current_org_id(conn)
    chrome_locale = locale(conn)

    # The site's own base URL as this request renders it (#3194): canonical,
    # hreflang and Open Graph URLs are built from it, so the tag names exactly
    # the URLs in the body, whatever a host cache or a missed bust left behind.
    base_url = KilnCMSWeb.Tenant.base_url(KilnCMSWeb.Tenant.current_org(conn))

    raw =
      "#{record.id}:#{record.locale}:#{record.updated_at}:#{record.published_version_id}" <>
        ":#{base_url}" <>
        ":#{record.seo_title}:#{record.seo_description}" <>
        ":#{KilnCMSWeb.Robots.directive(record)}" <>
        ":#{KilnCMS.Cache.head_generation(org_id)}" <>
        if(validators.forms == "", do: "", else: ":" <> validators.forms) <>
        ":chrome=#{chrome_locale}" <>
        ":p=#{validators.payload}:m=#{validators.menus}" <>
        ":" <> KilnCMSWeb.BuildFingerprint.fingerprint()

    digest = :sha256 |> :crypto.hash(raw) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    ~s(W/"#{digest}")
  end

  # Weak comparison (RFC 9110 §13.1.2), as `If-None-Match` requires: the
  # validator may come back with or without `W/` (a compressing CDN adds it),
  # inside a list, or as `*`.
  defp delivery_fresh?(conn, record, validators) do
    PublicCache.fresh?(conn, etag(record, conn, validators))
  end

  # The header and footer menus as `Layouts.public/1` renders them (#2765):
  # the same keys, locale and cached trees, so this is two cache hits. A
  # `:content` item's URL is its target's current published path and an
  # unpublished target drops out, neither of which moves anything on this
  # page's row.
  defp menus_digest(conn) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    brand = KilnCMS.Branding.for_org(org)
    locale = locale(conn)

    [brand.header_menu_key, brand.footer_menu_key]
    |> Enum.map(&(&1 && KilnCMS.CMS.Menus.public_tree(&1, locale, org.id)))
    |> term_digest()
  end
end
